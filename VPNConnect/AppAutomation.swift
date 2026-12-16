#if canImport(TurtleDiverSystem)
import TurtleDiverSystem
#endif
import Combine
import Foundation

// MARK: - Paired-agent authority

/// A connection the authority can grant. `AppControlSession` conforms in
/// `AppDelegate.swift`; tests conform a fake. The authority compares the object
/// with `===`; a fingerprint is only the value a person compares.
protocol AgentTrustSession: AnyObject {
    var fingerprint: UUID { get }
    func isLive() -> Bool
    func invalidate()
}

@MainActor
protocol AgentTrustScheduler: AnyObject {
    @discardableResult
    func schedule(after seconds: TimeInterval,
                  _ action: @escaping @MainActor () -> Void) -> AgentTrustCancellation
}

@MainActor
protocol AgentTrustCancellation: AnyObject {
    func cancel()
}

/// A one-shot main-run-loop timer in common modes.
@MainActor
final class MainRunLoopScheduler: AgentTrustScheduler {
    private final class Token: AgentTrustCancellation {
        var timer: Timer?
        func cancel() {
            timer?.invalidate()
            timer = nil
        }
    }

    func schedule(after seconds: TimeInterval,
                  _ action: @escaping @MainActor () -> Void) -> AgentTrustCancellation {
        let token = Token()
        let timer = Timer(timeInterval: max(seconds, 0.01), repeats: false) { _ in
            MainActor.assumeIsolated { action() }
        }
        token.timer = timer
        RunLoop.main.add(timer, forMode: .common)
        return token
    }
}

/// The non-secret inputs that decide how a connect is made.
///
/// A typed value, not a joined string: two different configurations cannot
/// compare equal by accident. Bookmarks are included because they decide which
/// token files are used; credentials and passcodes are never read.
struct AgentTrustConfiguration: Equatable, Sendable {
    var host = ""
    var userID = ""
    var splitTunneling = false
    var sliceRoutes: [String] = []
    var askpassRequirement = ""
    var stokenScriptPath = ""
    var stokenTokenPath = ""
    var stokenScriptBookmark: Data?
    var stokenTokenBookmark: Data?
}

/// In-memory policy for a locally paired automation client, shared by the
/// settings UI and the control socket. Nothing is persisted.
///
/// A two-minute window admits one pending session; approval grants a scoped
/// session for at most six calendar months. The grant ends on revocation,
/// expiry, mode change, a changed configuration snapshot, or shutdown. A
/// repeating main-run-loop timer enforces expiry while the app is idle.
@MainActor
final class AgentTrust: ObservableObject {

    enum Mode: String, CaseIterable, Equatable, Sendable {
        case disabled
        case ask
        case trusted
    }

    /// The choices the approval panel offers, in display order.
    enum GrantDuration: CaseIterable, Hashable, Sendable {
        case eightHours
        case twentyFourHours
        case sevenDays
        case thirtyDays
        case threeMonths
        case sixMonths

        nonisolated static let defaultChoice: GrantDuration = .thirtyDays

        var label: String {
            switch self {
            case .eightHours: return "8 hours"
            case .twentyFourHours: return "24 hours"
            case .sevenDays: return "7 days"
            case .thirtyDays: return "30 days"
            case .threeMonths: return "3 months"
            case .sixMonths: return "6 months"
            }
        }

        /// Exact seconds for the fixed choices; months are calendar months.
        fileprivate var fixedSeconds: TimeInterval? {
            switch self {
            case .eightHours: return 8 * 60 * 60
            case .twentyFourHours: return 24 * 60 * 60
            case .sevenDays: return 7 * 24 * 60 * 60
            case .thirtyDays: return 30 * 24 * 60 * 60
            case .threeMonths, .sixMonths: return nil
            }
        }

        fileprivate var calendarMonths: Int? {
            switch self {
            case .threeMonths: return 3
            case .sixMonths: return 6
            case .eightHours, .twentyFourHours, .sevenDays, .thirtyDays: return nil
            }
        }
    }

    /// The wall-clock estimate and the monotonic interval behind a grant.
    struct GrantInterval {
        let expiry: Date
        let interval: TimeInterval
    }

    /// The only operations a paired session may be granted.
    nonisolated static let pairableScopes: Set<AppOperation> = [.vpnStatus, .vpnConnect, .vpnDisconnect]

    static let pairingWindow: Duration = .seconds(120)
    static let integrityInterval: TimeInterval = 15

    static let shared = AgentTrust(
        clock: { ContinuousClock().now },
        config: { AgentTrust.vpnConfigurationSnapshot() },
        scheduler: MainRunLoopScheduler()
    )

