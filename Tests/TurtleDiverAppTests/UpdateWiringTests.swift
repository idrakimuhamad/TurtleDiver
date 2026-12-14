import XCTest

/// The update check's wiring: the four places a release can surface, the one
/// place its request is allowed to run, and the promise the pane does not make.
///
/// These read the source rather than the built app because the interesting
/// properties are *absences* — that the launch check does not block the launch,
/// that the request is not on the main actor, that the pane has no download
/// button — and an absence cannot be observed from a running process.
final class UpdateWiringTests: XCTestCase {

    private let appDelegate = "VPNConnect/AppDelegate.swift"
    private let mainView = "VPNConnect/MainView.swift"
    private let settingsManager = "VPNConnect/SettingsManager.swift"
    private let settingsCatalog = "VPNConnect/Views/SettingsCatalog.swift"
    private let settingsView = "VPNConnect/SettingsView.swift"
    private let model = "VPNConnect/Views/UpdateModel.swift"
    private let pane = "VPNConnect/Views/UpdatesView.swift"

    // MARK: - Launch

    /// The check runs at launch only if the user has left it on, only after the
    /// status item exists, and never on the thread that has to paint the UI.
    func testTheLaunchCheckIsGatedAndRunsLastAndOffTheMainActor() throws {
        let code = try strippedCode(at: appDelegate)
        let launch = try body(of: "func applicationDidFinishLaunching", in: code)
        XCTAssertLessThan(launch.count, 8_000, "the slice must be the method, not the rest of the file")

        let gate = try XCTUnwrap(launch.range(of: "SettingsManager.shared.updatesCheckEnabled"),
                                 "the launch check must read the setting the user owns")
        let call = try XCTUnwrap(launch.range(of: "checkIfEnabled("),
                                 "the toggle has to reach the check")
        let task = try XCTUnwrap(launch.range(of: "Task {"),
                                 "an async check must not be awaited inline at launch")
        let statusItem = try XCTUnwrap(launch.range(of: "menuBarManager = MenuBarManager()"),
                                       "the status item must exist before the check")
        XCTAssertFalse(launch.contains("setupMainWindow"), "launch remains menu-bar first")
        XCTAssertFalse(launch.contains("makeKeyAndOrderFront"), "launch must not show a window")

        XCTAssertLessThan(task.lowerBound, call.lowerBound)
        // Last: a launch must never wait on the network, however briefly.
        XCTAssertLessThan(statusItem.lowerBound, gate.lowerBound)
        XCTAssertLessThan(statusItem.lowerBound, task.lowerBound)
    }

    /// One request, in a detached task. The transport waits on a semaphore
    /// around a socket; on the main actor that is a frozen window.
    func testTheRequestIsHandedToADetachedTask() throws {
        let code = try strippedCode(at: model)
        let check = try body(of: "public func check() async", in: code)
        XCTAssertLessThan(check.count, 4_000)

        let detached = try XCTUnwrap(check.range(of: "Task.detached"),
                                     "the request must not run on the main actor")
        let request = try XCTUnwrap(check.range(of: "checker.check(running: running)"),
                                    "the checker still makes the request")
        XCTAssertLessThan(detached.lowerBound, request.lowerBound,
                          "the request must be inside the detached task, not before it")
    }

    // MARK: - Where a release shows up

