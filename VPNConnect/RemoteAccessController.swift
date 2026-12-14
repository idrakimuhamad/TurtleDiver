import Foundation
import Combine
#if canImport(AppKit)
import AppKit
#endif

// The app target compiles these files into one module; the SPM target
// `TurtleDiverAppGlue` compiles them standalone.
#if canImport(TurtleDiverCore)
import TurtleDiverCore
#endif
#if canImport(TurtleDiverRules)
import TurtleDiverRules
#endif
#if canImport(TurtleDiverSystem)
import TurtleDiverSystem
#endif

// MARK: - The controller

/// Owns the opt-in "Remote Access" feature: a second, userspace `tailscaled`
/// that advertises this Mac's split-tunnel targets to the owner's phone.
///
/// The controller is level-triggered in the same shape as the exit-node code in
/// ``EngineController``: every event asks "what should be true now?", one
/// command runs at a time, and the durable withdrawal marker is written before
/// an advertisement. The dangerous directions (withdraw on VPN loss, quit and
/// disable, stale routes at launch) are the ones that must never depend on a
/// single event arriving.
@MainActor
final class RemoteAccessController: ObservableObject {

    // MARK: Published state

    @Published private(set) var phase: RemoteAccessPhase = .off
    @Published private(set) var routes: [RemoteAccessRoute] = []
    @Published private(set) var checks: [RemoteAccessCheck] = []
    @Published private(set) var phones: [RemoteAccessPeer] = []
    @Published private(set) var dnsServers: [String] = []
    @Published private(set) var splitDNSDomains: [String] = []
    @Published private(set) var warnings: [String] = []
    @Published private(set) var lastSync: Date?
    @Published private(set) var keyExpiry: Date?
    @Published private(set) var canOpenSignIn: Bool = false

    /// The app's one controller.
    ///
    /// Under XCTest it is deliberately inert: a disposable preferences suite and
    /// a configuration with no file locations, no tools and no LaunchAgent
    /// writer, so merely touching `.shared` from a test cannot read the app's
    /// real preferences, create the real support directory or run `launchctl`,
    /// `tailscale` or `route`.
    static let shared: RemoteAccessController = {
        if SystemTailscaleCommandRunner.isRunningUnderTests {
            return RemoteAccessController(
                settings: SettingsManager(preferences: .suite("turtlediver.remote.shared.under-test")),
                configuration: .testSafe()
            )
        }
        return RemoteAccessController(settings: .shared, configuration: .standard())
    }()

    var isEnabled: Bool { settings.remoteAccessEnabled }

    // MARK: The setup guide

    /// What the six-step guide may present right now, or nil when no running
    /// plan is in hand. The view keeps the guide visible either way and uses a
    /// nil context to hide what it cannot vouch for.
    ///
    /// Not gated on every route being approved: the guide is useful exactly
    /// while approval is partial, and the plan's phase already says whether the
    /// evidence is current.
    var setupContext: RemoteAccessSetupContext? {
        guard settings.remoteAccessEnabled, !isShuttingDown, !isRemoving else { return nil }
        guard phase == .ready || phase == .waitingForApproval else { return nil }
        guard let status, status.isRunning else { return nil }
        guard vpnBox.value else { return nil }
        guard let plan,
              plan.failure == nil,
              !plan.requiresSplitTunneling,
              !plan.advertisedCIDRs.isEmpty else { return nil }
        return RemoteAccessSetupContext(
            routerName: routerName(from: status),
            websites: plan.domainTargets,
            routes: RemoteRouterCIDR.normalizedSet(plan.advertisedCIDRs).sorted(),
            dnsServers: plan.dnsServers.map(\.text),
            splitDNSDomains: plan.splitDNSDomains,
            account: status.selfUserID.map(String.init),
            nodeID: status.selfID
        )
    }

    /// The name the Tailscale admin console lists this machine under. The DNS
    /// label is preferred because the reported host name can be reused.
    private func routerName(from status: RemoteRouterStatus) -> String? {
        if let dns = status.selfDNSName,
           let label = dns.split(separator: ".", maxSplits: 1).first,
           !label.isEmpty {
            return String(label)
        }
        if let host = status.selfHostName, !host.isEmpty { return host }
        return nil
    }

    // MARK: Injected configuration

    /// Everything a test needs to replace, and the production defaults.
    ///
    /// The default file locations, command runner and LaunchAgent writer all
    /// refuse under XCTest; when any of them is unavailable the controller
    /// performs no work, which is what keeps a test process from touching this
    /// machine's Tailscale.
    struct Configuration {
        var paths: RemoteRouterPaths?
        var tools: RemoteRouterTools?
        /// Re-located on every pass, so installing Homebrew's tools while the
        /// app is open starts working without a relaunch. `tools` is the test
        /// override; production leaves it nil.
        var locateTools: @Sendable () -> RemoteRouterTools?
        var runner: any RemoteRouterCommandRunning
        var launchAgentStore: (any RemoteRouterLaunchAgentStoring)?
        var isVPNConnected: @Sendable () -> Bool
        var vpnStatusChanges: AnyPublisher<Bool, Never>?
        var hostsText: @Sendable () -> String?
        var macLANAddresses: @Sendable () -> [IPAddress]
        var tunnelIsUp: @Sendable (String) -> Bool
        var now: @Sendable () -> Date
        var openURL: @MainActor (URL) -> Void
        var commandTimeout: TimeInterval
        /// The guard lane's argv builder. Production wires the signed app's
        /// guard; tests inject a fake. Nil fails closed.
        var guardProvider: (any RemoteRouterGuardProviding)?
        /// The signed app binary the guard belongs to; production uses the
        /// running executable.
        var appExecutable: URL?
        /// Tests keep the fake tool paths; production resolves the Homebrew
        /// symlinks before the audit.
        var toolResolver: (@Sendable (RemoteRouterTools) -> RemoteRouterTools)?

        init(
            paths: RemoteRouterPaths? = try? RemoteRouterPaths.standard(),
            tools: RemoteRouterTools? = nil,
            locateTools: @escaping @Sendable () -> RemoteRouterTools? = { RemoteRouterTools.locate() },
            runner: any RemoteRouterCommandRunning = SystemRemoteRouterCommandRunner(),
            launchAgentStore: (any RemoteRouterLaunchAgentStoring)? = try? SystemRemoteRouterLaunchAgentStore(),
            isVPNConnected: @escaping @Sendable () -> Bool = {
                if case .connected = VPNManager.shared.status { return true }
                return false
            },
            vpnStatusChanges: AnyPublisher<Bool, Never>? = nil,
            hostsText: @escaping @Sendable () -> String? = {
                try? String(contentsOfFile: "/etc/hosts", encoding: .utf8)
            },
            macLANAddresses: @escaping @Sendable () -> [IPAddress] = {
                [LANAddress.primaryLANIPv4(preferredNames: ["en0", "en1"])]
                    .compactMap { $0 }
                    .compactMap { IPAddress.parse($0) }
            },
            tunnelIsUp: @escaping @Sendable (String) -> Bool = { RemoteRouterInterfaces.isUp($0) },
            now: @escaping @Sendable () -> Date = { Date() },
            openURL: @escaping @MainActor (URL) -> Void = { url in
                #if canImport(AppKit)
                NSWorkspace.shared.open(url)
                #endif
            },
            commandTimeout: TimeInterval = 8,
            guardProvider: (any RemoteRouterGuardProviding)? = nil,
            appExecutable: URL? = nil,
            toolResolver: (@Sendable (RemoteRouterTools) -> RemoteRouterTools)? = nil
        ) {
            self.paths = paths
            self.tools = tools
            self.locateTools = locateTools
            self.runner = runner
            self.launchAgentStore = launchAgentStore
            self.isVPNConnected = isVPNConnected
            self.vpnStatusChanges = vpnStatusChanges
            self.hostsText = hostsText
            self.macLANAddresses = macLANAddresses
            self.tunnelIsUp = tunnelIsUp
            self.now = now
            self.openURL = openURL
            self.commandTimeout = commandTimeout
            self.guardProvider = guardProvider
            self.appExecutable = appExecutable
            self.toolResolver = toolResolver
        }

        /// The tools for this pass. Tests pin `tools`; production re-locates.
        func resolvedTools() -> RemoteRouterTools? { tools ?? locateTools() }

        /// The app's own wiring. The VPN signal is the live ``VPNManager``
        /// status, mapped to a Bool and delivered on the main queue.
        static func standard() -> Configuration {
            let changes = VPNManager.shared.$status
                .map { status -> Bool in
                    if case .connected = status { return true }
                    return false
                }
                .removeDuplicates()
                .receive(on: DispatchQueue.main)
                .eraseToAnyPublisher()
            return Configuration(
                isVPNConnected: {
                    if case .connected = VPNManager.shared.status { return true }
                    return false
                },
                vpnStatusChanges: changes,
                commandTimeout: 8,
                guardProvider: SystemRemoteRouterGuardProvider(),
                appExecutable: Bundle.main.executableURL
            )
        }

