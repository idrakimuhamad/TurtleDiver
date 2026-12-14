import Foundation

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

#if canImport(TurtleDiverCore)
import TurtleDiverCore
#endif
#if canImport(TurtleDiverRules)
import TurtleDiverRules
#endif

// MARK: - Request Log

/// Transport that produced the request.
public enum RequestTransport: String, Sendable {
    case http
    case socks5
}

/// One request row for the dashboard (Phase 5 renders this).
public struct RequestEntry: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let startedAt: Date
    public let host: String
    public let port: Int
    /// The rule that matched (nil = default/FINAL-miss).
    public let rule: ProfileRule?
    /// Policy the request was resolved to (as written in the profile).
    public let policy: String
    public var bytesToDestination: Int
    public var bytesToClient: Int
    public let transport: RequestTransport
    /// The LAN client's IPv4 address when this request arrived on the shared
    /// listener (`startSharing`); `nil` for the loopback listener, whose peer is
    /// always this Mac. In-memory only, like the rest of the log.
    public let client: String?
    /// Error text when the relay finished abnormally.
    public var error: String?
    public var endedAt: Date?
    /// Everything the engine could learn about this request without
    /// decrypting anything (nil = not captured, or nothing to capture).
    public var detail: RequestDetail?

    public var duration: TimeInterval? {
        endedAt.map { $0.timeIntervalSince(startedAt) }
    }

    init(
        id: UUID = UUID(),
        startedAt: Date = Date(),
        host: String,
        port: Int,
        rule: ProfileRule?,
        policy: String,
        bytesToDestination: Int,
        bytesToClient: Int,
        transport: RequestTransport,
        client: String? = nil,
        error: String?,
        detail: RequestDetail? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.host = host
        self.port = port
        self.rule = rule
        self.policy = policy
        self.bytesToDestination = bytesToDestination
        self.bytesToClient = bytesToClient
        self.transport = transport
        self.client = client
        self.error = error
        self.endedAt = nil
        self.detail = detail
    }
}

/// Ring buffer of recent requests (last N), thread-safe. `onChange` fires on
/// the mutating thread; the UI bridges to main.
public final class RequestLog: @unchecked Sendable {

    private let capacity: Int
    private let lock = NSLock()
    private var entries: [RequestEntry] = []
    private var byID: [UUID: Int] = [:]

    public var onChange: (() -> Void)?

    /// How many of the most recent entries may carry a detail payload. A detail
    /// is an order of magnitude larger than its row, and nobody scrolls 200
    /// rows back to read headers, so the oldest details are dropped first —
    /// the row itself always survives until the ring turns it over.
    public static let detailCapacity = 200

    private var capturesDetailsStorage = true
    private var revealsSensitiveHeadersStorage = false

    /// Whether newly captured entries keep a detail payload. The servers read
    /// this per request, so turning it off takes effect immediately; turning it
    /// back on cannot recover what was never kept.
    public var capturesDetails: Bool {
        get { lock.withLock { capturesDetailsStorage } }
        set { lock.withLock { capturesDetailsStorage = newValue } }
    }

    /// Whether sensitive header values (cookies, authorization, tokens) are
    /// kept as-is. Off by default, and it only affects *new* captures: a value
    /// withheld at capture time is not held anywhere to reveal later.
    public var revealsSensitiveHeaders: Bool {
        get { lock.withLock { revealsSensitiveHeadersStorage } }
        set { lock.withLock { revealsSensitiveHeadersStorage = newValue } }
    }

    public init(capacity: Int = 1000) {
        self.capacity = max(1, capacity)
    }

    /// Appends a new in-flight entry and returns it (with its id).
    @discardableResult
    public func append(_ entry: RequestEntry) -> RequestEntry {
        lock.lock()
        entries.append(entry)
        byID[entry.id] = entries.count - 1
        trimIfNeededLocked()
        lock.unlock()
        onChange?()
        return entry
    }

    /// Attaches (or extends) the detail for an entry.
    ///
    /// Captures arrive from two directions that race with each other and with
    /// the entry's own retirement, so a late or repeated capture merges rather
    /// than replaces, and one for an entry that has already been trimmed away
    /// is dropped.
    public func attachDetail(id: UUID, detail: RequestDetail) {
        guard !detail.isEmpty else { return }
        lock.lock()
        if capturesDetailsStorage, let index = byID[id] {
            entries[index].detail = (entries[index].detail ?? RequestDetail()).merged(with: detail)
            trimDetailsLocked()
        }
        lock.unlock()
        onChange?()
    }

