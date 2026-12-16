import Darwin
import Dispatch
import Foundation
import Security

// MARK: - The contract

/// The complete vocabulary of things a local client may ask the app to do.
///
/// This enum is the *whole* wire contract. A request carries one of these and
/// nothing else — no paths, no profile names, no text the app would echo back.
/// The app decides how to carry out each verb and prompts the person at the
/// machine for every one of them; a client can ask, but it can never supply
/// arguments that widen what the app is willing to do.
///
/// `requiresControl` is the one distinction the wire needs to carry: four verbs
/// change state, three only report. A client that is only allowed to observe
/// can be checked against that split without teaching it each verb, and the app
/// prompts for the four regardless of who asked.
public enum AppOperation: String, Codable, CaseIterable, Sendable {
    /// Start the VPN connection. Mutates.
    case vpnConnect = "vpn_connect"
    /// End the VPN connection. Mutates.
    case vpnDisconnect = "vpn_disconnect"
    /// Report the VPN state. Read only.
    case vpnStatus = "vpn_status"
    /// Turn Remote Access on. Mutates.
    case remoteEnable = "remote_enable"
    /// Turn Remote Access off. Mutates.
    case remoteDisable = "remote_disable"
    /// Report the Remote Access state. Read only.
    case remoteStatus = "remote_status"
    /// Collect the app's diagnostics. Read only: it runs no privileged command.
    case diagnosticsRun = "diagnostics_run"

    /// Whether carrying this out would change the machine's state.
    ///
    /// Exactly four cases are `true`. The split is a *property of the
    /// operation*, not of the caller: it is what a request-authorising layer
    /// checks before it shows a prompt, and what a client uses to refuse a
    /// read-only credential that somehow asked for a mutation.
    public var requiresControl: Bool {
        switch self {
        case .vpnConnect, .vpnDisconnect, .remoteEnable, .remoteDisable:
            return true
        case .vpnStatus, .remoteStatus, .diagnosticsRun:
            return false
        }
    }
}

/// The one answer the socket carries back.
///
/// Deliberately small and closed: enums, plus the single `enabled` flag that
/// says whether the thing being reported is on. There is no message string,
/// no error detail and no path — a reply is a status word, not a channel. If
/// the app needs to explain something it does so in its own window.
public struct AppReply: Codable, Equatable, Sendable {

    /// What happened to the request as a whole.
    public enum Outcome: String, Codable, Sendable {
        /// A read-only verb answered; see `vpn`, `remote` or `enabled`.
        case status
        /// A mutating verb was carried out.
        case accepted
        /// A mutating verb found the state already as asked; nothing was done.
        case unchanged
        /// The person, or policy, refused the request.
        case denied
        /// The app cannot serve this request now (wrong state, missing setup).
        case unavailable
        /// The other end could not prove its code identity.
        case untrusted
        /// The request expired before it could be executed.
        case timeout
        /// Another request was already being served.
        case busy
        /// The app tried and failed.
        case failed
        /// The request was not a valid operation line.
        case invalid
    }

    /// The VPN state as this app models it.
    public enum VPN: String, Codable, Sendable {
        case disconnected
        case connecting
        case connected
        case disconnecting
        case failed
        case unknown
    }

    /// The Remote Access state as this app models it.
    public enum Remote: String, Codable, Sendable {
        case off
        case starting
        case ready
        case attention
        case unknown
    }

    public let outcome: Outcome
    public let vpn: VPN?
    public let remote: Remote?
    public let enabled: Bool?

    public init(_ outcome: Outcome, vpn: VPN? = nil, remote: Remote? = nil, enabled: Bool? = nil) {
        self.outcome = outcome
        self.vpn = vpn
        self.remote = remote
        self.enabled = enabled
    }
}

/// What an explicit pairing attempt found.
///
/// `pending` carries the app-generated fingerprint for a person to compare. It
/// is not a credential: it is never sent back over the wire and grants nothing
/// by itself. `refused` means no retained connection exists.
public enum AppPairResult: Equatable, Sendable {
    case pending(UUID)
    case refused(AppReply.Outcome)
}

/// One retained, authenticated connection, held by the server.
///
/// Created only by `AppControlServer`; there is no public initializer, so an
/// app-side caller cannot forge one. Authority is the object reference
/// (`===`): a fingerprint is for comparison, while the server always compares
/// the instance it admitted with the instance a request arrived on.
///
/// Admission here is *transport* state only: the connection was accepted after
/// the app's pairing window said yes. It is never authorization for an
/// operation — every request is decided again by the app's handler and its own
/// policy. No operation state is duplicated in this class.
///
/// The object owns the descriptor logically but never closes it. Closing is the
/// serving thread's job, after it has taken the descriptor away under the same
/// lock, so an `invalidate()` from the UI can never shut down — or let the
/// kernel reuse — a descriptor that has already been closed and reassigned.
public final class AppControlSession: @unchecked Sendable {

    /// The app-generated value shown to a person for comparison. Never read
    /// from the wire and never used as proof of identity.
    public let fingerprint: UUID

    private enum Status {
        case pending
        case admitted
        case ended
    }

    private let lock = NSLock()
    private var storedDescriptor: Int32
    private var status: Status = .pending
    private var deadline: DispatchTime

    internal init(descriptor: Int32, pendingUntil: DispatchTime, fingerprint: UUID = UUID()) {
        storedDescriptor = descriptor
        deadline = pendingUntil
        self.fingerprint = fingerprint
    }

    /// True while the connection is open and the session has not expired.
    ///
    /// A pending session is live; liveness is not privilege. A peer that has
    /// already sent an extra frame is still connected — the serving loop, not
    /// this question, decides whether that frame is allowed.
    public func isLive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard status != .ended, storedDescriptor >= 0, DispatchTime.now() < deadline else {
            return false
        }
        return AppControlSocket.isConnected(storedDescriptor)
    }

    /// Ends the session. Idempotent, and safe to call from any thread.
    ///
    /// The descriptor is shut down so a blocked read wakes immediately; it is
    /// not closed here, because the serving thread owns the close.
    public func invalidate() {
        lock.lock()
        defer { lock.unlock() }
        guard status != .ended else { return }
        status = .ended
        if storedDescriptor >= 0 {
            _ = shutdown(storedDescriptor, SHUT_RDWR)
        }
    }

    // MARK: Server-side state

    /// Transport admission only. The app decides every operation; nothing here
    /// records a permission.
    internal var isAdmitted: Bool {
        lock.lock()
        defer { lock.unlock() }
        return status == .admitted
    }

    /// Marks an admitted connection live. Fails if it was invalidated (or its
    /// connection taken) before the pairing answer arrived.
    internal func admit(until deadline: DispatchTime) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard status == .pending, storedDescriptor >= 0 else { return false }
        status = .admitted
        self.deadline = deadline
        return true
    }

    internal func touch(until deadline: DispatchTime) {
        lock.lock()
        defer { lock.unlock() }
        guard status == .admitted else { return }
        self.deadline = deadline
    }

    /// Admitted, unexpired and connected. A frame already queued is not a
    /// revocation — a client may legitimately send right after the pending
    /// reply — so the serving loop, not this question, reads that frame.
    internal func isAdmittedLive() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard status == .admitted, storedDescriptor >= 0, DispatchTime.now() < deadline else {
            return false
        }
        return AppControlSocket.isConnected(storedDescriptor)
    }

    /// The gate's question, asked immediately before an operation executes:
    /// admitted, unexpired, connected, **and no extra frame queued**. The peek
    /// is under the status lock, so the descriptor cannot be closed and reused
    /// between the check and the answer.
    internal func isAdmittedIdle() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard status == .admitted, storedDescriptor >= 0, DispatchTime.now() < deadline else {
            return false
        }
        return AppControlSocket.isLive(storedDescriptor)
    }

    internal var descriptor: Int32 {
        lock.lock()
        defer { lock.unlock() }
        return storedDescriptor
    }

    /// Hands the descriptor to the serving thread for its one close. Afterwards
    /// the session can no longer touch the number, so it cannot act on a
    /// descriptor the kernel has since reused.
    internal func takeDescriptor() -> Int32 {
        lock.lock()
        defer { lock.unlock() }
        status = .ended
        let descriptor = storedDescriptor
        storedDescriptor = -1
        return descriptor
    }
}