        /// A configuration that cannot reach anything this machine owns. Used
        /// for ``RemoteAccessController/shared`` in a test process, where even
        /// reading the real support directory or preferences is off limits.
        static func testSafe() -> Configuration {
            Configuration(
                paths: nil,
                tools: nil,
                locateTools: { nil },
                launchAgentStore: nil,
                isVPNConnected: { false },
                vpnStatusChanges: nil,
                hostsText: { nil },
                macLANAddresses: { [] },
                tunnelIsUp: { _ in false }
            )
        }
    }

    // MARK: Private state

    private let settings: SettingsManager
    private let configuration: Configuration
    private var cancellables = Set<AnyCancellable>()

    /// The main-queue copy of "is the VPN connected right now". A detached
    /// command cannot read the manager, and a value captured at dispatch is
    /// exactly what goes stale during a disconnect; this box is updated on the
    /// main queue the moment the status changes, so the command path re-reads
    /// it immediately before it advertises.
    private let vpnBox: RemoteBooleanBox
    private let domainCache = RemoteDomainAnswerCache()
    /// Serializes service lifecycle work (bootstrap, stop, remove, sign-in) so a
    /// stale sync cannot re-bootstrap an agent a teardown just stopped.
    private let operationGate = RemoteOperationGate()
    /// Incremented by every disable, remove, reset and VPN loss. A pass carries
    /// the value it started with; a different value means its result is stale
    /// and must not advertise.
    private let generationBox = RemoteGenerationBox()

    private var syncTask: Task<Void, Never>?
    private var syncInFlight = false
    private var syncRequested = false
    private var commandTask: Task<Void, Never>?
    private var commandInFlight = false
    private var commandSemaphore: DispatchSemaphore?
    private var teardownTask: Task<Void, Never>?
    private var teardownInFlight = false
    private var signInTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var retryAttempts = 0
    private var retryAfter: Date?
    private var isShuttingDown = false
    private var isRemoving = false
    private var disabledTeardownAttempted = false
    /// True once a withdrawal has been confirmed this session. While false and
    /// the marker is set, an advertise is preceded by a withdrawal.
    private var withdrawalConfirmed = false
    /// A withdrawal was requested while a command was in flight and must run
    /// as soon as it completes, on success or failure.
    private var pendingWithdraw = false
    private var reconcileAfterTeardown = false
    /// Prevents an endless withdraw→recheck loop when the daemon refuses to
    /// restore the three safe preferences.
    private var unsafeRepairAttempted = false
    var signInPollInterval: TimeInterval = 3
    var signInPollDuration: TimeInterval = 120

    private var status: RemoteRouterStatus?
    private var preferences: RemoteRouterPreferences?
    private var plan: RemoteRouterPlan?
    private var toolsMissing = false
    private(set) var toolsCompatibilityError: String?
    private var toolsVersionVerified = false
    private var routerEvidence: String?
    private var statusDate: Date?
    private var signInURL: URL?
    /// The tunnel the current plan was verified against. The advertise command
    /// rechecks it immediately before `set`.
    private var plannedTunnelDevice: String?
    /// The socket and generation of the runtime this controller verified. It is
    /// never inferred from a previous daemon: a replacement changes it.
    private var activeRuntime: RemoteRouterRuntime?

    private let retryDelay: TimeInterval = 30
    private let maxRetries = 5

    // MARK: Init

