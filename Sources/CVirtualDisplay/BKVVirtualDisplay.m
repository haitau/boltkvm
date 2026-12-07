// BKVVirtualDisplay.m
//
// A minimal wrapper over the private CGVirtualDisplay API. The creation and
// HiDPI-negotiation logic is extracted from lyonDan/vdscreen (MIT); see
// THIRD_PARTY_NOTICES.md. Only what boltkvm needs is vendored: create, verify
// the mode, report the displayID, and notice when the system takes the display
// away. Layout restore, main-display switching and the CLI stay upstream.

#import "BKVVirtualDisplay.h"
#import "CGVirtualDisplayShim.h"

#import <Foundation/Foundation.h>
#import <CoreGraphics/CoreGraphics.h>

struct BKVVirtualDisplay {
    void *display;              // CGVirtualDisplay, +1 retained
    int width;
    int height;
    int hiDPI;
    void (*lostHandler)(void *);
    void *lostContext;
};

/// Stable per-identity serial: the system remembers a display's last mode by
/// identity, and a fresh random serial would make every launch a new display.
static uint32_t BKVSerialFor(NSString *identity) {
    uint32_t hash = 2166136261u;
    const char *bytes = identity.UTF8String;
    while (bytes && *bytes) {
        hash ^= (uint32_t)(uint8_t)*bytes++;
        hash *= 16777619u;
    }
    return hash;
}

/// The six T5 preset logical sizes. Every display registers each preset's 1:1
/// and 2x backing mode (deduped by backing size), so the client's quality and
/// resolution choices can be reached with an in-place mode switch instead of a
/// destroy-and-recreate round trip.
static const int BKVPresets[][2] = {
    {3008, 1692}, {1728, 1117}, {1920, 1080},
    {2560, 1440}, {2880, 1620}, {3840, 2160},
};
static const int BKVPresetCount = (int)(sizeof(BKVPresets) / sizeof(BKVPresets[0]));

/// The largest backing mode the bank may register (3840x2160 at 2x); the
/// descriptor's max pixels must cover it or applySettings silently drops the
/// mode. Custom requests larger than a preset still widen the max below.
/// A 1:1 display never registers 2x backing modes at all — the probe-adjacent
/// E2E run showed macOS 27 refuses applySettings outright for an hiDPI=0
/// display whose mode bank carries 2x backings, and a 1:1 display has no use
/// for them.
static const int BKPresetMaxPixelsWide = 7680;
static const int BKPresetMaxPixelsHigh = 4320;

/// Presets the T5 spike (tools/vd-modeswitch-probe.swift, 2026-12-07,
/// macOS 27.2.1 / M5 Pro) switched in place while holding the 2x backing
/// store before the session's repeated create/destroy + switch cycles wedged
/// WindowServer twice and panicked the kernel — see
/// docs/reports/2026-12-07-vd-modeswitch-panic.md. The verdict for automated
/// switching is NO-GO; this list only bounds what the explicit
/// BOLTKVM_VD_HOT_SWITCH=1 path may attempt (single switches, never loops).
/// 1920x1080 is additionally excluded because its scaled mode (1920x1080 on
/// a 3840x2160 backing) was refused with CGError 1001 whenever the full
/// preset family was registered — the backing size is then also a standalone
/// preset mode, and the WindowServer will not re-interpret it as a scaled
/// mode. Transitions to/from 1920x1080 (and to any custom size) always take
/// the destroy-and-recreate path.
static BOOL BKVHotSwitchablePreset(int w, int h) {
    static const int verified[][2] = {
        {3008, 1692}, {1728, 1117}, {2560, 1440}, {2880, 1620}, {3840, 2160},
    };
    const int count = (int)(sizeof(verified) / sizeof(verified[0]));
    for (int i = 0; i < count; i++) {
        if (verified[i][0] == w && verified[i][1] == h) return YES;
    }
    return NO;
}

