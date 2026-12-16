import Cocoa
import Combine
import SwiftUI

// MARK: - Startup Logger

enum StartupLog {
    /// Next to the VPN connection log, for the same two reasons: `/tmp` names
    /// are predictable (another user can pre-create the file), and
    /// `~/Library/Logs` is where Console.app looks.
    static let logPath: String = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/TurtleDiver", isDirectory: true)
        .appendingPathComponent("launch.log")
        .path
    private static let queue = DispatchQueue(label: "com.turtlediver.startup-log")
    
    static func write(_ message: String) {
        print("[TurtleDiver] \(message)")
        let timestamp = ISO8601DateFormatter().string(from: Date())
        let line = "[\(timestamp)] \(message)\n"
        queue.async {
            if let handle = try? FileHandle(forWritingTo: URL(fileURLWithPath: logPath)) {
                handle.seekToEndOfFile()
                if let data = line.data(using: .utf8) {
                    handle.write(data)
                }
                handle.closeFile()
            } else {
                // First write — create the file, owner-only.
                try? line.write(toFile: logPath, atomically: false, encoding: .utf8)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600],
                                                       ofItemAtPath: logPath)
            }
        }
    }
    
    static func reset() {
        try? FileManager.default.createDirectory(
            at: URL(fileURLWithPath: logPath).deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try? FileManager.default.removeItem(atPath: logPath)
        write("=== Launch Log ===")
        write("App version: \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown")")
        write("Build: \(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "unknown")")
        write("LSUIElement: \(Bundle.main.infoDictionary?["LSUIElement"] ?? "not set")")
        write("NSPrincipalClass: \(Bundle.main.infoDictionary?["NSPrincipalClass"] ?? "not set")")
        write("NSMainStoryboardFile: \(Bundle.main.infoDictionary?["NSMainStoryboardFile"] ?? "not set")")
        write("ActivationPolicy: \(NSApp.activationPolicy().rawValue) (0=NSApplicationActivationPolicyRegular, 1=Accessory, 2=Prohibited)")
    }
}

class AppDelegate: NSObject, NSApplicationDelegate {
    
    var settingsWindowController: SettingsWindowController?
    var menuBarManager: MenuBarManager!
    private var cancellables = Set<AnyCancellable>()

    /// The automation surface, bound to the real managers below. Nil when the
    /// socket could not be started, which is the only failure mode: there is no
    /// second way to reach these operations.
    private var controlServer: AppControlServer?
    /// Set at the very start of the quit path, before any teardown. An
    /// automation request that arrives after this is refused, not raced.
    private var isTerminating = false
    
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        _ = NSApp.setActivationPolicy(.accessory)
        // Recorded first, before anything that can block or fail, so that a run
        // which never reaches its quit is still on the record. `lifecycle.log`
        // pairs this with the quit trace in `applicationWillTerminate`.
        LifecycleLog.append(.launch)

        // The teardown in `applicationWillTerminate` is not optional: it puts the
        // system proxy back and drops the vpn-slice hosts entries. macOS can end
        // the process without calling it — sudden termination for an app it
        // believes has nothing to lose, automatic termination for an idle hidden
        // one — and the Info.plist no longer opts into either. This makes the
        // guarantee unconditional at runtime rather than dependent on a
        // framework happening to hold an activity: measured, one quit of this
        // build was killed by sudden termination with no will-terminate markers,
        // while another ran the delegate. Never re-enabled anywhere.
        ProcessInfo.processInfo.disableSuddenTermination()

        StartupLog.reset()
        StartupLog.write("applicationDidFinishLaunching started")

        // 0. Bring anything stored under an older bundle identifier forward.
        // Settings first, and synchronously: the domain is keyed by the bundle
        // id, so after a rename the app would otherwise start with no
        // preferences at all, and this half cannot block on anything.
        StartupLog.write("Step 0: Migrating settings from older bundle ids...")
        let copiedKeys = SettingsDomainMigration.copyLegacyDomains()
        StartupLog.write("Step 0 done. settings keys: \(copiedKeys.count)")

        // 0b. Credentials, off the main thread. Reading an item that belongs to
        // the app's *previous* identity raises the system's "wants to access"
        // dialog, and the read blocks until it is answered. Done inline here it
        // once held a launch for nearly eleven hours — before the window, menu
        // bar or status item existed. In the background the app is usable, the
        // prompt just sits on top, and every credential read until then reports
        // what is true: not set yet.
        StartupLog.write("Step 0b: Migrating credentials from older bundle ids (background)...")
        KeychainHelper.migrateLegacyServicesInBackground { copied in
            StartupLog.write("Step 0b done. credentials: \(copied)")
        }

