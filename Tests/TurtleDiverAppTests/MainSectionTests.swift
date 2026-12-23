import Foundation
import XCTest
@testable import TurtleDiverAppGlue

final class MainSectionTests: XCTestCase {
    func testStoredValueFallsBackToOverview() {
        XCTAssertEqual(MainSection.route(forStoredValue: "not-a-section"), .overview)
        XCTAssertEqual(MainSection.route(forStoredValue: "devices"), .devices)
    }

    func testNavigationOrder() {
        XCTAssertEqual(MainSection.allCases, [.overview, .traffic, .routes, .profiles, .devices, .history, .logs])
    }

    func testShortcutsFollowNavigationOrder() {
        XCTAssertEqual(MainSection.allCases.map(\.shortcut), ["1", "2", "3", "4", "5", "6", "7"])
    }
}

final class MenuBarFirstWiringTests: XCTestCase {
    func testLaunchIsSilentUntilStatusItemInteraction() throws {
        let code = try source("VPNConnect/AppDelegate.swift")
        let launch = try declaration("func applicationDidFinishLaunching", in: code)
        XCTAssertLessThan(launch.count, 8_000)
        XCTAssertTrue(launch.contains("menuBarManager = MenuBarManager()"))
        XCTAssertFalse(launch.contains("setupMainWindow"))
        XCTAssertFalse(launch.contains("makeKeyAndOrderFront"))
        XCTAssertFalse(launch.contains("NSApp.activate"))
        XCTAssertTrue(launch.contains("NSApp.setActivationPolicy(.accessory)"))
        XCTAssertFalse(code.contains("private func setupMainWindow"))
        XCTAssertFalse(code.contains("func resizeWindowForContent"))
        XCTAssertFalse(code.contains("window = NSWindow("), "launch has no dashboard window")
    }

    func testStatusItemUsesAnchoredTransientPopoverAndContextMenu() throws {
        let appDelegate = try source("VPNConnect/AppDelegate.swift")
        let info = try source("VPNConnect/Info.plist")
        XCTAssertTrue(info.contains("<key>LSUIElement</key>\n\t<true/>"))
        XCTAssertTrue(appDelegate.contains("popover.behavior = .transient"))
        XCTAssertTrue(appDelegate.contains("button.sendAction(on: [.leftMouseUp, .rightMouseUp])"))
        XCTAssertTrue(appDelegate.contains("popover.show(relativeTo: button.bounds, of: button"))
        XCTAssertTrue(appDelegate.contains("contextMenu.popUp(positioning: nil"))
        XCTAssertFalse(appDelegate.contains("statusItem.menu = menu"), "the primary click is not an NSMenu")
        XCTAssertTrue(appDelegate.contains("NSImage(named: \"MenuBarIcon\")"), "keep the shipped template asset")
        XCTAssertTrue(appDelegate.contains("NSImage(named: \"MenuBarIconConnected\")"))
        XCTAssertFalse(appDelegate.contains("contentTintColor = NSColor"), "template icons keep the system adaptive menu bar tint")
        XCTAssertTrue(appDelegate.contains("button.contentTintColor = nil"))
        XCTAssertTrue(appDelegate.contains("NSApp.activate(ignoringOtherApps: true)"))
        XCTAssertTrue(appDelegate.contains("addGlobalMonitorForEvents"))
        XCTAssertTrue(appDelegate.contains("removeMonitor"))
        XCTAssertTrue(appDelegate.contains("func popoverDidClose"))
        let connectedAsset = try source("VPNConnect/Assets.xcassets/MenuBarIconConnected.imageset/Contents.json")
        XCTAssertTrue(connectedAsset.contains("\"template-rendering-intent\" : \"template\""))
        XCTAssertTrue(appDelegate.contains("button.setAccessibilityValue(spokenStatus)"))
        XCTAssertTrue(appDelegate.contains("button.toolTip = spokenStatus"))
        for action in ["toggleVPN", "toggleEngine", "toggleSystemProxy", "switchProfile", "selectPolicyMember",
                       "testLatency", "openToolSetup", "openUpdates", "openRemoteAccess", "openDashboard",
                       "openSettings", "openMainWindow", "quitApp"] {
            XCTAssertTrue(appDelegate.contains("#selector(\(action)"), "missing contextual action \(action)")
        }
        XCTAssertTrue(appDelegate.contains("NSApp.mainMenu = mainMenu"), "the standard Settings shortcut remains installed")
        XCTAssertTrue(appDelegate.contains("keyEquivalent: \",\""), "⌘, remains the Settings shortcut")
        XCTAssertTrue(appDelegate.contains("item.keyEquivalentModifierMask = .command"), "View shortcuts remain NSMenu bindings")
    }

