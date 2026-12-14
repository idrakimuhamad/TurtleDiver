import Foundation

/// Primary destinations in the main window. Raw values are persisted so adding
/// or reordering a destination never changes a user's saved selection.
enum MainSection: String, CaseIterable, Identifiable, Equatable, Hashable {
    case overview, traffic, routes, profiles, devices, history, logs

    var id: String { rawValue }
    var title: String {
        switch self {
        case .overview: "Overview"
        case .traffic: "Traffic"
        case .routes: "Routes"
        case .profiles: "Profiles"
        case .devices: "Devices"
        case .history: "History"
        case .logs: "Logs"
        }
    }
    var symbol: String {
        switch self {
        case .overview: "rectangle.grid.2x2"
        case .traffic: "arrow.left.arrow.right"
        case .routes: "point.topleft.down.to.point.bottomright.curvepath"
        case .profiles: "square.stack.3d.up"
        case .devices: "iphone.and.arrow.forward"
        case .history: "clock.arrow.circlepath"
        case .logs: "text.alignleft"
        }
    }
    var shortcut: String {
        guard let index = Self.allCases.firstIndex(of: self) else { return "" }
        return String(index + 1)
    }

    static func route(forStoredValue value: String) -> MainSection {
        MainSection(rawValue: value) ?? .overview
    }
}
