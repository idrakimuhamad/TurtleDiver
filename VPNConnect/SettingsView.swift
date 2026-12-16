import SwiftUI
import AppKit

@MainActor
final class SettingsNavigationModel: ObservableObject {
    @Published private(set) var history: SettingsNavigationHistory
    @Published private(set) var selection: SettingsRoute
    @Published private(set) var routeEditor: SettingsRoute

    init(initialRoute: SettingsRoute? = nil) {
        let stored = SettingsCatalog.route(forStoredValue: SettingsManager.shared.settingsPane)
        let initial = initialRoute ?? stored
        let savedEditor = SettingsRoute(rawValue: UserDefaults.standard.string(forKey: "settingsRoutesSubsection") ?? "routing")
            ?? .routing
        let history = SettingsNavigationHistory(initialRoute: initial, initialRouteEditor: savedEditor)
        self.history = history
        selection = history.current.section
        routeEditor = history.current.routeEditor ?? savedEditor
    }

    func navigate(to route: SettingsRoute, routeEditor requestedEditor: SettingsRoute? = nil) {
        let editor: SettingsRoute?
        if let legacyEditor = SettingsCatalog.routeEditor(for: route) {
            editor = legacyEditor
        } else if SettingsCatalog.canonicalRoute(route) == .routes {
            editor = requestedEditor ?? routeEditor
        } else {
            editor = nil
        }
        var next = history
        next.navigate(to: route, routeEditor: editor)
        guard next != history else { return }
        history = next
        apply(next.current)
    }

    func goBack() {
        var next = history
        guard let location = next.goBack() else { return }
        history = next
        apply(location)
    }

    func goForward() {
        var next = history
        guard let location = next.goForward() else { return }
        history = next
        apply(location)
    }

    private func apply(_ location: SettingsNavigationLocation) {
        selection = location.section
        if let editor = location.routeEditor {
            routeEditor = editor
            UserDefaults.standard.set(editor.rawValue, forKey: "settingsRoutesSubsection")
        }
        SettingsManager.shared.settingsPane = location.persistedRoute.rawValue
    }
}

// MARK: - Root Settings View

/// The Settings window: a sidebar in the order defined by `SettingsCatalog`,
/// and one pane at a time beside it.
///
/// It is a `NavigationSplitView` rather than the previous push-navigation
/// stack — settings are somewhere you jump between, not a hierarchy you descend
/// into, and the old stack forgot where you had been every time the window was
/// reopened. The selected pane is persisted instead (`settingsPane`).
struct SettingsView: View {
    @ObservedObject private var navigation: SettingsNavigationModel
    @ObservedObject private var engine = EngineController.shared

    @State private var selection: SettingsRoute
    @State private var query = ""
    @State private var columnVisibility: NavigationSplitViewVisibility = .all
    @State private var routeEditor: SettingsRoute

    @AppStorage("settingsRoutesSubsection") private var storedRouteEditor = SettingsRoute.routing.rawValue