    /// Updates an in-flight entry when its relay finishes.
    public func finish(id: UUID, bytesToDestination: Int, bytesToClient: Int, error: String?) {
        lock.lock()
        if let index = byID[id] {
            entries[index].bytesToDestination = bytesToDestination
            entries[index].bytesToClient = bytesToClient
            entries[index].error = error
            entries[index].endedAt = Date()
        }
        lock.unlock()
        onChange?()
    }

    /// Snapshot of the most recent entries (newest last).
    public func snapshot() -> [RequestEntry] {
        lock.withLock { entries }
    }

    public var count: Int {
        lock.withLock { entries.count }
    }

    public func clear() {
        lock.lock()
        entries.removeAll()
        byID.removeAll()
        lock.unlock()
        onChange?()
    }

    /// Drops details from the oldest entries once too many carry one.
    private func trimDetailsLocked() {
        var carrying = entries.reduce(0) { $0 + ($1.detail == nil ? 0 : 1) }
        guard carrying > Self.detailCapacity else { return }
        for index in entries.indices where carrying > Self.detailCapacity {
            if entries[index].detail != nil {
                entries[index].detail = nil
                carrying -= 1
            }
        }
    }

    private func trimIfNeededLocked() {
        guard entries.count > capacity else { return }
        let excess = entries.count - capacity
        let removed = Array(entries[..<excess])
        entries.removeFirst(excess)
        for entry in removed { byID.removeValue(forKey: entry.id) }
        // Reindex survivors.
        byID.removeAll()
        for (index, entry) in entries.enumerated() { byID[entry.id] = index }
    }
}

// MARK: - Relay Registry

/// Owns live relays and the shared relay queue. Retain/release counts keep
/// the process from exiting a connect-completion closure into a freed relay.
public final class RelayRegistry: @unchecked Sendable {

    /// Serial queue all relays pump on. One queue keeps the event handlers
    /// ordered; the pump does no blocking work, so a single queue scales fine
    /// for a local proxy's typical load.
    public let queue = DispatchQueue(label: "com.turtlediver.engine.relay", qos: .userInitiated)

    private let lock = NSLock()
    private var relays: [ObjectIdentifier: RelayConnection] = [:]
    private var counts: [ObjectIdentifier: Int] = [:]

    /// Fired when the last relay retires (engine can idle-stop timers).
    public var onAllRelaysFinished: (() -> Void)?

    public init() {}

    func retain(_ relay: RelayConnection) {
        lock.lock()
        let key = ObjectIdentifier(relay)
        relays[key] = relay
        counts[key, default: 0] += 1
        lock.unlock()
    }

    func release(_ relay: RelayConnection) {
        lock.lock()
        let key = ObjectIdentifier(relay)
        let remaining = (counts[key] ?? 0) - 1
        if remaining <= 0 {
            counts.removeValue(forKey: key)
            relays.removeValue(forKey: key)
        } else {
            counts[key] = remaining
        }
        let empty = relays.isEmpty
        lock.unlock()
        if empty { onAllRelaysFinished?() }
    }

    /// Number of live relays (for the dashboard).
    public var activeCount: Int {
        lock.withLock { relays.count }
    }

    /// Force-closes every live relay (engine stop).
    public func closeAll() {
        lock.lock()
        let all = Array(relays.values)
        lock.unlock()
        for relay in all { relay.finish(with: RelayError.upstreamConnectFailed("engine stopped")) }
    }
}

// MARK: - Sharing

/// How the LAN ("share with a device") listener is set up: which address to
/// bind, and the credential/allow-list that admits a phone on the same Wi-Fi.
public struct ShareConfiguration: Equatable, Sendable {
    /// The IPv4 address to bind: the LAN address for the LAN listener, or the
    /// Mac's tailnet address for the tailnet listener, e.g. "192.168.1.20".
    public var host: String
    /// Same number as the loopback HTTP port (the phone is configured to it).
    public var port: Int
    public var username: String
    public var password: String
    /// IPv4 addresses admitted without credentials, e.g. the phone itself.
    public var allowedClients: Set<String>
    /// Whether the tunnel carries everything or only explicit `vpn-slice`
    /// targets. Drives the PAC the shared device fetches.
    public var tunnelMode: SharePACGenerator.TunnelMode