    init(settings: SettingsManager, configuration: Configuration) {
        self.settings = settings
        self.configuration = configuration
        self.vpnBox = RemoteBooleanBox(configuration.isVPNConnected())
        // On a normal app launch with the feature already on, a marker from the
        // last session is not by itself a reason to drop working routes: the
        // first pass still withdraws when the VPN is down or the plan cannot be
        // verified, and `set` replaces the list atomically. Turning the feature
        // *off and on* is different and is handled by `prepareForEnable()`.
        self.withdrawalConfirmed = true

        observeSettings()
        observeVPNStatus()

        // "Reset all settings" switches the feature off synchronously in
        // `beginReset()`; this subscription notices that even if another
        // component replaced the reset hooks after this controller was built.
        // The hooks below are still chained so the reset can *await* the
        // teardown before it deletes anything.
        settings.$isResetting
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] resetting in
                guard resetting else { return }
                Task { @MainActor in
                    self?.handleResetBegan()
                }
            }
            .store(in: &cancellables)

        let previousBegan = settings.onResetBegan
        settings.onResetBegan = { [weak self] in
            previousBegan?()
            self?.handleResetBegan()
        }
        let previousWillDelete = settings.onResetWillDeleteCredentials
        settings.onResetWillDeleteCredentials = { [weak self] in
            await previousWillDelete?()
            await self?.resetTeardown()
        }

        // Retire the old autoload agent even while the feature is off. The
        // service only acts when the legacy plist or a retirement receipt is
        // present, so a clean first launch still runs no commands and creates
        // no files.
        if !settings.remoteAccessEnabled {
            migrateLegacyInBackground()
        }

        // Launch recovery: a crash or force-quit skips the withdrawal. The
        // marker or the live preferences decide that the first pass must
        // withdraw before it advertises.
        if settings.remoteAccessEnabled {
            updateRefreshLoop()
            reconcile()
        } else if settings.remoteRouterWithdrawalOwed {
            reconcile()
        } else {
            publishOff()
        }
    }

    // MARK: Public surface

    func setEnabled(_ on: Bool) {
        guard !isShuttingDown else { return }
        if settings.remoteAccessEnabled == on {
            if on { reconcile() }
            return
        }
        // Persist first: the publisher does the work, and a relaunch must see
        // the same intent even if this process dies a moment later.
        settings.remoteAccessEnabled = on
        if on {
            retryAttempts = 0
            retryAfter = nil
            prepareForEnable()
            reconcile()
        } else {
            isRemoving = false
            updateRefreshLoop()
            _ = startTeardown(removeIdentity: false)
        }
    }

    /// Starts (or restarts) the browser-based sign-in flow. This is the only
    /// place `up` is used after the first launch; everything afterwards goes
    /// through `set`, which leaves unrelated preferences alone.
    func beginSignIn() {
        guard !isShuttingDown, settings.remoteAccessEnabled else { return }
        guard let snapshot = makeSnapshot() else {
            setPhase(.failed(missingConfigurationMessage))
            return
        }
        signInTask?.cancel()
        setPhase(.starting)
        let service = makeService(
            paths: snapshot.paths,
            store: snapshot.launchAgentStore,
            tools: snapshot.tools,
            timeout: snapshot.timeout
        )
        let gate = operationGate
        let generationBox = generationBox
        let generation = snapshot.generation
        let pollInterval = signInPollInterval
        let pollDuration = signInPollDuration

        signInTask = Task { @MainActor [weak self] in
            // Bootstrap and, only when the node actually needs it, `up`.
            let start = await Task.detached(priority: .userInitiated) { () -> Result<RemoteRouterStatus, RemoteRouterError> in
                guard generationBox.value == generation else { return .failure(.notRunning) }
                guard gate.wait(10) else { return .failure(.notRunning) }
                defer { gate.signal() }
                guard generationBox.value == generation else { return .failure(.notRunning) }
                do {
                    try service.prepare()
                    let runtime = try service.ensureRuntime()
                    var before: RemoteRouterStatus?
                    for attempt in 0..<4 {
                        if let status = try? service.status(socket: runtime.socketPath) {
                            before = status
                            break
                        }
                        if attempt < 3 {
                            try? await Task.sleep(nanoseconds: 300_000_000)
                        }
                    }
                    guard let before else { return .failure(.notRunning) }
                    if before.isRunning || before.needsMachineAuth { return .success(before) }
                    // `up --timeout=…` exits non-zero while it waits for the
                    // browser; the service treats that as started, and the URL
                    // is picked up from `status` below.
                    if before.needsLogin
                        || before.backendState == "Stopped"
                        || !FileManager.default.fileExists(atPath: snapshot.paths.stateFile.path) {
                        try service.startSignIn(socket: runtime.socketPath)
                    }
                    return .success(before)
                } catch let error as RemoteRouterError {
                    return .failure(error)
                } catch {
                    return .failure(.commandFailed("Sign-in could not start."))
                }
            }.value

            guard let self, !self.isShuttingDown else { return }
            guard generationBox.value == generation else { return }
            switch start {
            case .success(let status):
                self.status = status
                self.statusDate = self.configuration.now()
                self.applySignInStatus(status)
            case .failure(let error):
                self.setPhase(.failed(error.errorDescription ?? "Sign-in could not start."))
                self.rebuildChecks()
                return
            }

            // Keep polling while the sign-in page is open, so an approval made
            // in the admin console shows up without a relaunch. The URL is
            // never opened from here.
            let deadline = Date().addingTimeInterval(max(pollDuration, pollInterval))
            while !Task.isCancelled, Date() < deadline, self.phase != .ready {
                try? await Task.sleep(nanoseconds: UInt64(max(pollInterval, 0.05) * 1_000_000_000))
                guard !Task.isCancelled else { return }
                guard generationBox.value == generation, self.settings.remoteAccessEnabled else { return }
                let next = await Task.detached(priority: .utility) { () -> RemoteRouterStatus? in
                    guard generationBox.value == generation else { return nil }
                    return try? service.status()
                }.value
                guard let next, !self.isShuttingDown else { continue }
                guard generationBox.value == generation else { return }
                self.status = next
                self.statusDate = self.configuration.now()
                self.applySignInStatus(next)
                if next.isRunning { break }
            }
        }
    }

    /// Opens the sign-in page — only from this method, and only when the URL the
    /// daemon reported is https. The URL itself is never logged or shown.
    func openSignInPage() {
        guard let url = signInURL,
              url.scheme?.lowercased() == "https",
              url.host?.isEmpty == false else {
            canOpenSignIn = false
            return
        }
        configuration.openURL(url)
    }

    /// The user asked, so a back-off earned by earlier failures no longer applies.
    func syncNow() {
        retryAttempts = 0
        retryAfter = nil
        retryTask?.cancel()
        retryTask = nil
        reconcile()
    }

    /// Removes the router completely: withdraw, bootout, delete the plist, log
    /// out, and delete only the directory this feature created.
    func removeRouter() async {
        guard !isShuttingDown else { return }
        isRemoving = true
        settings.remoteAccessEnabled = false
        signInTask?.cancel()
        signInTask = nil
        refreshTask?.cancel()
        refreshTask = nil
        // A disable pass may already be running; let it finish before the
        // destructive one so commands never interleave.
        if let running = teardownTask, teardownInFlight { await running.value }
        let task = startTeardown(removeIdentity: true)
        await task?.value
        isRemoving = false
    }

    /// Called from `applicationWillTerminate`, before the VPN is torn down.
    ///
    /// Synchronous with short deadlines, exactly like
    /// ``EngineController/shutdown()``: the app's last act is to withdraw the
    /// routes, because a route that outlives the VPN sends the phone's traffic
    /// nowhere (or, worse, through the home connection).
    func shutdown() {
        isShuttingDown = true
        bumpGeneration()
        syncTask?.cancel()
        syncTask = nil
        retryTask?.cancel()
        retryTask = nil
        signInTask?.cancel()
        signInTask = nil
        refreshTask?.cancel()
        refreshTask = nil

        let needsWithdrawal = settings.remoteAccessEnabled
            || settings.remoteRouterWithdrawalOwed
            || !routes.isEmpty
            || !(preferences?.advertiseRoutes.isEmpty ?? true)
        guard needsWithdrawal,
              let paths = configuration.paths,
              let store = configuration.launchAgentStore else { return }

        // A teardown already owns the daemon. Do not race it with a second
        // `set`; the marker is the next launch's guarantee.
        if teardownInFlight {
            settings.remoteRouterWithdrawalOwed = true
            return
        }

        // Serialize with a command already in flight. If it does not finish in
        // time, we cannot know whether it applied: keep the marker and leave
        // the withdrawal to the next launch rather than racing it.
        if let semaphore = commandSemaphore {
            guard semaphore.wait(timeout: .now() + 2) == .success else {
                settings.remoteRouterWithdrawalOwed = true
                return
            }
        }
        let service = makeService(
            paths: paths,
            store: store,
            tools: configuration.resolvedTools(),
            timeout: 2
        )

        let targetSocket = activeRuntime?.socketPath ?? service.currentSocket()
        do {
            // Only a daemon that is loaded can have live routes. An unloaded
            // one still remembers its advertised list in the state file, so the
            // marker stays; it is not cleared by "not loaded".
            if try service.isLoaded() {
                if let targetSocket {
                    try service.withdrawRoutes(socket: targetSocket)
                    settings.remoteRouterWithdrawalOwed = false
                    withdrawalConfirmed = true
                    routes = []
                } else if settings.remoteRouterWithdrawalOwed
                            || !routes.isEmpty
                            || !(preferences?.advertiseRoutes.isEmpty ?? true) {
                    settings.remoteRouterWithdrawalOwed = true
                }
                // One-shot guard: stop it now instead of leaving the job to
                // notice the owner's exit. The identity in the state stays.
                try? service.stop(expectedSocket: targetSocket)
            } else if settings.remoteRouterWithdrawalOwed
                        || !routes.isEmpty
                        || !(preferences?.advertiseRoutes.isEmpty ?? true) {
                // The state file still carries the list; deleting nothing here
                // means the next load could re-advertise it. Keep the marker.
                settings.remoteRouterWithdrawalOwed = true
            }
        } catch {
            // Leave the marker: the app is exiting, and the guard's owner watch
            // stops the daemon even when this withdrawal could not be confirmed.
            settings.remoteRouterWithdrawalOwed = true
            try? service.stop(expectedSocket: targetSocket)
        }
    }

    // MARK: Observation

    private func observeSettings() {
        settings.$remoteAccessEnabled
            // The initial value is not a transition. Acting on it would give
            // every launch — including one where the feature was never enabled
            // — a teardown that runs launchctl and deletes a plist.
            .dropFirst()
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                Task { @MainActor in
                    self?.handleEnabledChange()
                }
            }
            .store(in: &cancellables)
    }

    private func observeVPNStatus() {
        let box = vpnBox
        configuration.vpnStatusChanges?
            .sink { [weak self] connected in
                // The box is the thread-safe copy a detached command reads.
                box.set(connected)
                Task { @MainActor in
                    guard let self else { return }
                    if !connected {
                        // A later reconnect may already have landed; drive from
                        // the live box, not the event that was queued first.
                        guard !self.vpnBox.value else { return }
                        // A disconnect must withdraw even while a sync or a
                        // `set` is in flight; it must not wait behind a slow
                        // DNS pass.
                        self.vpnDidDisconnect()
                    } else if self.settings.remoteAccessEnabled {
                        // A reconnect is a new attempt: a back-off earned while
                        // the tunnel was down should not keep it stuck.
                        self.retryAttempts = 0
                        self.retryAfter = nil
                        self.reconcile()
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func handleEnabledChange() {
        guard !isShuttingDown, !isRemoving else { return }
        // Read the live intent, not the value that was published: a stale
        // `false` that was queued before a rapid off→on must not stop the
        // agent the user has already turned back on.
        let live = settings.remoteAccessEnabled
        if live {
            retryAttempts = 0
            retryAfter = nil
            prepareForEnable()
            reconcile()
        } else {
            if !teardownInFlight {
                bumpGeneration()
                signInTask?.cancel()
                signInTask = nil
                updateRefreshLoop()
                _ = startTeardown(removeIdentity: false)
            }
        }
    }

    /// Marks every running pass stale and sends the withdrawal at once, behind
    /// nothing except a `set` that is already in flight.
    private func vpnDidDisconnect() {
        guard settings.remoteAccessEnabled else {
            // Off: a `set` against a daemon that may not exist would only
            // manufacture a failure. If a withdrawal is still owed, retry the
            // teardown, which checks whether the agent is loaded first.
            if settings.remoteRouterWithdrawalOwed {
                disabledTeardownAttempted = false
                reconcile()
            }
            return
        }
        bumpGeneration()
        runCommand(.withdraw)
    }

    @discardableResult
    private func bumpGeneration() -> UInt64 {
        let next = generationBox.increment()
        syncRequested = false
        return next
    }

    private func prepareForEnable() {
        // Re-enabling after a crash, or after a teardown that could not confirm
        // a withdrawal, withdraws before it advertises again: the persisted
        // route list in the state file may still be live.
        if settings.remoteRouterWithdrawalOwed { withdrawalConfirmed = false }
        disabledTeardownAttempted = false
        reconcileAfterTeardown = false
        unsafeRepairAttempted = false
        pendingWithdraw = false
        updateRefreshLoop()
        if phase == .off || isFailedPhase {
            setPhase(.starting)
        }
    }

    private var isFailedPhase: Bool {
        if case .failed = phase { return true }
        return false
    }

    private func handleResetBegan() {
        guard !isShuttingDown else { return }
        // `beginReset()` already persisted the switch off; the teardown that
        // has to happen before credentials are deleted is started here as well
        // as from the settings publisher, because a reset must not depend on a
        // Combine delivery ordering.
        settings.remoteAccessEnabled = false
        bumpGeneration()
        _ = startTeardown(removeIdentity: false)
    }

    private func resetTeardown() async {
        settings.remoteAccessEnabled = false
        bumpGeneration()
        if let task = startTeardown(removeIdentity: false) {
            await task.value
        }
    }

    // MARK: Reconcile

    /// One level-triggered pass. Coalesces: a pass that arrives while another is
    /// running becomes one more pass after it, never a second concurrent one.
    private func reconcile() {
        guard !isShuttingDown else { return }
        if syncInFlight {
            syncRequested = true
            return
        }
        guard settings.remoteAccessEnabled else {
            setPhase(.off)
            // Off, but a crashed session may still owe a withdrawal. Try once;
            // an unloaded agent keeps the marker (the routes live in its state)
            // and does not loop or turn into a visible error.
            if settings.remoteRouterWithdrawalOwed,
               !disabledTeardownAttempted,
               !teardownInFlight {
                disabledTeardownAttempted = true
                _ = startTeardown(removeIdentity: false)
            }
            return
        }
        if teardownInFlight {
            // Off→on must not race the teardown it follows. The pass runs when
            // the teardown finishes.
            reconcileAfterTeardown = true
            return
        }
        guard let snapshot = makeSnapshot() else {
            toolsMissing = configuration.resolvedTools() == nil
            setPhase(toolsMissing ? .toolsMissing : .failed(missingConfigurationMessage))
            rebuildChecks()
            return
        }

        syncInFlight = true
        syncRequested = false
        let generation = snapshot.generation
        let work = Task.detached(priority: .utility) { [weak self] () -> RemoteSyncOutcome in
            guard let self else { return RemoteSyncOutcome.cancelled }
            return self.performSync(snapshot)
        }
        syncTask = Task { @MainActor [weak self] in
            let outcome = await work.value
            guard let self, !self.isShuttingDown else { return }
            self.apply(outcome, generation: generation)
        }
    }

    private var isBackoffActive: Bool {
        if retryAttempts >= maxRetries { return true }
        if let retryAfter, Date() < retryAfter { return true }
        return false
    }

    /// Re-queries the VPN's DNS while the feature is on. Domains change
    /// addresses without any local event, so a one-shot plan would rot.
    private func updateRefreshLoop() {
        guard settings.remoteAccessEnabled, !isShuttingDown else {
            refreshTask?.cancel()
            refreshTask = nil
            return
        }
        guard refreshTask == nil else { return }
        refreshTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                let interval = max(self?.refreshInterval ?? 30, 5)
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                guard !Task.isCancelled, let self else { return }
                guard self.settings.remoteAccessEnabled, !self.isShuttingDown else { return }
                self.reconcile()
            }
        }
    }

    var refreshInterval: TimeInterval = 30

    /// How long one sync pass may spend resolving targets. Test seam: a
    /// deterministic pass can force the deadline branch without slow lookups.
    var dnsPassBudget: TimeInterval = 25

    private func scheduleRetry() {
        guard !isShuttingDown, settings.remoteAccessEnabled else { return }
        guard retryAttempts < maxRetries, let fireAt = retryAfter else { return }
        let delay = max(0, fireAt.timeIntervalSinceNow)
        retryTask?.cancel()
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.retryTask = nil
            self.reconcile()
        }
    }

    /// The blocking half. Runs off the main actor with a snapshot that cannot
    /// change underneath it; it never touches published state.
    nonisolated private func performSync(_ snapshot: RemoteSyncSnapshot) -> RemoteSyncOutcome {
        guard snapshot.generation == generationBox.value else { return .cancelled }
        let service = RemoteRouterService(
            paths: snapshot.paths,
            tools: snapshot.tools,
            runner: snapshot.runner,
            launchAgentStore: snapshot.launchAgentStore,
            timeout: snapshot.timeout,
            appExecutable: snapshot.appExecutable,
            guardProvider: snapshot.guardProvider,
            toolResolver: snapshot.toolResolver
        )

        var runtime: RemoteRouterRuntime?
        // Bootstrap is serialized with teardown. The generation is checked
        // *after* taking the gate: a sync that began before a disable must not
        // re-create the agent that teardown just stopped.
        guard operationGate.wait(5) else { return .cancelled }
        let current = generationBox.value == snapshot.generation
        if current {
            do {
                try service.prepare()
                runtime = try service.ensureRuntime()
            } catch let error as RemoteRouterError {
                operationGate.signal()
                if case .unsupportedVersion = error {
                    return RemoteSyncOutcome(
                        error: error.errorDescription ?? "The Homebrew Tailscale tools are not supported.",
                        unsupportedVersionDetail: error.errorDescription ?? "The Homebrew Tailscale tools are not supported."
                    )
                }
                return RemoteSyncOutcome(error: error.errorDescription ?? "The router could not start.")
            } catch {
                operationGate.signal()
                return RemoteSyncOutcome(error: error.localizedDescription)
            }
        }
        operationGate.signal()
        guard current, generationBox.value == snapshot.generation else { return .cancelled }
        guard let runtime else { return .cancelled }

        let status: RemoteRouterStatus
        do {
            status = try service.status(socket: runtime.socketPath)
        } catch {
            // A daemon that was just bootstrapped may not answer for a moment.
            // This is not a failure the user should have to act on yet.
            return RemoteSyncOutcome(daemonUnavailable: true, runtime: runtime)
        }
        guard snapshot.generation == generationBox.value else { return .cancelled }
        let preferences = try? service.preferences(socket: runtime.socketPath)
        guard status.isRunning, snapshot.vpnConnected, snapshot.useTunneling else {
            return RemoteSyncOutcome(
                status: status,
                preferences: preferences,
                now: snapshot.now,
                runtime: runtime
            )
        }

        let hosts = snapshot.hostsText() ?? ""
        let parsedHosts = VPNSliceHosts.parse(hosts)
        let selection = RemoteRouterTunnel.select(hosts: parsedHosts, isUp: snapshot.tunnelIsUp)
        let dnsServers: [IPAddress]
        if case .device(let tunnel) = selection {
            dnsServers = parsedHosts.dnsServers(for: tunnel)
        } else {
            dnsServers = []
        }

        // One pass has a total budget. A long target list with a serial `dig`
        // each must not keep a stale plan alive for minutes.
        let deadline = Date().addingTimeInterval(snapshot.dnsBudget)
        let dns = RemoteRouterDNS(runner: snapshot.runner, timeout: 3)
        var resolved: [String: [IPAddress]] = [:]
        for domain in RemoteRouterPlanner.domainTargets(for: snapshot.targets) {
            // A generation bump means a disable, teardown or VPN loss now owns
            // the withdrawal; stay silent. An expired budget with the
            // generation intact is a different fact, and must reach the main
            // actor so the previous advertisement is withdrawn instead of
            // being left up until some later pass happens to finish.
            guard snapshot.generation == generationBox.value else { return .cancelled }
            guard Date() < deadline else {
                return RemoteSyncOutcome(
                    status: status,
                    preferences: preferences,
                    now: snapshot.now,
                    runtime: runtime,
                    dnsDeadlineExpired: true
                )
            }
            if let answers = dns.addresses(for: domain, servers: dnsServers) {
                // New addresses appear at once; an address that disappears from
                // two consecutive answers is dropped (see the cache).
                resolved[domain] = snapshot.domainCache.record(domain: domain, answers: answers)
            } else if !snapshot.domainCache.known(domain: domain).isEmpty {
                // The lookup failed; the cached answer is better than the
                // stale /etc/hosts fallback. With no cache at all the key is
                // left out, so the planner falls back to the hosts entries.
                resolved[domain] = snapshot.domainCache.known(domain: domain)
            }
        }
        guard snapshot.generation == generationBox.value else { return .cancelled }

        let probe = RemoteRouterRouteProbe(runner: snapshot.runner)
        let plan = RemoteRouterPlanner.plan(RemoteRouterPlanner.Input(
            targets: snapshot.targets,
            useTunneling: snapshot.useTunneling,
            vpnConnected: snapshot.vpnConnected,
            hostsText: hosts,
            resolvedDomains: resolved,
            macLANAddresses: snapshot.macLANAddresses,
            tunnelIsUp: snapshot.tunnelIsUp,
            interfaceForAddress: { address in
                guard Date() < deadline, snapshot.generation == self.generationBox.value else {
                    return nil
                }
                return probe.interfaceName(for: address)
            },
            maxRoutes: 48
        ))
        guard snapshot.generation == generationBox.value else { return .cancelled }
        return RemoteSyncOutcome(
            status: status,
            preferences: preferences,
            plan: plan,
            now: snapshot.now,
            runtime: runtime
        )
    }

    /// The main-actor half: publish the evidence, then drive one command.
    private func apply(_ outcome: RemoteSyncOutcome, generation: UInt64) {
        syncInFlight = false
        syncTask = nil
        guard !isShuttingDown else { return }
        // A pass that began before a disable, remove, reset or VPN loss carries
        // the old generation and must not publish routes or start a command.
        guard generation == generationBox.value else {
            finishPass()
            return
        }

        if let runtime = outcome.runtime, activeRuntime?.socketPath != runtime.socketPath {
            // A replacement daemon starts from the private alpha0 config with
            // an explicitly empty list. Nothing in this session verified its
            // predecessor's advertisement, so no cached evidence may survive.
            activeRuntime = runtime
            status = nil
            preferences = nil
            plan = nil
            plannedTunnelDevice = nil
            statusDate = nil
            lastSync = nil
            signInURL = nil
            canOpenSignIn = false
            domainCache.reset()
            settings.remoteRouterWithdrawalOwed = false
            withdrawalConfirmed = true
        }

        if let error = outcome.error {
            toolsCompatibilityError = outcome.unsupportedVersionDetail
            if outcome.unsupportedVersionDetail != nil { toolsVersionVerified = false }
            routerEvidence = error
            setPhase(.failed(error))
            rebuildChecks()
            finishPass()
            return
        }

        if outcome.runtime != nil { toolsVersionVerified = true }
        if let status = outcome.status {
            if status.isRunning {
                signInURL = nil
                canOpenSignIn = false
            }
            self.status = status
            self.statusDate = outcome.now
            self.lastSync = outcome.now
            self.keyExpiry = status.keyExpiry
            self.phones = status.peers
        } else {
            self.status = nil
            self.phones = []
        }
        self.preferences = outcome.preferences
        self.plan = outcome.plan
        self.plannedTunnelDevice = outcome.plan?.tunnelDevice
        self.toolsMissing = false
        toolsCompatibilityError = nil
        if outcome.error == nil { routerEvidence = nil }

        guard settings.remoteAccessEnabled else {
            publishOff()
            finishPass()
            return
        }

        guard let status = self.status else {
            setPhase(.starting)
            // A daemon that was just bootstrapped may need a moment. Try again
            // shortly without treating it as a user-visible failure or arming
            // the command back-off.
            retryTask?.cancel()
            retryTask = Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                guard !Task.isCancelled, let self, self.settings.remoteAccessEnabled else { return }
                self.retryTask = nil
                self.reconcile()
            }
            rebuildChecks()
            finishPass()
            return
        }

        if !status.isRunning {
            if status.needsMachineAuth {
                setPhase(.waitingForApproval)
                publishRouteList(advertised: outcome.preferences?.advertiseRoutes ?? [])
                rebuildChecks()
                finishPass()
                return
            }
            if status.backendState == "NeedsLogin" {
                setPhase(.needsSignIn)
            } else {
                setPhase(.starting)
            }
            publishRouteList(advertised: outcome.preferences?.advertiseRoutes ?? [])
            if status.backendState == "NeedsLogin" {
                withdrawIfNeeded(reason: .daemonNotRunning)
            }
            rebuildChecks()
            finishPass()
            return
        }

        guard vpnBox.value else {
            setPhase(.waitingForVPN)
            publishRouteList(advertised: outcome.preferences?.advertiseRoutes ?? [])
            withdrawIfNeeded(reason: .vpnDown)
            rebuildChecks()
            finishPass()
            return
        }

        if outcome.dnsDeadlineExpired {
            // The DNS pass ran out of its budget, so this pass has no plan to
            // compare with the daemon's list. Fail closed: withdraw whatever
            // the daemon still advertises now rather than leaving an old
            // advertisement in place. The refresh loop retries the lookups.
            setPhase(.starting)
            publishRouteList(advertised: outcome.preferences?.advertiseRoutes ?? [])
            withdrawIfNeeded(reason: .noUsableRoute)
            rebuildChecks()
            finishPass()
            return
        }

        guard let plan = outcome.plan else {
            setPhase(settings.useTunneling ? .starting : .needsSplitTunneling)
            if !settings.useTunneling {
                publishRouteList(advertised: outcome.preferences?.advertiseRoutes ?? [])
                withdrawIfNeeded(reason: .noUsableRoute)
                rebuildChecks()
            }
            finishPass()
            return
        }

        if plan.requiresSplitTunneling {
            setPhase(.needsSplitTunneling)
            publishPlan(plan, advertised: outcome.preferences?.advertiseRoutes ?? [])
            withdrawIfNeeded(reason: .noUsableRoute)
            rebuildChecks()
            finishPass()
            return
        }

        if let failure = plan.failure {
            setPhase(.failed(failure))
            publishPlan(plan, advertised: outcome.preferences?.advertiseRoutes ?? [])
            withdrawIfNeeded(reason: .noUsableRoute)
            rebuildChecks()
            finishPass()
            return
        }

        let advertised = outcome.preferences?.advertiseRoutes ?? []
        publishPlan(plan, advertised: advertised)
        if let preferences = outcome.preferences, let reason = preferences.unsafeReason {
            if unsafeRepairAttempted {
                setPhase(.failed(reason))
            } else {
                // Withdrawing is the repair: the `set` this runs also restores
                // the three preferences to false. Leaving the routes up while
                // showing a failure would be the worst of both.
                if !warnings.contains(reason) { warnings.append(reason) }
                unsafeRepairAttempted = true
                runCommand(.withdraw)
            }
            rebuildChecks()
            finishPass()
            return
        }
        unsafeRepairAttempted = false

        let desired = plan.advertisedCIDRs
        let desiredSet = RemoteRouterCIDR.normalizedSet(desired)
        let advertisedSet = RemoteRouterCIDR.normalizedSet(advertised)
        let allApproved = desiredSet.isSubset(of: RemoteRouterCIDR.normalizedSet(status.selfAllowedIPs))

        if plan.advertisedCIDRs.isEmpty {
            withdrawIfNeeded(reason: .noUsableRoute)
            setPhase(.needsSplitTunneling)
            rebuildChecks()
            finishPass()
            return
        }

        // Re-enabled after a crash or an unconfirmed teardown: the state file
        // may still carry the old advertised list, so withdraw it before
        // advertising anything again.
        if settings.remoteRouterWithdrawalOwed, !withdrawalConfirmed {
            runCommand(.withdraw)
            rebuildChecks()
            finishPass()
            return
        }

        if desiredSet != advertisedSet {
            // Re-check the box immediately before advertising: a disconnect
            // that landed after this pass was snapshotted must not be covered
            // by a fresh route advertisement.
            guard vpnBox.value else {
                setPhase(.waitingForVPN)
                withdrawIfNeeded(reason: .vpnDown)
                rebuildChecks()
                finishPass()
                return
            }
            runCommand(.advertise(desired))
            rebuildChecks()
            finishPass()
            return
        }

        setPhase(allApproved ? .ready : .waitingForApproval)
        rebuildChecks()
        finishPass()
    }

    private func finishPass() {
        guard syncRequested, !isShuttingDown else { return }
        syncRequested = false
        reconcile()
    }

    // MARK: Routes

    private func publishOff() {
        setPhase(.off)
        routes = []
        dnsServers = []
        splitDNSDomains = []
        warnings = []
        phones = []
        canOpenSignIn = false
        signInURL = nil
        status = nil
        preferences = nil
        plan = nil
        lastSync = nil
        keyExpiry = nil
        checks = makeChecks()
    }

    private func publishPlan(_ plan: RemoteRouterPlan, advertised: [String]) {
        publishRouteList(advertised: advertised)
        let approved = status?.selfAllowedIPs ?? []
        routes = RemoteRouterRouteStates.apply(
            to: plan.routes,
            advertised: advertised,
            approved: approved
        )
        dnsServers = plan.dnsServers.map(\.text)
        splitDNSDomains = plan.splitDNSDomains

        var allWarnings = plan.warnings
        if let status, status.otherUserPeers > 0 || status.taggedPeers > 0 {
            allWarnings.append(
                "This tailnet has devices owned by other users or tagged devices. Tailnet policy, not TurtleDiver, decides who may use these routes."
            )
        }
        if let preferences, let reason = preferences.unsafeReason {
            allWarnings.append(reason)
        }
        let desired = RemoteRouterCIDR.normalizedSet(plan.advertisedCIDRs)
        let stale = RemoteRouterCIDR.normalizedSet(advertised).subtracting(desired)
        if !stale.isEmpty {
            allWarnings.append(
                "The router is still advertising \(stale.count) route(s) that are no longer in the plan; they are being withdrawn."
            )
        }
        warnings = allWarnings
        rebuildChecks()
    }

    private func publishRouteList(advertised: [String]) {
        guard let plan else {
            routes = []
            return
        }
        routes = RemoteRouterRouteStates.apply(
            to: plan.routes,
            advertised: advertised,
            approved: status?.selfAllowedIPs ?? []
        )
    }

    private enum WithdrawReason {
        case daemonNotRunning
        case vpnDown
        case noUsableRoute
        case disabled
    }

    /// Withdraw whenever the evidence says routes may still be advertised and
    /// the reason we need them is gone. The durable marker means a crash between
    /// an advertise and its completion is still withdrawn here.
    private func withdrawIfNeeded(reason: WithdrawReason) {
        guard !isShuttingDown else { return }
        let advertised = RemoteRouterCIDR.normalizedSet(preferences?.advertiseRoutes ?? [])
        let owed = settings.remoteRouterWithdrawalOwed
        guard owed || !advertised.isEmpty else { return }
        runCommand(.withdraw)
    }

    // MARK: Commands

    private enum RouterCommand: Equatable {
        case advertise([String])
        case withdraw
    }

    /// One command at a time. A request that arrives mid-flight is remembered
    /// and resolved by the follow-up sync, so two `set`s never interleave.
    private func runCommand(_ command: RouterCommand) {
        guard !isShuttingDown, settings.remoteAccessEnabled || command == .withdraw else { return }
        // A teardown already withdraws and stops; a `set` beside it would race
        // the bootout. Remember that a withdrawal was wanted and let the
        // teardown's own withdrawal (and its marker rules) stand.
        if teardownInFlight {
            if command == .withdraw { pendingWithdraw = true }
            return
        }
        // A back-off only fences advertising. Withdrawals are the safety half
        // and must always be attempted, even after five failed advertisements.
        if case .advertise = command, isBackoffActive {
            setPhase(.failed(routerEvidence ?? "The router could not update the advertised routes."))
            scheduleRetry()
            return
        }
        guard !commandInFlight else {
            if command == .withdraw {
                // The safety half must not be lost to coalescing: run it as soon
                // as the in-flight command completes, on success or failure.
                pendingWithdraw = true
            } else {
                syncRequested = true
            }
            return
        }
        guard let snapshot = makeSnapshot() else {
            guard command == .withdraw else { return }
            // A withdrawal must not depend on Homebrew's tools: when they
            // disappear mid-session, the tool-free lifecycle stop still takes
            // the daemon — and the advertisement living in it — down. Nothing
            // was confirmed, so the durable marker stays set.
            settings.remoteRouterWithdrawalOwed = true
            guard configuration.paths != nil,
                  configuration.launchAgentStore != nil else { return }
            let message = RemoteRouterTools.missingMessage() + " The router is being stopped."
            routerEvidence = message
            setPhase(.failed(message))
            rebuildChecks()
            stopRuntimeAfterFailedWithdrawal()
            return
        }
        guard let socket = snapshot.socketPath else {
            setPhase(.failed("The router is not running on a verified socket."))
            rebuildChecks()
            return
        }

        if case .advertise = command {
            // Before the command, not after: a crash from here on leaves the
            // next launch knowing a withdrawal is owed.
            settings.remoteRouterWithdrawalOwed = true
        }
        commandInFlight = true
        setPhase(.syncing)
        let semaphore = DispatchSemaphore(value: 0)
        commandSemaphore = semaphore
        let service = RemoteRouterService(
            paths: snapshot.paths,
            tools: snapshot.tools,
            runner: snapshot.runner,
            launchAgentStore: snapshot.launchAgentStore,
            timeout: snapshot.timeout,
            appExecutable: snapshot.appExecutable,
            guardProvider: snapshot.guardProvider,
            toolResolver: snapshot.toolResolver
        )
        let box = vpnBox
        let generation = snapshot.generation
        let generationBox = generationBox
        let tunnelDevice = plannedTunnelDevice
        let tunnelIsUp = snapshot.tunnelIsUp

        let work = Task.detached(priority: .utility) { () -> Result<Void, RemoteRouterError> in
            defer { semaphore.signal() }
            do {
                switch command {
                case .advertise(let cidrs):
                    // The pass that produced this list may be seconds old. Look
                    // at the VPN, the planned tunnel and the generation again,
                    // immediately before the command: a route must never
                    // outlive the tunnel that justified it.
                    guard RemoteRouterAdvertisementGuard.stillJustified(
                        vpnConnected: box.value,
                        tunnelDevice: tunnelDevice,
                        tunnelIsUp: tunnelIsUp
                    ), generationBox.value == generation else {
                        return .failure(.commandFailed(
                            "The VPN tunnel is no longer up before the routes were advertised."
                        ))
                    }
                    try service.setRoutes(cidrs, socket: socket)
                case .withdraw:
                    try service.withdrawRoutes(socket: socket)
                }
                return .success(())
            } catch let error as RemoteRouterError {
                return .failure(error)
            } catch {
                return .failure(.commandFailed(error.localizedDescription))
            }
        }
        commandTask = Task { @MainActor [weak self] in
            let result = await work.value
            guard let self, !self.isShuttingDown else { return }
            self.finishCommand(command, result: result)
        }
    }

    private func finishCommand(_ command: RouterCommand, result: Result<Void, RemoteRouterError>) {
        commandInFlight = false
        commandSemaphore = nil
        commandTask = nil
        let wasWithdraw = command == .withdraw
        let mustWithdraw = pendingWithdraw || (!vpnBox.value && !wasWithdraw)
        pendingWithdraw = false
        guard !isShuttingDown else { return }

        switch result {
        case .success:
            retryAttempts = 0
            retryAfter = nil
            routerEvidence = nil
            switch command {
            case .advertise:
                settings.remoteRouterWithdrawalOwed = true
                // The status we hold predates the command; fetch a fresh one so
                // approval is read from the daemon, not assumed.
                statusDate = nil
            case .withdraw:
                // The one place the durable debt is cleared without deleting
                // the state: a withdrawal the daemon confirmed.
                settings.remoteRouterWithdrawalOwed = false
                withdrawalConfirmed = true
                statusDate = nil
            }
        case .failure(let error):
            let message = error.errorDescription ?? "The router command failed."
            routerEvidence = message
            if wasWithdraw {
                // A withdrawal that cannot be confirmed is not retried as a
                // command: stop the daemon now so the advertisement cannot
                // outlive this decision. The marker stays for the next launch.
                retryAttempts = 0
                retryAfter = nil
                unsafeRepairAttempted = false
                setPhase(.failed(message + " The router is being stopped."))
                rebuildChecks()
                stopRuntimeAfterFailedWithdrawal()
                return
            }
            retryAttempts += 1
            retryAfter = Date().addingTimeInterval(retryDelay)
            setPhase(.failed(message))
            rebuildChecks()
            if settings.remoteAccessEnabled {
                scheduleRetry()
            }
        }

        guard !isShuttingDown else { return }
        // An advertise that finished (or timed out) after the VPN dropped may
        // still have applied, so withdraw now rather than at the next retry.
        if mustWithdraw {
            runCommand(.withdraw)
            return
        }
        // Only an advertise can leave something to undo. Repeating a withdrawal
        // that just succeeded would never end.
        if case .success = result, !wasWithdraw, !settings.remoteAccessEnabled {
            runCommand(.withdraw)
            return
        }
        // A failure waits for the scheduled retry or the refresh loop. An
        // immediate pass would find the same routes and send the same `set`,
        // as fast as the daemon can refuse it.
        if case .failure = result { return }
        reconcile()
    }

    /// Retire the old autoload agent even when the feature is off.
    private func migrateLegacyInBackground() {
        guard let paths = configuration.paths,
              let store = configuration.launchAgentStore else { return }
        let service = makeService(
            paths: paths,
            store: store,
            tools: configuration.resolvedTools(),
            timeout: configuration.commandTimeout
        )
        let work = Task.detached(priority: .utility) {
            Result { try service.migrateLegacy() }
        }
        Task { @MainActor [weak self] in
            let result = await work.value
            guard let self else { return }
            switch result {
            case .success(let outcome):
                if outcome.confirmedWithdrawal {
                    self.settings.remoteRouterWithdrawalOwed = false
                    self.withdrawalConfirmed = true
                }
                if let conflict = outcome.conflict {
                    self.recordLegacyConflict(conflict)
                }
            case .failure(let error):
                self.recordLegacyConflict(
                    (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                )
            }
        }
    }

    private func recordLegacyConflict(_ message: String) {
        if !warnings.contains(message) { warnings.append(message) }
        guard settings.remoteAccessEnabled else { return }
        routerEvidence = message
        setPhase(.failed(message))
        rebuildChecks()
    }

    /// A withdrawal that cannot be confirmed stops the daemon immediately; the
    /// durable marker remains for the next launch. The owner-bound guard already
    /// guarantees that an app crash takes the daemon with it.
    private func stopRuntimeAfterFailedWithdrawal() {
        guard let paths = configuration.paths,
              let store = configuration.launchAgentStore else { return }
        let service = makeService(
            paths: paths,
            store: store,
            tools: configuration.resolvedTools(),
            timeout: configuration.commandTimeout
        )
        let targetSocket = activeRuntime?.socketPath
        activeRuntime = nil
        _ = bumpGeneration()
        Task.detached(priority: .utility) {
            try? service.stop(expectedSocket: targetSocket)
        }
    }

    // MARK: Teardown

    private struct TeardownOutcome: Sendable {
        var error: String?
        var notice: String?
        var withdrew = false
        var stopped = false
        var removed = false
    }

    /// Off: withdraw, bootout and remove the plist, keeping the identity. The
    /// same path with `removeIdentity` logs out and deletes the directory.
    ///
    /// This needs only `launchctl` and the plist; Homebrew's tools may already
    /// be gone, and turning the feature off must still remove the agent.
    @discardableResult
    private func startTeardown(removeIdentity: Bool) -> Task<Void, Never>? {
        if teardownInFlight, let teardownTask { return teardownTask }
        guard let paths = configuration.paths,
              let store = configuration.launchAgentStore else {
            setPhase(toolsMissing ? .toolsMissing : .off)
            return nil
        }
        bumpGeneration()
        signInTask?.cancel()
        signInTask = nil
        teardownInFlight = true
        setPhase(.syncing)
        let service = makeService(
            paths: paths,
            store: store,
            tools: configuration.resolvedTools(),
            timeout: configuration.commandTimeout
        )
        let gate = operationGate
        let task = Task { @MainActor [weak self] in
            // Serialize with a `set` that may still be in flight: a teardown
            // that raced it could be undone by the command's completion.
            if let commandTask = self?.commandTask {
                await commandTask.value
            }
            let work = Task.detached(priority: .utility) { () -> TeardownOutcome in
                var outcome = TeardownOutcome()
                guard gate.wait(10) else {
                    outcome.error = "Another router operation is still running."
                    return outcome
                }
                defer { gate.signal() }

                let targetSocket = service.currentSocket()
                // Withdraw first, and only when the agent is loaded and there is
                // a socket to target: an unloaded agent has no live routes, but
                // its state file still remembers the advertised list, so the
                // marker stays until a confirmed withdrawal or removal.
                do {
                    if try service.isLoaded(), let targetSocket {
                        try service.withdrawRoutes(socket: targetSocket)
                        outcome.withdrew = true
                    }
                } catch {
                    outcome.error = (error as? RemoteRouterError)?.errorDescription
                        ?? error.localizedDescription
                }

                // Never stop a replacement that appeared while the old socket
                // was being withdrawn. The socket is the generation identity;
                // a different one means another runtime now owns the guard.
                let replaced = service.currentSocket() != targetSocket
                if replaced {
                    if outcome.error == nil {
                        outcome.error = "The router was replaced while stopping; the replacement was left alone."
                    }
                } else {
                    // With no agent and no state there is no identity to sign
                    // out, and no device for the user to delete.
                    let hasIdentity = outcome.withdrew
                        || ((try? service.isLoaded()) ?? true)
                        || FileManager.default.fileExists(atPath: paths.stateFile.path)
                    if removeIdentity, hasIdentity {
                        do {
                            try service.logout(socket: targetSocket)
                        } catch {
                            // The node may stay in the tailnet; finish the
                            // teardown and tell the user to delete the device.
                            outcome.notice = "The router could not be signed out. Delete the turtlediver-remote device in the Tailscale admin console."
                        }
                    }

                    do {
                        try service.stop(expectedSocket: targetSocket)
                        outcome.stopped = true
                    } catch {
                        if outcome.error == nil {
                            outcome.error = (error as? RemoteRouterError)?.errorDescription
                                ?? error.localizedDescription
                        }
                    }
                }

                if removeIdentity {
                    // Only delete the state once the daemon is known to be down:
                    // a running daemon with the state file deleted would keep
                    // its in-memory routes with nothing left to withdraw them.
                    if outcome.stopped {
                        do {
                            try service.removeState()
                            outcome.removed = true
                        } catch {
                            if outcome.error == nil {
                                outcome.error = (error as? RemoteRouterError)?.errorDescription
                                    ?? error.localizedDescription
                            }
                        }
                    }
                }
                return outcome
            }
            let outcome = await work.value
            guard let self else { return }
            self.teardownInFlight = false
            self.teardownTask = nil
            self.finishTeardown(outcome, removeIdentity: removeIdentity)
        }
        teardownTask = task
        return task
    }

    private func finishTeardown(_ outcome: TeardownOutcome, removeIdentity: Bool) {
        if outcome.withdrew || outcome.removed {
            settings.remoteRouterWithdrawalOwed = false
            withdrawalConfirmed = true
        }
        guard !isShuttingDown else { return }

        let shouldReconcile = reconcileAfterTeardown
        reconcileAfterTeardown = false
        pendingWithdraw = false

        if let error = outcome.error {
            // A completed removal is still a completed removal; an earlier
            // withdrawal/logout failure is reported as a notice after the fact.
            if !outcome.removed {
                setPhase(.failed(error))
                rebuildChecks()
                return
            }
        }
        if removeIdentity || outcome.removed || !settings.remoteAccessEnabled {
            publishOff()
            if let notice = outcome.notice {
                warnings = [notice]
            }
            return
        }
        if shouldReconcile || settings.remoteAccessEnabled {
            reconcile()
        }
    }

    // MARK: Sign-in

    private func applySignInStatus(_ status: RemoteRouterStatus) {
        if let raw = status.authURL,
           let url = URL(string: raw),
           url.scheme?.lowercased() == "https",
           url.host?.isEmpty == false {
            signInURL = url
            canOpenSignIn = true
        } else {
            signInURL = nil
            canOpenSignIn = false
        }

        if status.isRunning {
            // Once signed in the URL and the page are no longer useful.
            signInURL = nil
            canOpenSignIn = false
            setPhase(.starting)
            reconcile()
        } else if status.needsMachineAuth {
            setPhase(.waitingForApproval)
        } else if status.needsLogin || status.backendState == "Stopped" {
            setPhase(.needsSignIn)
        } else {
            setPhase(.starting)
        }
        rebuildChecks()
    }

    // MARK: Checks

    private func rebuildChecks() {
        checks = makeChecks()
    }

    /// Every row is evidence, never a guess: `.unknown` is what an unasked
    /// question gets, and `.ok` requires something observed.
    private func makeChecks() -> [RemoteAccessCheck] {
        let tools: RemoteAccessCheck
        if toolsMissing || configuration.resolvedTools() == nil {
            tools = RemoteAccessCheck(
                id: "tools",
                title: "Tools",
                state: .failed,
                detail: RemoteRouterTools.missingMessage()
            )
        } else if let compatibilityError = toolsCompatibilityError {
            tools = RemoteAccessCheck(
                id: "tools",
                title: "Tools",
                state: .failed,
                detail: compatibilityError
            )
        } else if !toolsVersionVerified {
            tools = RemoteAccessCheck(
                id: "tools",
                title: "Tools",
                state: .unknown,
                detail: "Homebrew tailscaled and tailscale were found in the same directory; version not checked yet."
            )
        } else {
            tools = RemoteAccessCheck(
                id: "tools",
                title: "Tools",
                state: .ok,
                detail: "Homebrew tailscaled and tailscale were found in the same directory."
            )
        }

        let router: RemoteAccessCheck
        if toolsMissing {
            router = RemoteAccessCheck(id: "router", title: "Router", state: .unknown,
                                       detail: "The tools have to be installed first.")
        } else if let error = routerEvidence {
            router = RemoteAccessCheck(id: "router", title: "Router", state: .failed, detail: error)
        } else if let status {
            router = RemoteAccessCheck(
                id: "router",
                title: "Router",
                state: .ok,
                detail: "The separate router daemon is answering (state: \(status.backendState))."
            )
        } else {
            router = RemoteAccessCheck(
                id: "router",
                title: "Router",
                state: .unknown,
                detail: "The router has not answered yet."
            )
        }

        let signin: RemoteAccessCheck
        if let status {
            if status.isRunning {
                signin = RemoteAccessCheck(id: "signin", title: "Sign in", state: .ok,
                                           detail: "This Mac is signed in to its own tailnet node.")
            } else if status.backendState == "NeedsMachineAuth" {
                signin = RemoteAccessCheck(
                    id: "signin",
                    title: "Sign in",
                    state: .waiting,
                    detail: "This device itself needs approval. Enable it in the Tailscale admin console under Machines."
                )
            } else if status.backendState == "NeedsLogin" {
                signin = RemoteAccessCheck(
                    id: "signin",
                    title: "Sign in",
                    state: .waiting,
                    detail: "Sign in with the Tailscale account that owns the tailnet."
                )
            } else {
                signin = RemoteAccessCheck(
                    id: "signin",
                    title: "Sign in",
                    state: .unknown,
                    detail: "The router is still starting (state: \(status.backendState))."
                )
            }
        } else {
            signin = RemoteAccessCheck(id: "signin", title: "Sign in", state: .unknown,
                                       detail: "Sign-in state is not known yet.")
        }

        let vpn: RemoteAccessCheck
        if !settings.useTunneling {
            vpn = RemoteAccessCheck(
                id: "vpn",
                title: "VPN",
                state: .failed,
                detail: "Split tunneling is off. Remote Access cannot advertise a full tunnel."
            )
        } else if vpnBox.value {
            let detail: String
            if plan?.tunnelDevice != nil {
                detail = "The VPN is connected and vpn-slice is providing routes."
            } else {
                detail = "The VPN is connected."
            }
            vpn = RemoteAccessCheck(id: "vpn", title: "VPN", state: .ok, detail: detail)
        } else {
            vpn = RemoteAccessCheck(id: "vpn", title: "VPN", state: .waiting,
                                    detail: "Connect the VPN to make the routes available.")
        }

        let desired = RemoteRouterCIDR.normalizedSet(plan?.advertisedCIDRs ?? [])
        let advertised = RemoteRouterCIDR.normalizedSet(preferences?.advertiseRoutes ?? [])
        let approved = RemoteRouterCIDR.normalizedSet(status?.selfAllowedIPs ?? [])

        let routesCheck: RemoteAccessCheck
        if let plan, let failure = plan.failure {
            routesCheck = RemoteAccessCheck(id: "routes", title: "Routes", state: .failed, detail: failure)
        } else if let plan, plan.requiresSplitTunneling {
            routesCheck = RemoteAccessCheck(
                id: "routes",
                title: "Routes",
                state: .failed,
                detail: plan.warnings.first ?? "No usable route was found."
            )
        } else if desired.isEmpty {
            routesCheck = RemoteAccessCheck(id: "routes", title: "Routes", state: .unknown,
                                            detail: "No route plan has been built yet.")
        } else if desired == advertised {
            routesCheck = RemoteAccessCheck(
                id: "routes",
                title: "Routes",
                state: .ok,
                detail: "\(desired.count) route(s) are advertised by the router."
            )
        } else if settings.remoteRouterWithdrawalOwed && !vpnBox.value {
            routesCheck = RemoteAccessCheck(
                id: "routes",
                title: "Routes",
                state: .failed,
                detail: "Routes may still be advertised while the VPN is down. They are being withdrawn."
            )
        } else {
            routesCheck = RemoteAccessCheck(
                id: "routes",
                title: "Routes",
                state: .waiting,
                detail: "\(desired.count) route(s) are ready; waiting for the router to advertise them."
            )
        }

        let approval: RemoteAccessCheck
        if status == nil || desired.isEmpty {
            approval = RemoteAccessCheck(id: "approval", title: "Approval", state: .unknown,
                                         detail: "No route has been offered for approval yet.")
        } else {
            let count = desired.intersection(approved).count
            if count == desired.count {
                approval = RemoteAccessCheck(
                    id: "approval",
                    title: "Approval",
                    state: .ok,
                    detail: "All \(desired.count) route(s) are approved for this node in the tailnet."
                )
            } else {
                approval = RemoteAccessCheck(
                    id: "approval",
                    title: "Approval",
                    state: .waiting,
                    detail: "\(desired.count - count) of \(desired.count) route(s) still need approval in the Tailscale admin console."
                )
            }
        }

        let phone: RemoteAccessCheck
        if status == nil {
            phone = RemoteAccessCheck(id: "phone", title: "Phone", state: .unknown,
                                      detail: "No device list has been read yet.")
        } else if phones.isEmpty {
            phone = RemoteAccessCheck(
                id: "phone",
                title: "Phone",
                state: .unknown,
                detail: "No phone is listed in this tailnet. This Mac cannot verify iPhone setup or site access."
            )
        } else if phones.contains(where: \.online) {
            phone = RemoteAccessCheck(
                id: "phone",
                title: "Phone",
                state: .unknown,
                detail: "A phone is online in Tailscale. This does not verify iPhone setup or site access."
            )
        } else {
            phone = RemoteAccessCheck(
                id: "phone",
                title: "Phone",
                state: .unknown,
                detail: "A phone is listed but offline. This Mac cannot verify iPhone setup or site access."
            )
        }

        let rows: [String: RemoteAccessCheck] = [
            "tools": tools,
            "router": router,
            "signin": signin,
            "vpn": vpn,
            "routes": routesCheck,
            "approval": approval,
            "phone": phone,
        ]
        return RemoteAccessCheckIDs.all.compactMap { rows[$0] }
    }

    private func setPhase(_ next: RemoteAccessPhase) {
        guard phase != next else { return }
        phase = next
    }

    private var missingConfigurationMessage: String {
        "Remote Access is unavailable: the router's files or tools are missing."
    }

    private func makeService(
        paths: RemoteRouterPaths,
        store: any RemoteRouterLaunchAgentStoring,
        tools: RemoteRouterTools?,
        timeout: TimeInterval
    ) -> RemoteRouterService {
        RemoteRouterService(
            paths: paths,
            tools: tools,
            runner: configuration.runner,
            launchAgentStore: store,
            timeout: timeout,
            appExecutable: configuration.appExecutable
                ?? Bundle.main.executableURL
                ?? URL(fileURLWithPath: "/"),
            guardProvider: configuration.guardProvider,
            toolResolver: configuration.toolResolver
        )
    }

    private func makeSnapshot() -> RemoteSyncSnapshot? {
        guard let paths = configuration.paths,
              let tools = configuration.resolvedTools(),
              let store = configuration.launchAgentStore else {
            return nil
        }
        return RemoteSyncSnapshot(
            paths: paths,
            tools: tools,
            runner: configuration.runner,
            launchAgentStore: store,
            targets: settings.vpnSliceURLs,
            useTunneling: settings.useTunneling,
            vpnConnected: vpnBox.value,
            hostsText: configuration.hostsText,
            macLANAddresses: configuration.macLANAddresses(),
            tunnelIsUp: configuration.tunnelIsUp,
            now: configuration.now(),
            timeout: configuration.commandTimeout,
            dnsBudget: dnsPassBudget,
            domainCache: domainCache,
            guardProvider: configuration.guardProvider,
            appExecutable: configuration.appExecutable
                ?? Bundle.main.executableURL
                ?? URL(fileURLWithPath: "/"),
            toolResolver: configuration.toolResolver,
            socketPath: activeRuntime?.socketPath,
            generation: generationBox.value
        )
    }
}

