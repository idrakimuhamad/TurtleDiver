import AppKit
import SwiftUI

struct CopyFeedbackButton: View {
    let title: String
    let value: String
    var accessibilityLabel: String? = nil
    @State private var feedback: String?
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button(action: copy) {
            ZStack {
                Text("Copy failed").hidden().fixedSize().accessibilityHidden(true)
                Text(feedback ?? title)
            }
        }
        .accessibilityLabel(accessibilityLabel ?? title)
        .accessibilityValue(feedback ?? "")
        .onDisappear {
            resetTask?.cancel()
            resetTask = nil
            feedback = nil
        }
    }

    private func copy() {
        resetTask?.cancel()
        NSPasteboard.general.clearContents()
        feedback = NSPasteboard.general.setString(value, forType: .string) ? "Copied" : "Copy failed"
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            feedback = nil
            resetTask = nil
        }
    }
}

enum MainDesign {
    static let accent = Color(nsColor: NSColor(name: nil) { appearance in
        if appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua {
            return NSColor(srgbRed: 0.42, green: 0.78, blue: 0.74, alpha: 1)
        }
        return NSColor(srgbRed: 0.00, green: 0.36, blue: 0.34, alpha: 1)
    })
    /// Deep ocean teal keeps white button lettering above 4.5:1 in both themes.
    static let buttonFill = Color(red: 0.00, green: 0.34, blue: 0.32)
}

struct MainDesignCard<Content: View>: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let content: Content
    init(@ViewBuilder content: () -> Content) { self.content = content() }
    var body: some View {
        content.frame(maxWidth: .infinity, alignment: .leading).padding(20)
            .background(Color(nsColor: .controlBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Color.primary.opacity(colorSchemeContrast == .increased ? 0.36 : 0.10)))
    }
}

struct MainStatusLabel: View {
    let title: String
    let symbol: String
    var isWorking = false
    var statusFont: Font = .body.weight(.medium)
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    var body: some View {
        HStack(spacing: 6) {
            if isWorking && !reduceMotion {
                ProgressView().controlSize(.small).frame(width: 16, height: 16).accessibilityHidden(true)
            } else {
                Image(systemName: symbol).frame(width: 16, height: 16).accessibilityHidden(true)
            }
            Text(title)
        }
        .font(statusFont)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Status")
        .accessibilityValue(title)
    }
}

enum RemoteAccessPresentation {
    static func isWorking(_ phase: RemoteAccessPhase) -> Bool {
        phase == .starting || phase == .syncing
    }

    static func title(_ phase: RemoteAccessPhase) -> String {
        switch phase {
        case .off: "Off"
        case .toolsMissing: "Tools missing"
        case .needsSplitTunneling: "Split tunneling needs attention"
        case .starting: "Starting"
        case .needsSignIn: "Needs sign-in"
        case .waitingForVPN: "Waiting for VPN"
        case .syncing: "Syncing"
        case .waitingForApproval: "Waiting for approval"
        case .ready: "Ready"
        case .failed: "Failed"
        }
    }

    static func symbol(_ phase: RemoteAccessPhase) -> String {
        switch phase {
        case .off: "circle"
        case .toolsMissing, .needsSplitTunneling, .failed: "exclamationmark.triangle"
        case .starting, .syncing: "arrow.triangle.2.circlepath"
        case .needsSignIn, .waitingForVPN, .waitingForApproval: "clock"
        case .ready: "checkmark.circle"
        }
    }
}

struct MainPathHop: View {
    let title: String
    let state: String
    let symbol: String
    var detail: String? = nil
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: symbol).font(.title2)
            Text(title).font(.headline).lineLimit(1).minimumScaleFactor(0.8)
            Text(state).font(.callout).foregroundStyle(.secondary).lineLimit(1)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(detail.map { "\(state). \($0)" } ?? state)
        .help(detail ?? state)
        .frame(maxWidth: .infinity).padding(16)
    }
}

struct MainSectionHeader: View {
    let title: String
    let subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.largeTitle.weight(.semibold))
            Text(subtitle).font(.body).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.top, 24).padding(.bottom, 16)
    }
}