    @Published private(set) var mode: Mode = .disabled
    @Published private(set) var pairingOpen = false
    @Published private(set) var pendingFingerprint: UUID?
    @Published private(set) var activeFingerprint: UUID?
    @Published private(set) var scopes: Set<AppOperation> = []
    /// The duration the person chose, and the wall-clock estimate computed at
    /// approval. Cleared with the grant; actual expiry is monotonic.
    @Published private(set) var activeDuration: GrantDuration?
    @Published private(set) var activeExpiry: Date?

    /// Bumped on every real mode change. A one-shot request that started in Ask
    /// must not complete under a different Ask.
    private(set) var modeGeneration: UInt64 = 0

    private let clock: @MainActor () -> ContinuousClock.Instant
    private let config: @MainActor () -> AgentTrustConfiguration
    private let scheduler: AgentTrustScheduler
    private let date: @MainActor () -> Date
    private let zone: @MainActor () -> TimeZone

    private var pendingSession: AgentTrustSession?
    private var activeSession: AgentTrustSession?
    private var pairingDeadline: ContinuousClock.Instant?
    private var grantDeadline: ContinuousClock.Instant?
    private var grantedConfiguration: AgentTrustConfiguration?
    private var cleanup: AgentTrustCancellation?

    init(clock: @escaping @MainActor () -> ContinuousClock.Instant,
         config: @escaping @MainActor () -> AgentTrustConfiguration,
         scheduler: AgentTrustScheduler,
         date: @escaping @MainActor () -> Date = { Date() },
         zone: @escaping @MainActor () -> TimeZone = { TimeZone.current }) {
        self.clock = clock
        self.config = config
        self.scheduler = scheduler
        self.date = date
        self.zone = zone
    }

    // MARK: Mode

    /// A mode change revokes everything made under the old mode.
    func setMode(_ mode: Mode) {
        guard mode != self.mode else { return }
        revoke()
        self.mode = mode
        modeGeneration &+= 1
    }

    // MARK: Pairing

    /// Opens the two-minute window. Only the UI calls this. It refuses outside
    /// trusted mode, while a grant exists, and while a window or pending
    /// session already exists — so a second call cannot replace the pending
    /// session or extend the deadline.
    func beginPairing() {
        enforceIntegrity()
        guard mode == .trusted,
              activeSession == nil,
              pendingSession == nil,
              !pairingOpen else { return }
        pairingOpen = true
        pairingDeadline = clock().advanced(by: Self.pairingWindow)
        scheduleCleanup()
    }

    /// Admits one session as the pending fingerprint. Refusing here is how a
    /// closed window, a second request, or an existing grant stays single-use.
    func admit(_ session: AgentTrustSession) -> Bool {
        enforceIntegrity()
        guard mode == .trusted,
              pairingOpen,
              pendingSession == nil,
              activeSession == nil,
              let deadline = pairingDeadline,
              clock() < deadline,
              session.isLive() else { return false }

        pendingSession = session
        pendingFingerprint = session.fingerprint
        scheduleCleanup()
        return true
    }

    /// Grants the pending session for the chosen scopes and duration. Silent on
    /// refusal; the UI reads `activeFingerprint`, `scopes`, `activeDuration` and
    /// `activeExpiry`. There is no renewal: a second approval needs a new window
    /// and a new pending session.
    func approve(fingerprint: UUID,
                 scopes: Set<AppOperation>,
                 duration: GrantDuration = .defaultChoice) {
        enforceIntegrity()
        let approvedAt = clock()
        guard mode == .trusted,
              pairingOpen,
              let pending = pendingSession,
              pendingFingerprint == fingerprint,
              let deadline = pairingDeadline,
              approvedAt < deadline,
              pending.isLive(),
              !scopes.isEmpty,
              scopes.isSubset(of: Self.pairableScopes) else { return }

        // The calendar interval is computed once, at approval, in the local
        // zone. A failed calculation grants nothing.
        guard let grant = Self.grantInterval(duration, from: date(), zone: zone()) else {
            return
        }

        clearPending()
        activeSession = pending
        activeFingerprint = fingerprint
        self.scopes = scopes
        activeDuration = duration
        activeExpiry = grant.expiry
        grantDeadline = approvedAt.advanced(by: .seconds(grant.interval))
        grantedConfiguration = config()
        scheduleCleanup()
    }