    /// Deep links from the status menu preselect a pane; otherwise
    /// the pane the user had open last time wins.
    init(navigation: SettingsNavigationModel) {
        _navigation = ObservedObject(wrappedValue: navigation)
        _selection = State(initialValue: navigation.selection)
        _routeEditor = State(initialValue: navigation.routeEditor)
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columnVisibility) {
            sidebar
        } detail: {
            detailPane
        }
        .navigationSplitViewStyle(.balanced)
        .frame(minWidth: 780, minHeight: 560)
        .onChange(of: selection) { _, newValue in
            navigation.navigate(to: newValue, routeEditor: routeEditor)
        }
        .onChange(of: routeEditor) { _, newValue in
            storedRouteEditor = newValue.rawValue
            if selection == .routes { navigation.navigate(to: newValue, routeEditor: newValue) }
        }
        .onReceive(navigation.$history) { history in
            let location = history.current
            if selection != location.section { selection = location.section }
            if let editor = location.routeEditor, routeEditor != editor { routeEditor = editor }
        }
        .onChange(of: columnVisibility) { _, newValue in
            // The sidebar *is* the navigation here, and dragging the divider
            // shut used to hide it with no obvious way back (System Settings
            // does not let you lose its sidebar either).
            if newValue != .all { columnVisibility = .all }
        }
    }

    // MARK: Sidebar

    private var isSearching: Bool {
        !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var searchResults: [SettingsItem] { SettingsCatalog.filter(query) }

    private var sidebar: some View {
        List(selection: $selection) {
            if isSearching {
                if searchResults.isEmpty {
                    Text("No settings match “\(query.trimmingCharacters(in: .whitespaces))”")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ForEach(searchResults) { sidebarRow($0) }
                }
            } else {
                ForEach(SettingsCatalog.groups) { group in
                    Section {
                        ForEach(SettingsCatalog.items(in: group)) { sidebarRow($0) }
                    } header: {
                        // `listSectionSpacing` is iOS-only; padding the header
                        // is what gives the groups room to breathe on macOS.
                        Text(group.title)
                            .padding(.top, 10)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .searchable(text: $query, placement: .sidebar, prompt: "Search settings")
        .safeAreaInset(edge: .bottom, spacing: 0) { footer }
        // Outermost: `.searchable(placement: .sidebar)` rebuilds the sidebar's
        // chrome, and the width preference is only read from the view that ends
        // up as the column's content.
        .navigationSplitViewColumnWidth(min: SettingsSidebar.minWidth,
                                        ideal: SettingsSidebar.idealWidth,
                                        max: SettingsSidebar.maxWidth)
    }

    private func sidebarRow(_ item: SettingsItem) -> some View {
        Label {
            Text(item.title)
                .padding(.leading, 1)
        } icon: {
            SettingsIconChip(symbol: item.symbol, tint: item.tint, size: 21)
        }
        .padding(.vertical, 3)
        .tag(item.route)
    }

    private var footer: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.5)
            HStack(alignment: .center, spacing: 7) {
                Circle()
                    .fill(engine.engineRunning ? Color.green : Color.secondary.opacity(0.55))
                    .frame(width: 6, height: 6)
                VStack(alignment: .leading, spacing: 0) {
                    Text(engine.engineRunning ? "Proxy engine running" : "Proxy engine stopped")
                        .font(.system(size: 10.5, weight: .medium))
                    Text("v\(appVersion) · \(ProfileManager.shared.activeProfile.name)")
                        .font(.system(size: 9.5))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 0)
            }
            // Holds the column open at the minimum even though SwiftUI ignores
            // the explicit width request — the split view sizes the sidebar
            // from its content instead.
            .frame(minWidth: SettingsSidebar.footerMinWidth, alignment: .leading)
            .padding(.horizontal, SettingsSidebar.footerPadding)
            .padding(.vertical, 9)
        }
        .background(.bar)
    }

    private var appVersion: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "?"
    }

    // MARK: Detail

    @ViewBuilder
    private var detailPane: some View {
        // The spacer is invisible, but it holds the titlebar's height constant
        // for the panes that declare no toolbar item of their own — see
        // `SettingsToolbarSpacer`.
        //
        // On macOS 26 every toolbar item is given a glass capsule background by
        // default, which turns a 1×30 pt spacer into two hairlines sitting in
        // the titlebar. `sharedBackgroundVisibility(.hidden)` is the documented
        // way to switch that capsule off; it is macOS 26-only, and so is the
        // capsule, hence the branch.
        if #available(macOS 26.0, *) {
            paneContent.toolbar {
                ToolbarItem(placement: .navigation) {
                    Button { navigation.goBack() } label: { Image(systemName: "chevron.left") }
                        .disabled(!navigation.history.canGoBack)
                        .accessibilityLabel("Back").help("Back")
                        .keyboardShortcut("[", modifiers: .command)
                }
                ToolbarItem(placement: .navigation) {
                    Button { navigation.goForward() } label: { Image(systemName: "chevron.right") }
                        .disabled(!navigation.history.canGoForward)
                        .accessibilityLabel("Forward").help("Forward")
                        .keyboardShortcut("]", modifiers: .command)
                }
                ToolbarItem(placement: .navigation) { SettingsToolbarSpacer() }
                    .sharedBackgroundVisibility(.hidden)
            }
        } else {
            paneContent.toolbar {
                ToolbarItem(placement: .navigation) {
                    Button { navigation.goBack() } label: { Image(systemName: "chevron.left") }
                        .disabled(!navigation.history.canGoBack)
                        .accessibilityLabel("Back").help("Back")
                        .keyboardShortcut("[", modifiers: .command)
                }
                ToolbarItem(placement: .navigation) {
                    Button { navigation.goForward() } label: { Image(systemName: "chevron.right") }
                        .disabled(!navigation.history.canGoForward)
                        .accessibilityLabel("Forward").help("Forward")
                        .keyboardShortcut("]", modifiers: .command)
                }
                ToolbarItem(placement: .navigation) { SettingsToolbarSpacer() }
            }
        }
    }

    @ViewBuilder
    private var paneContent: some View {
        switch selection {
        case .overview:
            OverviewView(setEngineEnabled: EngineController.shared.setEngineEnabled)
        case .traffic, .dashboard:
            TrafficView()
        case .routes, .policies, .rules, .routing, .ruleSets:
            RoutesWorkspaceView(routeEditor: $routeEditor)
        case .profiles:
            VStack(spacing: 0) {
                MainSectionHeader(title: "Profiles", subtitle: "Named connection configurations")
                    .padding(.horizontal, 24)
                ProfilesView()
            }
        case .devices:
            DevicesView()
        case .history:
            HistoryView()
        case .logs:
            MainLogView()
        case .vpn:
            VPNConfigurationView()
        case .appearance:
            AppearanceView()
        case .setup:
            SetupView()
        case .updates:
            UpdatesView()
        case .advanced:
            AdvancedView()
        case .automation:
            AutomationSettingsView()
        }
    }
}

private extension AppOperation {
    var requestTitle: String {
        switch self {
        case .vpnConnect: "Connect VPN"
        case .vpnDisconnect: "Disconnect VPN"
        case .vpnStatus: "Read VPN status"
        case .remoteEnable: "Enable Remote Access"
        case .remoteDisable: "Disable Remote Access"
        case .remoteStatus: "Read Remote Access status"
        case .diagnosticsRun: "Create a sanitized diagnostics snapshot"
        }
    }
}

/// Session-only consent; approvals never carry over to another request or launch.
@MainActor
final class AutomationConsent: ObservableObject {
    static let shared = AutomationConsent()

    @Published var readRequestsEnabled = false
    @Published var controlRequestsEnabled = false

    private init() {}

    func allows(_ operation: AppOperation) -> Bool {
        operation.requiresControl ? controlRequestsEnabled : readRequestsEnabled
    }

    /// Presents a one-shot, deny-by-default native confirmation. The timeout
    /// closes only this alert; a modal already in progress is never interrupted.
    func confirm(_ operation: AppOperation) -> Bool {
        guard allows(operation), NSApp.modalWindow == nil else { return false }

        let alert = NSAlert()
        alert.messageText = "Approve this automation request?"
        alert.informativeText = "Requested operation: \(operation.requestTitle).\n\nOther software running on this Mac may be able to launch TurtleDiver’s signed command-line tool. Approve only requests you expected.\(operation == .remoteEnable ? "\n\n\(DevicesView.enableWarning)" : "")"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: operation == .remoteEnable ? "Enable" : "Allow Once")
        alert.buttons.first?.keyEquivalent = "\u{1b}"
        alert.buttons.last?.keyEquivalent = ""
        alert.window.defaultButtonCell = alert.buttons.first?.cell as? NSButtonCell

        let deadline = Date().addingTimeInterval(30)
        let timeout = Timer(timeInterval: 30, repeats: false) { [weak alert] _ in
            MainActor.assumeIsolated {
                guard let window = alert?.window, NSApp.modalWindow === window else { return }
                NSApp.abortModal()
            }
        }
        RunLoop.main.add(timeout, forMode: .modalPanel)
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)
        let response = alert.runModal()
        timeout.invalidate()
        return Date() < deadline && response == .alertSecondButtonReturn && allows(operation)
    }
}