    public init(
        host: String,
        port: Int,
        username: String,
        password: String,
        allowedClients: Set<String>,
        tunnelMode: SharePACGenerator.TunnelMode = .fullTunnel
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.password = password
        self.allowedClients = allowedClients
        self.tunnelMode = tunnelMode
    }
}

/// How the tailnet ("share over Tailscale") listener is set up: which tailnet
/// address to bind, the PAC host the device dials, the credential/allow-list,
/// and the caller-supplied same-user check that admits a device on the tailnet.
public struct TailnetShareConfiguration: Sendable {
    /// The Mac's tailnet IPv4 address to bind, e.g. "100.101.102.103".
    public var host: String
    /// Same number as the loopback HTTP port (the phone is configured to it).
    public var port: Int
    /// The host the served PAC names for the phone to dial: the MagicDNS name
    /// when there is one, else `host`.
    public var pacHost: String
    public var username: String
    public var password: String
    public var allowedClients: Set<String>
    public var tunnelMode: SharePACGenerator.TunnelMode
    /// The sole admission check for the tailnet listener: a peer address is
    /// forwarded to only when this returns true for it. The allow-list and Basic
    /// credentials are not a fallback, so a peer they would admit is still
    /// refused without a positive verdict here. Called on a network I/O queue;
    /// it may block briefly and must be thread-safe and fail closed.
    public var isSameUser: @Sendable (String) -> Bool

    public init(
        host: String,
        port: Int,
        pacHost: String,
        username: String,
        password: String,
        allowedClients: Set<String>,
        tunnelMode: SharePACGenerator.TunnelMode,
        isSameUser: @escaping @Sendable (String) -> Bool
    ) {
        self.host = host
        self.port = port
        self.pacHost = pacHost
        self.username = username
        self.password = password
        self.allowedClients = allowedClients
        self.tunnelMode = tunnelMode
        self.isSameUser = isSameUser
    }
}

/// A client a shared listener turned away: for want of valid credentials on the
/// LAN listener, or for want of the Mac owner's tailnet identity on the tailnet
/// listener. In-memory bookkeeping (most recent refusal first), never persisted.
public struct RefusedClient: Equatable, Sendable {
    public let address: String
    public let lastAttempt: Date
    public let attempts: Int
    /// True when the tailnet listener refused this peer; false for the LAN
    /// listener. The same address can be refused by both, and the two refusals
    /// need different remedies, so they are recorded separately.
    public let viaTailnet: Bool
}

// MARK: - ProxyEngine

/// Lifecycle owner for the local proxy listeners:
/// - starts/stops the HTTP and SOCKS5 listeners from the profile's
///   `[General]` listen addresses,
/// - owns the `RuleMatcher` (matching), `PolicyStore` (resolution),
///   `RequestLog` (dashboard data) and `RelayRegistry` (live relays),
/// - hot-swaps the profile into matcher + policy store.
///
/// The engine is independent of the VPN (Surge-like): the app may run it with
/// or without a tunnel, and the VPN's own flow is untouched.
public final class ProxyEngine: @unchecked Sendable {

    // MARK: Collaborators

    public let matcher: RuleMatcher
    public let policyStore: PolicyStore
    public let requestLog: RequestLog
    public let relayRegistry: RelayRegistry

    private let httpServer: HTTPProxyServer
    private let socksServer: SOCKS5Server

    private let lock = NSLock()
    private var running = false
    private var httpPort: Int?
    private var socksPort: Int?

    /// Live shared (LAN) listener, if sharing is on.
    private var shareServer: HTTPProxyServer?
    private var shareConfig: ShareConfiguration?
    /// Live tailnet listener, if "share over Tailscale" is on. Independent of
    /// the LAN listener: each can run without the other.
    private var tailnetServer: HTTPProxyServer?
    private var tailnetConfig: TailnetShareConfiguration?
    /// Refused shared clients, most recent first (cap ~20).
    private var refusedStorage: [RefusedClient] = []