/// Dumps every advertised mode so a missing HiDPI variant is distinguishable
/// from a present-but-unapplicable one.
static void BKVDumpModes(CGVirtualDisplay *display) {
    CGDirectDisplayID did = (CGDirectDisplayID)[display displayID];
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, NULL);
    if (!modes) {
        fprintf(stderr, "virtual display: modes dump: no mode list\n");
        return;
    }
    for (CFIndex i = 0; i < CFArrayGetCount(modes); i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        fprintf(stderr, "virtual display: modes dump: %ux%u pixel=%ux%u refresh=%.0f\n",
                (unsigned)CGDisplayModeGetWidth(mode), (unsigned)CGDisplayModeGetHeight(mode),
                (unsigned)CGDisplayModeGetPixelWidth(mode), (unsigned)CGDisplayModeGetPixelHeight(mode),
                CGDisplayModeGetRefreshRate(mode));
    }
    CFRelease(modes);
}

/// Runs the main run loop briefly so the window server can apply a mode change.
static void BKVPump(double seconds) {
    NSDate *deadline = [NSDate dateWithTimeIntervalSinceNow:seconds];
    while ([deadline timeIntervalSinceNow] > 0) {
        [[NSRunLoop mainRunLoop] runMode:NSDefaultRunLoopMode
                             beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    }
}

static CGVirtualDisplayDescriptor *BKVDescriptor(NSString *name, int w, int h,
                                                 BOOL hiDPI, NSString *identity,
                                                 BKVVirtualDisplay *owner) {
    CGVirtualDisplayDescriptor *desc = [[CGVirtualDisplayDescriptor alloc] init];
    desc.queue = dispatch_get_main_queue();
    desc.name = name;
    // The max must cover the whole mode bank (presets included), not just the
    // requested size, or applySettings silently drops the out-of-range modes.
    // The 1:1 fallback keeps main's minimal shape (requested size only): a
    // 1:1 display whose bank carries larger preset modes implies densities
    // macOS 27 refuses outright.
    desc.maxPixelsWide = (unsigned)(hiDPI ? MAX(BKPresetMaxPixelsWide, w * 2) : w);
    desc.maxPixelsHigh = (unsigned)(hiDPI ? MAX(BKPresetMaxPixelsHigh, h * 2) : h);
    // ~100 DPI is what makes the system treat the size as physically plausible;
    // getting this wrong silently costs the HiDPI variant.
    desc.sizeInMillimeters = CGSizeMake(w * 0.254, h * 0.254);
    desc.vendorID = 0x1AB2;
    desc.productID = 0x1234;
    desc.serialNum = BKVSerialFor(identity);
    if (owner) {
        desc.terminationHandler = ^(id reason, id gone) {
            void (*handler)(void *) = owner->lostHandler;
            void *context = owner->lostContext;
            if (handler) handler(context);
        };
    }
    return desc;
}

static CGVirtualDisplay *BKVMakeDisplay(NSString *name, int w, int h, BOOL hiDPI,
                                        NSString *identity, BKVVirtualDisplay *owner) {
    CGVirtualDisplayDescriptor *desc = BKVDescriptor(name, w, h, hiDPI, identity, owner);
    CGVirtualDisplaySettings *settings = [[CGVirtualDisplaySettings alloc] init];
    settings.hiDPI = hiDPI ? 1 : 0;
    // One mode object per distinct backing size: the requested size first (the
    // system tends to start on the first registered mode), then every preset's
    // 2x and 1:1 backing. Dedupe matters beyond tidiness - 1920x1080's 2x
    // backing IS 3840x2160's 1:1 backing; the probe showed 11 distinct sizes
    // for the six presets. Registering the preset sizes is what lets an
    // operator request a different resolution without a display rebuild (T5).
    NSMutableArray<CGVirtualDisplayMode *> *modes = [NSMutableArray array];
    NSMutableSet<NSString *> *seen = [NSMutableSet set];
    void (^addMode)(int, int) = ^(int bw, int bh) {
        NSString *key = [NSString stringWithFormat:@"%dx%d", bw, bh];
        if ([seen containsObject:key]) return;
        [seen addObject:key];
        [modes addObject:[[CGVirtualDisplayMode alloc] initWithWidth:(unsigned)bw
                                                              height:(unsigned)bh
                                                         refreshRate:60.0]];
    };
    if (!hiDPI) {
        // The 1:1 fallback rebuild keeps the pre-T5 minimal bank: macOS 27
        // refuses a 1:1 display whose bank carries larger preset modes (they
        // imply densities the panel cannot plausibly have for the same
        // sizeInMillimeters), and a degraded 1:1 display only has to preserve
        // the proportions of the current request.
        settings.modes = @[[[CGVirtualDisplayMode alloc] initWithWidth:(unsigned)w
                                                                height:(unsigned)h
                                                           refreshRate:60.0]];
    } else {
        addMode(w * 2, h * 2);
        addMode(w, h);
        for (int i = 0; i < BKVPresetCount; i++) {
            addMode(BKVPresets[i][0] * 2, BKVPresets[i][1] * 2);
            addMode(BKVPresets[i][0], BKVPresets[i][1]);
        }
        settings.modes = modes;
    }
    CGVirtualDisplay *display = [[CGVirtualDisplay alloc] initWithDescriptor:desc];
    if (!display) {
        fprintf(stderr, "virtual display: initWithDescriptor returned nil (class present: %d)\n",
                NSClassFromString(@"CGVirtualDisplay") != nil);
        return nil;
    }
    BOOL applied = [display applySettings:settings];
    if (!applied) {
        fprintf(stderr, "virtual display: applySettings refused %dx%d hiDPI=%d\n", w, h, hiDPI ? 1 : 0);
    }
    return applied ? display : nil;
}

/// Reads back the mode the system actually picked. CGDisplayModeGetPixelWidth is
/// trustworthy for virtual displays, so this confirms both the logical size and
/// that the backing store really is 2x.
static BOOL BKVModeMatches(CGVirtualDisplay *display, int w, int h, BOOL requireHiDPI) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode((CGDirectDisplayID)[display displayID]);
    if (!mode) return NO;
    BOOL sizeOK = (int)CGDisplayModeGetWidth(mode) == w && (int)CGDisplayModeGetHeight(mode) == h;
    BOOL hidpiOK = !requireHiDPI || ((int)CGDisplayModeGetPixelWidth(mode) == w * 2 &&
                                     (int)CGDisplayModeGetPixelHeight(mode) == h * 2);
    CFRelease(mode);
    return sizeOK && hidpiOK;
}