        // 0c. A privileged wrapper left behind by a previous run, swept before
        // anything can connect. This is the case the whole elevation change
        // exists for: a `sudo` blocked on a dialog used to sit there until the
        // machine was rebooted. Off the main thread — it shells out to `ps` — and
        // it refuses to touch a group that still has a connection attached, so a
        // running tunnel is never at risk.
        StartupLog.write("Step 0c: Sweeping stale elevation groups (background)...")
        DispatchQueue.global(qos: .utility).async {
            let decision = ElevationReaper.reapStaleGroup(log: { message in
                StartupLog.write("Step 0c: \(message)")
                DispatchQueue.main.async { VPNManager.shared.debugOutput += message + "\n" }
            })
            StartupLog.write("Step 0c done. \(decision)")
        }

        // 1. Set up the menu FIRST — before anything else
        StartupLog.write("Step 1: Setting up menu bar...")
        setupMenuBar()
        StartupLog.write("Step 1 done. mainMenu set: \(NSApp.mainMenu != nil)")
        
        // 2. Initialize menu bar (status item) manager
        StartupLog.write("Step 2: Initializing MenuBarManager...")
        menuBarManager = MenuBarManager()
        StartupLog.write("Step 2 done.")
        
        // 3. The app is menu-bar first: no window is created or activated here.
        
        // 4. Observe theme changes
        StartupLog.write("Step 4: Setting up theme observation...")
        SettingsManager.shared.$theme
            .receive(on: DispatchQueue.main)
            .sink { [weak self] theme in
                self?.applyTheme(theme)
            }
            .store(in: &cancellables)
        
        // 5. Initialize the proxy engine controller.
        StartupLog.write("Step 5: Initializing proxy engine controller...")
        _ = EngineController.shared // auto-starts the engine when enabled
        _ = RemoteAccessController.shared
        StartupLog.write("Step 5 done.")

        // 6. Automation control surface. Started only after both managers exist,
        // so a request that arrives before the launch finished has nothing to
        // talk to and is refused by the missing socket rather than by a policy
        // deciding on half-built state. Stopped first in `applicationWillTerminate`.
        StartupLog.write("Step 6: Starting automation control server...")
        startAutomation()
        StartupLog.write("Step 6 done. Listening: \(controlServer != nil)")
        
        // 7. Apply initial theme
        applyTheme(SettingsManager.shared.theme)
        StartupLog.write("Step 7: Theme applied")
        // 9. Ask whether there is a newer release — last, and off the main
        // thread. Last because a launch must never wait on the network, and
        // off the main thread because the request waits on a socket. The
        // setting is read here and passed in, so "off" means this line does
        // nothing at all; the check reads a version number and cannot install
        // anything, so nothing here needs the user's attention first.
        StartupLog.write("Step 9: Update check (background)...")
        let checkForUpdates = SettingsManager.shared.updatesCheckEnabled
        Task { await UpdateModel.shared.checkIfEnabled(checkForUpdates) }
        StartupLog.write("Step 9 done. enabled: \(checkForUpdates)")