    /// Fired (on any queue) when a shared client is refused for want of valid
    /// credentials — on a first refusal and on every repeat. Set by the UI to
    /// surface a notice; kept separate from the internal recording.
    public var onRefusedClient: (@Sendable (String) -> Void)?

    private static let refusedCapacity = 20

    // MARK: Init

    public convenience init(
        profile: Profile,
        policyStore: PolicyStore? = nil,
        requestLog: RequestLog = RequestLog(),
        relayRegistry: RelayRegistry = RelayRegistry(),
        dnsResolver: DNSResolving = CachingDNSResolver()
    ) {
        let store = policyStore ?? PolicyStore(profile: profile, autoStartTesting: false)
        self.init(
            matcher: RuleMatcher(profile: profile, resolver: dnsResolver),
            policyStore: store,
            requestLog: requestLog,
            relayRegistry: relayRegistry
        )
    }

    /// Designated initializer: collaborators are created or injected.
    public init(
        matcher: RuleMatcher,
        policyStore: PolicyStore,
        requestLog: RequestLog = RequestLog(),
        relayRegistry: RelayRegistry = RelayRegistry()
    ) {
        self.matcher = matcher
        self.policyStore = policyStore
        self.requestLog = requestLog
        self.relayRegistry = relayRegistry
        self.httpServer = HTTPProxyServer(
            matcher: matcher, policyStore: policyStore,
            requestLog: requestLog, relayRegistry: relayRegistry
        )
        self.socksServer = SOCKS5Server(
            matcher: matcher, policyStore: policyStore,
            requestLog: requestLog, relayRegistry: relayRegistry
        )
    }

    // MARK: Status

    public var isRunning: Bool {
        lock.withLock { running }
    }

    /// Bound ports after a successful start (nil = not listening).
    public var listeningPorts: (http: Int?, socks5: Int?) {
        lock.withLock { (httpPort, socksPort) }
    }

    // MARK: Sharing

    /// Starts (or replaces) the shared LAN listener: a second HTTP listener at
    /// `config.host:config.port` that shares this engine's matcher, policy
    /// store, relay registry and request log, but demands credentials (or an
    /// allow-listed client address) before serving a request.
    ///
    /// Throws if the address cannot be bound; any previous share is torn down
    /// first, since a replacement almost always reuses the same port.
    public func startSharing(_ config: ShareConfiguration) throws {
        stopSharing()
        let server = HTTPProxyServer(
            matcher: matcher,
            policyStore: policyStore,
            requestLog: requestLog,
            relayRegistry: relayRegistry,
            acceptQueue: DispatchQueue(label: "com.turtlediver.engine.http.share.accept", qos: .userInitiated),
            accessPolicy: ProxyAccessPolicy(
                username: config.username,
                password: config.password,
                allowedClients: config.allowedClients
            ),
            onRefusedClient: { [weak self] address in
                self?.recordRefusal(address, viaTailnet: false)
            },
            // Generated per fetch, from the engine's current profile and
            // policy selections, so a rule edit is live on the device's next
            // refresh. Weak: the engine owns the server.
            pacProvider: { [weak self] in self?.sharePACDocument() }
        )
        try server.start(host: config.host, port: config.port)
        lock.lock()
        shareServer = server
        shareConfig = config
        lock.unlock()
    }

    /// Hot-swaps the shared listener's credentials, allow-list and tunnel mode
    /// without rebinding; in-flight relays are untouched. `tunnelMode` is
    /// optional so an existing caller can change only the access rules.
    public func updateShareAccess(
        username: String,
        password: String,
        allowedClients: Set<String>,
        tunnelMode: SharePACGenerator.TunnelMode? = nil
    ) {
        lock.lock()
        if var config = shareConfig {
            config.username = username
            config.password = password
            config.allowedClients = allowedClients
            if let tunnelMode { config.tunnelMode = tunnelMode }
            shareConfig = config
        }
        let server = shareServer
        lock.unlock()
        server?.updateAccessPolicy(ProxyAccessPolicy(
            username: username, password: password, allowedClients: allowedClients
        ))
    }

