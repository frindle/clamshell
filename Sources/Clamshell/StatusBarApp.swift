import AppKit
import ServiceManagement
import UserNotifications

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private var updateAvailable: String? // e.g. "v0.4.0" when newer than us
    private let coordinator = CollapseCoordinator()
    private let monitor = ConnectionMonitor()
    private let webServer = WebServer()
    /// In-process native stream fleet (PROTOCOL.md). Same class the CLI
    /// `stream` command uses — nil when the "Native Streaming" toggle is off.
    private(set) var streamFleet: StreamFleet?
    private var diagnosticsWC: NSWindowController?
    /// Live remote-confirmation state (PROTOCOL.md "Remote confirmation").
    /// Driven today only by the Test YubiKey Confirmation… menu item; the
    /// WebSocket path will drive the same object once message types exist,
    /// and the panel/icon below need no change when it does.
    private let confirmations = ConfirmationCoordinator()
    private var confirmationWC: ConfirmationWindowController?
    /// The Devices menu and the window that asks before a new device may
    /// connect (PROTOCOL.md "Approving a device").
    private let devices = DevicesController()
    private let remoteAccessWatcher = RemoteAccessWatcher()
    private var autoMode = UserDefaults.standard.object(forKey: "autoMode") as? Bool ?? true

    // Remote-session state from the polled third-party detection (Jump
    // Desktop, Sunshine). Clamshell's own sessions arm the collapse elsewhere.
    private var thirdPartySessionActive = false

    /// The current collapse was commanded externally (Sunshine prep-command).
    /// The poller can't see a live Moonlight stream (Sunshine's serverinfo is
    /// arm-only, see ConnectionMonitor), so suppress poll-driven restore until
    /// the matching external restore — cleared whenever the coordinator
    /// returns to idle by any path.
    private var externallyCollapsed = false

    /// The current collapse was driven by a native-stream client (source ==
    /// "stream"); only then may a stream-side restore request tear it down.
    private var streamCollapsed = false

    /// When on (default), a native-stream client reporting a second display
    /// surface auto-enables dual display mode for that session (and reporting
    /// none auto-disables it). Off = the manual Dual Display Mode toggle
    /// alone decides, exactly as before.
    private var autoDualDetect = UserDefaults.standard.object(forKey: "autoDualDetect") as? Bool ?? true
    private var invertScroll = UserDefaults.standard.bool(forKey: "invertScroll")

    /// Window Handoff v1 menu-bar picker (PROTOCOL.md "Window Handoff v1") --
    /// wraps the same StreamServer(.window(id)) path `clamshell stream-window`
    /// already uses, so starting/stopping here is identical to the CLI. Only
    /// the port persists (windowId isn't stable across sessions, see
    /// WindowList.swift, so there's nothing to auto-resume on relaunch).
    private var windowStreamPort: UInt16 = {
        let saved = UserDefaults.standard.integer(forKey: "windowStreamPort")
        return saved > 0 && saved <= Int(UInt16.max) ? UInt16(saved) : windowStreamDefaultPort
    }()
    private var windowStreamServer: StreamServer?
    private var activeWindowStream: (id: UInt32, title: String)?
    private var capturableWindows: [WindowList.Entry] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Must run before anything else touches display config — a prior
        // instance that crashed/was force-quit mid-collapse can leave real
        // displays mirroring an orphaned virtual one with zero in-memory
        // record anywhere to undo it (see CollapseCoordinator's doc comment).
        CollapseCoordinator.recoverOrphanedMirrors()

        // Leftovers from the last self-update (off the main thread: it can
        // be a few hundred MB of files).
        DispatchQueue.global(qos: .utility).async { UpdateInstaller.removeOldCopies() }

        // App-host mode: does nothing unless the appHostEnabled default is set.
        AppHostController.shared.startIfEnabled()

        // Start-at-login used to be a login item; it is a KeepAlive launch
        // agent now. Move anyone who had it on, once.
        if Bundle.main.bundleIdentifier != nil {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) {
                LaunchAgentSetup.migrateFromLoginItem()
                AutoReturnPolicy.installIfNeeded()
            }
        }

        // Request notification authorization for collapse failure alerts
        UNUserNotificationCenter.current().requestAuthorization(
            options: [.alert, .sound]
        ) { granted, error in
            if let error = error {
                clog("notification authorization error: \(error)")
            }
            clog("notification authorization granted: \(granted)")
        }

        if !WindowLayoutStore.hasAccessibilityPermission {
            WindowLayoutStore.requestAccessibilityPermission()
        }

        if let presetName = UserDefaults.standard.string(forKey: "preset"),
           let preset = DisplayPreset.all.first(where: { $0.name == presetName }) {
            coordinator.preset = preset
        }
        coordinator.dualMode = UserDefaults.standard.bool(forKey: "dualMode")
        if let presetBName = UserDefaults.standard.string(forKey: "presetB"),
           let presetB = DisplayPreset.all.first(where: { $0.name == presetBName }) {
            coordinator.presetB = presetB
        }

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        updateIcon()
        rebuildMenu()

        // The curtain follows the connected-device count, which drops on every
        // way a session can end (see DisplayWake).
        DisplayWake.shared.onHolderCountChange = { Curtain.setSessionCount($0) }

        coordinator.onStateChange = { [weak self] state in
            guard let self else { return }
            if state == .idle {
                self.externallyCollapsed = false
                self.streamCollapsed = false
                self.coordinator.comfort.holdDisplayAwake = true
                self.coordinator.resizable = false
                self.restoreSavedPreset() // undo any client-dimension/dual override
            }
            self.updateIcon()
            self.rebuildMenu()
        }
        
        // A stream client's size that macOS would not give: the destroy-and-create
        // path always does. applyExternalCollapse is the same path a geometry change takes.
        coordinator.onWrongShape = { [weak self] preset in
            guard let self, self.streamCollapsed else { return }
            self.coordinator.restore { [weak self] in
                guard let self, RecreateFlow.shouldReapply(state: self.coordinator.state) else { return }
                self.applyExternalCollapse(preset: preset, dual: false, fromStream: true)
            }
        }

        coordinator.onCollapseFailed = { [weak self] message in
            guard let self else { return }
            self.showCollapseFailureNotification(message: message)
        }
        // Raising the panel from the state change (rather than from the menu
        // action) is what keeps the remote path a UI no-op later: whoever
        // starts a confirmation gets the panel, menu item or WS handler.
        confirmations.onChange = { [weak self] _ in
            guard let self else { return }
            if self.confirmations.isPending { self.showConfirmationPanel() }
            self.updateIcon()
            self.rebuildMenu()
        }
        // Devices asking to connect. Started here, after the status item
        // exists, because the first look at the device list already updates
        // the icon. The menu itself is rebuilt whenever it opens.
        devices.onChange = { [weak self] in self?.updateIcon() }
        devices.start()
        monitor.onChange = { [weak self] connected, _ in
            guard let self else { return }
            self.thirdPartySessionActive = connected
            self.recomputeSessionState()
        }
        monitor.start()
        remoteAccessWatcher.start()
        RFBRuntime.shared.start()
        NotificationCenter.default.addObserver(forName: RemoteAccessSwitch.didChange, object: nil, queue: .main) { [weak self] _ in
            self?.rebuildMenu()
        }
        webServer.bindHosts = UserDefaults.standard.stringArray(forKey: "bindHosts")
            ?? UserDefaults.standard.string(forKey: "bindHost").map { [$0] } // migrate pre-multi-select key
            ?? []
        // The token every /clipboard request must carry (see README). The
        // one in the preferences is used; when there is none, the server's
        // own random one is kept there, so a page that was open before a
        // relaunch goes on working.
        //   defaults write com.frindle.clamshell clipboardToken <secret>
        if let stored = UserDefaults.standard.string(forKey: "clipboardToken"), !stored.isEmpty {
            webServer.clipboardToken = stored
        } else {
            UserDefaults.standard.set(webServer.clipboardToken, forKey: "clipboardToken")
        }
        if UserDefaults.standard.bool(forKey: "webAccess") {
            webServer.start()
        }
        // Native streaming persists like Web Access / Start at Login: once
        // enabled it survives relaunches and reboots with no terminal.
        if UserDefaults.standard.bool(forKey: "nativeStreaming") {
            startNativeStreaming()
        }

        // A system sleep kills any live remote stream. On wake, drop the
        // external-collapse latch (Sunshine can't send its undo command for
        // a stream that died in sleep) and re-evaluate — the poller then
        // schedules a restore if nothing reconnects, instead of leaving the
        // Mac collapsed forever.
        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            guard let self, self.coordinator.state != .idle else { return }
            clog("system woke while collapsed — re-evaluating session state")
            self.externallyCollapsed = false
            self.recomputeSessionState()
        }

        // External collapse/restore commands (`Clamshell collapse|restore`),
        // used by Sunshine prep-commands for event-driven triggering.
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(forName: Notification.Name("com.frindle.clamshell.collapse"), object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            // Optional client pixel dimensions (Sunshine prep-command env
            // vars, or a native-stream client's HELLO report) — size the
            // virtual display to the connecting device.
            var preset = self.coordinator.preset
            if let w = (note.userInfo?["width"] as? String).flatMap(UInt32.init),
               let h = (note.userInfo?["height"] as? String).flatMap(UInt32.init),
               w >= 640, h >= 480 {
                // Odd client dimensions are floored to even so points * scale
                // == pixels. "scale" 1 is the browser's 1x (non-Retina) choice.
                preset = ClientDisplayRequest.preset(
                    name: "Client (\(w & ~1)×\(h & ~1)\((note.userInfo?["scale"] as? String) == "1" ? " @1x" : ""))",
                    widthPx: w, heightPx: h, scale: note.userInfo?["scale"] as? String)
            }
            let fromStream = (note.userInfo?["source"] as? String) == "stream"
            // A native-stream client also reports whether it has a second
            // display surface (external monitor on the iPad) — auto-drive
            // dual mode from that, unless the user turned auto-detect off.
            var dual = UserDefaults.standard.bool(forKey: "dualMode")
            if fromStream, self.autoDualDetect, let ext = note.userInfo?["external"] as? String {
                dual = ext == "1"
            }
            // When the client reports the external monitor's real pixel size,
            // size Display B to it (same treatment as Display A above) instead
            // of the fixed presetB.
            var presetB: DisplayPreset? = nil
            if dual, let bw = (note.userInfo?["widthB"] as? String).flatMap(UInt32.init),
               let bh = (note.userInfo?["heightB"] as? String).flatMap(UInt32.init),
               bw >= 640, bh >= 480 {
                let ew = bw & ~1, eh = bh & ~1
                presetB = DisplayPreset(name: "Client B (\(ew)×\(eh))", pointsWide: ew / 2, pointsHigh: eh / 2)
            }
            clog("external collapse command (\(preset.name), dual \(dual)\(presetB.map { ", B \($0.name)" } ?? "")\(fromStream ? ", stream" : ""))")
            self.applyExternalCollapse(preset: preset, presetB: presetB, dual: dual, fromStream: fromStream)
        }
        dnc.addObserver(forName: Notification.Name("com.frindle.clamshell.restore"), object: nil, queue: .main) { [weak self] note in
            guard let self else { return }
            let fromStream = (note.userInfo?["source"] as? String) == "stream"
            // A stream-side restore (client gone for the grace period) may
            // only undo a collapse the stream itself drove — never one the
            // user or Sunshine owns.
            if fromStream && !self.streamCollapsed { return }
            clog("external restore command\(fromStream ? " (stream client gone)" : "")")
            self.coordinator.restore()
        }

        checkForUpdate()
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            self?.checkForUpdate()
        }

        refreshCapturableWindows()
    }

    /// Repopulates the window picker (Streaming > Stream a Window…). Called at
    /// launch and on every menu open (menuNeedsUpdate) since windows open and
    /// close between opens and there's no live-updating SCShareableContent
    /// subscription here (v1 -- ponytail: poll-on-open instead of a change
    /// observer, revisit if the list feels stale while the menu is open).
    private func refreshCapturableWindows() {
        Task {
            guard let entries = try? await WindowList.listCapturable() else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.capturableWindows = entries
                self.rebuildMenu()
            }
        }
    }

    /// Best-effort cleanup on a clean quit (Cmd+Q / menu Quit) — un-mirrors
    /// and destroys any active collapse synchronously before the process
    /// exits, so a normal quit never leaves the orphaned-mirror state
    /// `recoverOrphanedMirrors()` exists to clean up after. Can't help with
    /// a crash or force-quit (nothing runs then, by definition) — that's
    /// what the launch-time recovery sweep is for.
    @MainActor
    func applicationWillTerminate(_ notification: Notification) {
        Curtain.shared.lower()
        if coordinator.state != .idle {
            clog("quitting while collapsed — restoring before exit")
            coordinator.restore()
        }
        if Curtain.exitNonZeroOnTerminate { exit(1) }
    }

    /// Compares the running bundle version against the latest GitHub release
    /// tag. Skipped for the bare dev binary (no bundle version).
    private func checkForUpdate() {
        guard let current = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String else { return }
        let url = URL(string: "https://api.github.com/repos/frindle/clamshell/releases/latest")!
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let data,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let tag = json["tag_name"] as? String else { return }
            let latest = tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
            DispatchQueue.main.async {
                guard let self else { return }
                self.updateAvailable = latest.compare(current, options: .numeric) == .orderedDescending ? tag : nil
                if self.updateAvailable != nil { clog("update available: \(tag) (running \(current))") }
                self.rebuildMenu()
                self.maybeAutoInstall()
            }
        }.resume()
    }

    private func recomputeSessionState() {
        guard autoMode else { return }
        let connected = thirdPartySessionActive
        // An externally-commanded collapse owns its lifecycle; don't restore
        // out from under a stream the poller can't see.
        if !connected && externallyCollapsed { return }
        coordinator.remoteSessionChanged(connected: connected)
    }

    private func updateIcon() {
        // A pending confirmation outranks collapse state in the icon: it's
        // time-boxed to 30 s and needs a human at the key, so it has to be
        // visible even when the panel is behind another window. Reverts to
        // the collapse/desk icon the moment it settles.
        let symbol: String
        let description: String
        let usual = coordinator.state == .collapsed ? "rectangle.compress.vertical" : "rectangle.expand.vertical"
        if confirmations.isPending {
            symbol = "key.fill"
            description = "Clamshell — confirmation pending"
        } else if devices.waitingCount > 0 {
            // A device waits until somebody answers, and the approval window
            // can be closed: the icon is what still says so afterwards.
            symbol = "person.crop.circle.badge.questionmark"
            description = "Clamshell — a device is waiting for approval"
        } else {
            symbol = usual
            description = "Clamshell Server"
        }
        // Never leave the menu bar without an icon over a symbol name.
        statusItem.button?.image = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
            ?? NSImage(systemSymbolName: usual, accessibilityDescription: description)
    }

    private let menu = NSMenu()

    private func rebuildMenu() {
        menu.removeAllItems()

        let stateLine = NSMenuItem(
            title: coordinator.state == .collapsed ? "Collapsed (remote)" : "Desk mode",
            action: nil, keyEquivalent: ""
        )
        stateLine.isEnabled = false
        menu.addItem(stateLine)
        if let tag = updateAvailable {
            let item = NSMenuItem(
                title: installingUpdate ? "Installing \(tag)…" : "⬆ Install Update \(tag)",
                action: installingUpdate ? nil : #selector(installUpdate), keyEquivalent: ""
            )
            item.target = self
            menu.addItem(item)
        }
        // What needs the user: devices waiting for an answer, approval off.
        for item in devices.attentionItems() { menu.addItem(item) }
        menu.addItem(.separator())

        // Grouped into Display / Streaming / System submenus so the
        // top-level list stays short as features accumulate — this used to
        // be ~15 flat items with only 2 separators.
        let displayMenu = NSMenu()
        if coordinator.state == .collapsed {
            displayMenu.addItem(withTitle: "Restore Displays Now", action: #selector(restoreNow), keyEquivalent: "r")
                .target = self
        } else {
            displayMenu.addItem(withTitle: "Collapse Now", action: #selector(collapseNow), keyEquivalent: "c")
                .target = self
        }
        displayMenu.addItem(.separator())

        let auto = NSMenuItem(title: "Auto (collapse on remote connect)", action: #selector(toggleAuto), keyEquivalent: "")
        auto.state = autoMode ? .on : .off
        auto.target = self
        displayMenu.addItem(auto)

        let presetMenu = NSMenu()
        for preset in DisplayPreset.all {
            let item = NSMenuItem(title: preset.name, action: #selector(selectPreset(_:)), keyEquivalent: "")
            item.state = coordinator.preset == preset ? .on : .off
            item.representedObject = preset.name
            item.target = self
            presetMenu.addItem(item)
        }
        let presetItem = NSMenuItem(
            title: coordinator.dualMode ? "Remote Screen Size (Display A)" : "Remote Screen Size",
            action: nil, keyEquivalent: ""
        )
        displayMenu.addItem(presetItem)
        displayMenu.setSubmenu(presetMenu, for: presetItem)

        let dual = NSMenuItem(title: "Dual Display Mode (two virtual screens)", action: #selector(toggleDual), keyEquivalent: "")
        dual.state = coordinator.dualMode ? .on : .off
        dual.target = self
        displayMenu.addItem(dual)

        let autoDual = NSMenuItem(title: "Auto-Detect Dual Display (native stream)", action: #selector(toggleAutoDual), keyEquivalent: "")
        autoDual.state = autoDualDetect ? .on : .off
        autoDual.target = self
        displayMenu.addItem(autoDual)

        if coordinator.dualMode {
            let presetBMenu = NSMenu()
            for preset in DisplayPreset.all {
                let item = NSMenuItem(title: preset.name, action: #selector(selectPresetB(_:)), keyEquivalent: "")
                item.state = coordinator.presetB == preset ? .on : .off
                item.representedObject = preset.name
                item.target = self
                presetBMenu.addItem(item)
            }
            let presetBItem = NSMenuItem(title: "External Monitor Size (Display B)", action: nil, keyEquivalent: "")
            displayMenu.addItem(presetBItem)
            displayMenu.setSubmenu(presetBMenu, for: presetBItem)
        }
        let displayItem = NSMenuItem(title: "Display", action: nil, keyEquivalent: "")
        menu.addItem(displayItem)
        menu.setSubmenu(displayMenu, for: displayItem)

        // Read-only: the macOS Screen Sharing switch is the one control, and it
        // governs Clamshell's remote access too.
        let remote = NSMenuItem(
            title: remoteAccessWatcher.current
                ? "Remote access on (System Settings > Sharing > Screen Sharing)"
                : "Remote access OFF (turn on in System Settings > Sharing > Screen Sharing)",
            action: nil, keyEquivalent: "")
        remote.isEnabled = false
        menu.addItem(remote)

        let streamingMenu = NSMenu()
        let web = NSMenuItem(
            title: webServer.isRunning
                ? "Web Access On — http://\(webServer.displayHost):\(webServer.httpPort)"
                : "Enable Web Access (browser remote desktop)",
            action: #selector(toggleWeb), keyEquivalent: ""
        )
        web.state = webServer.isRunning ? .on : .off
        web.target = self
        streamingMenu.addItem(web)

        let stream = NSMenuItem(
            title: streamFleet?.isServing == true
                ? "Native Streaming On (port \(streamDefaultPort)+)"
                : "Enable Native Streaming (iPad/iPhone apps)",
            action: #selector(toggleNativeStreaming), keyEquivalent: ""
        )
        stream.state = streamFleet != nil ? .on : .off
        stream.target = self
        streamingMenu.addItem(stream)

        // Whether the apps can find this Mac by themselves on the local
        // network. Finding it gives a device nothing: it still has to be
        // approved.
        let announce = NSMenuItem(
            title: "Announce on Local Network (apps find this Mac)",
            action: #selector(toggleAnnounce), keyEquivalent: ""
        )
        announce.state = BonjourAdvertiser.isEnabled ? .on : .off
        announce.target = self
        streamingMenu.addItem(announce)
        if case .failed(let code)? = streamFleet?.announcement {
            let why = NSMenuItem(title: "Not announced: \(BonjourAdvertiser.describe(code))",
                                 action: nil, keyEquivalent: "")
            why.isEnabled = false
            streamingMenu.addItem(why)
        }

        // Bind-address picker — only interesting with more than one LAN IP.
        // Multi-select: each interface toggles independently; "All Interfaces"
        // clears the selection (empty selection = bind everything).
        let ips = WebServer.lanIPv4s()
        if ips.count > 1 {
            streamingMenu.addItem(.separator())
            let bindMenu = NSMenu()
            let all = NSMenuItem(title: "All Interfaces", action: #selector(selectBind(_:)), keyEquivalent: "")
            all.state = webServer.bindHosts.isEmpty ? .on : .off
            all.target = self
            bindMenu.addItem(all)
            for (name, ip) in ips {
                let item = NSMenuItem(title: "\(ip) (\(name))", action: #selector(selectBind(_:)), keyEquivalent: "")
                item.representedObject = ip
                item.state = webServer.bindHosts.contains(ip) ? .on : .off
                item.target = self
                bindMenu.addItem(item)
            }
            let bindItem = NSMenuItem(title: "Listen On", action: nil, keyEquivalent: "")
            streamingMenu.addItem(bindItem)
            streamingMenu.setSubmenu(bindMenu, for: bindItem)
        }
        // Window Handoff v1 (PROTOCOL.md) -- explicit menu-driven pick of one
        // window to stream, wrapping the same StreamServer(.window(id)) path
        // `clamshell stream-window` uses. No AX auto-hide/drag-trigger here,
        // same as the CLI -- out of scope for v1 (blocked, see
        // WindowHideSelfTest.swift).
        streamingMenu.addItem(.separator())
        let windowStreamMenu = NSMenu()
        if let active = activeWindowStream {
            let stop = NSMenuItem(
                title: "Stop Streaming \"\(active.title)\" (port \(windowStreamPort))",
                action: #selector(stopWindowStream), keyEquivalent: ""
            )
            stop.target = self
            windowStreamMenu.addItem(stop)
            windowStreamMenu.addItem(.separator())
        }
        if capturableWindows.isEmpty {
            let empty = NSMenuItem(title: "No capturable windows found", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            windowStreamMenu.addItem(empty)
        } else {
            for w in capturableWindows {
                let item = NSMenuItem(
                    title: "\(w.appName) — \(w.title)", action: #selector(selectWindowStream(_:)), keyEquivalent: ""
                )
                item.representedObject = NSNumber(value: w.windowId)
                item.state = activeWindowStream?.id == w.windowId ? .on : .off
                item.target = self
                windowStreamMenu.addItem(item)
            }
        }
        let windowStreamItem = NSMenuItem(
            title: activeWindowStream != nil
                ? "Window Streaming On — \"\(activeWindowStream!.title)\""
                : "Stream a Window…",
            action: nil, keyEquivalent: ""
        )
        streamingMenu.addItem(windowStreamItem)
        streamingMenu.setSubmenu(windowStreamMenu, for: windowStreamItem)

        let streamingItem = NSMenuItem(title: "Streaming", action: nil, keyEquivalent: "")
        menu.addItem(streamingItem)
        menu.setSubmenu(streamingMenu, for: streamingItem)

        // Who may connect: waiting, trusted and denied devices.
        let devicesItem = NSMenuItem(title: "Devices", action: nil, keyEquivalent: "")
        menu.addItem(devicesItem)
        menu.setSubmenu(devices.makeMenu(), for: devicesItem)

        // Files a connected device sends land in Downloads/Clamshell.
        let receiveFiles = NSMenuItem(title: "Receive Files from Devices", action: #selector(toggleReceiveFiles), keyEquivalent: "")
        receiveFiles.state = HostDeviceSettings.filesEnabled ? .on : .off
        receiveFiles.target = self
        menu.addItem(receiveFiles)

        // Black screens on this Mac while someone is connected remotely.
        let curtain = NSMenuItem(title: "Blank This Mac's Screens During Remote Sessions", action: #selector(toggleCurtain), keyEquivalent: "")
        curtain.state = HostDeviceSettings.curtainEnabled ? .on : .off
        curtain.target = self
        menu.addItem(curtain)

        // Game controllers attached to a connected device act as keys and the
        // pointer here; each can be removed, and all can be turned off.
        let peripheralsMenu = NSMenu()
        let acceptPeripherals = NSMenuItem(title: "Accept Game Controllers", action: #selector(togglePeripherals), keyEquivalent: "")
        acceptPeripherals.state = HostDeviceSettings.peripheralsEnabled ? .on : .off
        acceptPeripherals.target = self
        peripheralsMenu.addItem(acceptPeripherals)
        let attachedPeripherals = PeripheralHub.shared.attached
        peripheralsMenu.addItem(.separator())
        if attachedPeripherals.isEmpty {
            let none = NSMenuItem(title: "None attached", action: nil, keyEquivalent: "")
            none.isEnabled = false
            peripheralsMenu.addItem(none)
        }
        for p in attachedPeripherals {
            let item = NSMenuItem(title: "Remove \(p.name) (from \(p.device))", action: #selector(removePeripheral(_:)), keyEquivalent: "")
            item.representedObject = p.key
            item.target = self
            peripheralsMenu.addItem(item)
        }
        let peripheralsItem = NSMenuItem(title: attachedPeripherals.isEmpty ? "Game Controllers" : "Game Controllers (\(attachedPeripherals.count))",
                                         action: nil, keyEquivalent: "")
        menu.addItem(peripheralsItem)
        menu.setSubmenu(peripheralsMenu, for: peripheralsItem)

        let systemMenu = NSMenu()
        let mute = NSMenuItem(title: "Mute Speakers While Remote", action: #selector(toggleMute), keyEquivalent: "")
        mute.state = coordinator.comfort.muteWhileCollapsed ? .on : .off
        mute.target = self
        systemMenu.addItem(mute)

        // Injected scroll events go straight to .cghidEventTap and aren't
        // reliably caught by third-party direction-inverting tools like
        // Scroll Reverser (confirmed live) -- Clamshell owns inversion
        // itself instead of depending on that interop.
        let invertScrollItem = NSMenuItem(title: "Invert Scroll Direction", action: #selector(toggleInvertScroll), keyEquivalent: "")
        invertScrollItem.state = invertScroll ? .on : .off
        invertScrollItem.target = self
        systemMenu.addItem(invertScrollItem)

        // SMAppService only works from a real .app bundle; hide the toggle
        // when running the bare SwiftPM binary during development.
        if Bundle.main.bundleIdentifier != nil {
            let login = NSMenuItem(title: "Start at Login", action: #selector(toggleLogin), keyEquivalent: "")
            login.state = LaunchAgentSetup.isEnabled ? .on : .off
            login.target = self
            systemMenu.addItem(login)

            systemMenu.addItem(withTitle: "Check Reboot Readiness…", action: #selector(checkRebootReadiness), keyEquivalent: "")
            systemMenu.addItem(withTitle: "Restart (skip disk unlock)…", action: #selector(restartSkippingUnlock), keyEquivalent: "")
                .target = self
        }

        // Remote confirmation (PROTOCOL.md). Deliberately outside the
        // bundle-only block above: this needs the smartcard entitlement,
        // which is applied to the built binary, so it has to be reachable
        // from the bare dev build too. Until the WS carries confirmations
        // this is the only way to exercise the loop end to end.
        systemMenu.addItem(.separator())
        let confirm = NSMenuItem(
            title: confirmations.isPending
                ? "Confirmation Pending — Show Panel"
                : "Test YubiKey Confirmation…",
            action: #selector(testYubiKeyConfirmation), keyEquivalent: ""
        )
        confirm.target = self
        systemMenu.addItem(confirm)

        let systemItem = NSMenuItem(title: "System", action: nil, keyEquivalent: "")
        menu.addItem(systemItem)
        menu.setSubmenu(systemMenu, for: systemItem)

        menu.addItem(.separator())
        menu.addItem(withTitle: "Diagnostics…", action: #selector(openDiagnostics), keyEquivalent: "d")
            .target = self
        menu.addItem(withTitle: "Open Log File", action: #selector(openLog), keyEquivalent: "l")
            .target = self

        if !WindowLayoutStore.hasAccessibilityPermission {
            menu.addItem(.separator())
            let warn = NSMenuItem(
                title: "⚠ Grant Accessibility for window restore",
                action: #selector(openAccessibilitySettings), keyEquivalent: ""
            )
            warn.target = self
            menu.addItem(warn)
            // macOS only re-evaluates the TCC grant at process launch.
            let hint = NSMenuItem(title: "   (already granted? quit & reopen Clamshell)", action: nil, keyEquivalent: "")
            hint.isEnabled = false
            menu.addItem(hint)
        }

        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit Clamshell", action: #selector(quit), keyEquivalent: "q")
            .target = self

        menu.delegate = self // re-check permissions/state every open
        statusItem.menu = menu
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        // Repopulate on every open so the Accessibility warning clears
        // without waiting for a state change.
        rebuildMenu()
        refreshCapturableWindows() // async -- rebuilds again once the list lands
    }

    private var installingUpdate = false

    /// Auto-install when nothing is at stake: not collapsed, no live
    /// sessions. A surprise relaunch mid-remote-session would drop the
    /// user's connection.
    private func maybeAutoInstall() {
        guard let tag = updateAvailable, !installingUpdate,
              UpdateInstaller.canInstall,
              coordinator.state == .idle,
              !thirdPartySessionActive else { return }
        // The poller above only sees Jump Desktop and Sunshine sessions. A native
        // stream viewer (or a streamed window) is a live session too, and
        // relaunching would drop it; try again on the next update check.
        let streamInUse = streamFleet?.clientStatus.contains(where: { $0.connected }) == true
            || windowStreamServer?.isClientConnected == true
        guard !streamInUse else {
            clog("update: a stream viewer is connected — waiting to install")
            return
        }
        // A version that was installed and rolled back is not tried again by
        // itself; installing it from the menu still works.
        if SafeUpdate.shouldSkipAutoInstall(tag: tag, lastRecord: SafeUpdateOps.readRecord()) {
            if skippedAutoInstall != tag {
                skippedAutoInstall = tag
                clog("update: \(tag) was installed and rolled back — not installing it automatically")
            }
            return
        }
        installUpdate()
    }

    private var skippedAutoInstall: String?

    @objc private func installUpdate() {
        guard !installingUpdate else { return }
        installingUpdate = true
        rebuildMenu()
        UpdateInstaller.install { [weak self] errorMessage in
            // Only called on failure — success relaunches the app.
            self?.installingUpdate = false
            self?.rebuildMenu()
            clog("update aborted: \(errorMessage) — opening releases page")
            NSWorkspace.shared.open(URL(string: "https://github.com/frindle/clamshell/releases")!)
        }
    }

    @objc private func collapseNow() { coordinator.collapse() }
    @objc private func restoreNow() { coordinator.restore() }

    @objc private func toggleAuto() {
        autoMode.toggle()
        UserDefaults.standard.set(autoMode, forKey: "autoMode")
        rebuildMenu()
    }

    @objc private func selectPreset(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let preset = DisplayPreset.all.first(where: { $0.name == name }) else { return }
        coordinator.preset = preset
        UserDefaults.standard.set(preset.name, forKey: "preset")
        rebuildMenu()
    }

    @objc private func toggleAutoDual() {
        autoDualDetect.toggle()
        UserDefaults.standard.set(autoDualDetect, forKey: "autoDualDetect")
        rebuildMenu()
    }

    @objc private func toggleDual() {
        coordinator.dualMode.toggle()
        UserDefaults.standard.set(coordinator.dualMode, forKey: "dualMode")
        rebuildMenu()
    }

    @objc private func selectPresetB(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String,
              let preset = DisplayPreset.all.first(where: { $0.name == name }) else { return }
        coordinator.presetB = preset
        UserDefaults.standard.set(preset.name, forKey: "presetB")
        rebuildMenu()
    }

    @objc private func toggleWeb() {
        if webServer.isRunning {
            webServer.stop()
        } else {
            webServer.start()
        }
        UserDefaults.standard.set(webServer.isRunning, forKey: "webAccess")
        rebuildMenu()
    }

    private func startNativeStreaming() {
        guard streamFleet == nil else { return }
        let fleet = StreamFleet(basePort: streamDefaultPort, announce: BonjourAdvertiser.isEnabled)
        fleet.rebuild()
        streamFleet = fleet
        StreamFleet.shared = fleet
        clog("native streaming enabled from menu bar")
    }

    private func stopNativeStreaming() {
        streamFleet?.stop()
        streamFleet = nil
        StreamFleet.shared = nil
        clog("native streaming disabled from menu bar")
    }

    @objc private func toggleAnnounce() {
        let on = !BonjourAdvertiser.isEnabled
        BonjourAdvertiser.setEnabled(on)
        streamFleet?.setAnnounce(on)
        rebuildMenu()
    }

    @objc private func toggleNativeStreaming() {
        if streamFleet != nil { stopNativeStreaming() } else { startNativeStreaming() }
        UserDefaults.standard.set(streamFleet != nil, forKey: "nativeStreaming")
        rebuildMenu()
    }

    @objc private func selectWindowStream(_ sender: NSMenuItem) {
        guard let id = (sender.representedObject as? NSNumber)?.uint32Value,
              let entry = capturableWindows.first(where: { $0.windowId == id }) else { return }
        windowStreamServer?.stop()
        let server = StreamServer(source: .window(entry.windowId), port: windowStreamPort, isPrimary: false)
        do {
            try server.start()
            windowStreamServer = server
            activeWindowStream = (entry.windowId, "\(entry.appName) — \(entry.title)")
            UserDefaults.standard.set(Int(windowStreamPort), forKey: "windowStreamPort")
            clog("window streaming started from menu bar: \(entry.appName) — \(entry.title) (id \(entry.windowId), port \(windowStreamPort))")
        } catch {
            windowStreamServer = nil
            activeWindowStream = nil
            clog("window streaming failed to start on port \(windowStreamPort): \(error)")
        }
        rebuildMenu()
    }

    @objc private func stopWindowStream() {
        windowStreamServer?.stop()
        windowStreamServer = nil
        activeWindowStream = nil
        clog("window streaming stopped from menu bar")
        rebuildMenu()
    }

    @objc private func openDiagnostics() {
        if diagnosticsWC == nil {
            diagnosticsWC = DiagnosticsWindowController(appDelegate: self)
        }
        NSApp.activate(ignoringOtherApps: true)
        diagnosticsWC?.showWindow(nil)
        diagnosticsWC?.window?.makeKeyAndOrderFront(nil)
    }

    /// Manual end-to-end run of the confirmation loop against a real
    /// YubiKey — the stand-in for a remote trigger while the wire path is
    /// still unassigned (PROTOCOL.md). Real card, real PIN, real touch, real
    /// P-256 verification: there is no mock signer on this path, so a green
    /// "Approved" here means the hardware leg genuinely works.
    @objc private func testYubiKeyConfirmation() {
        // Already running: the menu item just re-raises the panel rather
        // than stacking a second challenge on top of the live one.
        guard !confirmations.isPending else {
            showConfirmationPanel()
            return
        }
        guard let pin = promptForPIVPIN() else { return }
        confirmations.runYubiKeyTest(action: "test-confirmation", pin: { pin })
    }

    /// PIV PIN for the confirmation test. $CLAMSHELL_PIV_PIN skips the
    /// prompt (same env var confirmation-yubikey-selftest honours) so repeat
    /// runs don't mean retyping it. Returns nil if the user cancels.
    ///
    /// Collected up front, before the challenge is issued, for two reasons:
    /// a modal alert can't be run from the signing task's thread, and
    /// anything typed here would otherwise burn the 30 s the nonce is alive.
    private func promptForPIVPIN() -> String? {
        if let env = ProcessInfo.processInfo.environment["CLAMSHELL_PIV_PIN"], !env.isEmpty {
            return env
        }
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 220, height: 24))
        let alert = NSAlert()
        alert.messageText = "PIV PIN"
        alert.informativeText = "Unlocks PIV slot 9a to sign the confirmation challenge. "
            + "The key will blink for a touch once the PIN is accepted."
        alert.accessoryView = field
        alert.addButton(withTitle: "Sign")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue.isEmpty ? nil : field.stringValue
    }

    /// Same lazy window-controller pattern as Diagnostics. Idempotent: the
    /// coordinator fires a state change several times per run and only the
    /// first should steal focus.
    private func showConfirmationPanel() {
        if confirmationWC == nil {
            confirmationWC = ConfirmationWindowController(coordinator: confirmations)
        }
        guard confirmationWC?.window?.isVisible != true else { return }
        NSApp.activate(ignoringOtherApps: true)
        confirmationWC?.showWindow(nil)
        confirmationWC?.window?.makeKeyAndOrderFront(nil)
    }

    /// Disconnect All / Restart Streaming, driven from the Diagnostics window.
    func disconnectAllClients() { streamFleet?.disconnectAllClients() }
    func restartStreaming() {
        guard streamFleet != nil else { return }
        stopNativeStreaming()
        startNativeStreaming()
        UserDefaults.standard.set(true, forKey: "nativeStreaming")
        rebuildMenu()
    }

    @objc private func selectBind(_ sender: NSMenuItem) {
        if let ip = sender.representedObject as? String {
            // Toggle this interface in/out of the selection.
            if let idx = webServer.bindHosts.firstIndex(of: ip) {
                webServer.bindHosts.remove(at: idx)
            } else {
                webServer.bindHosts.append(ip)
            }
        } else {
            webServer.bindHosts = [] // All Interfaces
        }
        UserDefaults.standard.set(webServer.bindHosts, forKey: "bindHosts")
        UserDefaults.standard.removeObject(forKey: "bindHost") // superseded single-choice key
        if webServer.isRunning { // rebind live
            webServer.stop()
            webServer.start()
        }
        rebuildMenu()
    }

    @objc private func toggleMute() {
        coordinator.comfort.muteWhileCollapsed.toggle()
        UserDefaults.standard.set(coordinator.comfort.muteWhileCollapsed, forKey: "muteWhileCollapsed")
        rebuildMenu()
    }

    @objc private func toggleInvertScroll() {
        invertScroll.toggle()
        UserDefaults.standard.set(invertScroll, forKey: "invertScroll")
        rebuildMenu()
    }

    @objc private func toggleReceiveFiles() {
        HostDeviceSettings.filesEnabled.toggle()
        rebuildMenu()
    }

    @objc private func toggleCurtain() {
        HostDeviceSettings.curtainEnabled.toggle()
        Curtain.refresh()
        rebuildMenu()
    }

    @objc private func togglePeripherals() {
        HostDeviceSettings.peripheralsEnabled.toggle()
        rebuildMenu()
    }

    @objc private func removePeripheral(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        PeripheralHub.shared.requestRemove(key: key)
    }

    @objc private func toggleLogin() {
        if LaunchAgentSetup.isEnabled {
            AutoReturnPolicy.setOptedOut(true)
            LaunchAgentSetup.disable()
        } else if LaunchAgentSetup.enable() != nil {
            AutoReturnPolicy.setOptedOut(false)
            // The agent starts its own copy; hand this instance over to it.
            LaunchAgentSetup.handOff()
        } else {
            clog("start-at-login: could not install the launch agent")
        }
        rebuildMenu()
    }

    @objc private func checkRebootReadiness() {
        let report = RebootReadiness.check()
        let alert = NSAlert()
        alert.messageText = "Reboot Readiness"
        alert.informativeText = RebootReadiness.summary(report)
        alert.addButton(withTitle: "OK")
        if !report.autorestartOn {
            alert.addButton(withTitle: "Copy pmset command")
        }
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(RebootReadiness.autorestartCommand, forType: .string)
        }
    }

    /// Planned restart with `fdesetup authrestart`. The credentials live in these two fields
    /// for this one call and are handed to RestartService; nothing is stored.
    @objc private func restartSkippingUnlock() {
        let alert = NSAlert()
        alert.messageText = "Restart this Mac"
        alert.informativeText = "Restarts now and skips the disk unlock screen once. Enter an account that can unlock the disk. Nothing is saved."
        let user = NSTextField(frame: NSRect(x: 0, y: 30, width: 260, height: 24))
        user.stringValue = NSUserName()
        let pass = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 260, height: 24))
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 56))
        box.addSubview(user); box.addSubview(pass)
        alert.accessoryView = box
        alert.addButton(withTitle: "Restart")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let name = user.stringValue, secret = pass.stringValue
        pass.stringValue = ""
        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = RestartService.restart(username: name, password: secret)
            guard outcome != .restarting else { return }
            DispatchQueue.main.async {
                let done = NSAlert()
                done.messageText = "Restart"
                done.informativeText = RestartService.message(outcome)
                done.runModal()
            }
        }
    }

    @objc private func openLog() {
        NSWorkspace.shared.open(URL(fileURLWithPath: clamshellLogPath))
    }

    @objc private func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    /// Every terminate path (menu Quit, update relaunch, logout) waits for
    /// the restore — including the deferred window-layout pass — before the
    /// process dies. Terminating immediately used to kill the 2s-delayed
    /// window restore, leaving windows stranded on a dead virtual display.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if coordinator.state == .idle { return .terminateNow }
        coordinator.restore {
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    /// Applies an externally-commanded collapse (Sunshine prep-command or a
    /// native-stream client's display report). Already collapsed with the
    /// same geometry: keep it (and cancel any pending grace-period restore).
    /// Geometry changed mid-collapse (new client resolution, or a second
    /// screen appeared/vanished): rebuild the collapse with the new shape.
    private func applyExternalCollapse(preset: DisplayPreset, presetB: DisplayPreset? = nil, dual: Bool, fromStream: Bool) {
        if coordinator.state != .idle {
            if coordinator.preset == preset && coordinator.dualMode == dual
                && (presetB == nil || coordinator.presetB == presetB) {
                externallyCollapsed = true
                if fromStream { streamCollapsed = true }
                coordinator.collapse() // no-op that cancels a pending restore
                return
            }
            // A stream client that only changed the size (window resized,
            // another monitor size picked) keeps its stream: resize the
            // virtual display where it stands. StreamFleet then re-sizes the
            // capture and encoder (StreamServer.displaySizeMayHaveChanged).
            if fromStream, !dual, !coordinator.dualMode, coordinator.resizeInPlace(to: preset) {
                externallyCollapsed = true
                streamCollapsed = true
                StreamFleet.shared?.displaySizeChanged()
                return
            }
            clog("external collapse geometry changed — recollapsing")
            coordinator.restore { [weak self] in
                self?.applyExternalCollapse(preset: preset, presetB: presetB, dual: dual, fromStream: fromStream)
            }
            return
        }
        coordinator.preset = preset
        coordinator.resizable = fromStream
        if let presetB { coordinator.presetB = presetB }
        coordinator.dualMode = dual
        externallyCollapsed = true
        if fromStream { streamCollapsed = true }
        // No stream-liveness signal here, so don't hold the display awake.
        coordinator.comfort.holdDisplayAwake = false
        coordinator.collapse()
    }

    /// Shows a native macOS notification when collapse fails.
    private func showCollapseFailureNotification(message: String) {
        let content = UNMutableNotificationContent()
        content.title = "Clamshell: Collapse Failed"
        content.subtitle = "Virtual display creation failed"
        content.body = message
        content.sound = .default
        
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request) { error in
            if let error = error {
                clog("notification error: \(error)")
            }
        }
    }

    /// Re-apply the user's saved preset (and manual dual-mode choice) after
    /// any collapse ends, so a client-dimension/auto-dual override doesn't
    /// stick for later manual collapses.
    private func restoreSavedPreset() {
        let name = UserDefaults.standard.string(forKey: "preset")
        let saved = DisplayPreset.all.first { $0.name == name } ?? .iPadAir13
        let savedDual = UserDefaults.standard.bool(forKey: "dualMode")
        guard coordinator.preset != saved || coordinator.dualMode != savedDual else { return }
        coordinator.preset = saved
        coordinator.dualMode = savedDual
    }
}
