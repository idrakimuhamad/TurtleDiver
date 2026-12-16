import Foundation
import CoreGraphics

// MARK: - Route

/// A pane in the Settings window.
///
/// The raw value is what gets persisted (`SettingsManager.settingsPane`), so
/// renaming a case silently migrates users back to the default pane — which is
/// exactly what `SettingsCatalog.route(forStoredValue:)` is there to absorb.
public enum SettingsRoute: String, Hashable, CaseIterable, Identifiable, Sendable {
    case overview
    case traffic
    case routes
    case devices
    case logs
    case vpn
    case profiles
    case dashboard
    case policies
    case rules
    case routing
    case ruleSets
    case history
    case appearance
    case setup
    case updates
    case advanced
    case automation

    public var id: String { rawValue }
}

/// A Settings destination, including the selected editor within Routes.
public struct SettingsNavigationLocation: Equatable, Sendable {
    public let section: SettingsRoute
    public let routeEditor: SettingsRoute?

    public init(route: SettingsRoute, routeEditor: SettingsRoute? = nil) {
        let section = SettingsCatalog.canonicalRoute(route)
        self.section = section
        if section == .routes {
            let requested = SettingsCatalog.routeEditor(for: route) ?? routeEditor
            if let requested, let editor = SettingsCatalog.routeEditor(for: requested) {
                self.routeEditor = editor
            } else {
                self.routeEditor = .routing
            }
        } else {
            self.routeEditor = nil
        }
    }

    public var persistedRoute: SettingsRoute {
        section == .routes ? routeEditor ?? .routing : section
    }
}

/// In-memory back/forward history. Revisiting the current destination is a no-op;
/// navigating after Back discards the forward branch.
public struct SettingsNavigationHistory: Equatable, Sendable {
    public private(set) var locations: [SettingsNavigationLocation]
    public private(set) var currentIndex: Int

    public init(initialRoute: SettingsRoute, initialRouteEditor: SettingsRoute? = nil) {
        locations = [SettingsNavigationLocation(route: initialRoute, routeEditor: initialRouteEditor)]
        currentIndex = 0
    }

    public var current: SettingsNavigationLocation { locations[currentIndex] }
    public var canGoBack: Bool { currentIndex > 0 }
    public var canGoForward: Bool { currentIndex + 1 < locations.count }

    public mutating func navigate(to route: SettingsRoute, routeEditor: SettingsRoute? = nil) {
        let destination = SettingsNavigationLocation(route: route, routeEditor: routeEditor)
        guard destination != current else { return }
        if canGoForward { locations = Array(locations.prefix(currentIndex + 1)) }
        locations.append(destination)
        currentIndex = locations.count - 1
    }

    @discardableResult
    public mutating func goBack() -> SettingsNavigationLocation? {
        guard canGoBack else { return nil }
        currentIndex -= 1
        return current
    }

    @discardableResult
    public mutating func goForward() -> SettingsNavigationLocation? {
        guard canGoForward else { return nil }
        currentIndex += 1
        return current
    }
}

/// Sidebar grouping. Order of `allCases` is the order in the sidebar.
public enum SettingsGroup: String, Hashable, CaseIterable, Identifiable, Sendable {
    case workspace
    case connection
    case engine
    case monitoring
    case application

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .workspace: return "TurtleDiver"
        case .connection: return "Connection"
        case .engine: return "Proxy Engine"
        case .monitoring: return "Monitoring"
        case .application: return "Application"
        }
    }
}

/// Semantic colour for a sidebar icon chip. Kept as data (rather than a
/// `Color`) so the catalog stays Foundation-only and testable; the view layer
/// maps it in `SettingsTint.color`.
public enum SettingsTint: String, Hashable, Sendable {
    case blue, green, orange, purple, teal, indigo, gray, red
}

/// Everything the sidebar and the pane header need to know about a pane.
public struct SettingsItem: Identifiable, Equatable, Sendable {
    public let route: SettingsRoute
    public let title: String
    /// One-line description, shown under the pane title. Also searched.
    public let subtitle: String
    public let symbol: String
    public let tint: SettingsTint
    public let group: SettingsGroup
    /// Extra words a user might type into the sidebar search.
    public let keywords: [String]

    public var id: SettingsRoute { route }
}

/// The single source of truth for Settings navigation: sidebar order, titles,
/// icons and search keywords.
public enum SettingsCatalog {

    /// Where Settings opens when nothing else is remembered.
    public static let defaultRoute: SettingsRoute = .overview