    /// The calendar/wall interval for one duration, or nil when the calendar
    /// cannot produce a positive interval. Fixed choices are exact seconds;
    /// months are Gregorian months in `zone`, clamped at month ends.
    static func grantInterval(_ duration: GrantDuration,
                              from approval: Date,
                              zone: TimeZone) -> GrantInterval? {
        let expiry: Date
        if let seconds = duration.fixedSeconds {
            expiry = approval.addingTimeInterval(seconds)
        } else if let months = duration.calendarMonths {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = zone
            guard let computed = calendar.date(byAdding: .month, value: months, to: approval) else {
                return nil
            }
            expiry = computed
        } else {
            return nil
        }

        let interval = expiry.timeIntervalSince(approval)
        guard interval.isFinite, interval > 0 else { return nil }
        return GrantInterval(expiry: expiry, interval: interval)
    }

    // MARK: Authority

    /// Whether this exact object may perform this operation right now.
    /// Expiry and the configuration snapshot are enforced by `enforceIntegrity`
    /// before the identity and scope checks.
    func authorize(_ session: AgentTrustSession, operation: AppOperation) -> Bool {
        enforceIntegrity()
        guard mode == .trusted,
              let active = activeSession, active === session,
              let deadline = grantDeadline, clock() < deadline,
              Self.pairableScopes.contains(operation),
              scopes.contains(operation),
              session.isLive() else { return false }
        return true
    }

    /// Clears only the instance that holds the slot; a late callback from an
    /// older session cannot touch a newer grant.
    func sessionEnded(_ session: AgentTrustSession) {
        if let active = activeSession, active === session { clearActive() }
        if let pending = pendingSession, pending === session { clearPending() }
        scheduleCleanup()
    }

    /// Ends all trust and dismisses anything pending.
    func revoke() {
        let active = activeSession
        let pending = pendingSession
        clearActive()
        clearPending()
        cleanup?.cancel()
        cleanup = nil
        active?.invalidate()
        pending?.invalidate()
        scheduleCleanup()
    }

    func shutdown() {
        revoke()
        cleanup?.cancel()
        cleanup = nil
    }

    // MARK: Deadlines and configuration

    private func enforceIntegrity() {
        let now = clock()
        if let deadline = pairingDeadline, now >= deadline { dismissPending() }
        if let deadline = grantDeadline, now >= deadline { revokeActive() }

        // Fail closed: a live grant with no recorded snapshot is not a grant.
        if activeSession != nil {
            guard let granted = grantedConfiguration, config() == granted else {
                revokeActive()
                return
            }
        }
    }

    private func dismissPending() {
        let pending = pendingSession
        clearPending()
        pending?.invalidate()
        scheduleCleanup()
    }

    private func revokeActive() {
        let active = activeSession
        clearActive()
        active?.invalidate()
        scheduleCleanup()
    }

    private func clearActive() {
        activeSession = nil
        activeFingerprint = nil
        scopes = []
        activeDuration = nil
        activeExpiry = nil
        grantDeadline = nil
        grantedConfiguration = nil
    }

    private func clearPending() {
        pendingSession = nil
        pendingFingerprint = nil
        pairingOpen = false
        pairingDeadline = nil
    }

    private func scheduleCleanup() {
        cleanup?.cancel()
        cleanup = nil
        guard activeSession != nil || pendingSession != nil || pairingOpen else { return }
        cleanup = scheduler.schedule(after: Self.integrityInterval) { [weak self] in
            guard let self else { return }
            self.cleanup = nil
            self.enforceIntegrity()
            self.scheduleCleanup()
        }
    }

    // MARK: Production configuration

    @MainActor
    static func vpnConfigurationSnapshot() -> AgentTrustConfiguration {
        let settings = SettingsManager.shared
        return AgentTrustConfiguration(
            host: settings.vpnHost,
            userID: settings.vpnID,
            splitTunneling: settings.useTunneling,
            sliceRoutes: settings.vpnSliceURLs,
            askpassRequirement: settings.askpassHelperRequirement,
            stokenScriptPath: settings.stokenRCPath,
            stokenTokenPath: settings.stokenTokenFilePath,
            stokenScriptBookmark: settings.stokenBookmarkData,
            stokenTokenBookmark: settings.stokenTokenBookmarkData
        )
    }
}

// MARK: - Dispatch

/// Decides one automation request. nil session is a one-shot request, allowed
/// only in Ask; a session is a paired client, allowed only in Trusted, for its
/// exact instance and scopes, with no confirmation.
@MainActor
final class AppAutomation {

    struct Bindings {
        var trust: AgentTrust
        var grants: @MainActor (AppOperation) -> Bool
        var confirm: @MainActor (AppOperation) -> Bool
        var isReady: @MainActor () -> Bool
        var vpn: @MainActor () -> AppReply.VPN
        var remote: @MainActor () -> AppReply.Remote
        var remoteEnabled: @MainActor () -> Bool
        var connect: @MainActor () -> Void
        var disconnect: @MainActor () -> Void
        var setRemoteEnabled: @MainActor (Bool) -> Void
    }

    private let bindings: Bindings

