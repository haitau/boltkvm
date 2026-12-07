// vd-modeswitch-probe.swift
//
// **DO NOT RUN THIS REPEATEDLY. DO NOT RUN IT UNATTENDED.**
//
// The 2026-12-07 spike session (repeated CGVirtualDisplay create/destroy plus
// CGDisplaySetDisplayMode sweeps, ~10 display lifecycles and ~50 mode switches
// in half an hour) wedged WindowServer twice on the reference machine
// (macOS 27.2.1 / M5 Pro) and tripped the userspace watchdog into a KERNEL
// PANIC — docs/reports/2026-12-07-vd-modeswitch-panic.md. Automated mode
// switching is NO-GO on that OS build. Any future re-evaluation must follow
// the manual procedure in that report: one switch per step, human
// confirmation between steps, no external displays attached, recovery paths
// ready. This file is kept as the record of what was measured and as the tool
// for that supervised re-check, not as something to run in a loop.
//
// T5 spike: register every preset resolution as a display mode on ONE
// CGVirtualDisplay, then hot-switch between the presets with
// CGDisplaySetDisplayMode and measure how long each flip takes and whether
// the 2x HiDPI backing store survives. The result decides whether
// BKVVirtualDisplaySwitchMode can replace the destroy-and-recreate path for
// every preset or only for the verified ones (task
// 20261207-boltkvm-10x-upgrade/T5).
//
// The private CGVirtualDisplay classes are reached through NSClassFromString
// plus KVC/IMP casts so this stays a single-file swiftc build; the production
// vendored shim lives in Sources/CVirtualDisplay/CGVirtualDisplayShim.h. The
// same WindowServer rule the helper learned the hard way applies here: the
// mode list only populates when the probe runs from a minimal .app bundle
// (LaunchServices identity) with an NSApplication loop active — a bare /tmp
// binary gets a single-mode static display, and the background-application
// transform alone returns paramErr (-50).
//
// Build: swiftc tools/vd-modeswitch-probe.swift -o /tmp/vd-modeswitch-probe
// Run:   /tmp/vd-modeswitch-probe [--lodpi]   (see the warning above)
//
// Exit status 0 = every preset switched below the 500 ms gate with the
// requested backing store held; 1 = at least one preset failed or degraded.
// The full mode list is dumped at the end so a missing variant is
// distinguishable from a present-but-unapplicable one.

import AppKit
import CoreGraphics
import Foundation

// MARK: - Private CGVirtualDisplay access

private func privateClass(_ name: String) -> NSObject.Type? {
    guard let cls = NSClassFromString(name) as? NSObject.Type else {
        print("probe: private class \(name) missing (private API changed?)")
        return nil
    }
    return cls
}

/// The +1-allocated but never initialised instance, obtained the only way
/// Swift still allows for private classes (alloc() and new() are unavailable).
private func uninitialized(_ cls: NSObject.Type) -> NSObject {
    cls.perform(Selector(("alloc")))!.takeUnretainedValue() as! NSObject
}

/// alloc + the given plain initializer, for classes whose designated init
/// takes no arguments (the settings/descriptor property bags).
private func newInstance(_ cls: NSObject.Type) -> NSObject? {
    let raw = uninitialized(cls)
    typealias Init = @convention(c) (NSObject, Selector) -> Unmanaged<NSObject>?
    let sel = Selector(("init"))
    let fn = unsafeBitCast(raw.method(for: sel), to: Init.self)
    return fn(raw, sel)?.takeRetainedValue()
}

/// CGVirtualDisplayMode -initWithWidth:height:refreshRate: (60 Hz like the
/// production shim).
private func makeMode(width: UInt32, height: UInt32) -> NSObject? {
    guard let cls = privateClass("CGVirtualDisplayMode") else { return nil }
    let raw = uninitialized(cls)
    typealias Init = @convention(c) (NSObject, Selector, UInt32, UInt32, Double) -> Unmanaged<NSObject>?
    let sel = Selector(("initWithWidth:height:refreshRate:"))
    let fn = unsafeBitCast(raw.method(for: sel), to: Init.self)
    guard let mode = fn(raw, sel, width, height, 60.0)?.takeRetainedValue() else { return nil }
    return mode
}