    /// Sections shown in the single searchable Settings window. Legacy route
    /// cases stay decodable but do not create duplicate sidebar editors.
    public static let sidebarRoutes: [SettingsRoute] = [
        .overview, .traffic, .routes, .profiles, .devices, .history, .logs,
        .vpn, .appearance, .setup, .updates, .advanced, .automation
    ]

    public static let items: [SettingsItem] = [
        SettingsItem(route: .overview, title: "Overview", subtitle: "Connection, traffic and routes at a glance",
                     symbol: "rectangle.grid.2x2", tint: .teal, group: .workspace,
                     keywords: ["connection", "status", "summary", "home"]),
        SettingsItem(route: .traffic, title: "Traffic", subtitle: "Live requests, engine metrics and policy health",
                     symbol: "arrow.left.arrow.right", tint: .blue, group: .workspace,
                     keywords: ["requests", "bytes", "latency", "health", "proxy", "log"]),
        SettingsItem(route: .routes, title: "Routes", subtitle: "Routing, rules, rule sets and policy groups",
                     symbol: "point.topleft.down.to.point.bottomright.curvepath", tint: .green, group: .workspace,
                     keywords: ["routing", "rules", "rule sets", "policies", "upstream", "url-test", "split"]),
        SettingsItem(route: .profiles, title: "Profiles", subtitle: "Named connection configurations",
                     symbol: "square.stack.3d.up.fill", tint: .indigo, group: .workspace,
                     keywords: ["profile", "conf", "import", "export", "duplicate", "rename", "activate"]),
        SettingsItem(route: .devices, title: "Devices", subtitle: "Remote Access, Wi-Fi sharing and exit node",
                     symbol: "iphone.and.arrow.forward", tint: .teal, group: .workspace,
                     keywords: ["remote access", "tailscale", "share", "phone", "exit node", "router"]),
        SettingsItem(route: .history, title: "History", subtitle: "Past connection attempts and their logs",
                     symbol: "clock.arrow.circlepath", tint: .gray, group: .workspace,
                     keywords: ["attempts", "connect", "duration", "log", "clear", "past"]),
        SettingsItem(route: .logs, title: "Logs", subtitle: "Live connection output",
                     symbol: "text.alignleft", tint: .purple, group: .workspace,
                     keywords: ["debug", "console", "output", "connection log"]),
        SettingsItem(
            route: .vpn,
            title: "VPN",
            subtitle: "Credentials, software token and split tunneling for the active profile",
            symbol: "lock.shield.fill",
            tint: .blue,
            group: .connection,
            keywords: ["password", "passcode", "2fa", "token", "stoken", "sudo", "admin",
                       "tunneling", "split", "vpn-slice", "slice", "host", "username", "login",
                       "unattended", "askpass", "prepare", "elevation", "touch id"]
        ),
        SettingsItem(
            route: .appearance,
            title: "Appearance",
            subtitle: "Follow the system, or pin a light or dark look",
            symbol: "circle.lefthalf.filled",
            tint: .blue,
            group: .application,
            keywords: ["theme", "dark", "light", "system", "colors", "appearance"]
        ),
        SettingsItem(
            route: .setup,
            title: "Setup",
            subtitle: "The command-line tools the app drives, and installing them",
            symbol: "wrench.and.screwdriver.fill",
            tint: .green,
            group: .application,
            keywords: ["homebrew", "brew", "openconnect", "stoken", "vpn-slice", "tools",
                       "install", "missing", "path", "dependencies", "requirements"]
        ),
        SettingsItem(
            route: .updates,
            title: "Updates",
            subtitle: "Check for a newer release of the app itself",
            symbol: "arrow.down.circle.fill",
            tint: .indigo,
            group: .application,
            keywords: ["update", "upgrade", "release", "version", "newer", "github",
                       "check", "download"]
        ),
        SettingsItem(
            route: .advanced,
            title: "Advanced",
            subtitle: "Engine ports, log files, storage and reset",
            symbol: "gearshape.2.fill",
            tint: .red,
            group: .application,
            keywords: ["ports", "listener", "log", "path", "storage", "reset", "keychain",
                        "diagnostics", "version"]
        ),
        SettingsItem(
            route: .automation,
            title: "Automation",
            subtitle: "Allow local tools to request one-time actions",
            symbol: "command.square.fill",
            tint: .orange,
            group: .application,
            keywords: ["automation", "cli", "local", "read", "control", "permission"]
        ),
    ]

    public static var sidebarItems: [SettingsItem] {
        items.filter { sidebarRoutes.contains($0.route) }
    }

    /// The item for a route. Every route has one (pinned by a test), so the
    /// fallback is only here to keep the function total.
    public static func item(for route: SettingsRoute) -> SettingsItem {
        let route = canonicalRoute(route)
        return items.first { $0.route == route } ?? items[0]
    }