    func testStatusActivityWiringRespectsMotionAndUserWaits() throws {
        let design = try source("VPNConnect/Views/MainDesign.swift")
        let label = try declaration("struct MainStatusLabel: View", in: design)
        XCTAssertTrue(label.contains("accessibilityReduceMotion"))
        XCTAssertTrue(label.contains("if isWorking && !reduceMotion"))
        XCTAssertTrue(label.contains("ProgressView()"))
        XCTAssertTrue(label.contains("Image(systemName: symbol)"))
        XCTAssertTrue(label.contains(".accessibilityValue(title)"))

        let phases = try declaration("static func isWorking(_ phase: RemoteAccessPhase)", in: design)
        XCTAssertTrue(phases.contains("phase == .starting || phase == .syncing\n    }"))
        for path in ["VPNConnect/MainView.swift", "VPNConnect/Views/OverviewView.swift", "VPNConnect/Views/DevicesView.swift"] {
            let view = try source(path)
            XCTAssertTrue(view.contains("isWorking: RemoteAccessPresentation.isWorking(remote.phase)"), path)
            if !path.hasSuffix("DevicesView.swift") {
                XCTAssertTrue(view.contains("isWorking: vpn.status == .connecting || vpn.status == .disconnecting"), path)
            }
        }
    }

    func testPolicyFeedbackUsesTheBatchCallbackAndRejectsStaleResults() throws {
        let policies = try source("VPNConnect/Views/PolicyViews.swift")
        let overview = try source("VPNConnect/Views/OverviewView.swift")
        XCTAssertTrue(policies.contains("PolicyTestAllButton()"))
        XCTAssertTrue(overview.contains("PolicyTestAllButton()"))
        let run = try declaration("func run()", in: policies)
        XCTAssertTrue(run.contains("guard !isRunning"))
        XCTAssertTrue(run.contains("guard !profile.proxies.isEmpty"))
        let callback = try XCTUnwrap(run.range(of: "store.testAllPolicies {"))
        let finish = try XCTUnwrap(run.range(of: "self.message = \"Tests finished\""))
        XCTAssertLessThan(callback.lowerBound, finish.lowerBound)
        let completion = run[callback.lowerBound...]
        XCTAssertTrue(completion.contains("Task { @MainActor"))
        XCTAssertTrue(completion.contains("guard self.runID == id"))
        XCTAssertTrue(completion.contains("current.proxies == profile.proxies"))
        XCTAssertTrue(policies.contains(".disabled(feedback.isRunning)"))
    }

    func testCopyFeedbackUsesPasteboardResultWithoutCopyingLiveDataInTests() throws {
        let design = try source("VPNConnect/Views/MainDesign.swift")
        let copy = try declaration("private func copy()", in: design)
        XCTAssertTrue(copy.contains("setString(value, forType: .string) ? \"Copied\" : \"Copy failed\""))
        XCTAssertTrue(copy.contains("resetTask?.cancel()"))
        XCTAssertTrue(copy.contains("guard !Task.isCancelled"))
        for path in ["Views/RequestsCard.swift", "Views/OverviewView.swift", "Views/DevicesView.swift", "SettingsView.swift"] {
            let view = try source("VPNConnect/\(path)")
            XCTAssertTrue(view.contains("CopyFeedbackButton("), path)
            XCTAssertFalse(view.contains("NSPasteboard.general"), path)
        }
    }

