import AppKit
import SwiftUI

struct OverviewView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject private var vpn = VPNManager.shared
    @ObservedObject private var settings = SettingsManager.shared
    @ObservedObject private var engine = EngineController.shared
    @ObservedObject private var updates = UpdateModel.shared
    @ObservedObject private var remote = RemoteAccessController.shared
    let setEngineEnabled: (Bool) -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                MainSectionHeader(title: "Overview", subtitle: "Your connection, routing and devices")
                MainDesignCard {
                    HStack(spacing: 18) {
                        VStack(alignment: .leading, spacing: 8) {
                            MainStatusLabel(title: statusTitle, symbol: statusSymbol,
                                            isWorking: vpn.status == .connecting || vpn.status == .disconnecting,
                                            statusFont: .title2.weight(.semibold))
                                .accessibilityLabel("VPN status").accessibilityValue(statusTitle)
                            if let detail = connectionDetail { Text(detail).foregroundStyle(.secondary) }
                            if vpn.status == .connected {
                                Text(vpn.durationString).font(.system(.title3, design: .monospaced))
                                    .accessibilityLabel("Connection duration").accessibilityValue(vpn.durationString)
                            }
                            if case .error(let message) = vpn.status {
                                Text(message).font(.callout).foregroundStyle(.secondary)
                            }
                        }
                        Spacer()
                        connectionAction
                    }
                }
                if let offer = updates.offer {
                    Button { (NSApp.delegate as? AppDelegate)?.openSettingsRoute(.updates) } label: {
                        Label("TurtleDiver \(offer.version.description) is available", systemImage: "arrow.down.circle")
                    }.buttonStyle(.plain)
                }
                HStack(alignment: .top, spacing: 16) {
                    MainDesignCard {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Traffic this session").font(.headline)
                            metric("Sent", bytes(engine.requests.reduce(0) { $0 + $1.bytesToDestination }), symbol: "arrow.up")
                            metric("Received", bytes(engine.requests.reduce(0) { $0 + $1.bytesToClient }), symbol: "arrow.down")
                            Text("Totals include finished relays in the retained request list.")
                                .font(.callout).foregroundStyle(.secondary)
                        }
                    }
                    MainDesignCard {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Proxy engine").font(.headline)
                            MainStatusLabel(title: engine.engineRunning ? "Running" : "Off", symbol: engine.engineRunning ? "checkmark.circle" : "circle")
                            if engine.engineRunning {
                                Text("HTTP \(engine.httpPort.map(String.init) ?? "Unknown") · SOCKS5 \(engine.socks5Port.map(String.init) ?? "Unknown")")
                                    .font(.system(.body, design: .monospaced))
                            }
                            if let error = engine.lastError { Text(error).foregroundStyle(.secondary) }
                        }
                    }
                }
                MainDesignCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Profile and split routes").font(.headline)
                        Label(ProfileManager.shared.activeProfile.name, systemImage: "person.crop.rectangle")
                        if settings.vpnSliceURLs.isEmpty {
                            Text("No split routes configured").foregroundStyle(.secondary)
                        } else {
                            ForEach(Array(settings.vpnSliceURLs.prefix(5)), id: \.self) { Text($0).font(.system(.body, design: .monospaced)) }
                            if settings.vpnSliceURLs.count > 5 { Text("And \(settings.vpnSliceURLs.count - 5) more") }
                        }
                        Button("Edit split routes in VPN Settings") { (NSApp.delegate as? AppDelegate)?.openSettingsRoute(.vpn) }
                            .buttonStyle(.link)
                    }
                }
                MainDesignCard {
                    MainStatusLabel(title: "Remote Access: \(RemoteAccessPresentation.title(remote.phase))",
                                    symbol: RemoteAccessPresentation.symbol(remote.phase),
                                    isWorking: RemoteAccessPresentation.isWorking(remote.phase))
                }
                MainDesignCard {
                    VStack(alignment: .leading, spacing: 12) {
                        Text("Quick controls").font(.headline)
                        Toggle("Tunneling (vpn-slice)", isOn: $settings.useTunneling)
                        Toggle("Proxy Engine", isOn: Binding(get: { engine.engineRunning }, set: setEngineEnabled))
                        Toggle(isOn: Binding(get: { engine.systemProxyOn }, set: { on in Task { await engine.setSystemProxyEnabled(on) } })) {
                            HStack(spacing: 6) {
                                Text("Use as System Proxy")
                                if engine.systemProxyBusy {
                                    if !reduceMotion { ProgressView().controlSize(.small).accessibilityHidden(true) }
                                    Text("Applying…").foregroundStyle(.secondary)
                                }
                            }
                        }
                        .accessibilityLabel("Use as System Proxy")
                        .disabled(!engine.engineRunning || engine.systemProxyBusy)
                        .accessibilityValue(engine.systemProxyBusy ? "Applying" : (engine.systemProxyOn ? "On" : "Off"))
                        Toggle("Debug Output", isOn: $settings.debugMode)
                    }
                }
            }.padding(.horizontal, 24).padding(.bottom, 28)
        }
    }

    @ViewBuilder private var connectionAction: some View {
        if #available(macOS 26.0, *) {
            Button(VPNConnectionAction.title(for: vpn.status),
                   role: vpn.status == .connected ? .destructive : nil,
                   action: VPNConnectionAction.perform)
                .buttonStyle(.glassProminent).tint(MainDesign.buttonFill)
                .disabled(vpn.status == .disconnecting)
        } else {
            Button(VPNConnectionAction.title(for: vpn.status),
                   role: vpn.status == .connected ? .destructive : nil,
                   action: VPNConnectionAction.perform)
                .buttonStyle(.borderedProminent).tint(MainDesign.buttonFill)
                .disabled(vpn.status == .disconnecting)
        }
    }

    private var connectionDetail: String? {
        switch vpn.status {
        case .error: return settings.vpnHost.isEmpty ? "VPN host not set" : settings.vpnHost
        case .disconnected, .connected: return settings.vpnHost.isEmpty ? "VPN host not set — open Settings" : settings.vpnHost
        case .connecting, .disconnecting: return nil
        }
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
    private func metric(_ title: String, _ value: String, symbol: String) -> some View {
        HStack { Label(title, systemImage: symbol); Spacer(); Text(value).font(.system(.body, design: .monospaced)) }
    }
    private func bytes(_ count: Int) -> String { ByteCountFormatter.string(fromByteCount: Int64(max(0, count)), countStyle: .file) }
}