    func testThePopoverAndOverviewShowBannersOnlyWhileThereIsAnOffer() throws {
        let code = try strippedCode(at: mainView)
        let popoverConnection = try body(of: "private var connectionPane", in: code)
        XCTAssertLessThan(popoverConnection.count, 4_000, "the slice must end at Traffic's next declaration")
        let popoverCondition = try XCTUnwrap(popoverConnection.range(of: "if let offer = updates.offer"),
                                             "the Connection pane banner must be conditional")
        let popoverBanner = try XCTUnwrap(popoverConnection.range(of: "updateBanner(offer)"),
                                           "the Connection pane must host the banner")
        XCTAssertLessThan(popoverCondition.lowerBound, popoverBanner.lowerBound)
        XCTAssertEqual(code.components(separatedBy: "updateBanner(offer)").count - 1, 1,
                       "the popover banner must have no unconditional use")
        XCTAssertEqual(code.components(separatedBy: "openSettings(.updates)").count - 1, 1,
                       "the popover banner routes to Updates exactly once")

        let banner = try body(of: "private func updateBanner", in: code)
        XCTAssertLessThan(banner.count, 3_000)
        XCTAssertFalse(banner.contains("URLSession"), "the popover must not download")
        XCTAssertFalse(banner.contains("installer"), "the popover must not touch release files")

        let overviewCode = try strippedCode(at: "VPNConnect/Views/OverviewView.swift")
        let overviewBody = try body(of: "var body: some View", in: overviewCode)
        XCTAssertLessThan(overviewBody.count, 7_000, "the slice must end at the next Overview declaration")
        let overviewCondition = try XCTUnwrap(overviewBody.range(of: "if let offer = updates.offer"),
                                              "the Overview banner must be conditional")
        let overviewRoute = try XCTUnwrap(overviewBody.range(of: "openSettingsRoute(.updates)"),
                                          "the Overview banner opens the Updates pane")
        XCTAssertLessThan(overviewCondition.lowerBound, overviewRoute.lowerBound)
        XCTAssertEqual(overviewCode.components(separatedBy: "openSettingsRoute(.updates)").count - 1, 1,
                       "the Overview banner route must occur exactly once")
        XCTAssertFalse(overviewBody.contains("URLSession"), "Overview must not download")
        XCTAssertFalse(overviewBody.contains("installer"), "Overview must not touch release files")
    }

    func testTheStatusItemGainsARowOnlyWhileThereIsAnOffer() throws {
        let code = try strippedCode(at: appDelegate)
        let menu = try body(of: "private func updateMenu", in: code)
        XCTAssertLessThan(menu.count, 8_000)

        let offer = try XCTUnwrap(menu.range(of: "if let offer = UpdateModel.shared.offer"),
                                  "the update row must be added only when there is an offer")
        let row = try XCTUnwrap(menu.range(of: "#selector(openUpdates)"),
                                "the row has to lead somewhere")
        XCTAssertLessThan(offer.lowerBound, row.lowerBound)

        // The row appears when the answer arrives and goes when it stops being
        // true, which means the menu is rebuilt on every change of phase.
        let bindings = try body(of: "private func setupBindings", in: code)
        XCTAssertNotNil(bindings.range(of: "UpdateModel.shared.$phase"),
                        "the menu must be rebuilt when the phase changes")
    }

    func testTheUpdatesPaneIsReachableFromTheSidebar() throws {
        let catalog = try strippedCode(at: settingsCatalog)
        XCTAssertNotNil(catalog.range(of: "route: .updates,"),
                        "the pane needs a catalog entry to appear in the sidebar")
        XCTAssertNotNil(catalog.range(of: "group: .application,"))

        let code = try strippedCode(at: settingsView)
        XCTAssertNotNil(code.range(of: "case .updates:\n            UpdatesView()"),
                        "the sidebar must dispatch to the pane")
    }

    // MARK: - The setting

    /// On by default, and remembered. `bool(forKey:)` cannot tell "off" from
    /// "never answered", and reading an unset key as off would ship the check
    /// disabled for every install that predates it.
    func testTheSettingIsOnByDefaultAndPersists() throws {
        let code = try strippedCode(at: settingsManager)

        XCTAssertNotNil(code.range(of: "static let updatesCheckEnabled = \"updatesCheckEnabled\""),
                        "the preference needs a key")
        XCTAssertNotNil(code.range(of: "updatesCheckEnabled = defaults.object(forKey: Keys.updatesCheckEnabled) as? Bool ?? true"),
                        "an absent key must read as on")
        XCTAssertNotNil(code.range(of: "@Published var updatesCheckEnabled: Bool = true"),
                        "the default is on")
        XCTAssertNotNil(code.range(of: "defaults.set(updatesCheckEnabled, forKey: Keys.updatesCheckEnabled)"),
                        "the choice must survive a relaunch")
    }

    // MARK: - What the pane promises

    /// The pane now downloads and installs, and these are the promises that come
    /// with that: an install is offered only where the release carries something
    /// this app would verify, the pane itself still makes no request, and the row
    /// that always works is still there for a release it will not install.
    func testThePaneOnlyOffersAnInstallForAReleaseItWouldVerify() throws {
        let code = try strippedCode(at: pane)

        XCTAssertNotNil(code.range(of: "Button(\"Open Release Page\")"),
                        "the acting row that always works must stay")
        XCTAssertNotNil(code.range(of: "Button(\"Download and Install\")"))
        XCTAssertNotNil(code.range(of: "if offer.canInstall {"),
                        "the install row appears only where there is something to install")
        XCTAssertNotNil(code.range(of: "isLast: !offer.canInstall"),
                        "and a release without one leaves the release-page row as the last row")

        // The pane drives the model; it must not grow its own network or its own
        // file handling.
        XCTAssertFalse(code.contains("URLSession"), "the pane itself must not make requests")
        XCTAssertFalse(code.contains("FileDigest"), "and it must not hash anything itself")
        XCTAssertFalse(code.contains("hdiutil"), "nor mount anything itself")
    }