    func testSettingsFeedbackTracksOperationState() throws {
        let devices = try source("VPNConnect/Views/DevicesView.swift")
        XCTAssertTrue(devices.contains("remote.phase == .starting && signInPreparing"))
        XCTAssertTrue(devices.contains("if phase != .starting { signInPreparing = false }"))
        let overview = try source("VPNConnect/Views/OverviewView.swift")
        XCTAssertTrue(overview.contains(".accessibilityValue(engine.systemProxyBusy ? \"Applying\""))
        let advanced = try source("VPNConnect/Views/AdvancedView.swift")
        XCTAssertTrue(advanced.contains(".disabled(settings.isResetting)"))
        let reset = try XCTUnwrap(advanced.range(of: "await SettingsManager.shared.resetAllSettings()"))
        XCTAssertTrue(advanced[reset.upperBound...].contains("didReset = true"))
        let settings = try source("VPNConnect/SettingsView.swift")
        let save = try declaration("private func save()", in: settings)
        let applied = try XCTUnwrap(save.range(of: "loaded = draft"))
        XCTAssertTrue(save[applied.upperBound...].contains("saveFeedback = true"))
    }

    func testPopoverTabSwitchIsAnimatedAndRespectsReducedMotion() throws {
        let popover = try source("VPNConnect/MainView.swift")
        XCTAssertTrue(popover.contains("Button { select(pane) }"), "tabs go through the animated selection")
        XCTAssertFalse(popover.contains("Button { selectedPane = pane }"),
                       "no direct pane mutation outside the animated path")
        let select = try declaration("private func select(_ pane: PopoverPane)", in: popover)
        XCTAssertTrue(select.contains("if reduceMotion {\n            selectedPane = pane\n        } else {"),
                      "reduced motion swaps panes with no animation")
        XCTAssertTrue(select.contains("withAnimation(.snappy(duration: 0.22)) { selectedPane = pane }"))
        XCTAssertTrue(popover.contains("matchedGeometryEffect(id: \"pane-tab-indicator\", in: tabIndicator)"),
                      "the selected capsule slides between tabs instead of popping")
        XCTAssertTrue(popover.contains(".id(selectedPane)"))
        XCTAssertTrue(popover.contains(".transition(paneTransition)"),
                      "pane content animates through the shared transition")
        let transition = try declaration("private var paneTransition: AnyTransition", in: popover)
        XCTAssertTrue(transition.contains("AnyTransition.opacity"),
                      "pane content settles in with a crossfade under reduced motion")
        XCTAssertTrue(transition.contains("AnyTransition.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity)"))
        XCTAssertTrue(popover.contains(".transition(.opacity)"), "the pane title row fades with the swap")
        XCTAssertTrue(popover.contains("@Environment(\\.accessibilityReduceMotion)"))
    }