struct TrafficView: View {
    @ObservedObject private var engine = EngineController.shared
    @ObservedObject private var settings = SettingsManager.shared
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
            MainSectionHeader(title: "Traffic", subtitle: "Requests and engine metrics")
            HStack {
                Text("Engine: \(engine.engineRunning ? "Running" : "Off")")
                Spacer()
                Text("HTTP \(engine.httpPort.map(String.init) ?? "Unknown") · SOCKS5 \(engine.socks5Port.map(String.init) ?? "Unknown")")
                    .font(.system(.body, design: .monospaced))
            }
            HStack(spacing: 24) {
                Label("Sent \(bytes(engine.requests.reduce(0) { $0 + $1.bytesToDestination }))", systemImage: "arrow.up")
                Label("Received \(bytes(engine.requests.reduce(0) { $0 + $1.bytesToClient }))", systemImage: "arrow.down")
            }.font(.system(.body, design: .monospaced))
            Text("Totals include finished relays in the retained request list.")
                .font(.callout).foregroundStyle(.secondary)
            RequestsCard()
            MainDesignCard {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Request details").font(.headline)
                    Toggle("Record request details", isOn: Binding(get: { settings.recordRequestDetails }, set: { on in
                        settings.recordRequestDetails = on
                        engine.refreshRequestDetailSettings()
                    }))
                    Toggle("Show sensitive header values", isOn: Binding(get: { settings.revealSensitiveHeaders }, set: { on in
                        settings.revealSensitiveHeaders = on
                        engine.refreshRequestDetailSettings()
                    }))
                    .disabled(!settings.recordRequestDetails)
                    Text("Memory only. Sensitive values stay hidden unless allowed.").font(.callout).foregroundStyle(.secondary)
                }
            }
            PolicyHealthPanel()
            }.padding(.horizontal, 24).padding(.bottom, 24)
        }
        .onAppear { engine.refreshRequests() }
    }
    private func bytes(_ count: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(max(0, count)), countStyle: .file)
    }
}