/// Exact shape check: logical size AND the backing store the request implies
/// (2x for HiDPI, 1:1 otherwise). Unlike BKVModeMatches this never accepts a
/// HiDPI current mode for a 1:1 request.
static BOOL BKVShapeMatches(CGVirtualDisplay *display, int w, int h, BOOL hiDPI) {
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode((CGDirectDisplayID)[display displayID]);
    if (!mode) return NO;
    int wantW = hiDPI ? w * 2 : w;
    int wantH = hiDPI ? h * 2 : h;
    BOOL ok = (int)CGDisplayModeGetWidth(mode) == w && (int)CGDisplayModeGetHeight(mode) == h &&
              (int)CGDisplayModeGetPixelWidth(mode) == wantW && (int)CGDisplayModeGetPixelHeight(mode) == wantH;
    CFRelease(mode);
    return ok;
}

/// The system can hand back the LoDPI variant because it cached that choice for
/// this display identity; ask for the requested variant explicitly, with a
/// second API path because the first one is not always honoured.
///
/// For HiDPI only a proper scaled pair (GetWidth==w, pixel==2w) is acceptable:
/// on macOS 27 the plain enumeration carries raw backing sizes only, and
/// applying a raw entry lands 1:1 — exactly the degradation a switch must not
/// silently produce. The scaled pairs are therefore enumerated with
/// kCGDisplayShowDuplicateLowResolutionModes (T5 spike finding; the plain
/// enumeration never contains them on 27.2.1).
static BOOL BKVSelectMode(CGVirtualDisplay *display, int w, int h, BOOL hiDPI) {
    CGDirectDisplayID did = (CGDirectDisplayID)[display displayID];
    CFDictionaryRef options = NULL;
    NSDictionary *dupModes = nil;
    if (hiDPI) {
        dupModes = @{(__bridge NSString *)kCGDisplayShowDuplicateLowResolutionModes: @YES};
        options = (__bridge CFDictionaryRef)dupModes;
    }
    CFArrayRef modes = CGDisplayCopyAllDisplayModes(did, options);
    if (!modes) return NO;

    BOOL done = NO;
    for (CFIndex i = 0; i < CFArrayGetCount(modes) && !done; i++) {
        CGDisplayModeRef mode = (CGDisplayModeRef)CFArrayGetValueAtIndex(modes, i);
        if ((int)CGDisplayModeGetWidth(mode) != w || (int)CGDisplayModeGetHeight(mode) != h) continue;
        int pixelW = (int)CGDisplayModeGetPixelWidth(mode);
        int pixelH = (int)CGDisplayModeGetPixelHeight(mode);
        if (hiDPI) {
            if (pixelW != w * 2 || pixelH != h * 2) continue;
        } else {
            if (pixelW != w || pixelH != h) continue;
        }

        CGDisplayConfigRef config = NULL;
        if (CGBeginDisplayConfiguration(&config) == kCGErrorSuccess) {
            CGConfigureDisplayWithDisplayMode(config, did, mode, NULL);
            if (CGCompleteDisplayConfiguration(config, kCGConfigureForSession) == kCGErrorSuccess) {
                BKVPump(0.8);
                done = BKVShapeMatches(display, w, h, hiDPI);
            }
        }
        if (!done) {
            CGDisplaySetDisplayMode(did, mode, NULL);
            BKVPump(0.8);
            done = BKVShapeMatches(display, w, h, hiDPI);
        }
    }
    CFRelease(modes);
    return done;
}

