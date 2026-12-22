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

/// The pure decisions of the curtain, apart from AppKit, so they can be tested.
enum CurtainPolicy {
    /// Screens to cover. Normally the physical ones. With the virtual display
    /// collapsed into the physical screens (mirroring), the virtual screen is
    /// the only one AppKit lists and is what the physical panels show, so it is
    /// the one to cover.
    static func coveredScreens<S>(_ all: [S], isVirtual: (S) -> Bool) -> [S] {
        let physical = all.filter { !isVirtual($0) }
        return physical.isEmpty ? all : physical
    }

    /// Whether an input event counts as the local user asking for the curtain
    /// to come down: anything the remote injector posted does not.
    static func isLocalInput(userData: Int64) -> Bool {
        userData != InputInjector.injectedTag
    }

    /// Whether the curtain should be up. Once lowered locally it stays down
    /// until the session ends or the setting is switched.
    static func shouldBeUp(enabled: Bool, sessions: Int, loweredLocally: Bool) -> Bool {
        enabled && sessions > 0 && !loweredLocally
    }

    /// Windows at the curtain's level that are not the current curtain: left
    /// over from a lowering that raced a display reconfiguration (#97).
    static func strays<W>(_ all: [W], level: (W) -> Int, number: (W) -> Int,
                          curtainLevel: Int, current: Set<Int>) -> [W] {
        all.filter { level($0) == curtainLevel && !current.contains(number($0)) }
    }

    /// Window numbers in a CGWindowList snapshot owned by `pid` at the curtain's
    /// level and not in the current curtain: what the window server still shows
    /// after AppKit lost track of a window (#109).
    static func orphanNumbers(_ info: [[String: Any]], pid: Int32, curtainLevel: Int, current: Set<Int>) -> [Int] {
        info.compactMap { d in
            guard (d[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (d[kCGWindowLayer as String] as? NSNumber)?.intValue == curtainLevel,
                  let n = (d[kCGWindowNumber as String] as? NSNumber)?.intValue,
                  !current.contains(n) else { return nil }
            return n
        }
    }

    enum OrphanAction: Equatable { case none, restart, streaming, guarded }

    /// Whether to restart the process to drop orphans the window server keeps.
    /// Never while streaming; at most once per `minInterval` seconds.
    static func orphanAction(orphans: Int, sessions: Int, lastRestart: Date?, now: Date,
                             minInterval: TimeInterval = 600) -> OrphanAction {
        if orphans == 0 { return .none }
        if sessions > 0 { return .streaming }
        // A future timestamp (clock stepped back) counts as expired.
        if let last = lastRestart, (0..<minInterval).contains(now.timeIntervalSince(last)) { return .guarded }
        return .restart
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
    private var inputMonitor: Any?
    /// The local user lowered the curtain; stays down for this session.
    private var loweredLocally = false

    var isUp: Bool { !windows.isEmpty }

    private static let level = NSWindow.Level(rawValue: Int(CGShieldingWindowLevel()))

    /// Stays for the life of the app: windows that come back after a display
    /// reconfiguration finishes are swept even while the curtain is down.
    private init() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main
        ) { _ in
            Task { @MainActor in
                Curtain.shared.closeStrays()
                Curtain.shared.scheduleOrphanCheck()
            }
        }
    }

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
        let enabled = HostDeviceSettings.curtainEnabled
        let sessions = CurtainShared.shared.sessions
        if !enabled || sessions == 0 { loweredLocally = false }
        if CurtainPolicy.shouldBeUp(enabled: enabled, sessions: sessions, loweredLocally: loweredLocally) {
            raise()
        } else {
            lower()
        }
    }

