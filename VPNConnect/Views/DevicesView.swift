import AppKit
import CoreImage
import SwiftUI

struct DevicesView: View {
    @ObservedObject private var remote = RemoteAccessController.shared
    @ObservedObject private var vpn = VPNManager.shared
    @State private var showEnableConfirmation = false
    @State private var showRemoveConfirmation = false
    @AppStorage("remoteAccessSetupProgress") private var setupProgressData = Data()
    @State private var setupExpansionOverride: Bool?
    @State private var signInPreparing = false

    private var isSetupExpanded: Bool {
        setupExpansionOverride ?? !shouldCollapseSetup
    }

    static let enableWarning = "Devices allowed by your tailnet policy can reach these addresses. TurtleDiver’s rules and same-owner check do not apply. A background helper starts at login."
    private var shouldCollapseSetup: Bool {
        RemoteAccessSetupProgress.shouldCollapse(setupProgressData, for: remote.setupContext)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                MainSectionHeader(title: "Devices", subtitle: "Choose what your phone can reach")
                MainDesignCard {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Remote Access").font(.title2.weight(.semibold))
                                Text("Selected routes over Wi-Fi and cellular").foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("Remote Access", isOn: Binding(get: { remote.isEnabled }, set: { on in
                                if on { showEnableConfirmation = true }
                                else { remote.setEnabled(on) }
                            })).labelsHidden().accessibilityLabel("Remote Access")
                        }
                        MainStatusLabel(title: remote.phase == .starting && signInPreparing
                                            ? "Remote Access · Preparing sign-in…"
                                            : "Remote Access · \(RemoteAccessPresentation.title(remote.phase))",
                                        symbol: RemoteAccessPresentation.symbol(remote.phase),
                                        isWorking: RemoteAccessPresentation.isWorking(remote.phase))
                        path
                        phaseAction
                        setupAssistant
                        if remote.isEnabled && remote.phase != .off {
                            ForEach(remote.checks) { check in
                                VStack(alignment: .leading, spacing: 4) {
                                    MainStatusLabel(title: "\(check.title) · \(check.detail)", symbol: checkSymbol(check.state))
                                    if check.state == .failed || check.state == .waiting {
                                        Text(checkTroubleshooting(check.id)).font(.caption).foregroundStyle(.secondary).padding(.leading, 28)
                                    }
                                }
                            }
                            if !remote.routes.isEmpty && remote.setupContext != nil && (remote.phase == .ready || remote.phase == .waitingForApproval)
                                && !(isSetupExpanded && resolvedStep(RemoteAccessSetupProgress.load(setupProgressData, for: remote.setupContext).step) == 3) {
                                Text("Shared routes").font(.headline)
                                ForEach(remote.routes) { route in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(route.cidr ?? route.source).font(.system(.body, design: .monospaced))
                                        Text(routeDescription(route)).foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 4)
                                }
                            }
                            if let lastSync = remote.lastSync { Text("Last sync: \(lastSync.formatted())") }
                            if let keyExpiry = remote.keyExpiry { Text("Key expires: \(keyExpiry.formatted())") }
                            Button("Sync Now") { remote.syncNow() }.disabled(remote.phase == .syncing)
                        }
                        // Outside the enabled block: removing the router turns the
                        // feature off, and its sign-out warning must still show.
                        ForEach(remote.warnings, id: \.self) { warning in
                            Label(warning, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                        }
                        removeRouterAction
                    }
                }
                MainDesignCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Same Wi-Fi sharing").font(.title3.weight(.semibold))
                        Text("Share selected proxy traffic with devices on the same Wi-Fi network.").foregroundStyle(.secondary)
                        DashboardView()
                    }
                }
                MainDesignCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Send all phone traffic").font(.title3.weight(.semibold))
                        Text("Exit node sends all traffic through this Mac, not just selected routes. It may bypass the VPN and its routing rules.")
                            .foregroundStyle(.secondary)
                        ExitNodeControls()
                    }
                }
            }
            .padding(.horizontal, 24).padding(.bottom, 28)
        }
        .alert("Enable Remote Access?", isPresented: $showEnableConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Enable") { remote.setEnabled(true) }
        } message: {
            Text(Self.enableWarning)
        }
        .alert("Remove Router?", isPresented: $showRemoveConfirmation) {
            Button("Cancel", role: .cancel) {}
            Button("Remove Router", role: .destructive) {
                Task {
                    await remote.removeRouter()
                    setupProgressData = Data()
                    setupExpansionOverride = nil
                    signInPreparing = false
                }
            }
        } message: {
            Text("This removes the router and deletes its Tailscale sign-in. You will need to sign in again to set it up.")
        }
        .onAppear { setupExpansionOverride = nil }
        .onChange(of: shouldCollapseSetup) { setupExpansionOverride = nil }
        .onChange(of: remote.phase) { _, phase in
            if phase != .starting { signInPreparing = false }
        }
    }

    @ViewBuilder private var removeRouterAction: some View {
        if remote.isEnabled {
            Button("Remove Router…", role: .destructive) { showRemoveConfirmation = true }
        } else {
            Button("Remove Router…") { showRemoveConfirmation = true }
                .buttonStyle(.plain).foregroundStyle(.secondary)
        }
    }

    private var path: some View {
        HStack(spacing: 0) {
            MainPathHop(title: "Phone", state: shortState(for: "phone"), symbol: "iphone", detail: checkDetail(for: "phone"))
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            MainPathHop(title: "Tailscale", state: shortState(for: "signin"), symbol: "point.3.connected.trianglepath.dotted", detail: checkDetail(for: "signin"))
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            MainPathHop(title: "Home Mac", state: shortState(for: "router"), symbol: "desktopcomputer", detail: checkDetail(for: "router"))
            Image(systemName: "arrow.right").foregroundStyle(.secondary)
            MainPathHop(title: "VPN", state: vpnPathState, symbol: "lock.shield", detail: vpnPathDetail)
        }
    }

    @ViewBuilder private var phaseAction: some View {
        switch remote.phase {
        case .off:
            Text("Turn on Remote Access to begin guided setup.").foregroundStyle(.secondary)
        case .toolsMissing:
            VStack(alignment: .leading, spacing: 8) {
                Text("Install or update the supported Homebrew pair yourself—not the Tailscale app—then select Sync Now.")
                copyable("brew install tailscale")
                Link("Homebrew: tailscale", destination: URL(string: "https://formulae.brew.sh/formula/tailscale")!)
            }
        case .needsSplitTunneling:
            Button("Open VPN Settings to adjust split tunneling") { (NSApp.delegate as? AppDelegate)?.openSettingsRoute(.vpn) }
        case .starting, .syncing:
            EmptyView()
        case .needsSignIn:
            Text(remote.canOpenSignIn ? "Use the link in step 2 to finish signing in through your browser." : "Go to step 2 to begin sign-in.")
                .foregroundStyle(.secondary)
        case .waitingForVPN:
            Button("Open Overview to connect the VPN") { (NSApp.delegate as? AppDelegate)?.openSettingsRoute(.overview) }
        case .waitingForApproval:
            VStack(alignment: .leading, spacing: 8) {
                Text("Waiting for administrator approval.").foregroundStyle(.secondary)
                if let detail = checkDetail(for: "approval") { Text(detail) }
                if let detail = checkDetail(for: "signin") { Text(detail).foregroundStyle(.secondary) }
            }
        case .ready:
            EmptyView()
        case .failed(let reason):
            VStack(alignment: .leading, spacing: 8) {
                Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(.secondary)
                if remote.toolsCompatibilityError != nil {
                    Text("Install or update the supported Homebrew pair yourself, then select Sync Now.")
                    copyable("brew install tailscale")
                }
            }
        }
    }

    private var setupAssistant: some View {
        let progress = RemoteAccessSetupProgress.load(setupProgressData, for: remote.setupContext)
        let step = resolvedStep(progress.step)
        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Remote Access Setup Assistant").font(.headline)
                    Text(isSetupExpanded ? "Step \(step) of 6 · \(stepTitle(step))" : "Setup guide · collapsed")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Button(isSetupExpanded ? "Collapse" : "Reopen") { setupExpansionOverride = !isSetupExpanded }.buttonStyle(.plain)
            }
            if isSetupExpanded {
                HStack(spacing: 5) {
                    ForEach(1...6, id: \.self) { number in
                        Button {
                            setupExpansionOverride = true
                            updateProgress { $0.step = number }
                        } label: {
                            Text("\(number)").font(.caption.weight(.semibold)).frame(width: 25, height: 25)
                                .background(number == step ? Color.accentColor : Color.secondary.opacity(0.12), in: Circle())
                                .foregroundStyle(number == step ? Color.white : Color.primary)
                        }
                        .buttonStyle(.plain).accessibilityLabel("Go to step \(number)")
                    }
                }
                Group {
                    switch step {
                    case 1:
                        installStep
                    case 2:
                        routerStep
                    case 3:
                        approvalStep
                    case 4:
                        dnsStep
                    case 5:
                        phoneStep
                    default:
                        testStep
                    }
                }
                .font(.callout)
                HStack {
                    Button("Back") { updateProgress { $0.step = max(1, step - 1) } }.disabled(step <= 1)
                    Button("Next") { updateProgress { $0.step = min(6, step + 1) } }.disabled(step >= 6)
                }
            }
        }
        .padding(12).background(Color.secondary.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
    }

    private var websiteBinding: Binding<String> {
        Binding(get: { RemoteAccessSetupProgress.load(setupProgressData, for: remote.setupContext).website },
                set: { host in
                    guard let context = remote.setupContext, host.isEmpty || context.websites.contains(host) else { return }
                    updateProgress { $0.selectWebsite(host) }
                })
    }

    private func progressBinding(_ keyPath: WritableKeyPath<RemoteAccessSetupProgress, Bool>) -> Binding<Bool> {
        Binding(get: { RemoteAccessSetupProgress.load(setupProgressData, for: remote.setupContext)[keyPath: keyPath] },
                set: { value in
                    guard remote.setupContext != nil else { return }
                    updateProgress { $0[keyPath: keyPath] = value }
                })
    }

    private func networkProgressBinding(_ keyPath: WritableKeyPath<RemoteAccessSetupProgress, Bool>) -> Binding<Bool> {
        Binding(get: { RemoteAccessSetupProgress.load(setupProgressData, for: remote.setupContext)[keyPath: keyPath] },
                set: { value in
                    guard remote.setupContext != nil,
                          !RemoteAccessSetupProgress.load(setupProgressData, for: remote.setupContext).website.isEmpty else { return }
                    updateProgress { $0[keyPath: keyPath] = value }
                })
    }

    private func updateProgress(_ change: (inout RemoteAccessSetupProgress) -> Void) {
        var progress = RemoteAccessSetupProgress.load(setupProgressData, for: remote.setupContext)
        change(&progress)
        setupProgressData = progress.encoded(for: remote.setupContext, preserving: setupProgressData)
    }

    private func resolvedStep(_ stored: Int) -> Int {
        guard stored == 0 else { return min(6, max(1, stored)) }
        switch remote.phase {
        case .off, .toolsMissing: return 1
        case .needsSignIn: return 2
        case .waitingForVPN, .waitingForApproval, .needsSplitTunneling, .starting, .syncing: return 3
        case .ready:
            let progress = RemoteAccessSetupProgress.load(setupProgressData, for: remote.setupContext)
            if !progress.dnsConfirmed { return 4 }
            if !progress.phoneConfirmed { return 5 }
            return 6
        case .failed: return 1
        }
    }

    private func stepTitle(_ step: Int) -> String {
        ["Install tools", "Sign in", "Approve routes", "Configure DNS", "Set up iPhone", "Test access"][step - 1]
    }

    private var installStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Install or update the matching supported Homebrew pair: tailscale and tailscaled. TurtleDiver manages its own router on this Mac; this is separate from the Tailscale app.")
            Text("Supported Tailscale versions: \(RemoteRouterVersion.supportedList)").foregroundStyle(.secondary)
            copyable("brew install tailscale")
            copyable("brew upgrade tailscale")
            Link("Homebrew", destination: URL(string: "https://brew.sh")!)
            Link("Tailscale formula", destination: URL(string: "https://formulae.brew.sh/formula/tailscale")!)
            Text("Use the first command to install or the second to update. Check the formula version first. Turn on Remote Access for automatic checks, or choose Sync Now to check again.").foregroundStyle(.secondary)
        }
    }

    private var routerStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("TurtleDiver creates a separate Tailscale device on this Mac to share selected routes. Sign it in to the same tailnet as your iPhone, even if the Mac app is already signed in.")
            if let name = remote.setupContext?.routerName { Text("Router node: \(name)").fontWeight(.medium) }
            if case .needsSignIn = remote.phase {
                if remote.canOpenSignIn { Button("Open sign-in page") { remote.openSignInPage() } }
                else {
                    Button("Begin sign in") {
                        remote.beginSignIn()
                        signInPreparing = remote.phase == .starting
                    }
                }
            }
        }
    }

    private var approvalStep: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("In Machines, select this router and open Subnets. Select the routes you want to approve, then choose Save. You can continue setup while other routes await approval.")
            if let name = remote.setupContext?.routerName { Text("Router node: \(name)").fontWeight(.medium) }
            if remote.setupContext == nil {
                Text("No current setup plan is available. Pending routes are not yet advertised; skipped routes were not shared. Review the current node in the admin console before approving anything.").foregroundStyle(.secondary)
            } else if remote.routes.isEmpty { Text("No route details are currently available. Sync this Mac, then review the node in the admin console.").foregroundStyle(.secondary) }
            else {
                ForEach(remote.routes) { route in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(route.cidr ?? route.source).font(.system(.body, design: .monospaced))
                        Text("Source: \(route.source) · \(routeDescription(route))").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Link("Machines and route settings", destination: URL(string: "https://login.tailscale.com/admin/machines")!)
        }
    }

    private var dnsStep: some View {
        return VStack(alignment: .leading, spacing: 8) {
            Text("In DNS → Nameservers, choose Add nameserver → Custom, enter a server IP, enable Restrict to domain, enter its domain, then Save. Repeat for each server/domain pair; do not add these as global nameservers.")
            Text("Suggested nameserver IPs").fontWeight(.semibold)
            if remote.setupContext == nil { Text("No current setup plan; server suggestions are hidden.").foregroundStyle(.secondary) }
            else if remote.dnsServers.isEmpty { Text("No nameserver suggestions detected.").foregroundStyle(.secondary) }
            if remote.setupContext != nil { ForEach(remote.dnsServers, id: \.self) { copyable($0) } }
            Text("Suggested restricted domains").fontWeight(.semibold)
            if remote.setupContext != nil && remote.splitDNSDomains.isEmpty { Text("No split-DNS domains detected.").foregroundStyle(.secondary) }
            if remote.setupContext != nil { ForEach(remote.splitDNSDomains, id: \.self) { copyable($0) } }
            Link("Open DNS settings", destination: URL(string: "https://login.tailscale.com/admin/dns")!)
            Toggle("I confirmed split DNS manually", isOn: progressBinding(\.dnsConfirmed)).disabled(remote.setupContext == nil)
        }
    }

    private var phoneStep: some View {
        return VStack(alignment: .leading, spacing: 8) {
            Text("On iPhone, install Tailscale, sign in to the same tailnet, then connect. Do not select an exit node.")
            Link("Get Tailscale for iPhone", destination: Self.appStoreURL)
            if let image = Self.phoneQRCode { HStack { Spacer(); Image(nsImage: image).interpolation(.none).resizable().frame(width: 148, height: 148).padding(16).background(Color.white).accessibilityLabel("QR code for the official Tailscale iPhone app"); Spacer() } }
            Text("Optional: tap your profile picture in Tailscale → VPN On Demand. Enable it and choose when to connect on Wi-Fi and cellular.").foregroundStyle(.secondary)
            Toggle("I completed iPhone setup manually", isOn: progressBinding(\.phoneConfirmed)).disabled(remote.setupContext == nil)
        }
    }

    private var testStep: some View {
        let progress = RemoteAccessSetupProgress.load(setupProgressData, for: remote.setupContext)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Choose a site. On iPhone, turn Wi-Fi off and open the site in Safari over cellular. Then join Wi-Fi and reload the site. Confirm each result here. Mac checks and online devices don’t prove phone access.")
            if let context = remote.setupContext {
                if context.websites.isEmpty { Text("No configured websites are available to test.").foregroundStyle(.secondary) }
                else {
                    Picker("Website to test", selection: websiteBinding) {
                        Text("Choose a website").tag("")
                        ForEach(context.websites, id: \.self) { Text($0).tag($0) }
                    }
                    if progress.website.isEmpty { Text("Select a website before confirming network tests.").font(.caption).foregroundStyle(.secondary) }
                }
            } else { Text("Website choices and confirmations are unavailable until a setup plan is ready.").foregroundStyle(.secondary) }
            Toggle("I opened the selected site on cellular", isOn: networkProgressBinding(\.cellularConfirmed))
                .disabled(remote.setupContext == nil || progress.website.isEmpty)
            Toggle("I opened the selected site on Wi-Fi", isOn: networkProgressBinding(\.wifiConfirmed))
                .disabled(remote.setupContext == nil || progress.website.isEmpty)
            Text("If the site fails: for a DNS error, check that each nameserver is restricted to the matching domain, then save. For a connection failure, confirm the iPhone is signed in to the same tailnet and connected, and that this exact route is approved; then retry the site.").font(.caption).foregroundStyle(.secondary)
            ForEach(remote.phones) { phone in
                MainStatusLabel(title: "\(phone.name) · \(phone.online ? "Online" : "Offline") · \(phone.os) (peer status only)", symbol: phone.online ? "iphone" : "iphone.slash")
            }
        }
    }

    private static let appStoreURL = URL(string: "https://apps.apple.com/app/tailscale/id1470499037")!
    private static let phoneQRCode: NSImage? = {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(Self.appStoreURL.absoluteString.utf8), forKey: "inputMessage")
        filter.setValue("H", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)),
              let cgImage = CIContext().createCGImage(output, from: output.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
    }()

    private func checkTroubleshooting(_ id: String) -> String {
        switch id {
        case "tools": "Install or upgrade both tailscale and tailscaled from the supported Homebrew formula, then choose Sync Now."
        case "router": "Confirm Remote Access is enabled and let TurtleDiver manage its separate router; use Sync Now to refresh this check."
        case "signin": "Use step 2 to finish signing this Mac’s separate router into the intended tailnet; if machine approval is requested, approve that node in Machines."
        case "vpn": "Connect the VPN and make sure split tunneling is enabled in VPN Settings, then refresh the check."
        case "routes": "Review the route plan and VPN state. If routes are being withdrawn after a VPN failure, keep Remote Access off until the VPN is restored; do not restart the router."
        case "approval": "In Machines, open this router’s route settings, select each intended subnet, and save. Check partial and pending routes individually."
        case "phone": "This check cannot establish iPhone site access. Sign in to the same tailnet on iPhone and test the chosen site on both networks in step 6."
        default: "Review the related setup step and its source details, then select Sync Now to refresh Mac checks."
        }
    }

    private func shortState(for id: String) -> String {
        guard let check = remote.checks.first(where: { $0.id == id }) else { return "Unknown" }
        return switch check.state {
        case .ok: "OK"
        case .waiting: "Waiting"
        case .failed: "Problem"
        case .unknown: "Unknown"
        }
    }
    private func checkDetail(for id: String) -> String? { remote.checks.first(where: { $0.id == id })?.detail }
    private var vpnPathState: String {
        switch vpn.status {
        case .connected: "Connected"
        case .connecting: "Connecting"
        case .disconnected: "Off"
        case .disconnecting: "Stopping"
        case .error: "Problem"
        }
    }
    private var vpnPathDetail: String? {
        switch vpn.status {
        case .error(let message): message
        case .connected, .disconnected: vpn.status == .connected ? "VPN connected" : "VPN not connected"
        case .connecting: "VPN is connecting"
        case .disconnecting: "VPN is disconnecting"
        }
    }
    private func checkSymbol(_ state: RemoteAccessCheck.State) -> String {
        switch state {
        case .ok: "checkmark.circle"
        case .waiting: "clock"
        case .failed: "exclamationmark.triangle"
        case .unknown: "questionmark.circle"
        }
    }
    private func routeDescription(_ route: RemoteAccessRoute) -> String {
        switch route.state {
        case .pending: "Pending"
        case .advertised: "Advertised · approval not confirmed"
        case .approved: "Approved"
        case .skipped(let reason): "Skipped: \(reason)"
        }
    }
    private func copyable(_ value: String) -> some View {
        CopyableValueRow(value: value)
    }
}

private struct CopyableValueRow: View {
    let value: String
    var body: some View {
        HStack {
            Text(value).font(.system(.body, design: .monospaced)).textSelection(.enabled)
            Spacer()
            CopyFeedbackButton(title: "Copy", value: value, accessibilityLabel: "Copy \(value)")
        }
    }
}