BKVVirtualDisplay *BKVVirtualDisplayCreate(const char *nameC, int width, int height, int hiDPI) {
    if (width <= 0 || height <= 0) return NULL;
    NSString *name = nameC ? [NSString stringWithUTF8String:nameC] : @"boltKVM";
    // Fixed identity: same display across restarts, so the system's per-identity
    // mode cache and window positions survive a reboot.
    // Configurable for diagnostics: two processes cannot own the same identity,
    // and a stale display can hold it, which looks exactly like a system refusal.
    const char *identityEnv = getenv("BOLTKVM_DISPLAY_IDENTITY");
    NSString *identity = identityEnv && identityEnv[0]
        ? [NSString stringWithUTF8String:identityEnv]
        : @"io.github.boltkvm.virtualdisplay";

    BKVVirtualDisplay *handle = calloc(1, sizeof(BKVVirtualDisplay));
    if (!handle) return NULL;
    handle->width = width;
    handle->height = height;

    CGVirtualDisplay *display = BKVMakeDisplay(name, width, height, hiDPI != 0, identity, handle);
    BOOL gotHiDPI = NO;

    if (display && hiDPI) {
        // Poll for the HiDPI mode instead of pumping one fixed window: the
        // 6016x3384 flip can take well over 2 s to reach the client side
        // (first creation after a reboot, system under load — 2026-11-13
        // mini read back LoDPI at 2 s while WindowServer was still flipping,
        // then the premature 1:1 fallback made the whole stream blurry), and
        // CGDisplayCopyAllDisplayModes returns NULL until the client-side
        // mode list populates. Poll ~12 s before considering a fallback.
        for (int attempt = 0; attempt < 24; attempt++) {
            BKVPump(0.5);
            gotHiDPI = BKVModeMatches(display, width, height, YES);
            if (gotHiDPI) break;
            if (attempt >= 1) {
                // T5: with the full preset bank registered the system sometimes
                // starts on a different preset than requested. The mode list
                // usually populates within the first pump (probe: ~290 ms), so
                // select the requested HiDPI mode now instead of waiting out
                // the whole poll window before the legacy recovery kicks in.
                gotHiDPI = BKVSelectMode(display, width, height, YES);
            }
        }
        if (!gotHiDPI) gotHiDPI = BKVSelectMode(display, width, height, YES);
        if (!gotHiDPI) {
            // No HiDPI variant exists: rebuild at 1x so proportions stay right
            // (a rejected 2x request silently degrades to a squashed picture).
            fprintf(stderr, "virtual display: no %dx%d HiDPI variant, falling back to 1:1\n", width, height);
            BKVDumpModes(display);
            display = nil;
            // Tearing the display down is asynchronous and the identity stays
            // busy until the WindowServer reaps it — with the T5 mode bank the
            // teardown takes visibly longer than the old fixed 0.6 s sleep, so
            // poll for up to ~8 s instead of losing the rebuild to the race.
            for (int attempt = 0; attempt < 8 && display == nil; attempt++) {
                BKVPump(1.0);
                display = BKVMakeDisplay(name, width, height, NO, identity, handle);
            }
            BKVPump(1.8);
        }
    } else if (display) {
        BKVPump(1.8);
    }

    if (!display) {
        fprintf(stderr, "virtual display: system refused %dx%d (a display with this identity may already exist)\n",
                width, height);
        free(handle);
        return NULL;
    }

    handle->hiDPI = gotHiDPI ? 1 : 0;
    handle->display = (__bridge_retained void *)display;
    return handle;
}