// MARK: - Thread-safe plumbing

/// A Bool that the main queue writes and detached commands read. It is the
/// second look before an advertise: the snapshot that started a pass can be
/// seconds old by the time the command is built.
final class RemoteBooleanBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool

    init(_ value: Bool) { self.stored = value }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func set(_ newValue: Bool) {
        lock.lock()
        stored = newValue
        lock.unlock()
    }
}

/// Serializes service lifecycle work. A `DispatchSemaphore`, not a lock: the
/// waits have deadlines, so a stuck operation reports rather than hangs the
/// caller.
final class RemoteOperationGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 1)

    func wait(_ timeout: TimeInterval) -> Bool {
        semaphore.wait(timeout: .now() + timeout) == .success
    }

    func signal() {
        semaphore.signal()
    }
}

/// The generation every detached pass carries. A disable, remove, reset or VPN
/// loss increments it; a pass whose value no longer matches is stale and may
/// not advertise.
final class RemoteGenerationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: UInt64 = 0

    var value: UInt64 {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    @discardableResult
    func increment() -> UInt64 {
        lock.lock(); defer { lock.unlock() }
        stored &+= 1
        return stored
    }
}

/// Immutable work order for one detached sync.
struct RemoteSyncSnapshot: Sendable {
    let paths: RemoteRouterPaths
    let tools: RemoteRouterTools
    let runner: any RemoteRouterCommandRunning
    let launchAgentStore: any RemoteRouterLaunchAgentStoring
    let targets: [String]
    let useTunneling: Bool
    let vpnConnected: Bool
    let hostsText: @Sendable () -> String?
    let macLANAddresses: [IPAddress]
    let tunnelIsUp: @Sendable (String) -> Bool
    let now: Date
    let timeout: TimeInterval
    /// The time this pass may spend on DNS lookups before it fails closed.
    let dnsBudget: TimeInterval
    let domainCache: RemoteDomainAnswerCache
    let guardProvider: (any RemoteRouterGuardProviding)?
    let appExecutable: URL
    let toolResolver: (@Sendable (RemoteRouterTools) -> RemoteRouterTools)?
    /// The socket this pass was planned against. Commands capture it, so a
    /// replacement daemon is never reached by a stale command.
    let socketPath: String?
    let generation: UInt64
}

