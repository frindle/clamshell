import AppKit
@preconcurrency import ScreenCaptureKit

/// State the capture code and the session hooks read from any thread. The
/// controller itself is main-actor only; this is the part that is not.
final class CurtainShared {
    static let shared = CurtainShared()

    private let lock = NSLock()
    private var sessionCount = 0
    private var numbers: [Int] = []

    var sessions: Int {
        lock.lock(); defer { lock.unlock() }
        return sessionCount
    }

    func setSessions(_ n: Int) {
        lock.lock(); sessionCount = n; lock.unlock()
    }

    var windowNumbers: [Int] {
        lock.lock(); defer { lock.unlock() }
        return numbers
    }

    func setWindowNumbers(_ n: [Int]) {
        lock.lock(); numbers = n; lock.unlock()
    }
}

/// Curtain mode: while at least one remote session is streaming and the
/// setting is on, every physical screen shows black with a short notice. A
/// privacy screen, not a lock: the windows ignore the mouse and the local
/// keyboard still works. The capture filter excludes these windows, so the
/// remote user sees the real desktop.
///
/// Main actor only. The session count comes from `DisplayWake` (one holder
/// per admitted device, dropped on every way a session can end); anything
/// else asks for a re-evaluation through `refresh()`.
@MainActor
final class Curtain {
    static let shared = Curtain()

    private var windows: [NSWindow] = []
    private var screenObserver: NSObjectProtocol?

    var isUp: Bool { !windows.isEmpty }

    /// The number of devices streaming right now. Safe from any thread; the
    /// curtain follows on the main actor.
    nonisolated static func setSessionCount(_ n: Int) {
        CurtainShared.shared.setSessions(n)
        refresh()
    }

    /// Re-reads the setting and the session count; raises or lowers to match.
    nonisolated static func refresh() {
        Task { @MainActor in Curtain.shared.apply() }
    }

    /// Window numbers of the curtain windows, for the capture filter. Any thread.
    nonisolated static func windowNumbers() -> [Int] {
        CurtainShared.shared.windowNumbers
    }

    /// The curtain windows among `content`'s windows.
    nonisolated static func excludedWindows(in content: SCShareableContent) -> [SCWindow] {
        let numbers = Set(windowNumbers())
        if numbers.isEmpty { return [] }
        return content.windows.filter { numbers.contains(Int($0.windowID)) }
    }

    func apply() {
        if HostDeviceSettings.curtainEnabled && CurtainShared.shared.sessions > 0 {
            raise()
        } else {
            lower()
        }
    }

    /// Puts the curtain up. Already up (a second device joining): nothing
    /// changes, so running captures keep the window list they filter on.
    func raise() {
        if windows.isEmpty { rebuildWindows() }
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { _ in
                Task { @MainActor in Curtain.shared.screensChanged() }
            }
        }
    }

    /// Closes every curtain window. Safe to repeat.
    func lower() {
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        guard !windows.isEmpty else { return }
        for w in windows { w.orderOut(nil); w.close() }
        windows = []
        publish()
        clog("curtain: lowered")
    }

    /// Same number of screens: move the windows that are there, so their
    /// numbers (and every capture filter built on them) stay valid and the
    /// remote user never sees a curtain flash. Otherwise build them again.
    private func screensChanged() {
        guard screenObserver != nil else { return }
        let screens = NSScreen.screens.filter { !Self.isClamshellVirtual($0) }
        guard screens.count == windows.count else { rebuildWindows(); return }
        for (window, screen) in zip(windows, screens) {
            window.setFrame(screen.frame, display: true)
            if let label = window.contentView?.subviews.first {
                let size = screen.frame.size
                label.frame.origin = NSPoint(x: (size.width - label.frame.width) / 2,
                                             y: (size.height - label.frame.height) / 2)
            }
        }
    }

    private func rebuildWindows() {
        for w in windows { w.orderOut(nil); w.close() }
        windows = NSScreen.screens.filter { !Self.isClamshellVirtual($0) }.map { makeWindow(for: $0) }
        for w in windows { w.orderFrontRegardless() }
        publish()
        clog("curtain: raised over \(windows.count) screen(s)")
    }

    /// Publishes the window numbers and has running captures re-filter.
    private func publish() {
        CurtainShared.shared.setWindowNumbers(windows.map { $0.windowNumber })
        StreamFleet.shared?.curtainChanged()
    }

    private static func isClamshellVirtual(_ screen: NSScreen) -> Bool {
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
            return false
        }
        let id = CGDirectDisplayID(number.uint32Value)
        return CGDisplayVendorNumber(id) == VirtualDisplayController.vendorID
            && CGDisplayModelNumber(id) == VirtualDisplayController.productID
    }

    private func makeWindow(for screen: NSScreen) -> NSWindow {
        let window = NSWindow(contentRect: screen.frame, styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.setFrame(screen.frame, display: false)
        window.backgroundColor = .black
        window.isOpaque = true
        window.hasShadow = false
        window.level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))
        window.ignoresMouseEvents = true
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        window.sharingType = .none

        let label = NSTextField(labelWithString: "This Mac is being used remotely.")
        label.textColor = .white
        label.font = NSFont.systemFont(ofSize: 24, weight: .medium)
        label.sizeToFit()
        let size = screen.frame.size
        label.frame.origin = NSPoint(x: (size.width - label.frame.width) / 2,
                                     y: (size.height - label.frame.height) / 2)
        label.autoresizingMask = [.minXMargin, .maxXMargin, .minYMargin, .maxYMargin]
        window.contentView?.addSubview(label)
        return window
    }
}