private struct AutomationSettingsView: View {
    @ObservedObject private var consent = AutomationConsent.shared
    @ObservedObject private var trust = AgentTrust.shared
    @State private var acknowledgedFingerprint: UUID?
    @State private var selectedScopes: Set<AppOperation> = []
    @State private var selectedDuration = AgentTrust.GrantDuration.defaultChoice
    @State private var onboardingClient = "OpenCode V2"
    @State private var onboardingExpanded = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                MainSectionHeader(title: "Automation", subtitle: "Choose how local tools can use TurtleDiver")
                Text("Trusted agent lets anyone using one paired MCP session run the VPN operations you select. It excludes one-off CLI commands and Remote Access. TurtleDiver and macOS may still ask you to authenticate.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Picker("Automation access", selection: modeBinding) {
                    Text("Disabled").tag(AgentTrust.Mode.disabled)
                    Text("Ask every time").tag(AgentTrust.Mode.ask)
                    Text("Trusted agent").tag(AgentTrust.Mode.trusted)
                }
                .pickerStyle(.radioGroup)
                .accessibilityHint("Choose whether this live MCP session is disabled, asks before every request, or uses a time-limited trusted pairing.")

                onboardingGuide

                if trust.mode == .ask {
                    VStack(alignment: .leading, spacing: 14) {
                        Text("Approve each CLI or MCP request in the app. These switches reset when you change modes or quit TurtleDiver.")
                            .foregroundStyle(.secondary)
                        Toggle("Allow read-only requests", isOn: $consent.readRequestsEnabled)
                            .accessibilityHint("Allows read-only requests. Each request asks once.")
                        Toggle("Allow connection controls", isOn: $consent.controlRequestsEnabled)
                            .accessibilityHint("Allows connection changes. Each request asks once.")
                    }
                }

                if trust.mode == .trusted {
                    trustedAgentContent
                }