/// What one detached sync found. It carries evidence only; the main actor turns
/// it into published state and commands.
struct RemoteSyncOutcome: Sendable {
    var status: RemoteRouterStatus?
    var preferences: RemoteRouterPreferences?
    var plan: RemoteRouterPlan?
    var error: String?
    var unsupportedVersionDetail: String?
    var daemonUnavailable = false
    var now: Date?
    var runtime: RemoteRouterRuntime?
    /// The pass stopped before the whole target list was resolved, with its
    /// generation still current. Unlike a cancellation, this must be applied.
    var dnsDeadlineExpired = false

    init(
        status: RemoteRouterStatus? = nil,
        preferences: RemoteRouterPreferences? = nil,
        plan: RemoteRouterPlan? = nil,
        error: String? = nil,
        unsupportedVersionDetail: String? = nil,
        daemonUnavailable: Bool = false,
        now: Date? = nil,
        runtime: RemoteRouterRuntime? = nil,
        dnsDeadlineExpired: Bool = false
    ) {
        self.status = status
        self.preferences = preferences
        self.plan = plan
        self.error = error
        self.unsupportedVersionDetail = unsupportedVersionDetail
        self.daemonUnavailable = daemonUnavailable
        self.now = now
        self.runtime = runtime
        self.dnsDeadlineExpired = dnsDeadlineExpired
    }

    static let cancelled = RemoteSyncOutcome(error: "Remote Access stopped.")
}
