import AppKit
import SwiftUI

@MainActor
enum VPNConnectionAction {
    static func title(for status: VPNStatus) -> String {
        switch status {
        case .disconnected: "Connect"
        case .connecting: "Cancel"
        case .connected: "Disconnect"
        case .disconnecting: "Disconnecting…"
        case .error: "Reconnect"
        }
    }

    static func perform() {
        let vpn = VPNManager.shared
        let settings = SettingsManager.shared
        switch vpn.status {
        case .connected, .connecting:
            vpn.disconnect()
        case .disconnected, .error:
            var missing: [String] = []
            if settings.vpnHost.isEmpty { missing.append("Organization Domain") }
            if settings.vpnID.isEmpty { missing.append("Username") }
            if settings.vpnPassword.isEmpty { missing.append("Password") }
            if settings.vpnPasscode.isEmpty { missing.append("Passcode (2FA)") }
            guard missing.isEmpty else {
                let alert = NSAlert()
                alert.messageText = "Missing Configuration"
                alert.informativeText = "Please set the following required information in Settings:\n\n"
                    + missing.map { "• \($0)" }.joined(separator: "\n")
                alert.addButton(withTitle: "Open Settings")
                alert.addButton(withTitle: "Cancel")
                if alert.runModal() == .alertFirstButtonReturn {
                    (NSApp.delegate as? AppDelegate)?.openSettingsRoute(.vpn)
                }
                return
            }
            vpn.connect()
        case .disconnecting:
            break
        }
    }
}

private enum PopoverPane: String, CaseIterable, Identifiable {
    case connection, traffic, routing, devices, logs

    var id: String { rawValue }
    var title: String {
        switch self {
        case .connection: "Connection"
        case .traffic: "Traffic"
        case .routing: "Routing"
        case .devices: "Devices"
        case .logs: "Logs"
        }
    }
    var symbol: String {
        switch self {
        case .connection: "network"
        case .traffic: "arrow.left.arrow.right"
        case .routing: "point.topleft.down.to.point.bottomright.curvepath"
        case .devices: "iphone"
        case .logs: "text.alignleft"
        }
    }
    var settingsRoute: SettingsRoute {
        switch self {
        case .connection: .vpn
        case .traffic: .traffic
        case .routing: .routes
        case .devices: .devices
        case .logs: .logs
        }
    }
    var settingsTitle: String {
        switch self {
        case .connection: "VPN Settings"
        case .traffic: "Traffic Settings"
        case .routing: "Routing Settings"
        case .devices: "Devices Settings"
        case .logs: "Logs Settings"
        }
    }
}

/// Compact, status-item anchored controls. Full editing lives in the one Settings window.
struct MainView: View {
    @ObservedObject private var vpn = VPNManager.shared
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var engine = EngineController.shared
    @ObservedObject private var remote = RemoteAccessController.shared
    @ObservedObject private var updates = UpdateModel.shared
    @ObservedObject private var profiles = ProfileModelBridge.shared
    @State private var selectedPane: PopoverPane = .connection
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var tabIndicator