                Label("No credentials or logs are shared. Diagnostics are a sanitized local snapshot.", systemImage: "lock.shield")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onChange(of: trust.mode) { _, _ in
            consent.readRequestsEnabled = false
            consent.controlRequestsEnabled = false
            resetPairingChoices()
        }
        .onChange(of: trust.pendingFingerprint) { _, _ in resetPairingChoices() }
    }

    private var modeBinding: Binding<AgentTrust.Mode> {
        Binding(get: { trust.mode }, set: { trust.setMode($0) })
    }

    private var onboardingGuide: some View {
        DisclosureGroup("Connect a local MCP client", isExpanded: $onboardingExpanded) {
            VStack(alignment: .leading, spacing: 10) {
                Text("Install the matching PKG to add the signed CLI at /usr/local/bin/turtlediver; the DMG alone does not. Keep TurtleDiver open.")
                    .fixedSize(horizontal: false, vertical: true)
                Text("Use a dedicated private project directory and session. Chats and clients sharing one MCP process share its grants. If you cannot isolate the session or inspect raw tool output, choose Ask every time.")
                    .fixedSize(horizontal: false, vertical: true)
                Picker("Client", selection: $onboardingClient) {
                    Text("OpenCode V2").tag("OpenCode V2")
                    Text("Claude Code").tag("Claude Code")
                    Text("Codex").tag("Codex")
                }
                .pickerStyle(.menu)
                Text(onboardingSnippet)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
                    .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7))
                CopyFeedbackButton(title: "Copy snippet", value: onboardingSnippet)
                    .accessibilityHint("Copies only the displayed setup snippet. It does not run commands or change configuration.")
                Text(onboardingClient == "Codex"
                     ? "Merge this into .codex/config.toml in your trusted project. Update the existing table if present."
                     : "Run this command in Terminal from your dedicated project directory.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("For Trusted agent, open pairing and call automation_pair in that session. Match the UUID in the raw tool result exactly to the pending fingerprint here. Don’t rely on a chat summary. Choose operations and duration, then approve. Pair again after expiry or restart. Never put secrets or the UUID in configuration.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            .font(.callout)
            .padding(.top, 8)
        }
        .transaction { $0.animation = nil }
    }

    private var onboardingSnippet: String {
        switch onboardingClient {
        case "Claude Code":
            "claude mcp add --scope local --transport stdio turtlediver -- /usr/local/bin/turtlediver mcp"
        case "Codex":
            "[mcp_servers.turtlediver]\ncommand = \"/usr/local/bin/turtlediver\"\nargs = [\"mcp\"]"
        default:
            "opencode mcp add turtlediver -- /usr/local/bin/turtlediver mcp"
        }
    }

    @ViewBuilder
    private var trustedAgentContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Trust is limited to one live MCP session. It ends when that session exits or loses its socket, when TurtleDiver restarts, or when monitored VPN settings change. Pair again to restore access; trust never renews automatically.")
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if let fingerprint = trust.activeFingerprint {
                GroupBox("Trusted session") {
                    VStack(alignment: .leading, spacing: 10) {
                        LabeledContent("Fingerprint", value: fingerprint.uuidString)
                            .textSelection(.enabled)
                        Text("Allowed operations: \(scopeSummary(trust.scopes))")
                            .fixedSize(horizontal: false, vertical: true)
                        if let duration = trust.activeDuration {
                            LabeledContent("Granted for", value: duration.label)
                        }
                        if let expiry = trust.activeExpiry {
                            LabeledContent("Estimated local expiry", value: expiry.formatted(date: .long, time: .shortened))
                        }
                        Button("Revoke trust", role: .destructive) { trust.revoke() }
                            .accessibilityHint("Immediately removes this session's trusted access.")
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
            }

            if trust.pairingOpen || trust.pendingFingerprint != nil {
                GroupBox("Pair a session") {
                    VStack(alignment: .leading, spacing: 12) {
                        if trust.pairingOpen {
                            Text("Pairing is open for up to 2 minutes. In the desired MCP session, call the zero-argument automation_pair tool. Compare its public UUID exactly with the pending fingerprint shown here.")
                                .fixedSize(horizontal: false, vertical: true)
                        } else {
                            Text("This pairing window is no longer open. Do not approve this request; cancel it before starting another pairing.")
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if let fingerprint = trust.pendingFingerprint {
                            Text("Pending fingerprint: \(fingerprint.uuidString)")
                                .font(.system(.body, design: .monospaced))
                                .textSelection(.enabled)
                                .accessibilityLabel("Pending public fingerprint \(fingerprint.uuidString)")

                            Toggle(isOn: comparisonAcknowledgment(for: fingerprint)) {
                                Text("I compared the exact UUID with the output from my intended session.")
                            }
                            .fixedSize(horizontal: false, vertical: true)

                            Text("Choose how long to trust this session and which operations to allow. No operations are selected by default.")
                                .foregroundStyle(.secondary)
                            Picker("Session duration", selection: $selectedDuration) {
                                ForEach(AgentTrust.GrantDuration.allCases, id: \.self) { duration in
                                    Text(duration.label).tag(duration)
                                }
                            }
                            .pickerStyle(.menu)
                            .accessibilityHint("Choose how long this session may stay trusted. The choice is shown again before approval.")
                            scopeToggle("Read VPN status", operation: .vpnStatus)
                            scopeToggle("Connect VPN", operation: .vpnConnect)
                            scopeToggle("Disconnect VPN", operation: .vpnDisconnect)

                            Button("Approve this fingerprint…") { approvePending(fingerprint) }
                                .disabled(!trust.pairingOpen || acknowledgedFingerprint != fingerprint || selectedScopes.isEmpty)
                                .accessibilityHint("Requires your UUID comparison acknowledgment and a second local confirmation. No permissions are selected by default.")
                        } else {
                            Text("Waiting for a pairing request from the intended MCP session…")
                                .foregroundStyle(.secondary)
                        }
                        Button("Cancel pairing", role: .cancel) { trust.revoke() }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 4)
                }
            } else if trust.activeFingerprint == nil {
                Button("Open pairing for 2 minutes") {
                    resetPairingChoices()
                    trust.beginPairing()
                }
                .accessibilityHint("Opens a temporary pairing window. You must then call automation_pair in the intended MCP session and compare its UUID here.")
            }
        }
    }

    private func comparisonAcknowledgment(for fingerprint: UUID) -> Binding<Bool> {
        Binding(
            get: { acknowledgedFingerprint == fingerprint },
            set: { acknowledgedFingerprint = $0 ? fingerprint : nil }
        )
    }

    private func scopeToggle(_ title: String, operation: AppOperation) -> some View {
        Toggle(title, isOn: Binding(
            get: { selectedScopes.contains(operation) },
            set: { selected in
                if selected { selectedScopes.insert(operation) }
                else { selectedScopes.remove(operation) }
            }
        ))
    }

    private func approvePending(_ fingerprint: UUID) {
        let scopesToApprove = selectedScopes
        let durationToApprove = selectedDuration
        guard trust.mode == .trusted,
              trust.pairingOpen,
              trust.pendingFingerprint == fingerprint,
              acknowledgedFingerprint == fingerprint,
              !scopesToApprove.isEmpty,
              confirmPairing(fingerprint, scopes: scopesToApprove, duration: durationToApprove) else { return }
        // Recheck after the modal: a newer request must never inherit this action.
        guard trust.mode == .trusted,
              trust.pairingOpen,
              trust.pendingFingerprint == fingerprint,
              acknowledgedFingerprint == fingerprint,
              selectedScopes == scopesToApprove,
              selectedDuration == durationToApprove else { return }
        trust.approve(fingerprint: fingerprint, scopes: scopesToApprove, duration: durationToApprove)
        resetPairingChoices()
    }

    private func confirmPairing(_ fingerprint: UUID, scopes: Set<AppOperation>, duration: AgentTrust.GrantDuration) -> Bool {
        guard NSApp.modalWindow == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "Approve this exact MCP session?"
        alert.informativeText = "Fingerprint: \(fingerprint.uuidString)\n\nOnly approve if you compared this exact UUID with the output from the MCP session you intended. Approved operations: \(scopeSummary(scopes)).\n\nTrust duration: \(duration.label). It ends when the MCP session exits, its socket is lost, or TurtleDiver restarts; it will not renew automatically."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Approve Selected Operations")
        alert.buttons.first?.keyEquivalent = "\u{1b}"
        alert.buttons.last?.keyEquivalent = ""
        alert.window.defaultButtonCell = alert.buttons.first?.cell as? NSButtonCell
        NSApp.activate(ignoringOtherApps: true)
        alert.window.makeKeyAndOrderFront(nil)
        return alert.runModal() == .alertSecondButtonReturn
    }

    private func scopeSummary(_ scopes: Set<AppOperation>) -> String {
        let order: [AppOperation] = [.vpnStatus, .vpnConnect, .vpnDisconnect]
        let labels: [AppOperation: String] = [
            .vpnStatus: "Read VPN status",
            .vpnConnect: "Connect VPN",
            .vpnDisconnect: "Disconnect VPN"
        ]
        let selected = order.filter(scopes.contains).compactMap { labels[$0] }
        return selected.isEmpty ? "None" : selected.joined(separator: ", ")
    }

    private func resetPairingChoices() {
        acknowledgedFingerprint = nil
        selectedScopes = []
        selectedDuration = .defaultChoice
    }
}

private struct RoutesWorkspaceView: View {
    @Binding var routeEditor: SettingsRoute

    var body: some View {
        VStack(spacing: 0) {
            MainSectionHeader(title: "Routes", subtitle: "Routing, rules, rule sets and policy groups")
                .padding(.horizontal, 24)
            Picker("Route tools", selection: $routeEditor) {
                Text("Routing").tag(SettingsRoute.routing)
                Text("Rules").tag(SettingsRoute.rules)
                Text("Rule Sets").tag(SettingsRoute.ruleSets)
                Text("Policies").tag(SettingsRoute.policies)
            }
            .pickerStyle(.segmented).padding(.horizontal, 24).padding(.bottom, 12)
            Group {
                switch routeEditor {
                case .rules: RulesEditorView()
                case .ruleSets: RuleSetsView()
                case .policies: PoliciesView()
                default: RoutingView()
                }
            }
        }
    }
}