    /// Closes the shared LAN listener and every relay that originated from it.
    /// Loopback relays are untouched. The refused-client record is kept.
    public func stopSharing() {
        lock.lock()
        let server = shareServer
        shareServer = nil
        shareConfig = nil
        lock.unlock()
        // The server's own teardown fences admission, wakes pre-relay
        // connections and finishes its relays — including any request accepted
        // just before the fence.
        server?.stop()
    }

    /// The shared listener's bound address, or nil when sharing is off.
    public var sharingAddress: (host: String, port: Int)? {
        lock.withLock { shareConfig.map { ($0.host, $0.port) } }
    }

    // MARK: Tailnet sharing

    /// Starts (or replaces) the tailnet listener: a second shared HTTP listener
    /// bound to the Mac's Tailscale address so a phone on the tailnet can route
    /// through this Mac's VPN. It shares the engine's matcher, policy store,
    /// relay registry and request log with the LAN listener, but admits a peer
    /// only when `config.isSameUser` vouches for it: the allow-list and Basic
    /// credentials do not widen that. The LAN listener (`startSharing`) is not
    /// affected.
    ///
    /// Throws if the address cannot be bound; any previous tailnet listener is
    /// torn down first, since a replacement almost always reuses the same port.
    /// The new listener is published only after the bind succeeds, so a failure
    /// leaves no half-started state behind.
    public func startTailnetSharing(_ config: TailnetShareConfiguration) throws {
        stopTailnetSharing()
        let server = HTTPProxyServer(
            matcher: matcher,
            policyStore: policyStore,
            requestLog: requestLog,
            relayRegistry: relayRegistry,
            acceptQueue: DispatchQueue(label: "com.turtlediver.engine.http.tailnet-share.accept", qos: .userInitiated),
            accessPolicy: ProxyAccessPolicy(
                username: config.username,
                password: config.password,
                allowedClients: config.allowedClients
            ),
            onRefusedClient: { [weak self] address in
                self?.recordRefusal(address, viaTailnet: true)
            },
            // Generated per fetch, from the engine's current profile and policy
            // selections, naming `pacHost` (MagicDNS) rather than the bind
            // address the phone cannot necessarily reach. Weak: the engine owns
            // the server.
            pacProvider: { [weak self] in self?.tailnetSharePACDocument() },
            // Stored on the listener, not in the policy: an `updateAccessPolicy`
            // hot-swap replaces the policy wholesale and must not drop the
            // (possibly slow) same-user check.
            admitPeer: config.isSameUser
        )
        try server.start(host: config.host, port: config.port)
        lock.lock()
        tailnetServer = server
        tailnetConfig = config
        lock.unlock()
    }

    /// Hot-swaps the tailnet listener's credentials, allow-list and tunnel mode
    /// without rebinding; in-flight relays and the ownership check are
    /// untouched. Credentials and the allow-list do not admit a peer on this
    /// listener, but rotating the password rotates the PAC token. `tunnelMode`
    /// is optional so a caller can change only the access rules.
    public func updateTailnetShareAccess(
        username: String,
        password: String,
        allowedClients: Set<String>,
        tunnelMode: SharePACGenerator.TunnelMode? = nil
    ) {
        lock.lock()
        if var config = tailnetConfig {
            config.username = username
            config.password = password
            config.allowedClients = allowedClients
            if let tunnelMode { config.tunnelMode = tunnelMode }
            tailnetConfig = config
        }
        let server = tailnetServer
        lock.unlock()
        server?.updateAccessPolicy(ProxyAccessPolicy(
            username: username, password: password, allowedClients: allowedClients
        ))
    }

    /// Closes the tailnet listener and every relay that originated from it. LAN
    /// and loopback relays are untouched. The refused-client record is kept.
    /// Idempotent.
    public func stopTailnetSharing() {
        lock.lock()
        let server = tailnetServer
        tailnetServer = nil
        tailnetConfig = nil
        lock.unlock()
        // The server's own teardown fences admission, wakes pre-relay
        // connections and finishes its relays — including any request accepted
        // just before the fence.
        server?.stop()
    }

    /// The tailnet listener's bound address, or nil when it is off.
    public var tailnetSharingAddress: (host: String, port: Int)? {
        lock.withLock { tailnetConfig.map { ($0.host, $0.port) } }
    }