    public static func items(in group: SettingsGroup) -> [SettingsItem] {
        sidebarItems.filter { $0.group == group }
    }

    /// Groups in sidebar order, skipping any that have no items.
    public static var groups: [SettingsGroup] {
        SettingsGroup.allCases.filter { !items(in: $0).isEmpty }
    }

    /// Turns a persisted raw value back into a route, tolerating anything a
    /// previous build (or a hand-edited plist) might have left behind.
    public static func route(forStoredValue value: String?) -> SettingsRoute {
        guard let value, let route = SettingsRoute(rawValue: value) else { return defaultRoute }
        return route
    }

    /// Old deep links converge on the shared tool workspace rather than opening
    /// a second copy of an editor.
    public static func canonicalRoute(_ route: SettingsRoute) -> SettingsRoute {
        switch route {
        case .dashboard: return .traffic
        case .policies, .rules, .routing, .ruleSets: return .routes
        default: return route
        }
    }

    static func route(for section: MainSection) -> SettingsRoute {
        switch section {
        case .overview: return .overview
        case .traffic: return .traffic
        case .routes: return .routes
        case .profiles: return .profiles
        case .devices: return .devices
        case .history: return .history
        case .logs: return .logs
        }
    }

    /// Preserves the destination within Routes for legacy editor links.
    public static func routeEditor(for route: SettingsRoute) -> SettingsRoute? {
        switch route {
        case .policies, .rules, .routing, .ruleSets: return route
        default: return nil
        }
    }

    /// Sidebar search: matches the title, the subtitle and the keywords,
    /// case- and diacritic-insensitively. An empty or whitespace-only query
    /// returns everything (i.e. "not searching").
    public static func filter(_ query: String) -> [SettingsItem] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return sidebarItems }
        return sidebarItems.filter { item in
            ([item.title, item.subtitle] + item.keywords).contains {
                $0.range(of: needle, options: [.caseInsensitive, .diacriticInsensitive]) != nil
            }
        }
    }
}

// MARK: - Sidebar geometry

/// How wide the sidebar is, and why.
///
/// The search field is the widest fixed thing in the sidebar and it is not
/// compressible: its placeholder needs a fixed amount of room, so it — not the
/// longest pane name — decides the minimum. 144 pt (the width this window used
/// to open at) clipped the placeholder to "Search setting:"; 172 pt is where it
/// reads as evenly spaced.
///
/// Two things had to be true for `navigationSplitViewColumnWidth` to be
/// honoured at all: it has to be the *outermost* modifier on the sidebar
/// (`searchable(placement: .sidebar)` rebuilds the column's chrome and swallows
/// the preference if it is applied underneath), and the footer asks for
/// `footerMinWidth` so the column's fitting width cannot pull it back under the
/// minimum.
public enum SettingsSidebar {
    /// Magnifier plus "Search settings" at the field's font, as measured on
    /// screen: 9.5 pt of leading inset and 121 pt of content.
    public static let searchFieldContentWidth: CGFloat = 121
    /// The field reserves this much at its trailing edge for the clear button,
    /// whether or not one is showing.
    public static let searchFieldTrailingReserve: CGFloat = 20
    /// A little air between the end of the placeholder and that reserve, so the
    /// text does not look jammed against the end of the pill.
    public static let searchFieldAir: CGFloat = 11
    /// The field's own inset inside the sidebar column.
    public static let fieldInset: CGFloat = 10
    /// The sidebar footer's horizontal padding, so its content can be asked to
    /// hold the column open at `minWidth` (see `footerMinWidth`) — SwiftUI does
    /// not honour the column-width preference here.
    public static let footerPadding: CGFloat = 14
    /// Minimum width for the footer's own content.
    public static var footerMinWidth: CGFloat { minWidth - 2 * footerPadding }
    /// The widest sidebar row: a 21 pt icon chip, its 8 pt gap, "Appearance",
    /// and the list row's horizontal insets.
    public static let widestRowWidth: CGFloat = 166

    /// Narrowest sidebar in which the search field still reads as evenly
    /// spaced. Also wide enough for the longest pane name.
    public static let minWidth: CGFloat = searchFieldContentWidth
        + searchFieldTrailingReserve + searchFieldAir + 2 * fieldInset
    /// Where a window opens, and where it snaps back to if it was ever narrower.
    public static let idealWidth: CGFloat = 196
    /// A ceiling, so a stray drag cannot turn Settings into a sidebar with a
    /// sliver of content.
    public static let maxWidth: CGFloat = 320
}