private func makeSettings(modes: [NSObject], hiDPI: Bool) -> NSObject? {
    guard let cls = privateClass("CGVirtualDisplaySettings"),
          let settings = newInstance(cls) else { return nil }
    // KVC coerces the Swift array / NSNumber into the ObjC properties.
    settings.setValue(modes, forKey: "modes")
    settings.setValue(hiDPI ? 1 : 0, forKey: "hiDPI")
    return settings
}

private func makeDescriptor(name: String, maxPixelsWide: Int, maxPixelsHigh: Int,
                            sizeInMillimeters: CGSize, serial: UInt32) -> NSObject? {
    guard let cls = privateClass("CGVirtualDisplayDescriptor"),
          let desc = newInstance(cls) else { return nil }
    desc.setValue(DispatchQueue.main, forKey: "queue")
    desc.setValue(name, forKey: "name")
    desc.setValue(maxPixelsWide, forKey: "maxPixelsWide")
    desc.setValue(maxPixelsHigh, forKey: "maxPixelsHigh")
    // ~100 DPI keeps the size physically plausible, which is what unlocks the
    // HiDPI variants (same trick as the production shim).
    desc.setValue(NSValue(size: sizeInMillimeters), forKey: "sizeInMillimeters")
    desc.setValue(0x1AB2, forKey: "vendorID")
    desc.setValue(0x1234, forKey: "productID")
    desc.setValue(Int(serial), forKey: "serialNum")
    // The production shim always installs a termination handler; leaving it
    // nil may leave the descriptor half-configured, so set a no-op one.
    typealias Termination = @convention(block) (AnyObject?, AnyObject?) -> Void
    let noop: Termination = { _, _ in }
    desc.setValue(unsafeBitCast(noop, to: AnyObject.self), forKey: "terminationHandler")
    return desc
}

private func makeVirtualDisplay(descriptor: NSObject) -> (display: NSObject, displayID: CGDirectDisplayID)? {
    guard let cls = privateClass("CGVirtualDisplay") else { return nil }
    let raw = uninitialized(cls)
    typealias Init = @convention(c) (NSObject, Selector, AnyObject) -> Unmanaged<NSObject>?
    let initSel = Selector(("initWithDescriptor:"))
    let initFn = unsafeBitCast(raw.method(for: initSel), to: Init.self)
    guard let display = initFn(raw, initSel, descriptor)?.takeRetainedValue() else {
        print("probe: initWithDescriptor returned nil")
        return nil
    }
    typealias GetDisplayID = @convention(c) (NSObject, Selector) -> UInt32
    let idSel = Selector(("displayID"))
    let idFn = unsafeBitCast(display.method(for: idSel), to: GetDisplayID.self)
    return (display, CGDirectDisplayID(idFn(display, idSel)))
}

private func applySettings(_ display: NSObject, _ settings: NSObject) -> Bool {
    typealias Fn = @convention(c) (NSObject, Selector, AnyObject) -> Bool
    let sel = Selector(("applySettings:"))
    let fn = unsafeBitCast(display.method(for: sel), to: Fn.self)
    return fn(display, sel, settings)
}

// MARK: - Mode helpers

private func currentMode(_ displayID: CGDirectDisplayID) -> (logical: (Int, Int), pixel: (Int, Int), refresh: Double)? {
    guard let mode = CGDisplayCopyDisplayMode(displayID) else { return nil }
    return ((mode.width, mode.height), (mode.pixelWidth, mode.pixelHeight), mode.refreshRate)
}

private func describe(_ displayID: CGDirectDisplayID) -> String {
    guard let m = currentMode(displayID) else { return "unreadable" }
    return "\(m.logical.0)x\(m.logical.1) pixel \(m.pixel.0)x\(m.pixel.1) refresh \(Int(m.refresh))Hz"
}