// MARK: - VPN pane

/// Credentials, software token and split tunneling for the active profile.
///
/// This pane keeps the explicit Save/Revert model: the credentials land in the
/// Keychain, and writing a half-typed password on every keystroke would be both
/// noisy and a way to lose the previous one.
struct VPNConfigurationView: View {
    @ObservedObject private var settings = SettingsManager.shared

    @State private var draft = VPNConfigurationDraft()
    @State private var loaded = VPNConfigurationDraft()
    @State private var pickedTokenURL: URL?
    @State private var showFilePicker = false
    @StateObject private var askpass = AskpassSetupModel()
    /// Whether the Keychain holds an administrator password, read once per load
    /// so the row can say so without a Keychain read on every render.
    @State private var hasStoredAdminPassword = false
    @State private var saveFeedbackTask: Task<Void, Never>?
    @State private var saveFeedback = false

    var body: some View {
        SettingsPane(title: "VPN", subtitle: "Credentials, software token and split tunneling for the active profile") {
            credentialsGroup
            tokenGroup
            routingGroup
        }
        // Pinned, not part of the scrolling content: the credentials are the one
        // thing here that does not save itself, so Save must never be a scroll
        // away from view.
        .safeAreaInset(edge: .bottom) {
            SettingsSaveBar(isDirty: draft.differs(from: loaded), statusMessage: saveFeedback ? "Save action completed" : nil,
                            save: save, revert: revert)
        }
        .onAppear(perform: load)
        .onDisappear {
            saveFeedbackTask?.cancel()
            saveFeedbackTask = nil
            saveFeedback = false
        }
        .onChange(of: draft.differs(from: loaded)) { _, isDirty in
            if isDirty {
                saveFeedbackTask?.cancel()
                saveFeedbackTask = nil
                saveFeedback = false
            }
        }
        .fileImporter(isPresented: $showFilePicker, allowedContentTypes: [.data]) { result in
            if case .success(let url) = result {
                draft.tokenFilePath = url.path
                pickedTokenURL = url
            }
        }
    }

