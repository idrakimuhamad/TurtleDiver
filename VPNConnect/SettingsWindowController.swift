import Cocoa
import SwiftUI

// MARK: - Window Controller

class SettingsWindowController: NSWindowController, NSWindowDelegate {

    /// Route to select on the next `showWindow` (menu bar deep links).
    var pendingRoute: SettingsRoute?
    private var navigation: SettingsNavigationModel!

    /// Wide enough for the sidebar plus a comfortable form column; the Rules
    /// and Policies tables want the room.
    private static let defaultSize = NSSize(width: 860, height: 620)

    convenience init() {
        let navigation = SettingsNavigationModel()
        let settingsView = SettingsView(navigation: navigation)
        let hostingController = NSHostingController(rootView: settingsView)
        
        let window = NSWindow(contentViewController: hostingController)
        window.title = "Settings"
        window.setContentSize(Self.defaultSize)
        window.styleMask = [.titled, .closable, .miniaturizable, .resizable]
        window.contentMinSize = NSSize(width: 800, height: 560)
        window.toolbarStyle = .unifiedCompact
        window.center()
        
        self.init(window: window)
        self.navigation = navigation
        window.delegate = self
    }
    
    override func showWindow(_ sender: Any?) {
        if let route = pendingRoute {
            navigation.navigate(to: route)
        }
        pendingRoute = nil
        window?.title = "Settings"
        
        super.showWindow(sender)
        NSApp.activate(ignoringOtherApps: true)
    }
    
    func windowWillClose(_ notification: Notification) {
        // Reset window size and center for next open
        window?.setContentSize(Self.defaultSize)
        window?.center()
    }
}