/// The HiDPI (or, with `lodpi`, the 1:1) mode entry for a logical size among
/// the display's advertised modes.
/// The display's advertised modes, as Swift sees them. `includeScaled` adds
/// the duplicate low-resolution variants of every backing mode (scaled pairs
/// like 3008x1692/pixel 6016x3384): the plain enumeration only lists raw
/// backing sizes, while the display can be *in* a scaled variant that is
/// absent from the plain list.
private func allModes(_ displayID: CGDirectDisplayID, includeScaled: Bool = false) -> [CGDisplayMode] {
    let options: CFDictionary? = includeScaled
        ? [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        : nil
    guard let list = CGDisplayCopyAllDisplayModes(displayID, options) else { return [] }
    return (0..<CFArrayGetCount(list)).compactMap {
        unsafeBitCast(CFArrayGetValueAtIndex(list, $0), to: CGDisplayMode.self)
    }
}

/// The HiDPI (or, with `lodpi`, the 1:1) mode entry for a logical size among
/// the display's advertised modes. Preferred: a proper scaled pair
/// (GetWidth==w, pixel==2w) from the duplicate-low-resolution enumeration —
/// applying that one keeps the 2x backing. Fallback: the raw backing-size
/// entry, which on macOS 27 applies unscaled (the spike measures whether the
/// fallback ever holds HiDPI; the raw entry exists even when the scaled pair
/// does not).
private func findMode(_ displayID: CGDirectDisplayID, width: Int, height: Int, lodpi: Bool) -> (mode: CGDisplayMode, scaled: Bool)? {
    let wantPixelW = lodpi ? width : width * 2
    let wantPixelH = lodpi ? height : height * 2
    let modes = allModes(displayID, includeScaled: true)
    if let scaled = modes.first(where: { mode in
        mode.width == width && mode.height == height
            && mode.pixelWidth == wantPixelW && mode.pixelHeight == wantPixelH
    }) {
        return (scaled, true)
    }
    if let raw = modes.first(where: { mode in
        mode.pixelWidth == wantPixelW && mode.pixelHeight == wantPixelH
    }) {
        return (raw, false)
    }
    return nil
}

/// Pumps the main run loop briefly so WindowServer can apply a mode change
/// (the private API posts its work to the main queue).
/// The display-configuration transaction path (CGBegin/Configure/Complete),
/// which the production shim reaches for when the direct call is refused.
private func applyViaTransaction(_ displayID: CGDirectDisplayID, _ mode: CGDisplayMode) -> CGError {
    var config: CGDisplayConfigRef?
    guard CGBeginDisplayConfiguration(&config) == .success, let config else { return .failure }
    CGConfigureDisplayWithDisplayMode(config, displayID, mode, nil)
    let complete = CGCompleteDisplayConfiguration(config, .forSession)
    return complete == .success ? .success : .failure
}

private func pump(seconds: Double) {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
    }
}

private func stableHash(_ s: String) -> UInt32 {
    var hash: UInt32 = 2166136261
    for b in s.utf8 {
        hash ^= UInt32(b)
        hash &*= 16777619
    }
    return hash
}

// MARK: - Probe

/// The six presets from the T5 task, in the order they will be swept. The
/// first entry doubles as the mode the display is created with.
let presets: [(width: Int, height: Int)] = [
    (3008, 1692), (1728, 1117), (1920, 1080),
    (2560, 1440), (2880, 1620), (3840, 2160),
]

struct SwitchResult {
    let preset: (width: Int, height: Int)
    let callMs: Double          // the CGDisplaySetDisplayMode call itself
    let confirmMs: Double?      // first readback that shows the requested mode
    let logical: String
    let pixel: String
    let hidpiKept: Bool
    let note: String

    var verdict: String {
        guard let confirm = confirmMs else { return note }
        let gate = confirm < 500 ? "gate ok" : "OVER 500 ms"
        return "\(note), \(gate)"
    }
}