    private var credentialsGroup: some View {
        SettingsCard("Credentials", note: "Passwords are kept in your login Keychain, not in the app's preferences.") {
            SettingsRow(label: "Organization domain", caption: "Host name of the VPN gateway") {
                TextField("vpn.company.com", text: $draft.host)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .frame(width: 230)
            }
            SettingsRow(label: "Username") {
                TextField("username", text: $draft.username)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12))
                    .frame(width: 230)
            }
            SettingsRow(label: "VPN password") {
                SettingsSecureField(prompt: "Password", text: $draft.password)
            }
            SettingsRow(label: "Passcode", caption: "If your gateway asks for two credentials: the token from the software token file, then the password") {
                SettingsSecureField(prompt: "Passcode or token", text: $draft.passcode)
            }
            SettingsRow(label: "Administrator password", caption: "Used for sudo: running the VPN helper and changing the system proxy") {
                SettingsSecureField(prompt: "Admin password", text: $draft.adminPassword)
            }
            SettingsRow(label: "Unattended elevation",
                        caption: unattendedElevationCaption,
                        isLast: true) {
                HStack(spacing: 8) {
                    if askpass.isPreparing {
                        ProgressView().controlSize(.small)
                    }
                    Button("Prepare…") { Task { await askpass.prepare() } }
                        .controlSize(.small)
                        .disabled(!canPrepareUnattended)
                    Button("Forget") { askpass.forget() }
                        .controlSize(.small)
                        .disabled(!askpass.canForget)
                }
            }
            if let note = unattendedElevationNote {
                HStack(alignment: .top, spacing: 8) {
                    Text(note)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, SettingsStyle.rowPaddingH)
                .padding(.bottom, SettingsStyle.rowPaddingV)
            }
        }
    }

    private var tokenGroup: some View {
        SettingsCard("Software token", note: "stoken reads this file to generate the six-digit passcode for each connection.") {
            SettingsRow(label: "Token file (.stid)",
                        caption: draft.tokenFilePath.isEmpty ? "No token file selected" : nil,
                        isLast: true) {
                HStack(spacing: 8) {
                    Text(draft.tokenFilePath.isEmpty
                         ? "—"
                         : (draft.tokenFilePath as NSString).lastPathComponent)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(draft.tokenFilePath.isEmpty ? Color.secondary.opacity(0.6) : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(draft.tokenFilePath)
                    Button("Choose…") { showFilePicker = true }
                        .controlSize(.small)
                    if !draft.tokenFilePath.isEmpty {
                        Button("Clear") {
                            draft.tokenFilePath = ""
                            pickedTokenURL = nil
                        }
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    private var routingGroup: some View {
        SettingsCard("Traffic routing",
                      note: "Choose how much of your traffic goes through the VPN. The proxy engine routes whatever the VPN does not take.") {
            // Two described tiles instead of a "Mode" segmented control: the
            // labels alone ("Standard VPN" / "Split tunneling") name the
            // options without saying what either one does.
            HStack(alignment: .top, spacing: 10) {
                ForEach(TrafficMode.allCases) { mode in
                    SettingsChoiceTile(
                        icon: mode.icon,
                        title: mode.title,
                        detail: mode.detail,
                        isSelected: draft.useTunneling == mode.isOn,
                        choose: { draft.useTunneling = mode.isOn }
                    )
                }
            }
            .padding(.horizontal, SettingsStyle.rowPaddingH)
            .padding(.vertical, SettingsStyle.rowPaddingV)

            if draft.useTunneling {
                SplitTunnelTargetsEditor(text: $draft.sliceURLsText)
                    .padding(.horizontal, SettingsStyle.rowPaddingH)
                    .padding(.vertical, SettingsStyle.rowPaddingV)
            }
        }
    }

    // MARK: Load / save

    /// The row's one-line state, plus the one thing the user has to do first
    /// when the app cannot prepare yet.
    private var unattendedElevationCaption: String {
        if !hasStoredAdminPassword { return "Save an administrator password first" }
        if draft.adminPassword != loaded.adminPassword { return "Save your changes first" }
        return AskpassSetupModel.caption(for: askpass.status)
    }

    /// Preparing runs the helper against what is *stored*, so an unsaved field or
    /// an empty Keychain would prepare a password that is not the one on screen.
    /// The button is therefore off until the pane's own state agrees with the
    /// Keychain's.
    private var canPrepareUnattended: Bool {
        askpass.canPrepare && hasStoredAdminPassword && draft.adminPassword == loaded.adminPassword
    }

    /// What the state means, and what the button does — with the last attempt's
    /// outcome, which is the only place a refusal can be read.
    private var unattendedElevationNote: String? {
        if let outcome = askpass.outcome { return outcome }
        return AskpassSetupModel.explanation(for: askpass.status)
    }

    private func load() {
        let current = VPNConfigurationDraft(
            host: settings.vpnHost,
            username: settings.vpnID,
            password: settings.vpnPassword,
            passcode: settings.vpnPasscode,
            adminPassword: settings.adminPassword,
            tokenFilePath: settings.stokenTokenFilePath,
            useTunneling: settings.useTunneling,
            sliceURLsText: settings.vpnSliceURLs.joined(separator: "\n")
        )
        draft = current
        loaded = current
        pickedTokenURL = nil
        hasStoredAdminPassword = !settings.adminPassword.isEmpty
        saveFeedbackTask?.cancel()
        saveFeedbackTask = nil
        saveFeedback = false
    }

    private func revert() {
        draft = loaded
        pickedTokenURL = nil
    }

    private func save() {
        saveFeedbackTask?.cancel()
        settings.vpnHost = draft.host
        settings.vpnID = draft.username
        settings.vpnPassword = draft.password
        settings.vpnPasscode = draft.passcode
        settings.adminPassword = draft.adminPassword

        // The bookmark only exists for a URL that came from the file importer;
        // a path typed or inherited from before is stored as a path alone.
        if draft.tokenFilePath.isEmpty {
            settings.stokenTokenFilePath = ""
            settings.stokenTokenBookmarkData = nil
        } else if let url = pickedTokenURL {
            settings.updateStokenTokenURL(url)
        } else {
            settings.stokenTokenFilePath = draft.tokenFilePath
        }

        settings.useTunneling = draft.useTunneling
        settings.vpnSliceURLs = draft.sliceURLList

        loaded = draft
        pickedTokenURL = nil
        hasStoredAdminPassword = !settings.adminPassword.isEmpty
        saveFeedback = true
        saveFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            saveFeedback = false
            saveFeedbackTask = nil
        }
    }
}

/// An editable, scrollable target list. Edits stay in the settings draft until
/// the pane's Save button is used, just like the other VPN settings.
/// The whole target list as plain text, one per line. Applying replaces the
/// list; nothing is saved until the pane's Save.
private struct SplitTunnelTargetsTextSheet: View {
    let cancel: () -> Void
    let apply: (String) -> Void
    @State private var text: String

    init(initialText: String, cancel: @escaping () -> Void, apply: @escaping (String) -> Void) {
        _text = State(initialValue: initialText)
        self.cancel = cancel
        self.apply = apply
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Edit targets as text").font(.headline)
            Text("One domain or IP range per line. Blank lines are ignored. Applying replaces the list.")
                .font(.system(size: 11)).foregroundStyle(.secondary)
            TextEditor(text: $text)
                .font(.system(size: 12, design: .monospaced))
                .padding(5)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
            HStack {
                Spacer()
                Button("Cancel", action: cancel).keyboardShortcut(.cancelAction)
                Button("Apply") { apply(text) }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(minWidth: 520, minHeight: 420)
    }
}

private struct SplitTunnelTargetsEditor: View {
    @Binding var text: String
    @State private var targets: [String] = []
    @State private var selection = Set<Int>()
    @State private var search = ""
    @State private var showingBulkEditor = false
    @State private var lastWrittenText: String?

    private var visibleIndices: [Int] {
        let query = search.trimmingCharacters(in: .whitespacesAndNewlines)
        return targets.indices.filter { query.isEmpty || targets[$0].localizedCaseInsensitiveContains(query) }
    }

    private var duplicateIndices: Set<Int> {
        let grouped = Dictionary(grouping: targets.indices, by: { targets[$0].trimmingCharacters(in: .whitespaces).lowercased() })
        return Set(grouped.filter { !$0.key.isEmpty }.values.filter { $0.count > 1 }.flatMap { $0 })
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline) {
                Text("vpn-slice targets").font(.system(size: 12.5, weight: .medium))
                Text("\(targets.count) \(targets.count == 1 ? "target" : "targets")")
                    .font(.system(size: 10.5)).foregroundStyle(.tertiary)
                Spacer()
                Button("Edit as Text…") { showingBulkEditor = true }
                .controlSize(.small)
            }

            if targets.count >= 8 {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                    TextField("Filter targets", text: $search).textFieldStyle(.plain)
                }
                .font(.system(size: 11))
                .padding(.horizontal, 8).padding(.vertical, 6)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.1)))
            }

            List(selection: $selection) {
                ForEach(visibleIndices, id: \.self) { index in
                    targetRow(at: index)
                        .tag(index)
                        .listRowBackground(index.isMultiple(of: 2) ? Color.primary.opacity(0.025) : Color.clear)
                }
            }
            .listStyle(.inset)
            .frame(height: min(max(CGFloat(max(targets.count, 4)) * 29, 116), 360))
            .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
            .onDeleteCommand(perform: removeSelection)

            HStack(spacing: 0) {
                Button { addTarget() } label: { barSymbol("plus") }
                    .help("Add target")
                Rectangle().fill(Color.primary.opacity(0.14)).frame(width: 1, height: 14)
                Button(action: removeSelection) { barSymbol("minus") }
                    .disabled(selection.isEmpty)
                    .help("Remove selected targets")
            }
            .buttonStyle(.borderless)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color.primary.opacity(0.12)))
            .fixedSize()
            .padding(.top, 1)
        }
        .onAppear { synchronizeFromText() }
        .onChange(of: text) { _, newValue in
            if newValue == lastWrittenText {
                lastWrittenText = nil
            } else {
                synchronizeFromText()
            }
        }
        .sheet(isPresented: $showingBulkEditor) {
            SplitTunnelTargetsTextSheet(
                initialText: targets.joined(separator: "\n"),
                cancel: { showingBulkEditor = false },
                apply: { newText in
                    targets = normalizedRows(newText)
                    writeTargets()
                    selection.removeAll()
                    showingBulkEditor = false
                }
            )
        }
    }

    private func barSymbol(_ name: String) -> some View {
        Image(systemName: name)
            .font(.system(size: 11, weight: .medium))
            .frame(width: 26, height: 20)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func targetRow(at index: Int) -> some View {
        let value = targets[index]
        let classification = VPNConfigurationDraft.classifySliceTarget(value)
        HStack(spacing: 8) {
            TextField("Enter domain or IP range", text: Binding(
                get: { targets.indices.contains(index) ? targets[index] : "" },
                set: { newValue in
                    guard targets.indices.contains(index) else { return }
                    targets[index] = newValue
                    writeTargets()
                }
            ))
            .textFieldStyle(.plain)
            .font(.system(size: 11.5, design: .monospaced))
            .onSubmit { addTarget(after: index) }

            Text(classification.kind.rawValue.uppercased())
                .font(.system(size: 8, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.primary.opacity(0.06), in: Capsule())

            if !value.trimmingCharacters(in: .whitespaces).isEmpty && !classification.isValid {
                Label("Invalid target", systemImage: "exclamationmark.triangle.fill")
                    .labelStyle(.iconOnly).font(.system(size: 10)).foregroundStyle(.orange)
                    .help("This target is not a valid domain, IP address, or range.")
            }
            if duplicateIndices.contains(index) {
                Label("Duplicate target", systemImage: "doc.on.doc.fill")
                    .labelStyle(.iconOnly).font(.system(size: 9)).foregroundStyle(.secondary)
                    .help("This target appears more than once.")
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("Remove Target", systemImage: "minus", role: .destructive) {
                targets.remove(at: index)
                selection = Set(selection.compactMap { $0 > index ? $0 - 1 : ($0 == index ? nil : $0) })
                writeTargets()
            }
        }
    }

    private func normalizedRows(_ value: String) -> [String] {
        value.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private func synchronizeFromText() {
        let parsed = normalizedRows(text)
        if parsed != targets { targets = parsed }
    }

    private func writeTargets() {
        let value = targets.joined(separator: "\n")
        if text != value {
            lastWrittenText = value
            text = value
        }
    }

    private func addTarget(after index: Int? = nil) {
        let newIndex = min((index.map { $0 + 1 } ?? targets.count), targets.count)
        targets.insert("", at: newIndex)
        selection = [newIndex]
        writeTargets()
    }

    private func removeSelection() {
        for index in selection.sorted(by: >) where targets.indices.contains(index) {
            targets.remove(at: index)
        }
        selection.removeAll()
        writeTargets()
    }
}

// MARK: - Appearance pane

struct AppearanceView: View {
    @ObservedObject private var settings = SettingsManager.shared

    var body: some View {
        SettingsPane(title: "Appearance", subtitle: "Follow the system, or pin a light or dark look") {
            SettingsCard("Theme", note: nil) {
                HStack(spacing: 12) {
                    ForEach(AppTheme.allCases, id: \.self) { theme in
                        ThemeChoiceTile(
                            theme: theme,
                            isSelected: settings.theme == theme,
                            choose: { settings.theme = theme }
                        )
                    }
                }
                .padding(12)
            }
        }
    }
}

/// A miniature window rendered in the theme it selects, so the choice is a
/// picture rather than a word.
private struct ThemeChoiceTile: View {
    let theme: AppTheme
    let isSelected: Bool
    let choose: () -> Void

    @Environment(\.colorScheme) private var ambientScheme

    var body: some View {
        Button(action: choose) {
            VStack(spacing: 8) {
                preview
                HStack(spacing: 5) {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .font(.system(size: 11))
                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary.opacity(0.45))
                    Text(theme.displayName)
                        .font(.system(size: 11.5, weight: isSelected ? .semibold : .regular))
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(isSelected ? Color.accentColor.opacity(0.10) : Color.primary.opacity(0.03))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? Color.accentColor.opacity(0.7) : Color.primary.opacity(0.10),
                                  lineWidth: isSelected ? 1.5 : 1)
            )
        }
        .buttonStyle(.plain)
        .help(theme == .system ? "Follow the macOS appearance" : "Always use the \(theme.displayName.lowercased()) look")
    }

    /// Explicit colours rather than `Color.primary` / dynamic `NSColor`s: the
    /// tile has to draw the *other* theme, which the ambient environment knows
    /// nothing about.
    private var isDark: Bool {
        switch theme {
        case .dark: return true
        case .light: return false
        case .system: return ambientScheme == .dark
        }
    }

    private var pageBackground: Color { isDark ? Color(white: 0.13) : Color(white: 0.99) }
    private var barColor: Color { isDark ? Color(white: 1, opacity: 0.10) : Color(white: 0, opacity: 0.10) }
    private var lineColor: Color { isDark ? Color(white: 1, opacity: 0.22) : Color(white: 0, opacity: 0.16) }

    private var preview: some View {
        VStack(spacing: 0) {
            HStack(spacing: 3) {
                Circle().fill(Color.red.opacity(0.75)).frame(width: 3.5, height: 3.5)
                Circle().fill(Color.yellow.opacity(0.8)).frame(width: 3.5, height: 3.5)
                Circle().fill(Color.green.opacity(0.75)).frame(width: 3.5, height: 3.5)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 5)
            .padding(.vertical, 4)
            .background(barColor)

            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: 3, style: .continuous)
                    .fill(Color.green.opacity(0.8))
                    .frame(height: 13)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(lineColor)
                    .frame(height: 4)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(lineColor)
                    .frame(height: 4)
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(lineColor)
                    .frame(height: 4)
                Spacer(minLength: 0)
            }
            .padding(6)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: 76)
        .background(pageBackground)
        .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12))
        )
        .allowsHitTesting(false)
    }
}