uint32_t BKVVirtualDisplayID(const BKVVirtualDisplay *handle) {
    if (!handle || !handle->display) return 0;
    CGVirtualDisplay *display = (__bridge CGVirtualDisplay *)handle->display;
    return (uint32_t)[display displayID];
}

int BKVVirtualDisplayIsHiDPI(const BKVVirtualDisplay *handle) {
    return handle ? handle->hiDPI : 0;
}

int BKVVirtualDisplayIsHotSwitchablePreset(int width, int height) {
    return BKVHotSwitchablePreset(width, height) ? 1 : 0;
}

int BKVVirtualDisplaySwitchMode(BKVVirtualDisplay *handle, int width, int height, int hiDPI) {
    if (!handle || !handle->display) return 0;
    if (width <= 0 || height <= 0) return 0;
    // Spike gate: only attempt the sizes the T5 probe verified. A refused
    // attempt is harmless (the current mode stays untouched), but pointless —
    // the caller owns a well-defined destroy-and-recreate fallback for the
    // unverified sizes, and skipping straight to it keeps the switch latency
    // predictable (~0.4 s attempt + rebuild vs rebuild alone).
    if (hiDPI && !BKVHotSwitchablePreset(width, height)) {
        fprintf(stderr,
                "virtual display: hot switch to %dx%d not attempted (outside the spike-verified presets; caller rebuilds)\n",
                width, height);
        return 0;
    }
    CGVirtualDisplay *display = (__bridge CGVirtualDisplay *)handle->display;
    if (BKVShapeMatches(display, width, height, hiDPI != 0)) {
        handle->width = width;
        handle->height = height;
        handle->hiDPI = hiDPI ? 1 : 0;
        return 1;
    }
    if (!BKVSelectMode(display, width, height, hiDPI != 0)) {
        fprintf(stderr, "virtual display: hot switch to %dx%d hiDPI=%d did not verify; caller rebuilds\n",
                width, height, hiDPI ? 1 : 0);
        return 0;
    }
    handle->width = width;
    handle->height = height;
    handle->hiDPI = hiDPI ? 1 : 0;
    return 1;
}

int BKVVirtualDisplayBackingPixels(const BKVVirtualDisplay *handle, int *outWidth, int *outHeight) {
    if (!handle || !handle->display) return 0;
    CGVirtualDisplay *display = (__bridge CGVirtualDisplay *)handle->display;
    CGDisplayModeRef mode = CGDisplayCopyDisplayMode((CGDirectDisplayID)[display displayID]);
    if (!mode) return 0;
    if (outWidth) *outWidth = (int)CGDisplayModeGetPixelWidth(mode);
    if (outHeight) *outHeight = (int)CGDisplayModeGetPixelHeight(mode);
    CFRelease(mode);
    return 1;
}

void BKVVirtualDisplaySetLostHandler(BKVVirtualDisplay *handle,
                                     void (*handler)(void *context),
                                     void *context) {
    if (!handle) return;
    handle->lostHandler = handler;
    handle->lostContext = context;
}

void BKVVirtualDisplayDestroy(BKVVirtualDisplay *handle) {
    if (!handle) return;
    handle->lostHandler = NULL;
    handle->lostContext = NULL;
    if (handle->display) {
        // The descriptor owns the termination block; clearing our function
        // pointer above is what makes it harmless when the display is released.
        CGVirtualDisplay *display = (__bridge_transfer CGVirtualDisplay *)handle->display;
        (void)display;              // released when this scope ends
        handle->display = NULL;
    }
    // Deliberately not freed. The descriptor's termination block captured this
    // pointer and the block runs on the main queue, so it can run *after* this
    // function returns; reading lostHandler out of a freed block is a
    // use-after-free, and because the next BKVVirtualDisplayCreate calloc()s the
    // same size it usually gets this very chunk back — the stale block would
    // then call the *new* display's handler (which is exit(3) in the server) or
    // a garbage pointer. The struct is ~48 bytes and there is one per display
    // creation (a handful per process), so leaking it is the cheap correct
    // trade; BKVVirtualDisplayDestroy is idempotent per display because the
    // Swift wrapper clears its handle.
}