        StartupLog.write("applicationDidFinishLaunching complete")
    }
    
    /// Binds the automation socket to the real managers.
    ///
    /// The split is the point: `AppAutomation` decides and never touches a
    /// singleton, `AppControlServer` moves one request and one reply, and this
    /// method is the only place that knows both and the app. Consent and the
    /// one-shot confirmation come from the Settings window's `AutomationConsent`,
    /// so the dialog is the same AppKit alert the app already shows for Remote
    /// Access, warning included.
    @MainActor
    private func startAutomation() {
        let automation = AppAutomation(bindings: AppAutomation.Bindings(
            trust: AgentTrust.shared,
            grants: { AutomationConsent.shared.allows($0) },
            confirm: { AutomationConsent.shared.confirm($0) },
            isReady: { [weak self] in
                guard let self, !self.isTerminating else { return false }
                // A modal is the user's own dialog; a request must not stack a
                // second one on top of it or act behind it.
                return NSApp.modalWindow == nil
            },
            vpn: { AppAutomation.vpnState(VPNManager.shared.status) },
            remote: { AppAutomation.remoteState(RemoteAccessController.shared.phase) },
            remoteEnabled: { SettingsManager.shared.remoteAccessEnabled },
            connect: { VPNManager.shared.connect() },
            disconnect: { VPNManager.shared.disconnect() },
            setRemoteEnabled: { RemoteAccessController.shared.setEnabled($0) }
        ))

        let server = AppControlServer()
        do {
            // One synchronous step on the main actor. `pair` is the only way a
            // session can become the pending fingerprint; `ended` is how the
            // server reports a connection that went away on its own.
            try server.start(
                pair: { session in AgentTrust.shared.admit(session) },
                ended: { session in AgentTrust.shared.sessionEnded(session) },
                handler: { operation, session, live in
                    automation.handle(operation, session: session, live: live)
                }
            )
            controlServer = server
        } catch {
            // No fallback and no second path. Without the socket the app is
            // exactly as it was before this feature existed.
            StartupLog.write("Automation control server unavailable: \(error)")
        }
    }

    private func applyTheme(_ theme: AppTheme) {
        switch theme {
        case .system:
            NSApp.appearance = nil
        case .light:
            NSApp.appearance = NSAppearance(named: .aqua)
        case .dark:
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
    
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }
    
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { menuBarManager.showPopover() }
        return true
    }

    @MainActor
    @objc func showSettings() {
        openSettingsRoute(nil)
    }

    /// Menu bar: jump straight to the tools pane — the one place that answers
    /// "why won't it connect" when a command-line tool is missing.
    @MainActor
    @objc func showToolSetup() {
        openSettingsRoute(.setup)
    }

    /// Menu bar: jump to the pane that says a newer version exists. Reached from
    /// the status item's row, which only appears when there is one — an update
    /// notification that lingers after the update is a notification nobody
    /// reads.
    @MainActor
    @objc func showUpdates() {
        openSettingsRoute(.updates)
    }

    /// Quits into the build that was just installed.
    ///
    /// The waiter is started *first*, and if it cannot start this returns `false`
    /// without quitting: an app that quits with nothing arranged to reopen it
    /// leaves the user staring at an empty desktop, which is worse than leaving
    /// them on the build they already have. The quit itself is the ordinary one,
    /// so the system proxy and the engine are torn down exactly as on any other
    /// quit — the teardown does not get a second, faster path.
    @discardableResult
    func relaunchAfterUpdate(at appURL: URL) -> Bool {
        do {
            try UpdateRelaunch().relaunch(pid: ProcessInfo.processInfo.processIdentifier,
                                          appURL: appURL)
        } catch {
            StartupLog.write("Could not arrange the relaunch: \(error.localizedDescription)")
            return false
        }
        NSApp.terminate(nil)
        return true
    }

    /// Opens the single Settings window, optionally deep-linking to a route;
    /// nil opens the last selected pane.
    @MainActor
    func openSettingsRoute(_ route: SettingsRoute?) {
        menuBarManager.closePopover()
        if let route { SettingsManager.shared.settingsPane = route.rawValue }
        if settingsWindowController == nil {
            settingsWindowController = SettingsWindowController()
        }
        settingsWindowController?.pendingRoute = route
        settingsWindowController?.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    func applicationWillTerminate(_ aNotification: Notification) {
        // Traced at both ends, and synchronously, because this method is not
        // guaranteed to run at all — `kill`, `SIGTERM` and a crash all skip it —
        // and because nothing else recorded a quit. `StartupLog` is no use here:
        // it writes on a queue, and the process can be gone before that queue is
        // drained. A launch line with no `ended` line is a quit that did not
        // finish its cleanup; a `began` line on its own says the cleanup hung.
        LifecycleLog.append(.willTerminateBegan)

        // Automation first, before anything it can reach begins to come down:
        // trust ends, the socket stops answering, and a request that was queued
        // behind it sees `unavailable` instead of a half-torn-down app.
        isTerminating = true
        AgentTrust.shared.shutdown()
        controlServer?.stop()
        controlServer = nil

        EngineController.shared.shutdown()
        RemoteAccessController.shared.shutdown()
        VPNManager.shared.cleanupOnTermination()

        LifecycleLog.append(.willTerminateEnded)
    }
    
    @MainActor
    private func setupMenuBar() {
        StartupLog.write("  setupMenuBar: creating main menu...")
        let mainMenu = NSMenu()
        mainMenu.autoenablesItems = false
        
        // --- App Menu ---
        let appMenuItem = NSMenuItem(title: "TurtleDiver", action: nil, keyEquivalent: "")
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu(title: "TurtleDiver")
        appMenu.autoenablesItems = false
        appMenuItem.submenu = appMenu
        
        let aboutItem = NSMenuItem(title: "About TurtleDiver",
                                    action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                                    keyEquivalent: "")
        aboutItem.target = NSApp
        appMenu.addItem(aboutItem)
        StartupLog.write("  setupMenuBar: added About item")
        
        appMenu.addItem(NSMenuItem.separator())
        
        let settingsItem = NSMenuItem(title: "Settings...",
                                       action: #selector(showSettings),
                                       keyEquivalent: ",")
        settingsItem.target = self
        appMenu.addItem(settingsItem)
        StartupLog.write("  setupMenuBar: added Settings item")
        
        appMenu.addItem(NSMenuItem.separator())
        
        let quitItem = NSMenuItem(title: "Quit",
                                   action: #selector(NSApplication.terminate(_:)),
                                   keyEquivalent: "q")
        quitItem.target = NSApp
        appMenu.addItem(quitItem)
        StartupLog.write("  setupMenuBar: added Quit item")
        
        // --- Edit Menu ---
        let editMenuItem = NSMenuItem(title: "Edit", action: nil, keyEquivalent: "")
        mainMenu.addItem(editMenuItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.autoenablesItems = true
        editMenuItem.submenu = editMenu
        
        editMenu.addItem(withTitle: "Undo", action: NSSelectorFromString("undo:"), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: NSSelectorFromString("redo:"), keyEquivalent: "Z")
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let viewMenuItem = NSMenuItem(title: "View", action: nil, keyEquivalent: "")
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "View")
        viewMenu.autoenablesItems = false
        viewMenuItem.submenu = viewMenu
        for section in MainSection.allCases {
            let item = NSMenuItem(title: section.title, action: #selector(openMainSection(_:)), keyEquivalent: section.shortcut)
            item.keyEquivalentModifierMask = .command
            item.target = self
            item.representedObject = section.rawValue
            viewMenu.addItem(item)
        }
        
        StartupLog.write("  setupMenuBar: assigning mainMenu...")
        NSApp.mainMenu = mainMenu
        let menuDump = mainMenu.items.map { item in
            let subItems = (item.submenu?.items ?? []).map { "\($0.title)(enabled=\($0.isEnabled),target=\($0.target != nil))" }
            return "\(item.title): [\(subItems.joined(separator: ", "))]"
        }.joined(separator: "; ")
        StartupLog.write("  setupMenuBar: done. menu=\(menuDump)")
    }

    @MainActor
    @objc private func openMainSection(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String else { return }
        let section = MainSection.route(forStoredValue: value)
        openSettingsRoute(SettingsCatalog.route(for: section))
    }
}

@MainActor
final class MenuBarManager: NSObject {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    private var contextMenu = NSMenu()
    private var cancellables = Set<AnyCancellable>()
    private var lastKnownStatus: VPNStatus = .disconnected
    
    override init() {
        StartupLog.write("MenuBarManager.init: creating status item...")
        super.init()
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        StartupLog.write("MenuBarManager.init: statusItem created: \(statusItem != nil)")

        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 380, height: 480)
        popover.contentViewController = NSHostingController(rootView: MainView(
            openSettings: { [weak self] route in
                (NSApp.delegate as? AppDelegate)?.openSettingsRoute(route)
                self?.closePopover()
            },
            quit: { NSApp.terminate(nil) }
        ))
        
        if let button = statusItem.button {
            button.image = NSImage(named: "MenuBarIcon")
            button.imagePosition = .imageOnly
            button.target = self
            button.action = #selector(statusItemClicked(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            StartupLog.write("MenuBarManager.init: button image set: \(button.image != nil)")
        } else {
            StartupLog.write("MenuBarManager.init: WARNING - no statusItem.button!")
        }
        
        updateMenu(status: .disconnected)
        setupBindings()
        StartupLog.write("MenuBarManager.init: done")
    }
    
    private func setupBindings() {
        VPNManager.shared.$status
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                MainActor.assumeIsolated {
                    self?.lastKnownStatus = status
                    self?.updateStatusItem(for: status)
                    self?.updateMenu(status: status)
                }
            }
            .store(in: &cancellables)

        // Engine toggle changes the icon dot and menu items.
        EngineController.shared.$engineRunning
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateStatusItem(for: self.lastKnownStatus)
                    self.updateMenu(status: self.lastKnownStatus)
                }
            }
            .store(in: &cancellables)

        // Policy health/selection changes refresh the menu contents.
        EngineController.shared.$policySummaries
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateMenu(status: self.lastKnownStatus)
                }
            }
            .store(in: &cancellables)

        // The update row comes and goes with the answer, so the menu is rebuilt
        // on every change of phase. The first delivery is the current phase, so
        // a build that already knows gets its row on the next run of the loop.
        UpdateModel.shared.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateMenu(status: self.lastKnownStatus)
                }
            }
            .store(in: &cancellables)

        RemoteAccessController.shared.$phase
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.updateStatusItem(for: self.lastKnownStatus)
                    self.updateMenu(status: self.lastKnownStatus)
                }
            }
            .store(in: &cancellables)
    }
    
    private func updateStatusItem(for status: VPNStatus) {
        guard let button = statusItem.button else { return }
        
        // Use the custom menu bar icon
        // Since we configured it as a template image in Assets.xcassets, 
        // we can set contentTintColor to indicate status if desired.
        
        button.image = Self.currentIcon(engineOn: EngineController.shared.engineRunning)
        
        switch status {
        case .connected:
            // For connected state, maybe we want it to be distinct?
            // Since it's a template image, it adopts the system text color (black/white).
            // We can try to tint it green, but macOS menu bar icons are usually monochrome.
            // Let's stick to the icon, but maybe we can change opacity or add an overlay if needed.
            // For now, the user requested "use icon-menu-bar.png for the menubar".
            // We'll keep the icon consistent.
            button.contentTintColor = NSColor.systemGreen
            
        case .disconnected:
            // Ensure it looks "inactive" or just normal?
            // Usually inactive icons are just the icon.
            button.contentTintColor = EngineController.shared.engineRunning ? nil : NSColor.secondaryLabelColor
            
        case .connecting, .disconnecting:
            // Maybe orange?
            button.contentTintColor = NSColor.systemOrange
            
        case .error:
            button.contentTintColor = NSColor.systemRed
        }

        let remote = RemoteAccessController.shared
        let engine = EngineController.shared
        let spokenStatus = "VPN \(Self.statusWord(status)); proxy engine \(engine.engineRunning ? "on" : "off"); Remote Access \(RemoteAccessPresentation.title(remote.phase))"
        button.setAccessibilityLabel("TurtleDiver")
        button.setAccessibilityValue(spokenStatus)
        button.toolTip = spokenStatus
    }

    @objc private func statusItemClicked(_ sender: NSStatusBarButton) {
        guard let event = NSApp.currentEvent else { togglePopover(); return }
        if event.type == .rightMouseUp {
            closePopover()
            contextMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
        } else {
            togglePopover()
        }
    }

    func togglePopover() {
        if popover.isShown { popover.performClose(nil) }
        else { showPopover() }
    }

    func showPopover() {
        guard !popover.isShown, let button = statusItem.button else { return }
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func closePopover() {
        if popover.isShown { popover.performClose(nil) }
    }

    private static func statusWord(_ status: VPNStatus) -> String {
        switch status {
        case .connected: "connected"
        case .disconnected: "disconnected"
        case .connecting: "connecting"
        case .disconnecting: "disconnecting"
        case .error: "error"
        }
    }
    
    private func updateMenu(status: VPNStatus) {
        let menu = NSMenu()

        // 1. Connection Status Item
        let statusTitle: String
        switch status {
        case .connected: statusTitle = "Status: Connected"
        case .disconnected: statusTitle = "Status: Disconnected"
        case .connecting: statusTitle = "Status: Connecting..."
        case .disconnecting: statusTitle = "Status: Disconnecting..."
        case .error(let message): statusTitle = "Status: Error — \(message)"
        }

        let statusMenuItem = NSMenuItem(title: statusTitle, action: #selector(openMainWindow), keyEquivalent: "")
        statusMenuItem.target = self
        menu.addItem(statusMenuItem)

        let remote = RemoteAccessController.shared
        let remoteTitle = "Remote Access: \(RemoteAccessPresentation.title(remote.phase))"
        let remoteItem = NSMenuItem(title: remoteTitle, action: #selector(openRemoteAccess), keyEquivalent: "")
        remoteItem.image = NSImage(systemSymbolName: RemoteAccessPresentation.symbol(remote.phase), accessibilityDescription: remoteTitle)
        remoteItem.target = self
        menu.addItem(remoteItem)

        menu.addItem(NSMenuItem.separator())

        // 2. VPN connect / disconnect
        switch status {
        case .connected:
            let item = NSMenuItem(title: "Disconnect VPN", action: #selector(toggleVPN), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        case .disconnected, .error:
            let item = NSMenuItem(title: "Connect VPN", action: #selector(toggleVPN), keyEquivalent: "")
            item.target = self
            menu.addItem(item)
        case .connecting, .disconnecting:
            let item = NSMenuItem(title: "VPN busy…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        menu.addItem(NSMenuItem.separator())

        // 3. Proxy engine section
        let engine = EngineController.shared
        let engineToggle = NSMenuItem(
            title: engine.engineRunning ? "Disable Proxy Engine" : "Enable Proxy Engine",
            action: #selector(toggleEngine), keyEquivalent: "")
        engineToggle.target = self
        menu.addItem(engineToggle)

        if engine.engineRunning {
            let ports = [engine.httpPort.map { "HTTP \($0)" }, engine.socks5Port.map { "SOCKS \($0)" }]
                .compactMap { $0 }.joined(separator: " · ")
            let portsItem = NSMenuItem(title: ports.isEmpty ? "Listening" : "Listening — \(ports)", action: nil, keyEquivalent: "")
            portsItem.isEnabled = false
            menu.addItem(portsItem)
        }

        // The system proxy is the switch users reach for most often, and it is
        // invisible otherwise: surface it here so it can be checked/flipped
        // without opening the Dashboard.
        let systemProxyItem = NSMenuItem(
            title: engine.systemProxyBusy ? "Applying Proxy Settings…" : "Use as System Proxy",
            action: #selector(toggleSystemProxy), keyEquivalent: "")
        systemProxyItem.target = self
        systemProxyItem.state = engine.systemProxyOn ? .on : .off
        systemProxyItem.isEnabled = engine.engineRunning && !engine.systemProxyBusy
        menu.addItem(systemProxyItem)

        menu.addItem(profileSubmenu())
        if let groupItem = selectGroupSubmenu() {
            menu.addItem(groupItem)
        }

        let testItem = NSMenuItem(title: "Test Latency Now", action: #selector(testLatency), keyEquivalent: "")
        testItem.target = self
        testItem.isEnabled = engine.engineRunning
        menu.addItem(testItem)

        menu.addItem(NSMenuItem.separator())

        // 4. Dashboard + Settings
        let dashboardItem = NSMenuItem(title: "Open TurtleDiver", action: #selector(openDashboard), keyEquivalent: "")
        dashboardItem.target = self
        menu.addItem(dashboardItem)

        let settingsItem = NSMenuItem(title: "Settings...", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let requirementsItem = NSMenuItem(title: "Check Requirements…",
                                          action: #selector(openToolSetup),
                                          keyEquivalent: "")
        requirementsItem.target = self
        menu.addItem(requirementsItem)

        // Only while there is something newer to say. The check runs after the
        // menu is first built, so this row appears when the answer arrives —
        // `setupBindings` rebuilds the menu on every change of phase.
        if let offer = UpdateModel.shared.offer {
            let updateItem = NSMenuItem(title: "Update Available — \(offer.version)…",
                                        action: #selector(openUpdates),
                                        keyEquivalent: "")
            updateItem.target = self
            menu.addItem(updateItem)
        }

        menu.addItem(NSMenuItem.separator())

        // 5. Quit
        let quitItem = NSMenuItem(title: "Quit", action: #selector(quitApp), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)

        contextMenu = menu
    }

    /// Status-bar icon: base asset with a distinct look while the engine is
    /// listening (asset catalog ships `MenuBarIcon` / `MenuBarIconEngine`;
    /// falls back to the base icon when the engine variant is missing).
    private static func currentIcon(engineOn: Bool) -> NSImage? {
        if engineOn, let engineIcon = NSImage(named: "MenuBarIconEngine") {
            return engineIcon
        }
        return NSImage(named: "MenuBarIcon")
    }

    /// Profile picker submenu; the checkmarked entry is active.
    private func profileSubmenu() -> NSMenuItem {
        let container = NSMenuItem(title: "Profile", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Profile")
        let manager = ProfileManager.shared
        let active = manager.activeProfile.name
        for name in manager.listProfileNames() {
            let item = NSMenuItem(title: name, action: #selector(switchProfile(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = name
            item.state = name == active ? .on : .off
            submenu.addItem(item)
        }
        container.submenu = submenu
        return container
    }

    /// One submenu per `select` group with the persisted choice checkmarked.
    private func selectGroupSubmenu() -> NSMenuItem? {
        let engine = EngineController.shared
        let groups = ProfileManager.shared.activeProfile.groups.filter { $0.type == .select }
        guard !groups.isEmpty else { return nil }

        let container = NSMenuItem(title: "Policy Groups", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "Policy Groups")
        for group in groups {
            let groupItem = NSMenuItem(title: group.name, action: nil, keyEquivalent: "")
            let groupMenu = NSMenu(title: group.name)
            let current = engine.engine.policyStore.selection(forGroup: group.name) ?? group.policies.first
            for member in group.policies {
                let item = NSMenuItem(title: member, action: #selector(selectPolicyMember(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = ["group": group.name, "member": member]
                item.state = member == current ? .on : .off
                groupMenu.addItem(item)
            }
            groupItem.submenu = groupMenu
            submenu.addItem(groupItem)
        }
        container.submenu = submenu
        return container
    }
    
    @objc private func openMainWindow() {
        showPopover()
    }
    
    @objc private func openSettings() {
        if let appDelegate = NSApp.delegate as? AppDelegate {
            appDelegate.showSettings()
        }
    }
    
    @objc private func quitApp() {
        // No disconnect call here. `applicationWillTerminate` owns the quit-time
        // teardown (`cleanupOnTermination`), and it is the *only* teardown that
        // runs for every way this app can be quit. Calling `disconnect()` first
        // duplicated it — and now that `disconnect()` resolves the tunnel's pid
        // asynchronously it would also start a teardown that `NSApp.terminate`
        // immediately races. `cleanupOnTermination` is synchronous, bounded, and
        // may not prompt, which is what a quit needs.
        NSApp.terminate(nil)
    }

    // MARK: Engine actions

    @objc private func toggleEngine() {
        let engine = EngineController.shared
        engine.setEngineEnabled(!engine.engineRunning)
    }

    @objc private func toggleSystemProxy() {
        let engine = EngineController.shared
        Task { await engine.setSystemProxyEnabled(!engine.systemProxyOn) }
    }

    @objc private func switchProfile(_ sender: NSMenuItem) {
        guard let name = sender.representedObject as? String else { return }
        _ = ProfileManager.shared.activateProfile(named: name)
    }

    @objc private func selectPolicyMember(_ sender: NSMenuItem) {
        guard let info = sender.representedObject as? [String: String],
              let group = info["group"], let member = info["member"] else { return }
        EngineController.shared.engine.policyStore.setSelection(member, forGroup: group)
    }

    @objc private func testLatency() {
        EngineController.shared.engine.policyStore.testAllPolicies()
    }

    @objc private func openToolSetup() {
        if let appDelegate = NSApp.delegate as? AppDelegate {
            appDelegate.showToolSetup()
        }
    }

    @objc private func openDashboard() {
        showPopover()
    }

    @objc private func openRemoteAccess() {
        (NSApp.delegate as? AppDelegate)?.openSettingsRoute(.devices)
    }

    @objc private func openUpdates() {
        if let appDelegate = NSApp.delegate as? AppDelegate {
            appDelegate.showUpdates()
        }
    }

    @objc private func toggleVPN() {
        // Derived from the status itself rather than from a case list repeated
        // here: a menu item that offers "Connect VPN" for a status the model
        // refuses to connect from is a dead control (that is what `.error` was).
        let status = VPNManager.shared.status
        if status == .connected {
            VPNManager.shared.disconnect()
        } else if status.isConnectable {
            VPNManager.shared.connect()
        }
    }
}

// MARK: - Automation session authority

/// The server's paired connection is the production `AgentTrustSession`.
///
/// Declared here rather than in `AppAutomation.swift` so the SwiftPM glue
/// target — which compiles the policy without the socket — never has to see the
/// server class. Identity is the object itself; the fingerprint is only the
/// value a person compares.
extension AppControlSession: AgentTrustSession {}