    init(bindings: Bindings) {
        self.bindings = bindings
    }

    func handle(_ operation: AppOperation,
                session: AgentTrustSession?,
                live: @escaping () -> Bool) -> AppReply {
        if let session {
            return handlePaired(operation, session: session, live: live)
        }
        guard bindings.trust.mode == .ask else { return AppReply(.denied) }
        return handleOneShot(operation,
                             live: live,
                             generation: bindings.trust.modeGeneration)
    }

    private func handleOneShot(_ operation: AppOperation,
                               live: @escaping () -> Bool,
                               generation: UInt64) -> AppReply {
        guard bindings.grants(operation) else { return AppReply(.denied) }
        guard bindings.isReady() else { return AppReply(.unavailable) }
        guard live() else { return AppReply(.unavailable) }

        guard bindings.confirm(operation) else { return AppReply(.denied) }

        // The confirmation was given under the Ask that was current when the
        // dialog opened. Leaving Ask and coming back is a different Ask.
        guard bindings.trust.mode == .ask,
              bindings.trust.modeGeneration == generation else { return AppReply(.denied) }

        guard bindings.grants(operation) else { return AppReply(.denied) }
        guard bindings.isReady() else { return AppReply(.unavailable) }
        guard live() else { return AppReply(.unavailable) }

        return dispatch(operation)
    }

    private func handlePaired(_ operation: AppOperation,
                              session: AgentTrustSession,
                              live: @escaping () -> Bool) -> AppReply {
        guard bindings.trust.authorize(session, operation: operation) else {
            return AppReply(.denied)
        }
        guard bindings.isReady(), live() else { return AppReply(.unavailable) }

        // Once more immediately before the synchronous dispatch.
        guard bindings.trust.authorize(session, operation: operation) else {
            return AppReply(.denied)
        }
        guard bindings.isReady(), live() else { return AppReply(.unavailable) }

        return dispatch(operation)
    }

    // MARK: Reading and changing

    private func dispatch(_ operation: AppOperation) -> AppReply {
        switch operation {
        case .vpnStatus:
            return AppReply(.status, vpn: bindings.vpn())
        case .remoteStatus:
            return AppReply(.status, remote: bindings.remote(), enabled: bindings.remoteEnabled())
        case .diagnosticsRun:
            return AppReply(.status,
                            vpn: bindings.vpn(),
                            remote: bindings.remote(),
                            enabled: bindings.remoteEnabled())
        case .vpnConnect:
            return runConnect()
        case .vpnDisconnect:
            return runDisconnect()
        case .remoteEnable:
            return runRemote(true)
        case .remoteDisable:
            return runRemote(false)
        }
    }

    private func runConnect() -> AppReply {
        switch bindings.vpn() {
        case .connected:
            return AppReply(.unchanged)
        case .connecting, .disconnecting:
            return AppReply(.busy)
        case .unknown:
            return AppReply(.unavailable)
        case .disconnected, .failed:
            bindings.connect()
            switch bindings.vpn() {
            case .connecting, .connected:
                return AppReply(.accepted)
            case .disconnected, .disconnecting, .failed, .unknown:
                return AppReply(.failed)
            }
        }
    }

    private func runDisconnect() -> AppReply {
        switch bindings.vpn() {
        case .disconnected:
            return AppReply(.unchanged)
        case .disconnecting:
            return AppReply(.busy)
        case .unknown:
            return AppReply(.unavailable)
        case .connected, .connecting, .failed:
            bindings.disconnect()
            switch bindings.vpn() {
            case .disconnecting, .disconnected:
                return AppReply(.accepted)
            case .connecting, .connected, .failed, .unknown:
                return AppReply(.failed)
            }
        }
    }

    private func runRemote(_ enabled: Bool) -> AppReply {
        guard bindings.remoteEnabled() != enabled else { return AppReply(.unchanged) }
        bindings.setRemoteEnabled(enabled)
        return bindings.remoteEnabled() == enabled ? AppReply(.accepted) : AppReply(.failed)
    }

    // MARK: State mapping

    nonisolated static func vpnState(_ status: VPNStatus) -> AppReply.VPN {
        switch status {
        case .disconnected: return .disconnected
        case .connecting: return .connecting
        case .connected: return .connected
        case .disconnecting: return .disconnecting
        case .error: return .failed
        }
    }

    nonisolated static func remoteState(_ phase: RemoteAccessPhase) -> AppReply.Remote {
        switch phase {
        case .off: return .off
        case .starting, .syncing: return .starting
        case .ready: return .ready
        case .toolsMissing, .needsSplitTunneling, .needsSignIn,
             .waitingForVPN, .waitingForApproval, .failed:
            return .attention
        }
    }
}