private func switchTo(_ displayID: CGDirectDisplayID, preset: (width: Int, height: Int),
                      lodpi: Bool, confirmBudgetMs: Double = 2000) -> SwitchResult {
    let wantPixelW = lodpi ? preset.width : preset.width * 2
    let wantPixelH = lodpi ? preset.height : preset.height * 2
    guard let found = findMode(displayID, width: preset.width, height: preset.height, lodpi: lodpi) else {
        let count = allModes(displayID, includeScaled: true).count
        return SwitchResult(preset: preset, callMs: 0, confirmMs: nil,
                            logical: "-", pixel: "-", hidpiKept: false,
                            note: "mode not registered (\(count) advertised)")
    }
    let mode = found.mode
    let scaledVariant = found.scaled
    let t0 = CFAbsoluteTimeGetCurrent()
    // Production's BKVSelectHiDPIMode tries the transaction API before
    // CGDisplaySetDisplayMode because the direct call is not always honoured;
    // measure both, one retry each, so the spike data covers both paths.
    var err = CGDisplaySetDisplayMode(displayID, mode, nil)
    var via = "set"
    if err != .success {
        err = applyViaTransaction(displayID, mode)
        via = "transaction"
    }
    if err != .success {
        pump(seconds: 0.2)
        err = CGDisplaySetDisplayMode(displayID, mode, nil)
        via = "set-retry"
    }
    let callMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
    guard err == .success else {
        return SwitchResult(preset: preset, callMs: callMs, confirmMs: nil,
                            logical: "-", pixel: "-", hidpiKept: false,
                            note: "CGDisplaySetDisplayMode error \(err.rawValue) (via \(via))")
    }
    // Poll the readback: the flip lands asynchronously on the client side.
    let deadline = t0 + confirmBudgetMs / 1000
    var confirmMs: Double?
    var logical = "-"
    var pixel = "-"
    while CFAbsoluteTimeGetCurrent() < deadline {
        pump(seconds: 0.01)
        if let m = currentMode(displayID),
           m.logical.0 == preset.width, m.logical.1 == preset.height,
           m.pixel.0 == wantPixelW, m.pixel.1 == wantPixelH {
            confirmMs = (CFAbsoluteTimeGetCurrent() - t0) * 1000
            logical = "\(m.logical.0)x\(m.logical.1)"
            pixel = "\(m.pixel.0)x\(m.pixel.1)"
            break
        }
    }
    let hidpiKept = logical != "-" && pixel == "\(wantPixelW)x\(wantPixelH)"
    let note: String
    if confirmMs == nil {
        note = "never confirmed (still \(describe(displayID)))"
    } else {
        let shape = scaledVariant ? "scaled-pair" : "raw-backing"
        note = lodpi ? "1:1 held (\(shape))" : (hidpiKept ? "HiDPI held (\(shape))" : "HiDPI LOST (\(shape))")
    }
    return SwitchResult(preset: preset, callMs: callMs, confirmMs: confirmMs,
                        logical: logical, pixel: pixel, hidpiKept: hidpiKept, note: note)
}

private func printResult(_ tag: String, _ r: SwitchResult) {
    let confirm = r.confirmMs.map { String(format: "%5.0fms", $0) } ?? " never"
    let padded = tag.padding(toLength: max(16, tag.count), withPad: " ", startingAt: 0)
    print("  \(padded) call=\(String(format: "%5.1f", r.callMs))ms confirm=\(confirm) logical=\(r.logical.padding(toLength: 11, withPad: " ", startingAt: 0)) pixel=\(r.pixel.padding(toLength: 11, withPad: " ", startingAt: 0)) \(r.verdict)")
}

/// Online/active snapshot of the probe display, for diagnosing a display that
/// was accepted but never went on screen.
private func displayState(_ id: CGDirectDisplayID) -> String {
    var online = [CGDirectDisplayID](repeating: 0, count: 16)
    var count: UInt32 = 0
    CGGetOnlineDisplayList(16, &online, &count)
    let inList = online.prefix(Int(count)).contains(id)
    let state = CGDisplayIsOnline(id) != 0 ? "online" : "offline"
    let active = CGDisplayIsActive(id) != 0 ? "active" : (CGDisplayIsAsleep(id) != 0 ? "asleep" : "inactive")
    return "\(state)/\(active) inOnlineList=\(inList)"
}