    /// Puts the curtain up. Already up (a second device joining): nothing
    /// changes, so running captures keep the window list they filter on.
    func raise() {
        if windows.isEmpty { rebuildWindows() }
        if inputMonitor == nil {
            // The windows ignore the mouse so remote clicks reach the desktop
            // below, so a global monitor watches for the local user instead.
            inputMonitor = NSEvent.addGlobalMonitorForEvents(
                matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]
            ) { event in
                let tag = event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0
                guard CurtainPolicy.isLocalInput(userData: tag) else { return }
                Task { @MainActor in Curtain.shared.lowerLocally() }
            }
        }
        if screenObserver == nil {
            screenObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification,
                object: nil, queue: .main
            ) { _ in
                Task { @MainActor in Curtain.shared.screensChanged() }
            }
        }
    }

    /// The local user clicked or pressed a key: take the curtain down for the
    /// rest of this session so they can reach the menu bar and the toggle.
    private func lowerLocally() {
        guard isUp else { return }
        loweredLocally = true
        clog("curtain: lowered locally (local click or keypress)")
        lower()
    }

    /// Closes every curtain window. Safe to repeat.
    func lower() {
        if let monitor = inputMonitor {
            NSEvent.removeMonitor(monitor)
            inputMonitor = nil
        }
        if let obs = screenObserver {
            NotificationCenter.default.removeObserver(obs)
            screenObserver = nil
        }
        defer { closeStrays(); scheduleOrphanCheck() }
        guard !windows.isEmpty else { return }
        for w in windows { w.orderOut(nil); w.close() }
        windows = []
        publish()
        clog("curtain: lowered")
    }

    /// Closes curtain-level windows of this app that are not the current curtain.
    private func closeStrays() {
        let current = Set(windows.map { $0.windowNumber })
        // Closed windows stay in NSApp.windows until released; only the ones still on screen matter.
        let onScreen = NSApp.windows.filter { $0.isVisible || $0.occlusionState.contains(.visible) }
        let strays = CurtainPolicy.strays(onScreen, level: { $0.level.rawValue }, number: { $0.windowNumber },
                                          curtainLevel: Self.level.rawValue, current: current)
        guard !strays.isEmpty else { return }
        for w in strays { w.orderOut(nil); w.close() }
        clog("curtain: closed \(strays.count) stray window(s)")
    }

    private var orphanTask: Task<Void, Never>?
    private static let restartKey = "curtainOrphanRestartAt"

    /// Set when the quit must exit non-zero so launchd's KeepAlive restarts us.
    static var exitNonZeroOnTerminate = false

    /// Re-checks the window server at +2 s and +8 s (a reconfiguration can take
    /// seconds), then every 30 s while the 10-minute guard holds a restart back;
    /// a new call replaces the pending checks.
    func scheduleOrphanCheck() {
        orphanTask?.cancel()
        orphanTask = Task { @MainActor in
            var i = 0
            while true {
                try? await Task.sleep(nanoseconds: UInt64([2.0, 6.0, 30.0][min(i, 2)] * 1e9))
                if Task.isCancelled { return }
                let remain = checkOrphans(final: i >= 1)
                if i >= 1 && !remain { return }
                i += 1
            }
        }
    }

    private func orphans() -> [Int] {
        let info = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        return CurtainPolicy.orphanNumbers(info, pid: ProcessInfo.processInfo.processIdentifier,
                                           curtainLevel: Self.level.rawValue,
                                           current: Set(windows.map { $0.windowNumber }))
    }

    /// True while orphans are still on screen.
    private func checkOrphans(final: Bool) -> Bool {
        let found = orphans()
        guard !found.isEmpty else { return false }
        var closed = 0
        for n in found {
            if let w = NSApp.window(withWindowNumber: n) { w.orderOut(nil); w.close(); closed += 1 }
        }
        let left = orphans().count
        clog("curtain: \(found.count) orphan window(s) on screen, closed \(closed) via AppKit, \(left) left")
        guard final else { return left > 0 }
        let defaults = UserDefaults.standard
        let last = defaults.object(forKey: Self.restartKey) as? Double
        switch CurtainPolicy.orphanAction(orphans: left, sessions: CurtainShared.shared.sessions,
                                          lastRestart: last.map { Date(timeIntervalSince1970: $0) }, now: Date()) {
        case .none: break
        case .streaming:
            clog("curtain: \(left) orphan window(s) on screen; a session is streaming, not restarting")
            return false // the lower() at session end checks again
        case .guarded: clog("curtain: \(left) orphan window(s) on screen; restart blocked (one per 10 minutes)")
        case .restart:
            clog("curtain: \(left) orphan window(s) on screen; restarting")
            defaults.set(Date().timeIntervalSince1970, forKey: Self.restartKey)
            defaults.synchronize()
            // launchd puts its job label here; only then does exiting non-zero bring us back.
            if ProcessInfo.processInfo.environment["XPC_SERVICE_NAME"] == SafeUpdate.agentLabel {
                Self.exitNonZeroOnTerminate = true
                NSApp.terminate(nil) // restores the collapse first, then exits 1
            } else {
                SelfRelaunchGuard.performRelaunch(reason: "curtain orphan window(s) on screen")
            }
        }
        return left > 0
    }

    /// Same number of screens: move the windows that are there, so their
    /// numbers (and every capture filter built on them) stay valid and the
    /// remote user never sees a curtain flash. Otherwise build them again.
    private func screensChanged() {
        guard screenObserver != nil else { return }
        let screens = CurtainPolicy.coveredScreens(NSScreen.screens, isVirtual: Self.isClamshellVirtual)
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
        windows = CurtainPolicy.coveredScreens(NSScreen.screens, isVirtual: Self.isClamshellVirtual).map { makeWindow(for: $0) }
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
        window.level = Self.level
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