/// Why `AppControlServer.start` refused, in a form the window can show.
public enum AppControlError: Error, Equatable, Sendable {
    case alreadyStarted
    case stopped
    /// A server is still listening at this path; it was not replaced.
    case liveServer(String)
    case socketPathTooLong(String)
    /// The socket or its directory is not ours, or others can write to it.
    case unsafeSocketPath(String)
    case socketUnavailable(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case socketCleanupFailed(Int32)
    /// The running app's own signature could not be read, so peers cannot be
    /// checked against it. Fail closed: the socket is not opened at all.
    case identityUnavailable

    /// A socket exists, but cannot be proven dead. It was not touched.
    case socketStateUnknown(String)

    public var description: String {
        switch self {
        case .alreadyStarted:
            return "The app control server is already running."
        case .stopped:
            return "The app control server has been stopped and cannot be restarted."
        case .liveServer(let path):
            return "Another process is already serving the app control socket at \(path)."
        case .socketPathTooLong(let path):
            return "The app control socket path is too long for a Unix socket: \(path)."
        case .unsafeSocketPath(let path):
            return "The app control socket path is not private to this user: \(path)."
        case .socketUnavailable(let code):
            return "The app control socket could not be created (errno \(code))."
        case .bindFailed(let code):
            return "The app control socket could not be bound (errno \(code))."
        case .listenFailed(let code):
            return "The app control socket could not listen (errno \(code))."
        case .socketCleanupFailed(let code):
            return "A stale app control socket could not be removed (errno \(code))."
        case .socketStateUnknown(let path):
            return "An app control socket already exists at \(path) and could not be proven dead, so it was not replaced."
        case .identityUnavailable:
            return "The app's own code signature could not be read, so callers cannot be verified."
        }
    }
}

/// Constants that both ends share. Fixed rather than negotiated: a length and a
/// budget are policy, and a peer that could suggest its own would remove the
/// bound they exist to impose.
enum AppControlProtocol {
    /// The longest operation line. The longest verb is `diagnostics_run`; the
    /// rest is JSON punctuation. Anything longer is not a request this app
    /// writes, so it is refused rather than buffered.
    static let requestLineLimit = 128
    /// The longest reply line. A reply is at most four short enum words.
    static let replyLineLimit = 512
    /// How long the handler may take, including any prompt it shows.
    static let handlerBudget: TimeInterval = 30
    /// How long the server waits for the request line after accepting.
    static let handshakeBudget: TimeInterval = 5
    /// How long the client waits for the connect to complete.
    static let connectTimeout: TimeInterval = 2
    /// How long the app may take to answer an admission request. Admission is
    /// an instantaneous window check, never a modal prompt.
    static let pairAdmissionBudget: TimeInterval = 4
    /// How long a pairing may stay pending before it is refused.
    static let pendingBudget: TimeInterval = 120
    /// Allow six calendar months (up to 184 days), clock-offset changes and
    /// the pairing window. Only AgentTrust sets the nonrenewable grant deadline.
    static let idleBudget: TimeInterval = 186 * 24 * 60 * 60
    /// How long one short write may take.
    static let writeTimeout: TimeInterval = 2
    /// How long the client waits for the reply: the handler's budget plus room
    /// for the server to write it. The server enforces the smaller bound.
    static let responseBudget: TimeInterval = handlerBudget + 2
}

// MARK: - Client

/// One request, one reply, synchronously.
///
/// Blocks the calling thread for up to `AppControlProtocol.responseBudget`, so
/// it must not be called on the main actor. It creates a fresh socket per call:
/// no pool, no retry, no state that a previous request could influence. Every
/// failure is an `AppReply`, because a caller that had to handle an error *and*
/// a reply would eventually forget one of them.
public enum AppControlClient {

    /// Asks the app to carry out `operation` and returns its answer.
    ///
    /// Never throws and never retries. The peer is authenticated before a byte
    /// of the request is written, so the request is not sent to something that
    /// merely holds the socket path.
    public static func send(_ operation: AppOperation) -> AppReply {
        let path = AppControlSocket.standardURL.path
        guard AppControlSocket.isValidPath(path) else { return AppReply(.failed) }
        guard let team = AppControlIdentity.ownTeamIdentifier(),
              let policy = AppControlIdentity.clientPolicy(teamIdentifier: team) else {
            // The caller itself is unsigned or unrecognisable. It cannot prove
            // the socket belongs to the app, so it must not use it.
            return AppReply(.untrusted)
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return AppReply(.failed) }
        defer { close(descriptor) }
        guard AppControlSocket.configure(descriptor: descriptor) else {
            return AppReply(.failed)
        }

        switch AppControlSocket.connect(
            fd: descriptor,
            path: path,
            timeout: AppControlProtocol.connectTimeout
        ) {
        case .connected:
            break
        case .timedOut:
            return AppReply(.timeout)
        case .failed(let code):
            switch code {
            case ENOENT, ECONNREFUSED:
                return AppReply(.unavailable)
            default:
                return AppReply(.failed)
            }
        }

        // Mutually authenticated: the server checks us, and we check that the
        // thing answering is the app, signed by our team.
        guard case .success = AppControlPeer.verify(fd: descriptor, policy: policy) else {
            return AppReply(.untrusted)
        }

        guard let request = AppControlWire.encodeRequest(operation),
              AppControlSocket.sendAll(
                  fd: descriptor,
                  bytes: [UInt8](request),
                  deadline: AppControlSocket.deadline(after: AppControlProtocol.writeTimeout)
              ) else {
            return AppReply(.unavailable)
        }

        let replyDeadline = AppControlSocket.deadline(after: AppControlProtocol.responseBudget)
        switch AppControlSocket.readLine(
            fd: descriptor,
            limit: AppControlProtocol.replyLineLimit,
            deadline: replyDeadline
        ) {
        case .failure(let failure):
            return failure == .timedOut ? AppReply(.timeout) : AppReply(.unavailable)
        case .success(let line):
            switch AppControlWire.decodeReply(line) {
            case .success(let reply):
                return reply
            case .failure:
                return AppReply(.invalid)
            }
        }
    }
}

// MARK: - Main-actor calls

/// Runs one main-actor closure from a serving thread and waits for its answer.
///
/// On the main thread (tests, or a caller that chooses to serve there) the
/// closure runs inline. Off it, it hops to the main actor and waits, which is
/// what lets a prompt run while the transport stays off the UI thread.
private enum AppControlMainActor {
    static func call<T>(timeout: TimeInterval, _ body: @escaping @MainActor () -> T) -> T? {
        if Thread.isMainThread {
            return MainActor.assumeIsolated { body() }
        }
        let slot = AppControlValueSlot<T>()
        let semaphore = DispatchSemaphore(value: 0)
        Task { @MainActor in
            slot.put(body())
            semaphore.signal()
        }
        guard semaphore.wait(timeout: .now() + timeout) == .success else { return nil }
        return slot.value
    }
}

private final class AppControlValueSlot<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: T?

    func put(_ value: T) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    var value: T? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

/// The gate handed to a handler. It remembers whether it ever said no, so a
/// reply that would confirm an action is replaced when the gate refused.
private final class AppControlGate: @unchecked Sendable {
    private let lock = NSLock()
    private let evaluate: () -> Bool
    private var denied = false

    init(_ evaluate: @escaping () -> Bool) {
        self.evaluate = evaluate
    }

    func proceed() -> Bool {
        let allowed = evaluate()
        if !allowed {
            lock.lock()
            denied = true
            lock.unlock()
        }
        return allowed
    }