// MARK: - History pane

struct HistoryView: View {
    @State private var history: [ConnectionAttempt] = []
    @State private var showClearAlert = false
    @State private var selectedAttempt: ConnectionAttempt?

    var body: some View {
        SettingsPane(title: "History", subtitle: "Past connection attempts and the log of each one") {
            if history.isEmpty {
                SettingsCard {
                    VStack(spacing: 7) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 22))
                            .foregroundStyle(.tertiary)
                        Text("No connection attempts yet")
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                        Text("The result of every connect shows up here, with its log.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 26)
                }
            } else {
                SettingsCard("Attempts (\(history.count))") {
                    ForEach(Array(history.enumerated()), id: \.element.id) { index, attempt in
                        Button {
                            selectedAttempt = attempt
                        } label: {
                            SettingsRow(label: attempt.host,
                                        caption: Self.formattedDate(attempt.timestamp),
                                        isLast: index == history.count - 1,
                                        controlWidth: 150) {
                                HStack(spacing: 10) {
                                    Spacer(minLength: 0)
                                    SettingsPill(text: SettingsDisplay.connectionStatus(attempt.status).title, tone: Self.tone(for: attempt.status))
                                    Text(attempt.duration.map { Self.formattedDuration($0) } ?? "—")
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                        .frame(width: 56, alignment: .trailing)
                                }
                            }
                        }
                        .buttonStyle(.plain)
                        .contextMenu {
                            Button("Open Log") { selectedAttempt = attempt }
                            Divider()
                            Button("Delete", role: .destructive) { delete(attempt) }
                        }
                    }
                }
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                if !history.isEmpty {
                    Button(role: .destructive) {
                        showClearAlert = true
                    } label: {
                        Label("Clear History", systemImage: "trash")
                    }
                    .help("Delete every recorded attempt")
                }
            }
        }
        .alert("Clear History", isPresented: $showClearAlert) {
            Button("Clear", role: .destructive) {
                ConnectionHistoryManager.shared.clearHistory()
                history = []
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Delete all \(history.count) recorded connection attempts?")
        }
        .sheet(item: $selectedAttempt) { attempt in
            ConnectionDetailView(attempt: attempt)
        }
        .onAppear {
            history = ConnectionHistoryManager.shared.getHistory()
        }
    }