    let openSettings: @MainActor (SettingsRoute?) -> Void
    let quit: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 16).padding(.top, 12)
            sectionPicker
                .padding(.horizontal, 16).padding(.top, 12)
            HStack(spacing: 8) {
                Text(selectedPane.title.uppercased())
                    .font(.caption.weight(.semibold)).tracking(1.1)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button { openSettings(selectedPane.settingsRoute) } label: {
                    Label(selectedPane.settingsTitle, systemImage: "arrow.up.right")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(MainDesign.accent)
                .accessibilityLabel(selectedPane.settingsTitle)
                .help("Open \(selectedPane.settingsTitle)")
            }
            .id(selectedPane)
            .transition(.opacity)
            .frame(maxWidth: .infinity, minHeight: 30, alignment: .leading)
            .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 8)

            ScrollView {
                paneContent
                    .padding(.horizontal, 16).padding(.bottom, 16)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .scrollBounceBehavior(.basedOnSize)

            Divider()
            HStack(spacing: 12) {
                Button { openSettings(nil) } label: {
                    Label("Settings", systemImage: "gearshape")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered).controlSize(.large)
                .help("Open Settings")
                Button(action: quit) {
                    Label("Quit", systemImage: "power")
                        .frame(maxWidth: .infinity, minHeight: 32)
                }
                .buttonStyle(.bordered).controlSize(.large)
                .help("Quit TurtleDiver")
            }
            .padding(.horizontal, 16).padding(.vertical, 12)
        }
        .frame(width: 380, height: 480, alignment: .topLeading)
        .tint(MainDesign.accent)
        .background(Color(nsColor: .windowBackgroundColor).ignoresSafeArea())
    }

    private var header: some View {
        HStack {
            Spacer(minLength: 0)
            Image(nsImage: NSImage(named: "MenuBarIcon") ?? NSApp.applicationIconImage)
                .renderingMode(.template)
                .resizable().scaledToFit().frame(width: 30, height: 30)
                .foregroundStyle(Color.primary)
                .accessibilityLabel("TurtleDiver")
            Spacer(minLength: 0)
        }
        .frame(height: 34)
    }

    private var sectionPicker: some View {
        HStack(spacing: 4) {
            ForEach(PopoverPane.allCases) { pane in
                let selected = selectedPane == pane
                Button { select(pane) } label: {
                    Image(systemName: pane.symbol)
                        .font(.system(size: 15, weight: selected ? .semibold : .regular))
                        .frame(maxWidth: .infinity).frame(height: 36)
                        .foregroundStyle(selected ? MainDesign.accent : Color.secondary)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(MainDesign.accent.opacity(0.16))
                                    .overlay(RoundedRectangle(cornerRadius: 10)
                                        .strokeBorder(MainDesign.accent.opacity(0.35)))
                                    .matchedGeometryEffect(id: "pane-tab-indicator", in: tabIndicator)
                            }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: 10))
                }
                .buttonStyle(.plain)
                .accessibilityLabel(pane.title)
                .accessibilityValue(selected ? "Selected" : "")
                .accessibilityAddTraits(selected ? .isSelected : [])
                .help(pane.title)
            }
        }
        .padding(5)
        .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color.primary.opacity(0.10)))
    }

    /// A tab press is a single confirmation-sized interaction: one animation
    /// scoped to the pane swap, and none at all when the user reduces motion.
    private func select(_ pane: PopoverPane) {
        if reduceMotion {
            selectedPane = pane
        } else {
            withAnimation(.snappy(duration: 0.22)) { selectedPane = pane }
        }
    }

    @ViewBuilder private var paneContent: some View {
        paneBody
            .id(selectedPane)
            .transition(paneTransition)
    }

    @ViewBuilder private var paneBody: some View {
        switch selectedPane {
        case .connection: connectionPane
        case .traffic: trafficPane
        case .routing: routingPane
        case .devices: devicesPane
        case .logs: logsPane
        }
    }

    /// A short settle-in: the pane fades up into place while the previous one
    /// fades out. Reduced motion keeps the crossfade and drops the offset.
    private var paneTransition: AnyTransition {
        reduceMotion
            ? AnyTransition.opacity
            : AnyTransition.asymmetric(insertion: .opacity.combined(with: .offset(y: 8)), removal: .opacity)
    }

    private var connectionPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            MainDesignCard {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 12) {
                        VStack(alignment: .leading, spacing: 6) {
                            MainStatusLabel(title: statusTitle, symbol: statusSymbol,
                                            isWorking: vpn.status == .connecting || vpn.status == .disconnecting)
                            if !settings.vpnHost.isEmpty {
                                Text(settings.vpnHost).font(.callout).foregroundStyle(.secondary).lineLimit(1)
                            }
                            if vpn.status == .connected {
                                Text(vpn.durationString).font(.system(.callout, design: .monospaced))
                                    .accessibilityLabel("Connection duration")
                                    .accessibilityValue(vpn.durationString)
                            }
                        }
                        Spacer(minLength: 0)
                        primaryAction
                    }
                    if case .error(let message) = vpn.status {
                        Text(message).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityLabel("Connection error: \(message)")
                    }
                }
            }
            MainDesignCard {
                HStack(spacing: 12) {
                    Text("Profile").font(.headline)
                    Spacer(minLength: 8)
                    profilePicker
                }
            }
            if let offer = updates.offer { updateBanner(offer) }
        }
    }

    private var trafficPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            MainDesignCard {
                VStack(alignment: .leading, spacing: 9) {
                    metric("Sent", bytes(engine.requests.reduce(0) { $0 + $1.bytesToDestination }), symbol: "arrow.up")
                    metric("Received", bytes(engine.requests.reduce(0) { $0 + $1.bytesToClient }), symbol: "arrow.down")
                    Text("Totals include finished relays in the retained request list.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            MainDesignCard {
                VStack(alignment: .leading, spacing: 8) {
                    compactSwitch("Proxy Engine",
                                  isOn: Binding(get: { engine.engineRunning }, set: engine.setEngineEnabled))
                    if engine.engineRunning {
                        HStack {
                            Text("Listeners").foregroundStyle(.secondary)
                            Spacer(minLength: 8)
                            Text("HTTP \(engine.httpPort.map(String.init) ?? "Unknown") · SOCKS5 \(engine.socks5Port.map(String.init) ?? "Unknown")")
                                .font(.system(.callout, design: .monospaced))
                        }
                    }
                    compactSwitch("System Proxy",
                                  isOn: Binding(get: { engine.systemProxyOn }, set: { on in Task { await engine.setSystemProxyEnabled(on) } }),
                                  disabled: !engine.engineRunning || engine.systemProxyBusy,
                                  value: engine.systemProxyBusy ? "Applying" : (engine.systemProxyOn ? "On" : "Off"))
                }
            }
        }
    }

    private var routingPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            MainDesignCard {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Active profile · \(ProfileManager.shared.activeProfile.name)")
                        .font(.callout.weight(.medium))
                    Text("Configured split routes").font(.callout.weight(.medium))
                    if settings.vpnSliceURLs.isEmpty {
                        Text("No split routes are configured for this profile.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(Array(settings.vpnSliceURLs.prefix(3)), id: \.self) { route in
                            Text(route).font(.system(.callout, design: .monospaced)).lineLimit(1)
                        }
                        if settings.vpnSliceURLs.count > 3 {
                            Text("And \(settings.vpnSliceURLs.count - 3) more configured routes")
                                .foregroundStyle(.secondary)
                        }
                    }
                    Divider()
                    if selectGroups.isEmpty {
                        Text("No policy groups are configured for this profile.").foregroundStyle(.secondary)
                    } else {
                        ForEach(selectGroups) { group in
                            HStack {
                                Text(group.name).lineLimit(1)
                                Spacer(minLength: 6)
                                Text(engine.engine.policyStore.selection(forGroup: group.name)
                                     ?? group.policies.first ?? "Unknown")
                                    .foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                }
            }
        }
    }

    private var devicesPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            MainDesignCard {
                VStack(alignment: .leading, spacing: 10) {
                    MainStatusLabel(title: "Remote Access · \(RemoteAccessPresentation.title(remote.phase))",
                                    symbol: RemoteAccessPresentation.symbol(remote.phase),
                                    isWorking: RemoteAccessPresentation.isWorking(remote.phase))
                    compactSwitch("Remote Access", isOn: Binding(
                        get: { remote.isEnabled },
                        set: { on in
                            if on {
                                confirmRemoteAccessEnable()
                            } else {
                                remote.setEnabled(false)
                            }
                        }
                    ), value: remote.isEnabled ? "On" : "Off")
                    if remote.phase == .off {
                        Text("Remote Access is off. Open Devices settings to set up selected routes for your iPhone.")
                            .font(.callout).foregroundStyle(.secondary)
                    } else if remote.phones.isEmpty {
                        Text("No phone status has been reported yet.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        ForEach(remote.phones) { phone in
                            HStack {
                                Label(phone.name, systemImage: "iphone")
                                Spacer()
                                Text(phone.online ? "Online" : "Offline").foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
        }
    }

    private func confirmRemoteAccessEnable() {
        let alert = NSAlert()
        alert.messageText = "Enable Remote Access?"
        alert.informativeText = DevicesView.enableWarning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Enable")
        alert.buttons.first?.keyEquivalent = "\u{1b}"
        if alert.runModal() == .alertSecondButtonReturn {
            remote.setEnabled(true)
        }
    }

    private var logsPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            MainDesignCard {
                VStack(alignment: .leading, spacing: 8) {
                    compactSwitch("Debug Output", isOn: $settings.debugMode)
                    let tail = vpn.debugOutput.split(separator: "\n").suffix(5).joined(separator: "\n")
                    if tail.isEmpty {
                        Text("No log output yet.").font(.callout).foregroundStyle(.secondary)
                    } else {
                        Text(tail).font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.primary).lineLimit(5).textSelection(.enabled)
                    }
                }
            }
        }
    }

    private var primaryAction: some View {
        let available = vpn.status != .disconnecting
        return Button(role: vpn.status == .connected ? .destructive : nil, action: VPNConnectionAction.perform) {
            Text(VPNConnectionAction.title(for: vpn.status))
                .font(.callout.weight(.semibold))
                .foregroundStyle(available ? Color.white : Color.secondary)
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(Capsule().fill(available ? MainDesign.buttonFill : Color(nsColor: .controlBackgroundColor)))
                .overlay(Capsule().strokeBorder(available ? Color.clear : Color.secondary.opacity(0.4)))
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(!available)
        .accessibilityValue(statusTitle)
    }

    private var profilePicker: some View {
        let _ = profiles
        let manager = ProfileManager.shared
        let active = manager.activeProfile.name
        return Menu {
            ForEach(manager.listProfileNames(), id: \.self) { name in
                Button {
                    _ = manager.activateProfile(named: name)
                } label: {
                    if name == active { Label(name, systemImage: "checkmark") } else { Text(name) }
                }
            }
        } label: {
            Label(active, systemImage: "person.crop.rectangle").lineLimit(1)
        }
        .menuStyle(.button).help("Choose the active profile")
    }

    private func compactSwitch(_ title: String, isOn: Binding<Bool>, disabled: Bool = false,
                               value: String? = nil) -> some View {
        HStack {
            Text(title).accessibilityHidden(true)
            Spacer()
            Toggle(title, isOn: isOn)
                .labelsHidden()
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(disabled)
                .accessibilityLabel(title)
                .accessibilityValue(value ?? (isOn.wrappedValue ? "On" : "Off"))
        }
        .frame(minHeight: 32)
    }

    private var selectGroups: [ProxyGroup] {
        ProfileManager.shared.activeProfile.groups.filter { $0.type == .select }
    }

    private var statusTitle: String {
        switch vpn.status {
        case .disconnected: "Disconnected"
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .disconnecting: "Disconnecting"
        case .error: "Connection error"
        }
    }

    private var statusSymbol: String {
        switch vpn.status {
        case .disconnected: "circle"
        case .connecting, .disconnecting: "arrow.triangle.2.circlepath"
        case .connected: "checkmark.circle.fill"
        case .error: "exclamationmark.triangle"
        }
    }

    private func updateBanner(_ offer: UpdateOffer) -> some View {
        Button { openSettings(.updates) } label: {
            Label("TurtleDiver \(offer.version.description) is available", systemImage: "arrow.down.circle")
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .buttonStyle(.plain)
    }

    private func metric(_ title: String, _ value: String, symbol: String) -> some View {
        HStack { Label(title, systemImage: symbol); Spacer(); Text(value).font(.system(.callout, design: .monospaced)) }
    }

    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, count)), countStyle: .file)
    }
}