    var wasDenied: Bool {
        lock.lock()
        defer { lock.unlock() }
        return denied
    }
}

// MARK: - Server

/// The app's end of the socket: one background listener, one request at a time.
///
/// Lifecycle: `init` opens nothing, `start` binds and listens, `stop` ends it
/// for good. A server is one-shot on purpose — `stop` cannot leave a half-closed
/// listener that a new `start` might mistake for a live peer, and the app only
/// ever needs one.
///
/// Every accepted peer is first the same user and then a signed `turtlediver`
/// before a request is read; the app itself is the server and is not a peer.
/// A connection may carry exactly one one-shot request, or it may pair and hold
/// a retained session. The two cannot overlap: while a pairing is pending or a
/// session is trusted, every other connection is refused as busy.
///
/// The handler runs on the main actor, because it is the app's state it mutates
/// and its prompts are UI. The handler is given a gate closure and must consult
/// it immediately before executing anything — including after a modal prompt has
/// returned — because a client can hang up or the deadline can pass while the
/// person is deciding.
public final class AppControlServer: @unchecked Sendable {

    /// Admits (or refuses) a pairing. Returning false ends the pending session.
    public typealias PairHandler = @MainActor (AppControlSession) -> Bool
    /// Reports that a session stopped being usable, once per session.
    public typealias EndedHandler = @MainActor (AppControlSession) -> Void
    /// Answers one request. `nil` is a one-shot; a session is a retained peer.
    public typealias Handler =
        @MainActor (AppOperation, AppControlSession?, @escaping () -> Bool) -> AppReply

    private enum Phase {
        case idle
        case running
        case stopped
    }

    private let lock = NSLock()
    private let socketURL: URL
    private let serving = DispatchQueue(label: "com.xvii.kurakura.vpn.app-control", qos: .userInitiated)

    private var phase: Phase = .idle
    private var configuration: AppControlRetainedConfiguration?
    private var inFlight = false
    private var activeClient: Int32 = -1
    private var activeSession: AppControlSession?
    /// Bumped by `start` and `stop`; a late handler answer from an old
    /// generation is dropped instead of written to a socket that has moved on.
    private var generation: UInt64 = 0

    public init() {
        socketURL = AppControlSocket.standardURL
    }

    // MARK: Lifecycle

    /// Opens the socket and starts serving. Throws instead of degrading: an app
    /// control socket that cannot authenticate its callers must not exist.
    public func start(
        pair: @escaping PairHandler,
        ended: @escaping EndedHandler,
        handler: @escaping Handler
    ) throws {
        lock.lock()
        let state = phase
        lock.unlock()
        switch state {
        case .running:
            throw AppControlError.alreadyStarted
        case .stopped:
            throw AppControlError.stopped
        case .idle:
            break
        }

        // The team is read from our own signature, never from a constant and
        // never from the peer. An unsigned build has no team, so it fails here
        // and opens nothing.
        guard let policy = AppControlIdentity.serverPolicy(
            teamIdentifier: AppControlIdentity.ownTeamIdentifier()
        ) else {
            throw AppControlError.identityUnavailable
        }

        let path = socketURL.path
        try AppControlSocket.prepareDirectory(containing: socketURL)
        try Self.clearStaleSocket(at: path, ourUID: getuid())

        let bound = try AppControlSocket.bindListening(path: path)

        lock.lock()
        guard phase == .idle else {
            lock.unlock()
            close(bound.fd)
            AppControlSocket.unlinkIfMatching(path: path, identity: bound.identity)
            throw AppControlError.stopped
        }
        phase = .running
        configuration = AppControlRetainedConfiguration(
            pair: pair,
            ended: ended,
            handler: handler,
            verifyPeer: { descriptor in
                if case .success = AppControlPeer.verify(fd: descriptor, policy: policy) {
                    return true
                }
                return false
            },
            pendingBudget: AppControlProtocol.pendingBudget,
            idleBudget: AppControlProtocol.idleBudget
        )
        inFlight = false
        activeClient = -1
        activeSession = nil
        generation &+= 1
        let runGeneration = generation
        lock.unlock()

        let thread = Thread { [weak self] in
            self?.acceptLoop(
                listener: bound.fd,
                identity: bound.identity,
                generation: runGeneration
            )
        }
        thread.name = "com.xvii.kurakura.vpn.app-control.listener"
        thread.start()
    }

    /// Ends the listener. Returns immediately: the accept loop notices within a
    /// quarter second and removes its own socket file, and a retained session is
    /// invalidated rather than waited for. Safe to call twice, and safe to call
    /// before `start` — which then makes `start` refuse.
    public func stop() {
        lock.lock()
        phase = .stopped
        generation &+= 1
        configuration = nil
        inFlight = false
        let session = activeSession
        activeSession = nil
        let client = activeClient
        activeClient = -1
        session?.invalidate()
        if client >= 0 {
            _ = shutdown(client, SHUT_RDWR)
        }
        lock.unlock()
    }

    // MARK: Listening

    private func acceptLoop(
        listener: Int32,
        identity: SocketFileIdentity?,
        generation: UInt64
    ) {
        defer {
            close(listener)
            AppControlSocket.unlinkIfMatching(path: socketURL.path, identity: identity)
        }

        // Poll instead of blocking in accept: `stop()` must be able to end this
        // loop without the app having to close a descriptor another thread is
        // blocked on, which is unspecified on Darwin.
        while isServing(generation: generation) {
            guard AppControlSocket.wait(
                fd: listener,
                events: Int16(POLLIN),
                deadline: AppControlSocket.deadline(after: 0.25)
            ) else {
                continue
            }
            let client = accept(listener, nil, nil)
            guard client >= 0 else { continue }
            guard isServing(generation: generation) else {
                close(client)
                break
            }
            guard AppControlSocket.configure(descriptor: client) else {
                close(client)
                continue
            }
            admit(client: client, generation: generation)
        }
    }

    private func admit(client: Int32, generation: UInt64) {
        lock.lock()
        let configuration = self.configuration
        lock.unlock()

        // Authentication first: an unauthenticated peer is closed without a
        // byte of reply, so the socket is not even an oracle for whether the
        // app is busy.
        guard let configuration, configuration.verifyPeer(client) else {
            close(client)
            return
        }

        lock.lock()
        let running = phase == .running && self.generation == generation
        let busy = activeSession != nil || inFlight
        if running && !busy {
            inFlight = true
        }
        lock.unlock()

        guard running && !busy else {
            if running {
                refuse(client: client, reason: .busy)
            }
            close(client)
            return
        }

        serving.async { [weak self] in
            guard let self else {
                close(client)
                return
            }
            self.serve(client: client, generation: generation, configuration: configuration)
        }
    }

    /// Answers a request that arrived while the one flight was taken. The frame
    /// is read only to answer it in its own vocabulary — a pairing client must
    /// not receive an operation reply — and no work is done.
    private func refuse(client: Int32, reason: AppReply.Outcome) {
        let deadline = AppControlSocket.deadline(after: 1)
        guard case .success(let line) = AppControlSocket.readLine(
            fd: client,
            limit: AppControlProtocol.requestLineLimit,
            deadline: deadline
        ) else {
            return
        }
        switch AppControlWire.decodeFrame(line) {
        case .success(.pair):
            _ = AppControlSocket.writePairReply(
                .refused(reason),
                fd: client,
                timeout: AppControlProtocol.writeTimeout
            )
        case .success(.operation):
            _ = AppControlSocket.writeLine(
                AppReply(reason),
                fd: client,
                timeout: AppControlProtocol.writeTimeout
            )
        case .failure:
            _ = AppControlSocket.writeLine(
                AppReply(.invalid),
                fd: client,
                timeout: AppControlProtocol.writeTimeout
            )
        }
    }

    // MARK: Serving

