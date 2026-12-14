import XCTest
import Foundation
@testable import TurtleDiverAppGlue

/// The main window is one window in two states: compact controls by default and
/// the full dashboard when expanded. `AppDelegate` sizes the frame from these
/// values, so the maths is pinned here rather than left to magic numbers.
final class MainWindowLayoutTests: XCTestCase {

    func testCompactIsTheNarrowSingleColumnWindow() {
        let size = MainWindowLayout.targetSize(expanded: false)
        XCTAssertEqual(size.width, MainWindowLayout.compactWidth)
        XCTAssertEqual(size.height, MainWindowLayout.compactHeight)
        XCTAssertEqual(size.width, 380)
    }

    func testExpandedIsWiderAndTallerThanCompact() {
        let compact = MainWindowLayout.targetSize(expanded: false)
        let expanded = MainWindowLayout.targetSize(expanded: true)
        XCTAssertGreaterThan(expanded.width, compact.width)
        XCTAssertGreaterThan(expanded.height, compact.height)
        XCTAssertEqual(expanded.width, MainWindowLayout.expandedWidth)
        XCTAssertEqual(expanded.height, MainWindowLayout.expandedHeight)
    }

    func testFullWindowMinimumFitsSidebarAndDetail() {
        XCTAssertGreaterThan(MainWindowLayout.expandedMinimumWidth, MainWindowLayout.compactWidth)
        XCTAssertLessThanOrEqual(MainWindowLayout.expandedMinimumWidth, MainWindowLayout.expandedWidth)
        XCTAssertGreaterThan(MainWindowLayout.expandedMinimumHeight, MainWindowLayout.compactHeight)
        XCTAssertLessThanOrEqual(MainWindowLayout.expandedMinimumHeight, MainWindowLayout.expandedHeight)
    }

    func testLargeScreenLeavesTheTargetSizeAlone() {
        let expanded = MainWindowLayout.targetSize(expanded: true, screen: CGSize(width: 2560, height: 1440))
        XCTAssertEqual(expanded, CGSize(width: MainWindowLayout.expandedWidth, height: MainWindowLayout.expandedHeight))
        let compact = MainWindowLayout.targetSize(expanded: false, screen: CGSize(width: 2560, height: 1440))
        XCTAssertEqual(compact, CGSize(width: MainWindowLayout.compactWidth, height: MainWindowLayout.compactHeight))
    }

    func testSmallScreenClampsTheExpandedWindow() {
        // 1024×768 display: width still fits, height loses the vertical margin.
        let size = MainWindowLayout.targetSize(expanded: true, screen: CGSize(width: 1024, height: 768))
        XCTAssertEqual(size.width, 940)
        XCTAssertEqual(size.height, 768 - MainWindowLayout.minimumScreenMargin.height)
    }

    func testTinyScreenNeverGoesBelowTheCompactFloor() {
        let size = MainWindowLayout.targetSize(expanded: true, screen: CGSize(width: 700, height: 500))
        XCTAssertEqual(size.width, 700 - MainWindowLayout.minimumScreenMargin.width)
        XCTAssertEqual(size.height, MainWindowLayout.compactHeight, "the compact height is the floor — the dashboard scrolls")
        XCTAssertGreaterThanOrEqual(size.width, MainWindowLayout.compactWidth)
    }

    func testUnknownOrDegenerateScreenSizeIsIgnored() {
        for screen in [CGSize?.none, CGSize(width: 0, height: 900), CGSize(width: 1440, height: 0)] {
            let size = MainWindowLayout.targetSize(expanded: true, screen: screen)
            XCTAssertEqual(size.width, MainWindowLayout.expandedWidth)
            XCTAssertEqual(size.height, MainWindowLayout.expandedHeight)
        }
    }

    /// The expansion state is a real preference: `AppDelegate` sizes the next
    /// window from it. A disposable suite stands in for the user's plist, so
    /// running the tests never reads or writes `UserDefaults.standard`.
    func testExpansionStateIsPersistedForTheNextLaunch() {
        let suiteName = "turtlediver.window.layout.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsManager(preferences: .suite(suiteName), secrets: InMemorySecrets())
        XCTAssertFalse(settings.dashboardExpanded, "a fresh suite starts compact")

        settings.dashboardExpanded = true
        XCTAssertTrue(defaults.bool(forKey: "mainWindowDashboardExpanded"))

        // The next launch reads the same suite back.
        let relaunched = SettingsManager(preferences: .suite(suiteName), secrets: InMemorySecrets())
        XCTAssertTrue(relaunched.dashboardExpanded,
                      "the expanded window must reopen expanded")

        settings.dashboardExpanded = false
        XCTAssertFalse(defaults.bool(forKey: "mainWindowDashboardExpanded"))
    }
}