private func runProbe() -> Never {
    let args = CommandLine.arguments
    let lodpi = args.contains("--lodpi")

    print("== T5 virtual-display mode-switch probe ==")
    print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString); \(lodpi ? "1:1 (LoDPI) modes" : "HiDPI (2x backing) modes")")

    // Background-application transform: an unregistered process only gets a
    // single-mode static display (see CLI.becomeBackgroundApp). The
    // NSApplication context must exist first — for a bare /tmp binary the
    // transform alone returns paramErr (-50).
    var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: UInt32(kCurrentProcess))
    let transform = TransformProcessType(&psn, ProcessApplicationTransformState(kProcessTransformToBackgroundApplication))
    print("TransformProcessType -> \(transform) (0 = ok)")

    // Own identity: a BoltKVM helper may be running with its own display; two
    // processes cannot share one identity.
    let identity = "io.github.boltkvm.vdprobe.\(getpid())"
    // 1920x1080's 2x backing (3840x2160) is literally 3840x2160's 1x backing:
    // one registered mode serves both, so the dedupe leaves one entry less
    // than the naive preset-count times two. Production must dedupe on the
    // backing size for the same reason.
    let bank = modeBank(lodpi: lodpi) ?? []
    print("mode bank entries: \(bank.count)")
    guard !bank.isEmpty,
          let settings = makeSettings(modes: bank, hiDPI: !lodpi) else {
        print("probe: setup failed (mode bank / settings)")
        exit(2)
    }
    guard let desc = makeDescriptor(name: "boltkvm-vdprobe",
                                    maxPixelsWide: 7680, maxPixelsHigh: 4320,
                                    sizeInMillimeters: CGSize(width: Double(activePresets[0].width) * 0.254,
                                                              height: Double(activePresets[0].height) * 0.254),
                                    serial: stableHash(identity)) else {
        print("probe: setup failed (descriptor)")
        exit(2)
    }
    guard let (display, displayID) = makeVirtualDisplay(descriptor: desc) else {
        print("probe: setup failed (display)")
        exit(2)
    }
    let applied = applySettings(display, settings)
    print("virtual display created id=\(displayID) identity=\(identity) modes=\(bank.count) applySettings=\(applied)")
    guard applied else {
        print("probe: applySettings refused the mode bank; aborting")
        exit(2)
    }

    // applySettings registers the mode bank; wait for the client-side mode
    // list to populate and note the mode the system came up in.
    let creationStart = CFAbsoluteTimeGetCurrent()
    var initial: (logical: (Int, Int), pixel: (Int, Int), refresh: Double)?
    var modeListCount = 0
    var lastProgressLog = 0
    while CFAbsoluteTimeGetCurrent() - creationStart < 30 {
        pump(seconds: 0.25)
        let list = allModes(displayID)
        let elapsed = Int((CFAbsoluteTimeGetCurrent() - creationStart) * 1000)
        if elapsed - lastProgressLog >= 5000 {
            lastProgressLog = elapsed
            print("  waiting: \(String(format: "%.1f", Double(elapsed) / 1000))s modes=\(list.count) current=\(describe(displayID)) \(displayState(displayID))")
        }
        if !list.isEmpty {
            modeListCount = list.count
            if let m = currentMode(displayID) {
                initial = m
                break
            }
        }
    }
    let modeListMs = (CFAbsoluteTimeGetCurrent() - creationStart) * 1000
    guard let initialMode = initial else {
        print("probe: mode list never populated (\(modeListCount) modes after 30 s); display state: \(displayState(displayID))")
        exit(2)
    }
    print(String(format: "mode list populated in %.0f ms with %d modes", modeListMs, modeListCount))
    print("came up at: \(describe(displayID))")
    let first = activePresets[0]
    if initialMode.logical.0 != first.width || initialMode.logical.1 != first.height {
        print("note: system did not start on the first registered mode; selecting \(first.width)x\(first.height) before the sweep")
        printResult("preselect \(first.width)x\(first.height)", switchTo(displayID, preset: first, lodpi: lodpi))
    }

    print("")
    print("sweep (\(activePresets.count) presets + return leg):")
    var results: [SwitchResult] = []
    for preset in activePresets {
        let r = switchTo(displayID, preset: preset, lodpi: lodpi)
        results.append(r)
        printResult("\(preset.width)x\(preset.height)", r)
    }
    // Return leg: the reverse direction must work too (operators flip back).
    let back = switchTo(displayID, preset: first, lodpi: lodpi)
    printResult("return to \(first.width)x\(first.height)", back)
    results.append(back)

    print("")
    dumpAllModes(displayID)

    let failed = results.filter { $0.confirmMs == nil || $0.confirmMs! >= 500 || !$0.hidpiKept }
    if failed.isEmpty {
        let worst = results.compactMap { $0.confirmMs }.max() ?? 0
        let worstCall = results.map { $0.callMs }.max() ?? 0
        print("GATE: PASS — all \(results.count) switches confirmed < 500 ms (worst confirm \(String(format: "%.0f", worst)) ms, worst call \(String(format: "%.1f", worstCall)) ms), backing store held everywhere")
        exit(0)
    } else {
        print("GATE: FAIL — \(failed.count)/\(results.count) switches missed the gate:")
        for r in failed {
            print("  \(r.preset.width)x\(r.preset.height): \(r.note) confirm=\(r.confirmMs.map { String(format: "%.0f ms", $0) } ?? "never")")
        }
        print("Per the T5 gate this means: enable hot switching only for the verified presets and keep the rebuild fallback for the rest.")
        exit(1)
    }
}