    private func serve(
        client: Int32,
        generation: UInt64,
        configuration: AppControlRetainedConfiguration
    ) {
        var handedOff = false
        defer {
            // Clear the bookkeeping and close under one lock acquisition: a
            // `stop()` that sees `activeClient` may shut the descriptor down,
            // so it must not be closed (and its number reused) first. A
            // retained session was already closed by the transport.
            lock.lock()
            if activeClient == client {
                activeClient = -1
            }
            if !handedOff {
                close(client)
            }
            inFlight = false
            lock.unlock()
        }

        lock.lock()
        guard phase == .running, self.generation == generation else {
            lock.unlock()
            return
        }
        lock.unlock()

        let handshakeDeadline = AppControlSocket.deadline(after: AppControlProtocol.handshakeBudget)
        guard case .success(let line) = AppControlSocket.readLine(
            fd: client,
            limit: AppControlProtocol.requestLineLimit,
            deadline: handshakeDeadline
        ) else {
            // No complete frame: the client gave up. There is nothing to answer.
            return
        }

        switch AppControlWire.decodeFrame(line) {
        case .success(.pair):
            // One frame at a time: a pair frame with a request behind it in the
            // same write is pipelining, and it ends the connection unserved.
            guard AppControlSocket.peerState(client) == .idle else { return }

            let session = AppControlSession(
                descriptor: client,
                pendingUntil: AppControlSocket.deadline(after: configuration.pendingBudget)
            )
            lock.lock()
            guard phase == .running, self.generation == generation, activeSession == nil else {
                lock.unlock()
                session.invalidate()
                return
            }
            activeSession = session
            lock.unlock()

            handedOff = true
            // From here the session is the only owner of the number: `stop()`
            // shuts a retained connection down through `invalidate()`, never
            // through `activeClient`, so clearing the one-shot tracker here is
            // what keeps a later `stop()` from touching a reused descriptor.
            lock.lock()
            if activeClient == client {
                activeClient = -1
            }
            lock.unlock()
            AppControlRetainedTransport.run(session: session, configuration: configuration)

            lock.lock()
            if activeSession === session {
                activeSession = nil
            }
            lock.unlock()

        case .success(.operation(let operation)):
            serveOneShot(
                client: client,
                operation: operation,
                configuration: configuration,
                generation: generation
            )

        case .failure:
            _ = AppControlSocket.writeLine(
                AppReply(.invalid),
                fd: client,
                timeout: AppControlProtocol.writeTimeout
            )
        }
    }

    private func serveOneShot(
        client: Int32,
        operation: AppOperation,
        configuration: AppControlRetainedConfiguration,
        generation: UInt64
    ) {
        lock.lock()
        guard phase == .running, self.generation == generation else {
            lock.unlock()
            return
        }
        activeClient = client
        lock.unlock()

        let deadline = AppControlSocket.deadline(after: AppControlProtocol.handlerBudget)
        let gate = AppControlGate { [weak self] in
            guard let self else { return false }
            return self.gateAllows(client: client, deadline: deadline, generation: generation)
        }
        let reply = AppControlMainActor.call(timeout: AppControlProtocol.handlerBudget + 1) {
            configuration.handler(operation, nil, gate.proceed)
        }

        guard let reply, !gate.wasDenied else {
            writeIfServing(AppReply(.timeout), client: client, generation: generation)
            return
        }
        writeIfServing(reply, client: client, generation: generation)
    }

    /// The one place that decides whether a one-shot handler may still act.
    ///
    /// The peek happens under the same lock `serve` closes the descriptor under:
    /// after the close the number can be reused by another socket in this
    /// process, so a check done outside the lock could read the wrong peer.
    private func gateAllows(client: Int32, deadline: DispatchTime, generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard phase == .running,
              self.generation == generation,
              activeClient == client,
              DispatchTime.now() < deadline else {
            return false
        }
        return AppControlSocket.isLive(client)
    }

    private func isServing(generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return phase == .running && self.generation == generation
    }

    private func writeIfServing(_ reply: AppReply, client: Int32, generation: UInt64) {
        guard isServing(generation: generation), AppControlSocket.isLive(client) else { return }
        _ = AppControlSocket.writeLine(
            reply,
            fd: client,
            timeout: AppControlProtocol.writeTimeout
        )
    }

    // MARK: Stale sockets

    /// Removes a socket file left by a crash, and refuses to touch anything that
    /// might still be alive or is not ours.
    private static func clearStaleSocket(at path: String, ourUID: uid_t) throws {
        var info = stat()
        let exists = lstat(path, &info) == 0
        let isSocket = exists && (info.st_mode & S_IFMT) == S_IFSOCK
        let owner = exists ? info.st_uid : nil
        let probe: AppControlSocket.Probe = exists
            ? AppControlSocket.probe(path: path)
            : .vanished

        switch AppControlSocketPolicy.verdict(
            exists: exists,
            isSocket: isSocket,
            owner: owner,
            ourUID: ourUID,
            probe: probe
        ) {
        case .fresh:
            // Nothing was there, or it vanished between `lstat` and the probe.
            // Nothing is removed on this branch: if the name really did vanish,
            // `bind` creates it; if it did not, `bind` says EADDRINUSE and the
            // next start decides again. Unlinking here could only ever remove
            // a file the probe could not reach.
            return
        case .stale:
            guard unlink(path) == 0 || errno == ENOENT else {
                throw AppControlError.socketCleanupFailed(errno)
            }
        case .refuse:
            if probe == .live {
                throw AppControlError.liveServer(path)
            }
            if !exists || !isSocket || owner != ourUID {
                throw AppControlError.unsafeSocketPath(path)
            }
            throw AppControlError.socketStateUnknown(path)
        }
    }
}

// MARK: - Retained transport

/// Everything one retained connection needs. `verifyPeer` is the production
/// authentication check; it is a stored closure so the transport can be driven
/// over a socketpair with both ends in one process. The server always installs
/// `AppControlPeer.verify`; there is no public or runtime switch that changes
/// it, and a peer that fails it is disconnected without a reply.
struct AppControlRetainedConfiguration {
    let pair: AppControlServer.PairHandler
    let ended: AppControlServer.EndedHandler
    let handler: AppControlServer.Handler
    let verifyPeer: (Int32) -> Bool
    let pendingBudget: TimeInterval
    let idleBudget: TimeInterval
}

/// The pairing handshake and the retained request loop for one connection.
///
/// Runs on the serving thread (the server's serial queue) and returns when the
/// connection ends. It owns the close: `session.takeDescriptor()` detaches the
/// number before `close`, so a concurrent `invalidate()` can only have shut the
/// old descriptor down, never touch a reused one.
enum AppControlRetainedTransport {

    static func run(session: AppControlSession, configuration: AppControlRetainedConfiguration) {
        let descriptor = session.descriptor
        guard descriptor >= 0 else { return }

        var endedNotified = false
        defer {
            session.invalidate()
            let owned = session.takeDescriptor()
            if owned >= 0 {
                close(owned)
            }
            if !endedNotified {
                endedNotified = true
                notifyEnded(configuration.ended, session)
            }
        }

        // The app's pairing window admits the connection; the transport only
        // carries it. Nothing is sent before that answer, so a pending
        // fingerprint can never arrive before admission. The answer must be
        // instant — this is a window check, not a prompt — and a late main-actor
        // answer after the budget must see the session already gone.
        let answer = AppControlMainActor.call(
            timeout: AppControlProtocol.pairAdmissionBudget,
            {
                session.isLive() && configuration.pair(session)
            }
        )
        guard let admitted = answer, admitted else {
            // Exactly one reply, in the pairing vocabulary, then the defer
            // closes the connection. There is no later message to dangle.
            _ = AppControlSocket.writePairReply(
                answer == nil ? .refused(.timeout) : .refused(.denied),
                fd: descriptor,
                timeout: AppControlProtocol.writeTimeout
            )
            return
        }

        guard session.admit(until: AppControlSocket.deadline(after: configuration.idleBudget)) else {
            _ = AppControlSocket.writePairReply(
                .refused(.unavailable),
                fd: descriptor,
                timeout: AppControlProtocol.writeTimeout
            )
            return
        }

        guard AppControlSocket.writePairReply(
            .pending(session.fingerprint),
            fd: descriptor,
            timeout: AppControlProtocol.writeTimeout
        ) else {
            return
        }

        while true {
            guard session.isAdmittedLive() else { return }
            let read = AppControlSocket.readLine(
                fd: descriptor,
                limit: AppControlProtocol.requestLineLimit,
                deadline: AppControlSocket.deadline(after: configuration.idleBudget),
                shouldContinue: { session.isAdmittedLive() }
            )
            guard case .success(let line) = read else { return }

            // Exactly one frame at a time. A second frame already queued is a
            // pipelined request; a pair frame is a session forgery.
            guard AppControlSocket.peerState(descriptor) == .idle else { return }
            guard case .success(.operation(let operation)) = AppControlWire.decodeFrame(line) else {
                return
            }

            // The signed peer is rechecked for every retained request, not only
            // when the connection was admitted.
            guard configuration.verifyPeer(descriptor) else { return }

            let deadline = AppControlSocket.deadline(after: AppControlProtocol.handlerBudget)
            let gate = AppControlGate {
                // Immediately before acting: admitted, unexpired, and nothing
                // already queued behind this frame.
                DispatchTime.now() < deadline && session.isAdmittedIdle()
            }
            let reply = AppControlMainActor.call(timeout: AppControlProtocol.handlerBudget + 1) {
                configuration.handler(operation, session, gate.proceed)
            }

            guard let reply, !gate.wasDenied else {
                _ = AppControlSocket.writeLine(
                    AppReply(.timeout),
                    fd: descriptor,
                    timeout: AppControlProtocol.writeTimeout
                )
                return
            }
            guard session.isAdmittedIdle() else { return }
            guard AppControlSocket.writeLine(
                reply,
                fd: descriptor,
                timeout: AppControlProtocol.writeTimeout
            ) else {
                return
            }
            session.touch(until: AppControlSocket.deadline(after: configuration.idleBudget))
        }
    }

