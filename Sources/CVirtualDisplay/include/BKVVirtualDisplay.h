#ifndef BKV_VIRTUAL_DISPLAY_H
#define BKV_VIRTUAL_DISPLAY_H

#include <stdint.h>

/// Opaque handle. The private API ties the display's lifetime to the process
/// that created it, so this must outlive every capture session that reads it.
typedef struct BKVVirtualDisplay BKVVirtualDisplay;

/// Creates a virtual display. **Call on the main thread**: the private API hands
/// its work to the main queue and this function pumps the main run loop while
/// the system applies the mode. Blocks for up to ~4 s when HiDPI has to be
/// negotiated or falls back.
///
/// `hiDPI` asks for a 2x backing store. macOS only offers HiDPI above a size
/// threshold and remembers the last mode per display identity, so the actual
/// mode is verified afterwards; when no HiDPI variant exists this falls back to
/// 1:1 (correct proportions, softer picture) rather than reporting a bogus mode.
///
/// Returns NULL when the system refuses the display.
BKVVirtualDisplay *BKVVirtualDisplayCreate(const char *name, int width, int height, int hiDPI);

uint32_t BKVVirtualDisplayID(const BKVVirtualDisplay *display);

/// Non-zero when the display ended up with a 2x backing store.
int BKVVirtualDisplayIsHiDPI(const BKVVirtualDisplay *display);

/// Switches the display in place to another pre-registered preset's mode,
/// without destroying and recreating it (T5). **Call on the main thread**:
/// this pumps the main run loop while the system applies the mode.
///
/// **Experimental, caller-gated.** During the 2026-12-07 spike, automated
/// mode switching on the reference machine (macOS 27.2.1 / M5 Pro) wedged
/// WindowServer twice and tripped the userspace watchdog into a kernel panic
/// — see docs/reports/2026-12-07-vd-modeswitch-panic.md. Production keeps the
/// destroy-and-recreate path as the default; this entry point is only reached
/// when the server opts in via BOLTKVM_VD_HOT_SWITCH=1, and even then never in
/// a loop: single-switch safety is unverified.
///
/// `hiDPI` selects the 2x variant (logical `width`x`height` on a
/// `width*2`x`height*2` backing store); 0 selects the 1:1 variant. The mode is
/// verified by read-back, so 1 means the display really shows the requested
/// shape now; 0 means the caller must fall back to destroy-and-recreate.
///
/// Returns 0 immediately for sizes outside BKVHotSwitchablePreset — 1920x1080's
/// scaled mode was refused with CGError 1001 whenever the full preset family
/// was registered, and custom sizes have no registered mode at all.
int BKVVirtualDisplaySwitchMode(BKVVirtualDisplay *display, int width, int height, int hiDPI);

/// Non-zero when (width, height) is a preset the spike switched without a
/// LoDPI degradation before the instability appeared. This limits the blast
/// radius of the experimental path; it does NOT mean automated switching is
/// safe (2026-12-07: NO-GO, see the panic report).
int BKVVirtualDisplayIsHotSwitchablePreset(int width, int height);

/// Writes the backing store size actually in effect and returns 1, or returns 0
/// when the mode is not readable yet.
int BKVVirtualDisplayBackingPixels(const BKVVirtualDisplay *display, int *outWidth, int *outHeight);

/// Called when the system removes the display — sleep/wake, a mode change forced
/// by the user, or the private API changing behaviour. Fires on the main queue.
/// The callback must not destroy the display from inside itself.
void BKVVirtualDisplaySetLostHandler(BKVVirtualDisplay *display,
                                     void (*handler)(void *context),
                                     void *context);

void BKVVirtualDisplayDestroy(BKVVirtualDisplay *display);

#endif