let args = CommandLine.arguments
let lodpi = args.contains("--lodpi")
/// BOLTKVM_PROBE_PRESETS=3008x1692,1920x1080 narrows the bank (diagnostics:
/// does a two-mode display negotiate where the full bank does not?).
private let activePresets: [(width: Int, height: Int)] = {
    let spec = ProcessInfo.processInfo.environment["BOLTKVM_PROBE_PRESETS"] ?? ""
    let parsed = spec.split(separator: ",").compactMap { part -> (width: Int, height: Int)? in
        let xy = part.split(separator: "x").compactMap { Int($0) }
        guard xy.count == 2 else { return nil }
        return (xy[0], xy[1])
    }
    return parsed.isEmpty ? presets : parsed
}()

// Mirror the helper's shape (2026-11-13): the NSApplication runloop runs on
// the main thread and the probe body executes on that same thread through the
// main queue, inside the live loop. A probe body run before the loop starts
// comes up with an online display whose mode list never populates.
_ = NSApplication.shared
DispatchQueue.main.async { runProbe() }
NSApplication.shared.run()
exit(0)

// MARK: - Mode bank + dump

/// One CGVirtualDisplayMode per backing-store size: for every preset the 2x
/// entry (HiDPI target) and the 1x entry (what a LoDPI fallback would select).
/// The first preset's 2x entry goes first because the system tends to start
/// on the first registered mode.
private func modeBank(lodpi: Bool) -> [NSObject]? {
    var bank: [NSObject] = []
    var seen = Set<String>()
    func add(_ w: Int, _ h: Int) {
        let key = "\(w)x\(h)"
        guard !seen.contains(key) else { return }
        guard let mode = makeMode(width: UInt32(w), height: UInt32(h)) else {
            print("mode bank: CGVirtualDisplayMode refused \(w)x\(h)")
            return
        }
        seen.insert(key)
        bank.append(mode)
    }
    if lodpi {
        for p in activePresets { add(p.width, p.height) }
    } else {
        add(activePresets[0].width * 2, activePresets[0].height * 2)
        // BOLTKVM_PROBE_SKIP_1X=3840x2160 drops the native 1x entries of the
        // named presets: diagnostics for the hypothesis that a scaled target
        // cannot be applied while its backing size is also a native mode
        // (1920x1080@2x shares its 3840x2160 backing with 3840x2160@1x).
        let skip = Set((ProcessInfo.processInfo.environment["BOLTKVM_PROBE_SKIP_1X"] ?? "")
            .split(separator: ",").map { $0.lowercased() })
        for p in activePresets {
            add(p.width * 2, p.height * 2)
            if !skip.contains("\(p.width)x\(p.height)") {
                add(p.width, p.height)
            }
        }
    }
    return bank
}

private func dumpAllModes(_ displayID: CGDirectDisplayID) {
    let modes = allModes(displayID, includeScaled: true)
    guard !modes.isEmpty else {
        print("mode dump: no mode list")
        return
    }
    print("mode dump (\(modes.count) modes, duplicate low-resolution variants included):")
    for mode in modes {
        let scaled = mode.pixelWidth != mode.width ? " SCALED" : ""
        print("  \(mode.width)x\(mode.height) pixel \(mode.pixelWidth)x\(mode.pixelHeight) refresh \(Int(mode.refreshRate))Hz\(scaled)")
    }
}