    /// Builds the PAC document from the *current* matcher, policy store and
    /// share configuration. Called by the shared listener on each fetch; a nil
    /// result means sharing stopped in the meantime.
    ///
    /// Policy classification is deliberately side-effect-free: it must not
    /// advance a load-balance counter or otherwise perturb the engine's own
    /// routing just because a phone asked for its PAC.
    private func sharePACDocument() -> String? {
        let config = lock.withLock { shareConfig }
        guard let config else { return nil }
        return pacDocument(proxyHost: config.host, proxyPort: config.port, mode: config.tunnelMode)
    }

    /// Builds the PAC document for the tailnet listener. The proxy host is
    /// `pacHost`, not the bound tailnet address: the phone is told to dial the
    /// MagicDNS name (when there is one) because that is what it can resolve.
    private func tailnetSharePACDocument() -> String? {
        let config = lock.withLock { tailnetConfig }
        guard let config else { return nil }
        return pacDocument(proxyHost: config.pacHost, proxyPort: config.port, mode: config.tunnelMode)
    }

    /// Shared PAC builder for both listeners: same rules, mode and token path,
    /// only the host/port the document names differ.
    private func pacDocument(
        proxyHost: String,
        proxyPort: Int,
        mode: SharePACGenerator.TunnelMode
    ) -> String {
        func isDirect(_ policy: String) -> Bool {
            policyStore.effect(of: policy) == .direct
        }

        let pacRules = SharePACGenerator.rules(from: matcher.expandedRules, isDirect: isDirect)
        return SharePACGenerator.pac(SharePACGenerator.Configuration(
            proxyHost: proxyHost,
            proxyPort: proxyPort,
            mode: mode,
            rules: pacRules,
            finalUsesProxy: !isDirect(matcher.defaultPolicyName)
        ))
    }

    /// Clients the shared listener refused, most recent first.
    public var refusedClients: [RefusedClient] {
        lock.withLock { refusedStorage }
    }

    /// Drops the LAN refusal for `address`. A tailnet refusal for the same
    /// address is kept: approving it on the LAN does nothing for its Tailscale
    /// identity, which is what the tailnet listener refused.
    public func forgetRefusedClient(_ address: String) {
        lock.withLock {
            refusedStorage.removeAll { $0.address == address && !$0.viaTailnet }
        }
    }

    /// Connections the shared listener has accepted but not yet turned into a
    /// relay. Internal: it exists so a test can prove `stopSharing()` fences a
    /// half-sent request instead of racing the accept loop.
    var sharedPendingConnectionCount: Int {
        lock.withLock { shareServer?.pendingConnectionCount ?? 0 }
    }

    /// Records a refusal, bumping the attempt count for a repeat on the same
    /// listener, and notifies the observer. Capped at the most recent
    /// ``refusedCapacity`` entries.
    private func recordRefusal(_ address: String, viaTailnet: Bool) {
        let now = Date()
        lock.lock()
        if let index = refusedStorage.firstIndex(where: {
            $0.address == address && $0.viaTailnet == viaTailnet
        }) {
            let attempts = refusedStorage[index].attempts + 1
            refusedStorage.remove(at: index)
            refusedStorage.insert(
                RefusedClient(address: address, lastAttempt: now, attempts: attempts, viaTailnet: viaTailnet),
                at: 0
            )
        } else {
            refusedStorage.insert(
                RefusedClient(address: address, lastAttempt: now, attempts: 1, viaTailnet: viaTailnet),
                at: 0
            )
            if refusedStorage.count > Self.refusedCapacity {
                refusedStorage.removeLast(refusedStorage.count - Self.refusedCapacity)
            }
        }
        lock.unlock()
        onRefusedClient?(address)
    }

    // MARK: Lifecycle