    private static func notifyEnded(
        _ ended: @escaping AppControlServer.EndedHandler,
        _ session: AppControlSession
    ) {
        if Thread.isMainThread {
            MainActor.assumeIsolated { ended(session) }
        } else {
            Task { @MainActor in ended(session) }
        }
    }
}

// MARK: - MCP client

/// One retained connection to the app, owned by a single synchronous loop.
///
/// Deliberately not thread-safe: the MCP stdio loop is the only caller. `pair()`
/// opens and mutually authenticates a fresh connection and keeps it; every
/// `send()` uses that same connection. There is no reconnect, no one-shot
/// fallback and no secret. A transport or protocol failure closes the
/// connection, and the next call reports `.unavailable`.
public final class AppControlMCPClient {

    private var descriptor: Int32 = -1

    public init() {}

    deinit {
        close()
    }

    /// Opens the pairing connection. A `.pending` fingerprint is for display
    /// and comparison; it grants nothing until the app's own policy authorises
    /// the session's requests.
    public func pair() -> AppPairResult {
        guard descriptor < 0 else { return .refused(.busy) }
        guard let team = AppControlIdentity.ownTeamIdentifier(),
              let policy = AppControlIdentity.clientPolicy(teamIdentifier: team) else {
            return .refused(.untrusted)
        }
        let path = AppControlSocket.standardURL.path
        guard AppControlSocket.isValidPath(path) else { return .refused(.failed) }

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return .refused(.failed) }
        guard AppControlSocket.configure(descriptor: fd) else {
            Darwin.close(fd)
            return .refused(.failed)
        }
        switch AppControlSocket.connect(
            fd: fd,
            path: path,
            timeout: AppControlProtocol.connectTimeout
        ) {
        case .connected:
            break
        case .timedOut:
            Darwin.close(fd)
            return .refused(.timeout)
        case .failed:
            Darwin.close(fd)
            return .refused(.unavailable)
        }
        guard case .success = AppControlPeer.verify(fd: fd, policy: policy) else {
            Darwin.close(fd)
            return .refused(.untrusted)
        }
        guard let frame = AppControlWire.encodePairRequest(),
              AppControlSocket.sendAll(
                  fd: fd,
                  bytes: [UInt8](frame),
                  deadline: AppControlSocket.deadline(after: AppControlProtocol.writeTimeout)
              ) else {
            Darwin.close(fd)
            return .refused(.unavailable)
        }

        switch AppControlSocket.readLine(
            fd: fd,
            limit: AppControlProtocol.replyLineLimit,
            deadline: AppControlSocket.deadline(after: AppControlProtocol.handshakeBudget)
        ) {
        case .failure(let failure):
            Darwin.close(fd)
            return .refused(failure == .timedOut ? .timeout : .unavailable)
        case .success(let line):
            switch AppControlWire.decodePairReply(line) {
            case .success(.pending(let fingerprint)):
                descriptor = fd
                return .pending(fingerprint)
            case .success(.refused(let outcome)):
                Darwin.close(fd)
                return .refused(outcome)
            case .failure:
                Darwin.close(fd)
                return .refused(.invalid)
            }
        }
    }

    /// Sends one request on the retained connection and waits for its reply.
    public func send(_ operation: AppOperation) -> AppReply {
        guard descriptor >= 0 else { return AppReply(.unavailable) }
        let fd = descriptor

        guard let team = AppControlIdentity.ownTeamIdentifier(),
              let policy = AppControlIdentity.clientPolicy(teamIdentifier: team) else {
            close()
            return AppReply(.untrusted)
        }
        // The server is rechecked before every retained request, not only at
        // pairing: the descriptor is a channel, never a credential.
        guard case .success = AppControlPeer.verify(fd: fd, policy: policy) else {
            close()
            return AppReply(.untrusted)
        }

        guard let frame = AppControlWire.encodeRequest(operation),
              AppControlSocket.sendAll(
                  fd: fd,
                  bytes: [UInt8](frame),
                  deadline: AppControlSocket.deadline(after: AppControlProtocol.writeTimeout)
              ) else {
            close()
            return AppReply(.unavailable)
        }

        switch AppControlSocket.readLine(
            fd: fd,
            limit: AppControlProtocol.replyLineLimit,
            deadline: AppControlSocket.deadline(after: AppControlProtocol.responseBudget)
        ) {
        case .failure(let failure):
            close()
            return AppReply(failure == .timedOut ? .timeout : .unavailable)
        case .success(let line):
            switch AppControlWire.decodeReply(line) {
            case .success(let reply):
                return reply
            case .failure:
                close()
                return AppReply(.invalid)
            }
        }
    }

    /// True while a paired connection is open and has no frame queued.
    ///
    /// Nonblocking and purely observational: it says the channel is usable, not
    /// that any request would be authorised. Its one intended use is deciding
    /// whether an explicit re-pair is needed after a revocation; it must never
    /// stand in for pairing.
    public var isConnected: Bool {
        descriptor >= 0 && AppControlSocket.peerState(descriptor) == .idle
    }

    /// Idempotent. The stdio loop owns this object, so closing needs no lock.
    public func close() {
        guard descriptor >= 0 else { return }
        let fd = descriptor
        descriptor = -1
        _ = shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}
// MARK: - Wire

/// The bytes on the socket: one newline-terminated JSON object each way.
///
/// Both shapes are closed. A request is exactly `{"operation":"<verb>"}`; a
/// reply is at most the four `AppReply` fields. Unknown fields, trailing bytes,
/// an empty line and an over-long line are all refusals, so neither end can use
/// the channel to carry anything the contract did not name.
enum AppControlWire {

    enum CodecError: Error, Equatable {
        case empty
        case tooLong
        case malformed
        case unknownOperation(String)
        case unknownField(String)
    }

    static func encodeRequest(_ operation: AppOperation) -> Data? {
        let object: [String: Any] = ["operation": operation.rawValue]
        guard let body = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        var line = body
        line.append(0x0A)
        guard line.count <= AppControlProtocol.requestLineLimit else { return nil }
        return line
    }

    static func decodeRequest(_ line: Data) -> Result<AppOperation, CodecError> {
        guard !line.isEmpty else { return .failure(.empty) }
        guard line.count <= AppControlProtocol.requestLineLimit else { return .failure(.tooLong) }
        guard let object = jsonObject(line) else { return .failure(.malformed) }
        guard object.count == 1, let raw = object["operation"] as? String else {
            if let extra = object.keys.first(where: { $0 != "operation" }) {
                return .failure(.unknownField(extra))
            }
            return .failure(.malformed)
        }
        guard let operation = AppOperation(rawValue: raw) else {
            return .failure(.unknownOperation(raw))
        }
        return .success(operation)
    }

    static func encodePairRequest() -> Data? {
        let object: [String: Any] = ["pair": true]
        guard let body = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        var line = body
        line.append(0x0A)
        guard line.count <= AppControlProtocol.requestLineLimit else { return nil }
        return line
    }