    private func delete(_ attempt: ConnectionAttempt) {
        ConnectionHistoryManager.shared.deleteAttempt(id: attempt.id)
        history = ConnectionHistoryManager.shared.getHistory()
    }

    /// Bridges the pure status mapping to the pill's palette.
    static func tone(for status: String) -> SettingsPill.Tone {
        switch SettingsDisplay.connectionStatus(status).tone {
        case .ok: return .ok
        case .warn: return .warn
        case .error: return .error
        case .neutral: return .neutral
        }
    }

    static func formattedDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func formattedDuration(_ duration: TimeInterval) -> String {
        let formatter = DateComponentsFormatter()
        formatter.allowedUnits = duration >= 3600 ? [.hour, .minute, .second] : [.minute, .second]
        formatter.unitsStyle = .abbreviated
        return formatter.string(from: duration) ?? "—"
    }
}

// MARK: - Connection detail (sheet)

struct ConnectionDetailView: View {
    let attempt: ConnectionAttempt

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top) {
                SettingsPaneHeader(title: attempt.host,
                                   subtitle: HistoryView.formattedDate(attempt.timestamp))
                Spacer(minLength: 12)
                SettingsPill(text: SettingsDisplay.connectionStatus(attempt.status).title, tone: HistoryView.tone(for: attempt.status))
            }
            .padding(.horizontal, SettingsStyle.panePadding)
            .padding(.top, 16)
            .padding(.bottom, 12)

            Divider().opacity(0.5)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    SettingsCard("Attempt") {
                        SettingsRow(label: "Host") {
                            SettingsMonoValue(value: attempt.host)
                        }
                        SettingsRow(label: "Started") {
                            Text(HistoryView.formattedDate(attempt.timestamp))
                                .font(.system(size: 11.5))
                                .foregroundStyle(.secondary)
                        }
                        SettingsRow(label: "Duration", isLast: true) {
                            Text(attempt.duration.map { HistoryView.formattedDuration($0) } ?? "—")
                                .font(.system(size: 11.5, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                    }

                    SettingsCard("Log") {
                        VStack(alignment: .leading, spacing: 6) {
                            ScrollView {
                                Text(attempt.logOutput.isEmpty ? "(no output)" : attempt.logOutput)
                                    .font(.system(size: 10, design: .monospaced))
                                    .textSelection(.enabled)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(8)
                            }
                            .frame(height: 260)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(Color(nsColor: .textBackgroundColor))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(Color.primary.opacity(0.12))
                            )

                            HStack {
                                Text("\(attempt.logOutput.components(separatedBy: .newlines).count) lines")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                                Spacer()
                                CopyFeedbackButton(title: "Copy Log", value: attempt.logOutput)
                                .controlSize(.small)
                                .disabled(attempt.logOutput.isEmpty)
                            }
                        }
                        .padding(SettingsStyle.rowPaddingH)
                    }
                }
                .padding(.horizontal, SettingsStyle.panePadding)
                .padding(.vertical, 14)
                .frame(maxWidth: SettingsStyle.contentMaxWidth, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(width: 620, height: 540)
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") { dismiss() }
            }
        }
    }
}
