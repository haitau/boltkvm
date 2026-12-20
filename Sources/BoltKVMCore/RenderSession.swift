import Foundation
import AppKit
import Metal
import MetalKit
import CoreVideo

final class RenderSession: NSObject, NSApplicationDelegate {
    static let shared = RenderSession()
    private var window: NSWindow?
    private(set) var renderer: Renderer?
    private var modeSwitcher = DisplayModeSwitcher()
    private var switchedMode = false
    var decoder: VideoDecoder?
    private(set) var inputCapture: InputCapture?
    private var statsTimer: DispatchSourceTimer?
    private var activity: NSObjectProtocol?

    func stopInput() {
        inputCapture?.stop()
        inputCapture = nil
    }

    func restartInput(transport: SessionTransport, audioSelected: Bool = false) {
        stopInput()
        startInput(transport: transport, audioSelected: audioSelected)
    }

    func startInput(transport: SessionTransport, audioSelected: Bool = false) {
        guard inputCapture == nil else { return }
        let cap = InputCapture(transport: transport, audioSelected: audioSelected)
        if cap.start() {
            inputCapture = cap
        } else {
            log("input: not started")
        }
    }

    func start(switchMode: Bool) {
        guard let device = MTLCreateSystemDefaultDevice() else { fatalError("no Metal device") }
        // The server and pattern modes already assert this; the render client did
        // not, so macOS was free to sleep the display mid-run, which stalls
        // MTKView and silently zeroes the render leg of a long test.
        // 仅 CLI 无人值守长跑使用，勿与 GUI 客户端会话统一。
        activity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiated, .idleDisplaySleepDisabled, .latencyCritical],
            reason: "boltkvm client render"
        )
        do {
            let r = try Renderer(device: device)
            renderer = r
            let screen = NSScreen.main?.frame ?? NSRect(x: 0, y: 0, width: 3840, height: 2160)
            let w = NSWindow(contentRect: screen, styleMask: [.borderless], backing: .buffered, defer: false)
            w.isOpaque = true
            w.backgroundColor = .black
            w.level = .screenSaver
            w.collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
            r.attach(to: w)
            window = w
            NSApplication.shared.presentationOptions = [.hideDock, .hideMenuBar]
            w.orderFrontRegardless()
            w.makeKeyAndOrderFront(nil)
            NSApplication.shared.activate(ignoringOtherApps: true)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
                NSApplication.shared.activate(ignoringOtherApps: true)
                w.orderFrontRegardless()
            }
            if switchMode {
                switchedMode = modeSwitcher.switchTo4K1x()
                w.setFrame(NSScreen.main?.frame ?? screen, display: true)
            }
            r.view.needsDisplay = true
            w.displayIfNeeded()
            let mode = CGDisplayCopyDisplayMode(CGMainDisplayID())
            let env = ProcessInfo.processInfo.environment
            let syncEffective = (env["BOLTKVM_DISPLAY_SYNC"] ?? "1") != "0"
            log("render window ready drawable=\(r.view.drawableSize.width)x\(r.view.drawableSize.height) switched=\(switchedMode) display=\(mode?.width ?? 0)x\(mode?.height ?? 0)@\(mode?.refreshRate ?? 0)Hz pref=\(env["BOLTKVM_PREFERRED_FPS"] ?? "60") sync=\(syncEffective ? 1 : 0)")
            // 60s cadence: one line per minute makes an 8h run a readable
            // series (fps/P95 drift, input liveness) instead of a single tail.
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now() + 60, repeating: 60)
            t.setEventHandler { [weak self] in
                guard let self else { return }
                self.renderer?.reportWindow()
                if let cap = self.inputCapture {
                    log("input.win sent=\(cap.sentEvents) tapDisabled=\(cap.tapDisabledCount)")
                } else {
                    log("input.win active=0")
                }
            }
            t.resume()
            statsTimer = t
        } catch {
            log("renderer init failed: \(error)")
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        statsTimer?.cancel()
        statsTimer = nil
        inputCapture?.stop()
        if switchedMode { modeSwitcher.restore() }
        renderer?.report()
        if let activity { ProcessInfo.processInfo.endActivity(activity) }
    }
}