    /// What one request line may be: exactly a pair frame or exactly an
    /// operation frame. Anything else — both keys, a false pair, a fingerprint —
    /// is refused, which is what keeps session forgery and pipelining out of
    /// the channel.
    enum Frame: Equatable {
        case operation(AppOperation)
        case pair
    }

    static func decodeFrame(_ line: Data) -> Result<Frame, CodecError> {
        guard !line.isEmpty else { return .failure(.empty) }
        guard line.count <= AppControlProtocol.requestLineLimit else { return .failure(.tooLong) }
        guard let object = jsonObject(line) else { return .failure(.malformed) }

        if object.count == 1, object["pair"] as? Bool == true {
            return .success(.pair)
        }
        if object.count == 1, object["operation"] != nil {
            return decodeRequest(line).map(Frame.operation)
        }
        if let extra = object.keys.first(where: { $0 != "operation" && $0 != "pair" }) {
            return .failure(.unknownField(extra))
        }
        return .failure(.malformed)
    }

    static func encodePairReply(_ result: AppPairResult) -> Data? {
        let object: [String: Any]
        switch result {
        case .pending(let fingerprint):
            object = ["pair": "pending", "fingerprint": fingerprint.uuidString]
        case .refused(let outcome):
            object = ["pair": "refused", "outcome": outcome.rawValue]
        }
        guard let body = try? JSONSerialization.data(withJSONObject: object) else { return nil }
        var line = body
        line.append(0x0A)
        guard line.count <= AppControlProtocol.replyLineLimit else { return nil }
        return line
    }

    static func decodePairReply(_ line: Data) -> Result<AppPairResult, CodecError> {
        guard !line.isEmpty else { return .failure(.empty) }
        guard line.count <= AppControlProtocol.replyLineLimit else { return .failure(.tooLong) }
        guard let object = jsonObject(line) else { return .failure(.malformed) }
        guard object.count == 2 else {
            if let extra = object.keys.first(where: {
                $0 != "pair" && $0 != "fingerprint" && $0 != "outcome"
            }) {
                return .failure(.unknownField(extra))
            }
            return .failure(.malformed)
        }
        switch object["pair"] as? String {
        case "pending":
            guard let raw = object["fingerprint"] as? String,
                  let fingerprint = UUID(uuidString: raw) else {
                return .failure(.malformed)
            }
            return .success(.pending(fingerprint))
        case "refused":
            guard let raw = object["outcome"] as? String,
                  let outcome = AppReply.Outcome(rawValue: raw) else {
                return .failure(.malformed)
            }
            return .success(.refused(outcome))
        default:
            return .failure(.malformed)
        }
    }

    static func encodeReply(_ reply: AppReply) -> Data? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let body = try? encoder.encode(reply) else { return nil }
        var line = body
        line.append(0x0A)
        guard line.count <= AppControlProtocol.replyLineLimit else { return nil }
        return line
    }

    static func decodeReply(_ line: Data) -> Result<AppReply, CodecError> {
        guard !line.isEmpty else { return .failure(.empty) }
        guard line.count <= AppControlProtocol.replyLineLimit else { return .failure(.tooLong) }
        guard let object = jsonObject(line) else { return .failure(.malformed) }
        let allowed: Set<String> = ["outcome", "vpn", "remote", "enabled"]
        if let extra = object.keys.first(where: { !allowed.contains($0) }) {
            return .failure(.unknownField(extra))
        }
        guard object["outcome"] is String else { return .failure(.malformed) }
        do {
            return .success(try JSONDecoder().decode(AppReply.self, from: line))
        } catch {
            return .failure(.malformed)
        }
    }

    private static func jsonObject(_ line: Data) -> [String: Any]? {
        guard let object = try? JSONSerialization.jsonObject(with: line) else { return nil }
        return object as? [String: Any]
    }
}

// MARK: - Identity

/// Who is allowed to be on the other end, and the requirement that proves it.
///
/// The only trust anchor used is Apple's: `anchor apple generic` means the
/// certificate chain reaches Apple, `certificate leaf[subject.OU]` pins the
/// team, and `identifier` pins the program. The team is *our own*, read from the
/// running process's signature at `start`, so an app built by another team
/// cannot be substituted for this one. The same-euid check in `AppControlPeer`
/// is an additional requirement, never a substitute: there is no fallback to a
/// pid or a path, and an uncheckable signature is a refusal.
///
/// Ids come from `publish.sh`: the app is signed as
/// `com.xvii.kurakura.vpn` (also `AppIdentity.bundleIdentifier`) and the command
/// line tool as `turtlediver`. The server accepts the CLI; the client accepts
/// the app.
enum AppControlIdentity {

    static let applicationIdentifier = "com.xvii.kurakura.vpn"
    static let commandLineIdentifier = "turtlediver"

    /// Which identifiers may hold a given end of the channel.
    struct Policy: Equatable, Sendable {
        let teamIdentifier: String
        let identifiers: [String]

        /// One designated-requirement string per accepted identifier.
        var requirementStrings: [String] {
            identifiers.map {
                "anchor apple generic and certificate leaf[subject.OU] = \"\(teamIdentifier)\" and identifier \"\($0)\""
            }
        }

        /// The cheap half of the check: the signing information must name one of
        /// our identifiers and our team. The requirement check below is the
        /// authoritative half; both are required.
        func allows(identifier: String?, teamIdentifier: String?) -> Bool {
            guard let identifier, let teamIdentifier else { return false }
            return identifiers.contains(identifier) && teamIdentifier == self.teamIdentifier
        }
    }

    /// Builds a policy, or `nil` when there is no trustworthy team to pin.
    ///
    /// The character checks are not cosmetic: these strings are interpolated
    /// into a requirement, and a quote or backslash would let a malformed team
    /// widen the requirement. Team IDs are Apple's ten-character uppercase
    /// alphanumerics; identifiers are reverse-DNS-ish or a bare tool name.
    static func policy(teamIdentifier: String?, identifiers: [String]) -> Policy? {
        guard let teamIdentifier, isTeamIdentifier(teamIdentifier) else { return nil }
        guard !identifiers.isEmpty, identifiers.allSatisfy(isIdentifier) else { return nil }
        return Policy(teamIdentifier: teamIdentifier, identifiers: identifiers)
    }

    /// The server accepts only the signed command line tool. The app is this
    /// channel's server, so admitting its own identifier would only ever let a
    /// second copy of the app (or a differently launched build) in.
    static func serverPolicy(teamIdentifier: String?) -> Policy? {
        policy(teamIdentifier: teamIdentifier, identifiers: [commandLineIdentifier])
    }

    /// The client accepts only the app: the one process that is the server.
    static func clientPolicy(teamIdentifier: String?) -> Policy? {
        policy(teamIdentifier: teamIdentifier, identifiers: [applicationIdentifier])
    }

    static func isTeamIdentifier(_ text: String) -> Bool {
        guard (1...32).contains(text.count) else { return false }
        return text.allSatisfy { $0.isASCII && ($0.isUppercase || $0.isNumber) }
    }

    static func isIdentifier(_ text: String) -> Bool {
        guard (1...128).contains(text.count) else { return false }
        return text.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-" || $0 == "_")
        }
    }

    /// The running program's own team, from its code signature.
    ///
    /// `nil` for an unsigned or ad-hoc-signed binary, which is exactly the case
    /// where no peer can be checked against anything. Callers must treat `nil`
    /// as a refusal, not as "any team".
    static func ownTeamIdentifier() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess,
              let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        ) == errSecSuccess, let dictionary = information as? [String: Any] else {
            return nil
        }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }
}

// MARK: - Peer authentication

/// Checks the *actual* peer on an accepted or connected socket.
///
/// The Unix socket path is not a credential: any process that can reach the
/// directory can connect. `LOCAL_PEERTOKEN` asks the kernel for the audit token
/// of the process on the other end, and `kSecGuestAttributeAudit` turns that
/// token into a `SecCode` for the process itself — not for a path, not for a
/// pid. The requirement is then evaluated against Apple's anchor, our team and
/// the pinned identifier.
///
/// API note: `LOCAL_PEERTOKEN` is a Darwin header macro (`sys/un.h`), not a
/// documented cross-platform API; this file names the SDK constant rather than
/// guessing its value. `kSecGuestAttributeAudit` expects exactly
/// `sizeof(audit_token_t)` bytes of `CFData`. A missing symbol does not compile;
/// at run time a missing token or failed requirement closes the connection.
/// There is no pid fallback.
enum AppControlPeer {