    /// Installing means quitting, and quitting ends the tunnel — so a connected
    /// app asks twice. This pins both halves: the first click only arms the
    /// second, and the second is the one that disconnects and installs.
    func testTheConnectedAppAsksTwiceBeforeItDisconnectsAndInstalls() throws {
        let code = try strippedCode(at: pane)

        let first = try XCTUnwrap(code.range(of: "Button(\"Disconnect and Update…\")"),
                                  "the first click has to say what is coming")
        XCTAssertNotNil(code.range(of: "confirmingDisconnect = true"),
                        "the first click only arms the second")
        let second = try XCTUnwrap(code.range(of: "Button(\"Disconnect and Install\")"),
                                   "the second click is the one that acts")
        XCTAssertLessThan(first.lowerBound, second.lowerBound)

        let start = try body(of: "private func startInstall", in: code)
        XCTAssertLessThan(start.count, 2_000)
        let disconnect = try XCTUnwrap(start.range(of: "tunnelStillUp = !(await vpn.disconnectAndWait())"),
                                       "the disconnect is awaited, and its answer decides what the model is told")
        let install = try XCTUnwrap(start.range(of: "model.install(isTunnelUp:"))
        XCTAssertLessThan(disconnect.lowerBound, install.lowerBound,
                          "the tunnel goes down before the install is asked for")

        // And the button that downloads without disconnecting is only for an app
        // that is not connected at all.
        let button = try body(of: "private var installButton", in: code)
        XCTAssertLessThan(button.count, 2_000)
        XCTAssertNotNil(button.range(of: "if isConnected && !confirmingDisconnect {"),
                        "a connected app is offered the first click, never the install")
        XCTAssertNotNil(button.range(of: "} else if isConnected {"),
                        "and only the arming click reaches it")
        XCTAssertNotNil(code.range(of: "vpn.status == .connected"),
                        "and that is read from the connection, not remembered")
    }

    /// The bare "Download and Install" exists for an app that is *not* connected,
    /// so that is the state the model has to be handed. The first version started
    /// from `true` and only replaced it when the user had asked for the disconnect
    /// first — so the one case the bare button is for was told "the tunnel is
    /// still up" and refused itself. Found live: with no openconnect running at
    /// all, the pane answered "Disconnect the VPN first".
    func testTheBareInstallReportsThePanesOwnKnowledgeOfTheTunnel() throws {
        let code = try strippedCode(at: pane)
        let start = try body(of: "private func startInstall", in: code)

        let reported = try XCTUnwrap(start.range(of: "var tunnelStillUp = isConnected"),
                                     "what the model is told starts from the connection, read at the press")
        XCTAssertFalse(start.contains("var tunnelStillUp = true"),
                       "a default of `true` refuses the disconnected case the bare button is for")
        let disconnect = try XCTUnwrap(start.range(of: "tunnelStillUp = !(await vpn.disconnectAndWait())"),
                                       "and a requested teardown still decides it")
        XCTAssertLessThan(reported.lowerBound, disconnect.lowerBound)
        XCTAssertNotNil(start.range(of: "await model.install(isTunnelUp: tunnelStillUp)"),
                        "the model is told the resolved state, never the request")
    }

    /// The refusal has to happen before anything is downloaded, and the work
    /// itself has to run off the main actor — a download is minutes of a blocked
    /// window if it runs on the thread that paints it.
    func testTheInstallIsRefusedBeforeItDownloadsAndRunsOffTheMainActor() throws {
        let code = try strippedCode(at: model)
        let install = try body(of: "public func install(isTunnelUp: Bool) async", in: code)
        XCTAssertLessThan(install.count, 5_000, "the slice must be the method, not the rest of the file")

        let refusal = try XCTUnwrap(install.range(of: "guard !isTunnelUp else {"),
                                    "a connected app must refuse")
        let download = try XCTUnwrap(install.range(of: "downloader.fetch(offer)"),
                                     "the download is the thing being ordered")
        XCTAssertLessThan(refusal.lowerBound, download.lowerBound,
                          "the refusal must come first: a refused install downloads nothing")

        let firstDetached = try XCTUnwrap(install.range(of: "Task.detached"))
        XCTAssertLessThan(firstDetached.lowerBound, download.lowerBound,
                          "the download must not run on the main actor")
        let installerCall = try XCTUnwrap(install.range(of: "installer.install(downloaded, running: running)"))
        let lastDetached = try XCTUnwrap(install.range(of: "Task.detached", options: .backwards))
        XCTAssertLessThan(lastDetached.lowerBound, installerCall.lowerBound,
                          "and neither must the install")
    }