    /// Starts listeners per the profile's `http-listen` / `socks5-listen`
    /// settings. `http-listen` / `socks5-listen` accept `host:port`; empty
    /// disables that listener.
    public func start(profile: Profile, ruleSets: [String: [ProfileRule]]? = nil) throws {
        if lock.withLock({ running }) {
            stop() // hot-restart with the new profile
        }

        var errors: [Error] = []

        let httpListen = profile.general.httpListen
        if !httpListen.isEmpty, let (host, port) = Self.parseListen(httpListen) {
            do {
                try httpServer.start(host: host, port: port)
                lock.lock(); httpPort = port; lock.unlock()
            } catch {
                errors.append(error)
            }
        }

        let socksListen = profile.general.socks5Listen
        if !socksListen.isEmpty, let (host, port) = Self.parseListen(socksListen) {
            do {
                try socksServer.start(host: host, port: port)
                lock.lock(); socksPort = port; lock.unlock()
            } catch {
                errors.append(error)
            }
        }

        matcher.updateProfile(profile, ruleSets: ruleSets)
        policyStore.updateProfile(profile)

        lock.lock()
        if errors.count == ((profile.general.httpListen.isEmpty ? 0 : 1) + (profile.general.socks5Listen.isEmpty ? 0 : 1)) {
            running = false
        } else {
            running = true
        }
        lock.unlock()

        if let first = errors.first {
            stop() // partial start: tear down what did bind
            throw first
        }
    }

    public func stop() {
        stopSharing()
        stopTailnetSharing()
        lock.lock()
        running = false
        httpPort = nil
        socksPort = nil
        lock.unlock()
        httpServer.stop()
        socksServer.stop()
        relayRegistry.closeAll()
    }

    deinit {
        stop()
    }

    /// Re-applies a (possibly edited) profile: matcher + policy store hot
    /// swap. Listener addresses only change on `start(profile:)`.
    /// - Parameter ruleSets: cached rules per set name. `nil` keeps the
    ///   expansions the matcher already has, so an unrelated profile edit does
    ///   not disturb them.
    public func reload(profile: Profile, ruleSets: [String: [ProfileRule]]? = nil) {
        matcher.updateProfile(profile, ruleSets: ruleSets)
        policyStore.updateProfile(profile)
    }

    // MARK: Helpers

    /// Parses `host:port` (IPv6 literal: `[::1]:6152`).
    public static func parseListen(_ value: String) -> (host: String, port: Int)? {
        let trimmed = value.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("[") {
            guard let close = trimmed.firstIndex(of: "]") else { return nil }
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<close])
            let rest = trimmed[trimmed.index(after: close)...]
            guard rest.hasPrefix(":"), let port = Int(rest.dropFirst()), (1...65535).contains(port) else { return nil }
            return (host, port)
        }
        let parts = trimmed.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let port = Int(parts[1]), (1...65535).contains(port), !parts[0].isEmpty else {
            return nil
        }
        return (String(parts[0]), port)
    }

    /// Creates a non-blocking TCP listener bound to `host:port`.
    static func makeListenerFD(host: String, port: Int) throws -> Int32 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw RelayError.upstreamConnectFailed("socket() failed: \(String(cString: strerror(errno)))")
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(clamping: port).bigEndian
        guard let addrUnion = in_addr(s_string: host) else {
            TCPClient.closeSocket(fd)
            throw RelayError.invalidTarget("listener host \(host)")
        }
        addr.sin_addr = addrUnion

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            let detail = String(cString: strerror(errno))
            TCPClient.closeSocket(fd)
            throw RelayError.upstreamConnectFailed("bind \(host):\(port) failed: \(detail)")
        }
        guard listen(fd, 128) == 0 else {
            let detail = String(cString: strerror(errno))
            TCPClient.closeSocket(fd)
            throw RelayError.upstreamConnectFailed("listen failed: \(detail)")
        }

        // Non-blocking: the accept source drains until EAGAIN.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)

        var nosigpipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &nosigpipe, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }
}

// MARK: - in_addr helper

extension in_addr {
    /// Parses dotted-quad into `in_addr` (network byte order, matching what
    /// `inet_aton` would store).
    init?(s_string: String) {
        guard let ip = IPAddress.parseIPv4(s_string) else { return nil }
        var value = in_addr()
        var packed: UInt32 = 0
        for byte in ip.bytes {
            packed = (packed << 8) | UInt32(byte)
        }
        // packed is big-endian semantics; s_addr expects network byte order,
        // which on little-endian hosts means the value must be byte-swapped
        // from host order. Constructing via bytes avoids endianness math.
        withUnsafeMutableBytes(of: &value.s_addr) { dst in
            dst.copyBytes(from: ip.bytes)
        }
        self = value
    }
}