    enum Failure: Error, Equatable {
        case credentialsUnavailable(Int32)
        case differentUser
        case auditTokenUnavailable(Int32)
        case guestRejected(OSStatus)
        case staticCodeUnavailable(OSStatus)
        case signingInformationUnavailable(OSStatus)
        case notAllowed
        case requirementFailed(OSStatus)
        case requirementRejected(OSStatus)
    }

    static func verify(fd: Int32, policy: AppControlIdentity.Policy) -> Result<String, Failure> {
        // Cheap and exact: both ends must be the same user. `getpeereid` reads
        // the kernel's credentials of the connected socket, so a peer cannot
        // claim another account. No root exception: a different euid is a
        // different user even when one of them is 0.
        guard let peer = credentials(fd: fd) else {
            return .failure(.credentialsUnavailable(errno))
        }
        guard sameUser(peerEUID: peer.euid, ourEUID: geteuid()) else {
            return .failure(.differentUser)
        }

        guard let token = auditToken(fd: fd) else {
            return .failure(.auditTokenUnavailable(errno))
        }

        var code: SecCode?
        let attributes: [String: Any] = [kSecGuestAttributeAudit as String: token]
        let guestStatus = SecCodeCopyGuestWithAttributes(
            nil,
            attributes as CFDictionary,
            [],
            &code
        )
        guard guestStatus == errSecSuccess, let code else {
            return .failure(.guestRejected(guestStatus))
        }

        // Signing information is read from the static half of the guest code:
        // the dynamic `SecCode` carries the running state, the static code is
        // what the signing-information API accepts.
        var staticCode: SecStaticCode?
        let staticStatus = SecCodeCopyStaticCode(code, [], &staticCode)
        guard staticStatus == errSecSuccess, let staticCode else {
            return .failure(.staticCodeUnavailable(staticStatus))
        }

        var information: CFDictionary?
        let informationStatus = SecCodeCopySigningInformation(
            staticCode,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &information
        )
        guard informationStatus == errSecSuccess,
              let dictionary = information as? [String: Any] else {
            return .failure(.signingInformationUnavailable(informationStatus))
        }

        let identifier = dictionary[kSecCodeInfoIdentifier as String] as? String
        let team = dictionary[kSecCodeInfoTeamIdentifier as String] as? String
        guard policy.allows(identifier: identifier, teamIdentifier: team) else {
            return .failure(.notAllowed)
        }

        for text in policy.requirementStrings {
            var requirement: SecRequirement?
            let created = SecRequirementCreateWithString(text as CFString, [], &requirement)
            guard created == errSecSuccess, let requirement else {
                return .failure(.requirementFailed(created))
            }
            if SecCodeCheckValidity(code, [], requirement) == errSecSuccess {
                return .success(identifier ?? "")
            }
        }
        return .failure(.requirementRejected(errSecCSReqFailed))
    }

    /// The user rule, pure so it can be asserted without a socket.
    static func sameUser(peerEUID: uid_t, ourEUID: uid_t) -> Bool {
        peerEUID == ourEUID
    }

    private static func credentials(fd: Int32) -> (euid: uid_t, egid: gid_t)? {
        var euid: uid_t = 0
        var egid: gid_t = 0
        guard getpeereid(fd, &euid, &egid) == 0 else { return nil }
        return (euid, egid)
    }

    private static func auditToken(fd: Int32) -> Data? {
        var token = audit_token_t()
        var length = socklen_t(MemoryLayout<audit_token_t>.size)
        let status = withUnsafeMutablePointer(to: &token) { pointer -> Int32 in
            pointer.withMemoryRebound(
                to: CChar.self,
                capacity: MemoryLayout<audit_token_t>.size
            ) { raw in
                getsockopt(fd, SOL_LOCAL, Int32(LOCAL_PEERTOKEN), raw, &length)
            }
        }
        guard status == 0, length == socklen_t(MemoryLayout<audit_token_t>.size) else {
            return nil
        }
        return Data(bytes: &token, count: MemoryLayout<audit_token_t>.size)
    }
}

// MARK: - Sockets

/// The file identity that proves a socket path is still the one we bound.
struct SocketFileIdentity: Equatable, Sendable {
    let device: dev_t
    let inode: ino_t
}

/// Whether an existing path may be removed before binding.
enum AppControlSocketPolicy {

    enum Verdict: Equatable {
        /// Nothing usable is there; bind.
        case fresh
        /// A dead socket left by a crash; unlink, then bind.
        case stale
        /// Something is there that must not be touched; refuse.
        case refuse
    }

    /// Pure decision, so the rules that keep a live server from being replaced
    /// can be asserted without creating a socket.
    ///
    /// A path is stale only when it is a socket, owned by us, and the connect
    /// probe was actively refused. A missing file, a non-socket, another user's
    /// file, a live listener and any inconclusive probe all stop the start.
    static func verdict(
        exists: Bool,
        isSocket: Bool,
        owner: uid_t?,
        ourUID: uid_t,
        probe: AppControlSocket.Probe
    ) -> Verdict {
        guard exists else { return .fresh }
        guard isSocket, owner == ourUID else { return .refuse }
        switch probe {
        case .live:
            return .refuse
        case .refused:
            return .stale
        case .vanished:
            return .fresh
        case .failed:
            return .refuse
        }
    }
}

/// Socket plumbing. Kept together so the client and the server cannot disagree
/// about framing, limits or the meaning of a descriptor.
enum AppControlSocket {

    enum Probe: Equatable {
        case live
        case refused
        case vanished
        case failed(Int32)
    }

    enum ConnectOutcome: Equatable {
        case connected
        case timedOut
        case failed(Int32)
    }

    enum ReadFailure: Error, Equatable {
        case timedOut
        case closed
        case tooLong
        case cancelled
    }

    static let fileName = "app-control.sock"
    /// `sun_path` on Darwin is 104 bytes including the terminating NUL, so the
    /// path itself may be 103. Checked before `bind`, which would otherwise fail
    /// with a misleading error.
    static let pathLimit = 103

