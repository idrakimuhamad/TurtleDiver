import AppKit
import SwiftUI
import CoreImage.CIFilterBuiltins

// MARK: - Dashboard View

/// Same-Wi-Fi sharing controls hosted in the Devices section.
struct DashboardView: View {
    @ObservedObject private var controller = EngineController.shared
    @ObservedObject private var settings = SettingsManager.shared
    @State private var revealSharePassword = false
    @State private var confirmPasswordReset = false
    @State private var showSetupSteps = false
    @State private var revealShareQR = false
    @State private var revealTailnetQR = false

    var body: some View {
        shareSection.onDisappear {
            revealShareQR = false
            revealTailnetQR = false
        }
    }

    // MARK: Share with a device

    private var shareSection: some View {
        VStack(alignment: .leading, spacing: 14) {
            Toggle("Share with a device", isOn: $settings.shareWithDevice)
                .padding(.vertical, 4)

            if settings.shareWithDevice {
                Label(shareStatus, systemImage: shareStatusSymbol)
                    .font(.system(size: 11))
                    .foregroundStyle(shareStatusColor)

                    if controller.tailnetShareState != .notInstalled {
                    LabeledContent("Tailscale") {
                        Label(tailnetShareStatus, systemImage: tailnetShareStatusSymbol)
                            .font(.system(size: 11))
                            .foregroundStyle(tailnetShareStatusColor)
                    }
                    Text("Works on iPhone and iPad over Wi-Fi only, not on cellular.")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    Text("If the setup URL uses HTTP, iOS may not accept it as an automatic proxy configuration; use the manual server and port instead.")
                        .font(.system(size: 11)).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let tailnetURL = controller.tailnetPACURL {
                        LabeledContent("Tailscale Setup URL") { shareCopyValue(tailnetURL) }
                        Button(revealTailnetQR ? "Hide setup QR" : "Reveal setup QR") { revealTailnetQR.toggle() }
                        if revealTailnetQR { SetupQRCodeView(value: tailnetURL).frame(width: 150, height: 150) }
                    }
                    if !tailnetRefusedClients.isEmpty {
                        Text("TAILSCALE DEVICES REFUSED").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                        ForEach(tailnetRefusedClients, id: \.address) { client in
                            HStack(spacing: 7) {
                                Text(client.address).font(.system(size: 10, design: .monospaced))
                                Text("· \(client.attempts) \(client.attempts == 1 ? "attempt" : "attempts") · \(client.lastAttempt, style: .relative) ago")
                                    .font(.system(size: 10)).foregroundStyle(.secondary)
                            }
                        }
                        Text("Sign the phone in to the same Tailscale account as this Mac.")
                            .font(.system(size: 10)).foregroundStyle(.tertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }

                if case let .active(host, port) = controller.shareState {
                    LabeledContent("Server") { shareCopyValue(host) }
                    LabeledContent("Port") { shareCopyValue(String(port)) }
                    if let setupURL = controller.sharePACURL {
                        LabeledContent("Setup URL") { shareCopyValue(setupURL) }
                        Button(revealShareQR ? "Hide setup QR" : "Reveal setup QR") { revealShareQR.toggle() }
                        if revealShareQR { SetupQRCodeView(value: setupURL).frame(width: 150, height: 150) }
                    }
                    LabeledContent("Username") {
                        Text(controller.shareUsername).font(.system(size: 11, design: .monospaced))
                    }
                    LabeledContent("Password") {
                        if let password = controller.sharePassword {
                            HStack(spacing: 6) {
                                Text(revealSharePassword ? password : String(repeating: "•", count: 10))
                                    .font(.system(size: 11, design: .monospaced))
                                Button { revealSharePassword.toggle() } label: {
                                    Image(systemName: revealSharePassword ? "eye.slash" : "eye")
                                }.help(revealSharePassword ? "Hide password" : "Show password")
                                Button { copyShareValue(password) } label: {
                                    Image(systemName: "doc.on.doc")
                                }.help("Copy password")
                                Button("Regenerate…") { confirmPasswordReset = true }
                            }
                            .buttonStyle(.borderless)
                            .font(.system(size: 10))
                        } else {
                            Label(controller.sharePasswordError ?? "Password unavailable.", systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.orange)
                        }
                    }
                    if controller.sharePassword != nil, let error = controller.sharePasswordError {
                        Label(error, systemImage: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(.orange)
                    }

                    DisclosureGroup("Setup instructions", isExpanded: $showSetupSteps) {
                        VStack(alignment: .leading, spacing: 7) {
                            Text("Automatic (recommended): On the phone, open Wi-Fi settings for this network, choose Proxy › Automatic / Auto-config, then paste the Setup URL. Only traffic that needs the VPN goes through the Mac; the rest goes direct from the phone.")
                            Text("Manual: Choose Proxy › Manual and enter the Server and Port above. On iPhone or iPad, turn on Authentication and enter the username and password.")
                            Text("Android can't save a proxy password: open any site on the phone, then allow it below. On iPhone or iPad, enter the username and password when asked the first time.")
                            Text("If the Mac sleeps or sharing stops, iPhones may lose connection until it is back; Android goes direct. Regenerating the password changes the Setup URL, so update it on the phone.")
                        }
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.top, 5)
                    }
                    .font(.system(size: 11, weight: .medium))

                    if !lanRefusedClients.isEmpty {
                        Text("NEEDS APPROVAL").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                        ForEach(lanRefusedClients, id: \.address) { client in
                            HStack(spacing: 7) {
                                Text(client.address).font(.system(size: 10, design: .monospaced))
                                Text("· \(client.attempts) \(client.attempts == 1 ? "attempt" : "attempts") · \(client.lastAttempt, style: .relative) ago")
                                    .font(.system(size: 10)).foregroundStyle(.secondary)
                                Spacer(minLength: 4)
                                Button("Allow") { controller.allowShareClient(client.address) }.controlSize(.small)
                            }
                        }
                    }
                    if !settings.shareAllowedClients.isEmpty {
                        Text("ALLOWED DEVICES").font(.system(size: 9, weight: .bold)).foregroundStyle(.tertiary)
                        ForEach(settings.shareAllowedClients, id: \.self) { address in
                            HStack {
                                Text(address).font(.system(size: 10, design: .monospaced))
                                Spacer()
                                Button("Remove") { controller.removeShareClient(address) }
                                    .controlSize(.small).buttonStyle(.borderless)
                            }
                        }
                    }
                    Text("Only traffic that uses the Wi-Fi proxy is routed. Browsers and most apps do; some games and apps ignore it.")
                        .font(.system(size: 10)).foregroundStyle(.tertiary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

        }
        .alert("Regenerate the share password?", isPresented: $confirmPasswordReset) {
            Button("Cancel", role: .cancel) {}
            Button("Regenerate", role: .destructive) { controller.regenerateSharePassword() }
        } message: {
            Text("Update the password and Setup URL on any phones using this share.")
        }
    }

    private var shareStatus: String {
        switch controller.shareState {
        case .off: return "Starting…"
        case .waitingForEngine: return "Waiting for the proxy engine"
        case .waitingForTunnel: return "Waiting for VPN connection"
        case .noNetwork: return "No Wi-Fi or Ethernet address found"
        case .active: return "Ready on your local network"
        case .failed(let message): return "Sharing failed: \(message)"
        }
    }

    private var shareStatusSymbol: String {
        if case .active = controller.shareState { return "checkmark.circle.fill" }
        if case .failed = controller.shareState { return "exclamationmark.triangle.fill" }
        return "hourglass"
    }

    private var shareStatusColor: Color {
        if case .active = controller.shareState { return .green }
        if case .failed = controller.shareState { return .orange }
        return .secondary
    }

    private var tailnetShareStatus: String {
        switch controller.tailnetShareState {
        case .notInstalled: return "Tailscale is not installed"
        case .waitingForEngine: return "Waiting for the proxy engine"
        case .waitingForTunnel: return "Waiting for VPN connection"
        case .checking: return "Checking…"
        case .tailscaleNotRunning: return "Tailscale is not running"
        case .noAddress: return "No Tailscale address found"
        case .active: return "Ready on your tailnet"
        case .failed(let message): return "Sharing failed: \(message)"
        }
    }

    private var tailnetShareStatusSymbol: String {
        if case .active = controller.tailnetShareState { return "checkmark.circle.fill" }
        if case .failed = controller.tailnetShareState { return "exclamationmark.triangle.fill" }
        return "hourglass"
    }

    private var tailnetShareStatusColor: Color {
        if case .active = controller.tailnetShareState { return .green }
        if case .failed = controller.tailnetShareState { return .orange }
        return .secondary
    }

    /// Devices the LAN listener refused: an Allow button can approve these.
    private var lanRefusedClients: [RefusedClient] {
        controller.shareRefusedClients.filter { !$0.viaTailnet }
    }

    /// Peers the tailnet listener refused. They need a Tailscale sign-in, not an
    /// Allow button: the LAN allow-list does nothing on that listener.
    private var tailnetRefusedClients: [RefusedClient] {
        controller.shareRefusedClients.filter(\.viaTailnet)
    }

    private func shareCopyValue(_ value: String) -> some View {
        HStack(spacing: 5) {
            Text(value).font(.system(size: 11, design: .monospaced))
                .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                .frame(minWidth: 0, maxWidth: .infinity, alignment: .trailing)
            Button { copyShareValue(value) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless).help("Copy")
        }
    }

    private func copyShareValue(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

}

private struct SetupQRCodeView: View {
    let value: String
    private let context = CIContext()
    var body: some View {
        let filter = CIFilter.qrCodeGenerator()
        let image = {
            filter.message = Data(value.utf8)
            filter.correctionLevel = "M"
            return filter.outputImage.flatMap { context.createCGImage($0.transformed(by: CGAffineTransform(scaleX: 8, y: 8)), from: $0.extent.applying(CGAffineTransform(scaleX: 8, y: 8))) }
        }()
        return Group {
            if let image { Image(decorative: image, scale: 1).interpolation(.none).resizable() }
        }.accessibilityLabel("Setup QR code; contains a private setup URL")
    }
}

struct ExitNodeControls: View {
    @ObservedObject private var controller = EngineController.shared
    @ObservedObject private var settings = SettingsManager.shared
    private var failed: Bool {
        if case .failed = controller.exitNodeState { return true }
        return false
    }
    private var status: String {
        switch controller.exitNodeState {
        case .off: "Off"
        case .notInstalled: "Tailscale is not installed"
        case .waitingForTunnel: "Waiting for VPN connection"
        case .checking: "Checking"
        case .advertising: "Advertising"
        case .waitingForApproval: "Waiting for approval in admin console"
        case .failed(let message): message
        }
    }
    private var symbol: String {
        switch controller.exitNodeState {
        case .off: "circle"
        case .advertising: "checkmark.circle"
        case .failed, .notInstalled: "exclamationmark.triangle"
        case .waitingForTunnel, .checking, .waitingForApproval: "clock"
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if controller.isTailscaleInstalled {
                Toggle("Use this Mac as an exit node while the VPN is connected", isOn: $settings.tailscaleExitNode)
            } else {
                Text("Install Tailscale to offer this Mac as an exit node.").foregroundStyle(.secondary)
            }
            if failed || (controller.isTailscaleInstalled && settings.tailscaleExitNode) {
                MainStatusLabel(title: status, symbol: symbol)
            }
            if controller.isTailscaleInstalled && settings.tailscaleExitNode {
                if case .waitingForApproval = controller.exitNodeState {
                    Link("Approve in the admin console", destination: URL(string: "https://login.tailscale.com/admin/machines")!)
                }
                Text("The phone's traffic leaves through this Mac and is not matched against your routing rules. The Mac must stay awake. On the phone, use Tailscale's Use Exit Node and Stop Using Exit Node actions.")
                    .foregroundStyle(.secondary)
                Text("Traffic may bypass the VPN. Check an address only reachable through the VPN; the public IP matches the VPN only when all traffic goes through it.")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