struct PolicyHealthPanel: View {
    @ObservedObject private var controller = EngineController.shared

    var body: some View {
        MainDesignCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Policy health").font(.headline)
                    Spacer()
                    PolicyTestAllButton()
                        .buttonStyle(.bordered).disabled(!controller.engineRunning)
                }
                if controller.policySummaries.isEmpty { Text("No policies in the active profile.").foregroundStyle(.secondary) }
                ForEach(controller.policySummaries, id: \.name) { item in
                    HStack { Text(item.name); Spacer(); healthLabel(item) }
                }
            }
        }
    }

    @ViewBuilder private func healthLabel(_ summary: PolicySummary) -> some View {
        switch summary.health.lastResult {
        case .notProbed: Text("Not checked")
        case .success(let ms): Text(String(format: "%.0f ms", ms))
        case .failure: Text("Failed")
        case .timeout: Text("Timed out")
        }
    }
}

struct MainLogView: View {
    @ObservedObject private var vpn = VPNManager.shared
    @ObservedObject private var settings = SettingsManager.shared
    private let bottomID = "live-log-bottom"
    private var lines: [DebugLogLine] { DebugLogParser.lines(from: vpn.debugOutput) }
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            MainSectionHeader(title: "Logs", subtitle: "Live connection output")
            HStack {
                Text("Live log").font(.headline)
                if settings.debugMode { Text("VERBOSE").font(.callout.weight(.semibold)).foregroundStyle(MainDesign.accent) }
                Spacer()
                CopyFeedbackButton(title: "Copy", value: vpn.debugOutput).disabled(vpn.debugOutput.isEmpty)
            }
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        if lines.isEmpty { Text("No log output yet.").foregroundStyle(Color(white: 0.78)) }
                        ForEach(lines) { line in logLineText(line) }
                        Color.clear.frame(height: 1).id(bottomID)
                    }
                    .font(.system(.callout, design: .monospaced)).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(16)
                }
                .background(Color(white: 0.12)).clipShape(RoundedRectangle(cornerRadius: 10))
                .onAppear { proxy.scrollTo(bottomID, anchor: .bottom) }
                .onChange(of: vpn.debugOutput) { _, _ in proxy.scrollTo(bottomID, anchor: .bottom) }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 24).padding(.bottom, 24)
    }

    private func logLineText(_ line: DebugLogLine) -> some View {
        var text = Text(line.time + (line.time.isEmpty ? "" : " ")).foregroundColor(Color(white: 0.58))
        if !line.tag.isEmpty { text = text + Text("[\(line.tag)] ").foregroundColor(logTagColor(line.tag)) }
        return text + Text(line.body).foregroundColor(logBodyColor(line.severity))
    }
    private func logTagColor(_ tag: String) -> Color {
        switch tag {
        case "SEND": Color(red: 0.78, green: 0.63, blue: 1.0)
        case "HANDLER": Color(red: 0.58, green: 0.78, blue: 1.0)
        case "stderr": Color(white: 0.68)
        default: Color(white: 0.55)
        }
    }
    private func logBodyColor(_ severity: DebugLogLine.Severity) -> Color {
        switch severity {
        case .normal: Color(white: 0.93)
        case .highlight: Color(red: 0.42, green: 0.85, blue: 0.5)
        case .warning: Color(red: 1.0, green: 0.78, blue: 0.35)
        case .error: Color(red: 1.0, green: 0.45, blue: 0.45)
        }
    }
}