    static var standardURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/TurtleDiver", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    static func isValidPath(_ path: String) -> Bool {
        let bytes = Array(path.utf8)
        return !bytes.isEmpty && bytes.count <= pathLimit && !bytes.contains(0)
    }

    /// Creates the directory if needed and refuses one that is not ours or is
    /// writable by anyone else. The socket's own mode is 0600 after `bind`; the
    /// directory check is what keeps another account from replacing the name.
    static func prepareDirectory(containing url: URL) throws {
        let directory = url.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        if FileManager.default.fileExists(atPath: directory.path, isDirectory: &isDirectory) {
            guard isDirectory.boolValue else {
                throw AppControlError.unsafeSocketPath(directory.path)
            }
        } else {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }

        var info = stat()
        guard stat(directory.path, &info) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == getuid(),
              (info.st_mode & 0o022) == 0 else {
            throw AppControlError.unsafeSocketPath(directory.path)
        }
    }

    static func bindListening(path: String) throws -> (fd: Int32, identity: SocketFileIdentity?) {
        guard isValidPath(path), var address = unixAddress(path) else {
            throw AppControlError.socketPathTooLong(path)
        }

        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else {
            throw AppControlError.socketUnavailable(errno)
        }
        guard configure(descriptor: descriptor) else {
            let code = errno
            close(descriptor)
            throw AppControlError.socketUnavailable(code)
        }

        let bound = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                bind(descriptor, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(descriptor)
            throw AppControlError.bindFailed(code)
        }

        // Owner-only, from the moment the name exists.
        guard chmod(path, 0o600) == 0 else {
            let code = errno
            close(descriptor)
            _ = unlink(path)
            throw AppControlError.bindFailed(code)
        }

        guard listen(descriptor, 4) == 0 else {
            let code = errno
            close(descriptor)
            _ = unlink(path)
            throw AppControlError.listenFailed(code)
        }

        return (descriptor, identity(at: path))
    }

    /// Is something listening at `path`?
    ///
    /// A successful connect means live, whatever process answers: the file must
    /// not be replaced either way. Only an active refusal is evidence of a dead
    /// socket.
    static func probe(path: String, timeout: TimeInterval = 1) -> Probe {
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return .failed(errno) }
        defer { close(descriptor) }
        guard configure(descriptor: descriptor) else {
            return .failed(errno)
        }

        switch connect(fd: descriptor, path: path, timeout: timeout) {
        case .connected:
            return .live
        case .timedOut:
            return .failed(ETIMEDOUT)
        case .failed(let code):
            switch code {
            case ENOENT:
                return .vanished
            case ECONNREFUSED, ENOTSOCK:
                return .refused
            default:
                return .failed(code)
            }
        }
    }

    /// Connects a descriptor that `configure` has already made non-blocking.
    static func connect(fd: Int32, path: String, timeout: TimeInterval) -> ConnectOutcome {
        guard var address = unixAddress(path) else { return .failed(ENAMETOOLONG) }

        let result = withUnsafePointer(to: &address) { pointer -> Int32 in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockaddrPointer in
                Darwin.connect(fd, sockaddrPointer, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result == 0 {
            return .connected
        }

        let error = errno
        guard error == EINPROGRESS else { return .failed(error) }

        guard wait(fd: fd, events: Int16(POLLOUT), deadline: deadline(after: timeout)) else {
            return .timedOut
        }
        var code: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &code, &length) == 0 else {
            return .failed(errno)
        }
        return code == 0 ? .connected : .failed(code)
    }

    /// `shouldContinue` runs before each byte wait. Session invalidation shuts
    /// down the socket to wake a wait already in progress.
    static func readLine(
        fd: Int32,
        limit: Int,
        deadline: DispatchTime,
        shouldContinue: () -> Bool = { true }
    ) -> Result<Data, ReadFailure> {
        var line = [UInt8]()
        line.reserveCapacity(min(limit, 128))

        while true {
            guard shouldContinue() else {
                return .failure(.cancelled)
            }
            guard wait(fd: fd, events: Int16(POLLIN), deadline: deadline) else {
                return .failure(.timedOut)
            }
            var byte: UInt8 = 0
            let count = read(fd, &byte, 1)
            if count == 0 {
                return .failure(.closed)
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                }
                return .failure(.closed)
            }
            if byte == 0x0A {
                return .success(Data(line))
            }
            guard line.count < limit else {
                return .failure(.tooLong)
            }
            line.append(byte)
        }
    }

    static func writePairReply(_ result: AppPairResult, fd: Int32, timeout: TimeInterval) -> Bool {
        guard let line = AppControlWire.encodePairReply(result) else { return false }
        return sendAll(
            fd: fd,
            bytes: [UInt8](line),
            deadline: deadline(after: timeout)
        )
    }

    static func writeLine(_ reply: AppReply, fd: Int32, timeout: TimeInterval) -> Bool {
        guard let line = AppControlWire.encodeReply(reply) else { return false }
        return sendAll(
            fd: fd,
            bytes: [UInt8](line),
            deadline: deadline(after: timeout)
        )
    }

    static func sendAll(fd: Int32, bytes: [UInt8], deadline: DispatchTime) -> Bool {
        var sent = 0
        while sent < bytes.count {
            guard wait(fd: fd, events: Int16(POLLOUT), deadline: deadline) else {
                return false
            }
            let count = bytes.withUnsafeBytes { buffer -> Int in
                guard let base = buffer.baseAddress else { return 0 }
                return write(fd, base.advanced(by: sent), bytes.count - sent)
            }
            if count < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK {
                    continue
                }
                return false
            }
            if count == 0 {
                return false
            }
            sent += count
        }
        return true
    }

    enum PeerState: Equatable {
        case idle
        case pending
        case closed
    }

    /// What the peer end looks like without consuming anything. `pending` means
    /// bytes the protocol did not ask for are already queued.
    static func peerState(_ fd: Int32) -> PeerState {
        var byte: UInt8 = 0
        let count = recv(fd, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        if count == 0 { return .closed }
        if count < 0 {
            return (errno == EAGAIN || errno == EWOULDBLOCK) ? .idle : .closed
        }
        return .pending
    }

    /// Strict liveness for the one-shot gate: the peer is connected and has
    /// sent nothing more. A readable byte is not live, because this protocol
    /// carries one request and one reply.
    static func isLive(_ fd: Int32) -> Bool {
        peerState(fd) == .idle
    }

    /// Connection liveness without the frame rule. Session liveness uses this;
    /// privilege is decided by the session's own granted state and the gate.
    static func isConnected(_ fd: Int32) -> Bool {
        peerState(fd) != .closed
    }

    /// Polls until the requested event, the peer's error/hang-up, or the
    /// deadline. `POLLNVAL` is a failure (the descriptor is not open), not a
    /// wake-up; an error or hang-up wakes the caller so the following read or
    /// write observes it. Deadlines are monotonic.
    static func wait(fd: Int32, events: Int16, deadline: DispatchTime) -> Bool {
        while true {
            let now = DispatchTime.now()
            guard now < deadline else { return false }
            let remaining = deadline.uptimeNanoseconds - now.uptimeNanoseconds
            let milliseconds = Int32(min(UInt64(250), max(UInt64(1), remaining / 1_000_000)))
            var descriptor = pollfd(fd: fd, events: events, revents: 0)
            let count = poll(&descriptor, 1, milliseconds)
            if count < 0 {
                if errno == EINTR { continue }
                return false
            }
            if count == 0 { continue }
            if descriptor.revents & Int16(POLLNVAL) != 0 { return false }
            if descriptor.revents & events != 0 { return true }
            if descriptor.revents & Int16(POLLERR | POLLHUP) != 0 { return true }
        }
    }

    /// Monotonic: wall-clock time can jump, and a timeout must not change
    /// because the clock did.
    static func deadline(after seconds: TimeInterval) -> DispatchTime {
        DispatchTime.now() + seconds
    }

    /// The three flags every socket here must have: no SIGPIPE when the peer
    /// vanishes, no inheritance across `exec`, and no blocking once poll has
    /// cleared the descriptor.
    @discardableResult
    static func configure(descriptor: Int32) -> Bool {
        ignoreBrokenPipe(on: descriptor)
            && preventInheritance(on: descriptor)
            && setNonBlocking(on: descriptor)
    }

    @discardableResult
    static func setNonBlocking(on descriptor: Int32) -> Bool {
        let flags = fcntl(descriptor, F_GETFL, 0)
        guard flags >= 0 else { return false }
        return fcntl(descriptor, F_SETFL, flags | O_NONBLOCK) == 0
    }

    /// Drops the descriptor across `exec`, so `openconnect`, `sudo` or any other
    /// child the app spawns cannot inherit a channel to a socket here.
    @discardableResult
    static func preventInheritance(on descriptor: Int32) -> Bool {
        fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0
    }

    /// `SO_NOSIGPIPE`, not `F_SETNOSIGPIPE`: that fcntl flag is for pipes and
    /// FIFOs, while this is the socket-level way to make a write to a vanished
    /// peer return `EPIPE` instead of raising `SIGPIPE`.
    @discardableResult
    static func ignoreBrokenPipe(on descriptor: Int32) -> Bool {
        var enabled: Int32 = 1
        return setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &enabled,
            socklen_t(MemoryLayout<Int32>.size)
        ) == 0
    }

    static func identity(at path: String) -> SocketFileIdentity? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return SocketFileIdentity(device: info.st_dev, inode: info.st_ino)
    }

    /// Removes the socket only if the name still points at the file we bound.
    /// A replacement is never unlinked, even on the way out.
    static func unlinkIfMatching(path: String, identity expected: SocketFileIdentity?) {
        guard let expected, let current = identity(at: path), current == expected else { return }
        _ = unlink(path)
    }

    static func unixAddress(_ path: String) -> sockaddr_un? {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)

        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: address.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity, !bytes.contains(0) else { return nil }

        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            for (index, byte) in bytes.enumerated() {
                raw[index] = byte
            }
            raw[bytes.count] = 0
        }
        return address
    }
}