    func testPopoverControlsAndFullSettingsShareWorkspaceActions() throws {
        let popover = try source("VPNConnect/MainView.swift")
        XCTAssertTrue(popover.contains("VPNConnectionAction.title(for: vpn.status)"))
        XCTAssertTrue(popover.contains("action: VPNConnectionAction.perform"))
        XCTAssertTrue(popover.contains("Image(nsImage: NSImage(named: \"MenuBarIcon\")"))
        XCTAssertTrue(popover.contains(".renderingMode(.template)"))
        XCTAssertTrue(popover.contains("PopoverPane.allCases"))
        XCTAssertTrue(popover.contains("Text(selectedPane.title.uppercased())"))
        XCTAssertTrue(popover.contains("accessibilityLabel(pane.title)"))
        XCTAssertTrue(popover.contains("accessibilityAddTraits(selected ? .isSelected : [])"))
        XCTAssertTrue(popover.contains("ScrollView"))
        XCTAssertTrue(popover.contains("HStack(spacing: 12)"), "the footer keeps both actions side by side")
        XCTAssertTrue(popover.contains(".frame(width: 380, height: 480"))
        XCTAssertTrue(popover.contains(".background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())"))
        let footerStart = try XCTUnwrap(popover.range(of: "HStack(spacing: 12)"))
        let footerRest = popover[footerStart.lowerBound...]
        let footerEnd = try XCTUnwrap(footerRest.range(of: ".padding(.horizontal, 16).padding(.vertical, 12)"))
        let footer = footerRest[..<footerEnd.lowerBound]
        XCTAssertEqual(footer.components(separatedBy: ".frame(maxWidth: .infinity, minHeight: 32)").count - 1, 2,
                       "Settings and Quit get equal footer widths")
        XCTAssertTrue(popover.contains("profilePicker"))
        XCTAssertTrue(popover.contains("vpn.durationString"))
        for pane in ["connectionPane", "trafficPane", "routingPane", "devicesPane", "logsPane"] {
            XCTAssertTrue(popover.contains(pane), "missing compact pane: \(pane)")
        }
        XCTAssertTrue(popover.contains("openSettings(nil)"))
        XCTAssertTrue(popover.contains("Button(action: quit)"))

        let settings = try source("VPNConnect/SettingsView.swift")
        for section in [".overview", ".traffic", ".routes", ".profiles", ".devices", ".history", ".logs"] {
            XCTAssertTrue(settings.contains("case \(section)"), "missing workspace route \(section)")
        }
        for editor in ["RoutingView()", "RulesEditorView()", "RuleSetsView()", "PoliciesView()"] {
            XCTAssertTrue(settings.contains(editor), "missing Routes subroute \(editor)")
        }
        XCTAssertTrue(settings.contains("OverviewView(setEngineEnabled: EngineController.shared.setEngineEnabled)"))
        XCTAssertTrue(settings.contains("SettingsCatalog.canonicalRoute(route)"))
        XCTAssertTrue(settings.contains("SettingsCatalog.routeEditor(for: route)"))
        XCTAssertTrue(settings.contains("navigation.navigate(to: newValue, routeEditor: newValue)"))
        XCTAssertTrue(settings.contains("navigation.history.canGoBack"))
        XCTAssertTrue(settings.contains("navigation.history.canGoForward"))
        XCTAssertTrue(settings.contains("navigation.goBack()"))
        XCTAssertTrue(settings.contains("navigation.goForward()"))

        let appDelegate = try source("VPNConnect/AppDelegate.swift")
        XCTAssertTrue(appDelegate.contains("menuBarManager.closePopover()"))
        XCTAssertTrue(appDelegate.contains("settingsWindowController = SettingsWindowController()"))
        XCTAssertTrue(appDelegate.contains("SettingsCatalog.route(for: section)"))
        let routeOpen = try declaration("func openSettingsRoute", in: appDelegate)
        XCTAssertTrue(routeOpen.contains("menuBarManager.closePopover()"))
        XCTAssertTrue(routeOpen.contains("settingsWindowController?.showWindow(nil)"))
        XCTAssertTrue(appDelegate.contains("func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {\n        return false\n    }"))
        let windowController = try source("VPNConnect/SettingsWindowController.swift")
        XCTAssertTrue(windowController.contains("windowWillClose"))
        XCTAssertTrue(windowController.contains("navigation.navigate(to: route)"))
        XCTAssertFalse(windowController.contains("contentViewController = NSHostingController"),
                       "deep links must not recreate the Settings root and erase history")
        XCTAssertEqual(windowController.components(separatedBy: "NSWindow(contentViewController: hostingController)").count - 1,
                       1, "only the Settings controller creates a full window")
    }

    private func declaration(_ marker: String, in text: String) throws -> Substring {
        let start = try XCTUnwrap(text.range(of: marker), "missing declaration: \(marker)")
        let rest = text[start.upperBound...]
        if let next = rest.range(of: "\n    private func ") { return rest[..<next.lowerBound] }
        return rest
    }

    private func source(_ path: String) throws -> String {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent(path)
        let text = try String(contentsOf: url, encoding: .utf8)
        return text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }
}