    /// Restarting into the new build goes through the ordinary quit, so the
    /// teardown the app already guarantees — proxy, engine, tunnel — is the one
    /// that runs. A second, faster quit path is how an update leaves a system
    /// proxy pointing at a dead engine.
    func testTheRelaunchUsesTheOrdinaryQuitAndArrangesItFirst() throws {
        let code = try strippedCode(at: appDelegate)
        let relaunch = try body(of: "func relaunchAfterUpdate", in: code)
        XCTAssertLessThan(relaunch.count, 2_000)

        let waiter = try XCTUnwrap(relaunch.range(of: "UpdateRelaunch().relaunch("))
        let quit = try XCTUnwrap(relaunch.range(of: "NSApp.terminate(nil)"))
        XCTAssertLessThan(waiter.lowerBound, quit.lowerBound,
                          "nothing may quit before something is arranged to reopen it")
        // One quit path, and it is the one that already tears things down.
        XCTAssertFalse(relaunch.contains("cleanupOnTermination"),
                       "the teardown belongs to the quit, not to the update")
        XCTAssertFalse(relaunch.contains("shutdown()"))

        XCTAssertNotNil(code.range(of: "NSApp.delegate as? AppDelegate") , "the pane reaches the delegate through AppKit")
    }

    /// The age line is redrawn on a clock, and it is drawn from *that* clock's
    /// date. A `TimelineView` whose closure ignored `context.date` would tick
    /// happily and re-draw the same frozen wording, which is the bug this pins:
    /// the pane said "Checked just now" while the check was eight minutes old.
    func testTheAgeLineIsRedrawnOnAClockRatherThanFrozenWhenDrawn() throws {
        let code = try strippedCode(at: pane)

        let clock = try XCTUnwrap(code.range(of: "TimelineView(.periodic(from: .now, by: 30))"),
                                  "the age line has to be redrawn on a clock")
        let drawn = try XCTUnwrap(code.range(of: "caption: model.checkedText(at: context.date)"),
                                  "the redraw must speak about the new date, not the one it was created with")
        XCTAssertLessThan(clock.lowerBound, drawn.lowerBound,
                          "the date must come from the clock that redraws the row")
        XCTAssertFalse(code.contains("caption: model.checkedText,"),
                       "no row may read the age from the frozen clock while the pane is open")
    }

    /// Both the check, its failures and an install are the connection log's
    /// business, and the connection log carries request lines — so neither file
    /// may write to it, or a version number ends up beside a tunnel's diagnostics.
    func testTheUpdatePathNeverWritesToTheConnectionLog() throws {
        for path in [model, pane] {
            let code = try strippedCode(at: path)
            for forbidden in ["vpn.log", "debugOutput", "StartupLog", "VpnConnectionLogger", "logSend"] {
                XCTAssertFalse(code.contains(forbidden),
                               "\(path) must not write to \(forbidden)")
            }
        }
    }

    // MARK: Helpers

    /// The text of one declaration, from its declaration to the next one at the
    /// same indentation — the nearest, not the first pattern that matches.
    private func body(of declaration: String, in code: String) throws -> Substring {
        let start = try XCTUnwrap(code.range(of: declaration), "\(declaration) not found")
        let rest = code[start.upperBound...]
        let anchors = ["\n    func ", "\n    private func ", "\n    static func ",
                       "\n    public func ", "\n    var ", "\n    private var ",
                       "\n    @objc func ", "\n    @ViewBuilder"]
        let ends = anchors.compactMap { rest.range(of: $0)?.lowerBound }
        guard let end = ends.min() else { return rest }
        return rest[..<end]
    }

    private func strippedCode(at path: String) throws -> String {
        let text = try String(contentsOf: repoRoot.appendingPathComponent(path), encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
    }
}
