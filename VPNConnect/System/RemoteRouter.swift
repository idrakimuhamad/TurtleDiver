import Foundation
#if canImport(Darwin)
import Darwin
#endif

// The app target compiles these files into one module; the SPM target
// `TurtleDiverSystem` (and the privileged agent that links it) compiles them
// standalone, so the Core/Rules modules are imported only when they exist as
// modules.
#if canImport(TurtleDiverCore)
import TurtleDiverCore
#endif
#if canImport(TurtleDiverRules)
import TurtleDiverRules
#endif

// MARK: - The UI-facing model

/// What "Remote Access" is doing right now. The cases are ordered roughly by
/// the order the user walks through them, and every one is a statement about
/// evidence the controller actually has — never a guess.
public enum RemoteAccessPhase: Equatable, Sendable {
    case off
    case toolsMissing
    case needsSplitTunneling
    case starting
    case needsSignIn
    case waitingForVPN
    case syncing
    case waitingForApproval
    case ready
    case failed(String)
}

/// One route the phone could use, and what is known about it.
///
/// `id` is stable across refreshes (it is derived from the kind and the CIDR or
/// domain), so SwiftUI can animate the list instead of rebuilding it.
public struct RemoteAccessRoute: Identifiable, Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case slice
        case domain
        case dns
    }

    public enum State: Equatable, Sendable {
        case pending
        case advertised
        case approved
        case skipped(String)
    }

    public let id: String
    public let cidr: String?
    public let source: String
    public let kind: Kind
    public let state: State

    public init(id: String, cidr: String?, source: String, kind: Kind, state: State) {
        self.id = id
        self.cidr = cidr
        self.source = source
        self.kind = kind
        self.state = state
    }
}

/// One row of the preflight list. The ids are fixed and ordered by the UI;
/// see ``RemoteAccessCheckIDs``.
public struct RemoteAccessCheck: Identifiable, Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case ok
        case waiting
        case failed
        case unknown
    }

    public let id: String
    public let title: String
    public let state: State
    public let detail: String

    public init(id: String, title: String, state: State, detail: String) {
        self.id = id
        self.title = title
        self.state = state
        self.detail = detail
    }
}

/// The stable order and spelling of the preflight rows.
public enum RemoteAccessCheckIDs {
    public static let all = ["tools", "router", "signin", "vpn", "routes", "approval", "phone"]
}

/// A phone (or tablet) on the tailnet that could use the advertised routes.
public struct RemoteAccessPeer: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let os: String
    public let online: Bool
    public let lastSeen: Date?

    public init(id: String, name: String, os: String, online: Bool, lastSeen: Date?) {
        self.id = id
        self.name = name
        self.os = os
        self.online = online
        self.lastSeen = lastSeen
    }
}

// MARK: - The setup guide's model

/// The router evidence a saved setup confirmation is bound to.
///
/// ``routerName`` and ``websites`` drive the guide; the remaining fields only
/// invalidate confirmations when the evidence behind them is replaced.
public struct RemoteAccessSetupContext: Equatable, Sendable {
    /// The admin console's machine name: the DNS name's first label.
    public let routerName: String?
    /// The configured website hosts, unique and in plan order.
    public let websites: [String]
    /// The advertised CIDRs.
    public let routes: [String]
    public let dnsServers: [String]
    public let splitDNSDomains: [String]
    /// The tailnet account; a different account means a different admin console.
    public let account: String?
    /// The node's stable `Self.ID`, so a reinstalled machine that reuses a host
    /// name does not inherit the old confirmations.
    public let nodeID: String?

    public init(
        routerName: String? = nil,
        websites: [String] = [],
        routes: [String] = [],
        dnsServers: [String] = [],
        splitDNSDomains: [String] = [],
        account: String? = nil,
        nodeID: String? = nil
    ) {
        self.routerName = routerName
        var seen = Set<String>()
        self.websites = websites.filter { host in
            !host.isEmpty && seen.insert(host.lowercased()).inserted
        }
        self.routes = routes
        self.dnsServers = dnsServers
        self.splitDNSDomains = splitDNSDomains
        self.account = account
        self.nodeID = nodeID
    }

    /// What a saved record is stamped with.
    ///
    /// Approval is not here: approving one more route must not discard the
    /// user's confirmations.
    var storageIdentity: String {
        [
            "v1",
            "node=" + (nodeID ?? ""),
            "account=" + (account?.lowercased() ?? ""),
            "router=" + (routerName?.lowercased() ?? ""),
            "routes=" + Self.list(routes),
            "dns=" + Self.list(dnsServers),
            "splitdns=" + Self.list(splitDNSDomains),
            "sites=" + Self.list(websites),
        ].joined(separator: "|")
    }

    private static func list(_ values: [String]) -> String {
        Set(values.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty })
            .sorted()
            .joined(separator: ",")
    }
}

/// The user's own progress through the six-step setup guide, stored as `Data`
/// through `@AppStorage`.
///
/// Confirmations are bound to the ``RemoteAccessSetupContext`` they were made
/// in; the step is navigation rather than evidence, so it survives a context
/// change and an unbound guide.
public struct RemoteAccessSetupProgress: Codable, Equatable, Sendable {
    /// 1 through 6, or 0 to let the guide choose.
    public var step: Int
    public var dnsConfirmed: Bool
    public var phoneConfirmed: Bool
    public var cellularConfirmed: Bool
    public var wifiConfirmed: Bool
    /// The chosen website host; empty means none.
    public var website: String

    /// The context these confirmations belong to; opaque storage bookkeeping.
    private var identity: String?

    public init(
        step: Int = 0,
        dnsConfirmed: Bool = false,
        phoneConfirmed: Bool = false,
        cellularConfirmed: Bool = false,
        wifiConfirmed: Bool = false,
        website: String = ""
    ) {
        self.step = step
        self.dnsConfirmed = dnsConfirmed
        self.phoneConfirmed = phoneConfirmed
        self.cellularConfirmed = cellularConfirmed
        self.wifiConfirmed = wifiConfirmed
        self.website = website
        self.identity = nil
    }

    // The stamp is bookkeeping, not a user-visible fact.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.step == rhs.step
            && lhs.dnsConfirmed == rhs.dnsConfirmed
            && lhs.phoneConfirmed == rhs.phoneConfirmed
            && lhs.cellularConfirmed == rhs.cellularConfirmed
            && lhs.wifiConfirmed == rhs.wifiConfirmed
            && lhs.website == rhs.website
    }

    /// Choosing a site is a new test, unless it is the site already chosen. No
    /// site can carry a network confirmation.
    public mutating func selectWebsite(_ host: String) {
        guard host != website else { return }
        website = host
        cellularConfirmed = false
        wifiConfirmed = false
    }

    /// Decodes stored progress. Without a context the guide stays visible but
    /// can vouch for nothing: the confirmations and the site are hidden while
    /// the step is kept. The stored record itself is not touched; save step
    /// edits with ``encoded(for:preserving:)``.
    public static func load(_ data: Data, for context: RemoteAccessSetupContext?) -> Self {
        guard !data.isEmpty, let stored = try? JSONDecoder().decode(Self.self, from: data) else {
            return Self()
        }
        var progress = stored
        progress.step = clampedStep(stored.step)
        guard let context else {
            progress.dnsConfirmed = false
            progress.phoneConfirmed = false
            progress.cellularConfirmed = false
            progress.wifiConfirmed = false
            progress.website = ""
            return progress
        }
        if stored.identity != context.storageIdentity {
            progress.dnsConfirmed = false
            progress.phoneConfirmed = false
            progress.cellularConfirmed = false
            progress.wifiConfirmed = false
            progress.identity = context.storageIdentity
        }
        progress.normalizeSite(context.websites)
        return progress
    }

    /// Encodes for `@AppStorage`. An unstamped record is bound by its first
    /// save; a record stamped for another context never carries confirmations
    /// across.
    public func encoded(for context: RemoteAccessSetupContext?) -> Data {
        var payload = self
        payload.step = Self.clampedStep(step)
        if let context {
            let identity = context.storageIdentity
            if let stored = payload.identity, stored != identity {
                payload.dnsConfirmed = false
                payload.phoneConfirmed = false
                payload.cellularConfirmed = false
                payload.wifiConfirmed = false
            }
            payload.identity = identity
            payload.normalizeSite(context.websites)
        } else if payload.website.isEmpty {
            payload.cellularConfirmed = false
            payload.wifiConfirmed = false
        }
        return Self.encode(payload)
    }

    /// The save used while the guide is unbound: only the step changes, so the
    /// stored confirmations, site and stamp survive until a context can
    /// validate them again. With a context this is the ordinary encode.
    public func encoded(for context: RemoteAccessSetupContext?, preserving data: Data) -> Data {
        guard context == nil else { return encoded(for: context) }
        var stored = (try? JSONDecoder().decode(Self.self, from: data)) ?? self
        stored.step = Self.clampedStep(step)
        return Self.encode(stored)
    }

    /// Whether the guide may start collapsed because the user has already
    /// finished every step it would show.
    ///
    /// Only a record the stored evidence vouches for counts as finished: manual
    /// DNS, the phone, and the chosen site over both cellular and Wi-Fi. With a
    /// context, the ordinary ``load`(_:for:)`` decides — a changed configuration
    /// or an unstamped record leaves nothing to collapse. A nil context is a
    /// transient outage rather than a reset: a record that was already complete
    /// and stamped keeps the guide out of the way for presentation only, without
    /// revealing a confirmation or touching what is stored.
    public static func shouldCollapse(_ data: Data, for context: RemoteAccessSetupContext?) -> Bool {
        guard let context else {
            guard let stored = try? JSONDecoder().decode(Self.self, from: data) else {
                return false
            }
            return stored.identity != nil && isComplete(stored)
        }
        return isComplete(load(data, for: context))
    }

    private static func isComplete(_ progress: Self) -> Bool {
        progress.dnsConfirmed
            && progress.phoneConfirmed
            && progress.cellularConfirmed
            && progress.wifiConfirmed
            && !progress.website.isEmpty
    }

    /// A site that is no longer offered cannot keep either network flag.
    private mutating func normalizeSite(_ websites: [String]) {
        guard website.isEmpty || !websites.contains(website) else { return }
        website = ""
        cellularConfirmed = false
        wifiConfirmed = false
    }

    private static func encode(_ progress: Self) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return (try? encoder.encode(progress)) ?? Data()
    }

    private static func clampedStep(_ step: Int) -> Int {
        min(max(step, 0), 6)
    }
}


// MARK: - Errors

/// Everything this subsystem can refuse to do, with a message meant for the
/// pane rather than a log.
public enum RemoteRouterError: Error, Equatable, LocalizedError {
    /// The real runner, LaunchAgent writer or default location was reached from
    /// a test process. Nothing on this Mac may be touched by a test.
    case unavailableUnderTesting
    /// `tailscaled` and `tailscale` are not both present in one Homebrew bin.
    case toolsMissing(String)
    /// A directory in our support tree is a symlink, has the wrong owner, or is
    /// not a directory at all.
    case unsafeDirectory(String)
    /// The socket path does not fit `sun_path`.
    case socketPathTooLong(path: String, bytes: Int, limit: Int)
    /// A plist with our label exists but is not the one this app writes.
    case launchAgentConflict(String)
    /// The command ran and exited non-zero.
    case commandFailed(String)
    /// The command did not finish before its deadline.
    case timedOut(String)
    /// The daemon is not answering on our socket.
    case notRunning
    /// The sign-in page is missing, or is not an https URL.
    case signInUnavailable(String)
    /// A preference the router depends on is not what this app requires.
    case unsafePreferences(String)
    /// Another process is inside the start/stop critical section.
    case runtimeBusy(String)
    /// The signed app does not contain (or this build does not link) the
    /// lifecycle guard that owns the daemon.
    case guardUnavailable(String)
    /// The installed Tailscale is not the audited build.
    case unsupportedVersion(String)
    /// A job with our label exists but is not the one this app owns.
    case runtimeConflict(String)
    /// The legacy autoload could not be retired safely.
    case migrationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailableUnderTesting:
            return "Remote Access is disabled while the tests are running."
        case .toolsMissing(let detail):
            return detail
        case .unsafeDirectory(let detail):
            return "Refusing to use the router directory: \(detail)"
        case .socketPathTooLong(let path, let bytes, let limit):
            return "The router socket path is \(bytes) bytes, which does not fit the "
                + "\(limit)-byte limit: \(path). Move the app's Application Support folder."
        case .launchAgentConflict(let detail):
            return "A launch agent named \(RemoteRouterLaunchAgent.label) already exists "
                + "and was not written by this app: \(detail). It was left untouched."
        case .commandFailed(let detail):
            return detail
        case .timedOut(let detail):
            return "\(detail) did not respond in time."
        case .notRunning:
            return "The remote router is not running."
        case .signInUnavailable(let detail):
            return detail
        case .unsafePreferences(let detail):
            return detail
        case .runtimeBusy(let detail):
            return "Another change to Remote Access is still in flight: \(detail)"
        case .guardUnavailable(let detail):
            return "The Remote Access lifecycle guard is unavailable: \(detail)"
        case .unsupportedVersion(let detail):
            return detail
        case .runtimeConflict(let detail):
            return "A launch job with the Remote Access label is not the one this app manages: \(detail). It was left untouched."
        case .migrationFailed(let detail):
            return "Remote Access could not complete its migration: \(detail)"
        }
    }
}

// MARK: - Tools

/// The Homebrew pair that runs the router: `tailscaled` and its sibling CLI.
///
/// Only the two Homebrew bin directories are considered. The GUI Tailscale.app
/// bundle's CLI is never used: it talks to the GUI daemon, which this app must
/// not touch, and it has no way to point at a second socket without also
/// changing what a person sees in the menu bar.
public struct RemoteRouterTools: Equatable, Sendable {
    public let daemon: URL
    public let cli: URL

    public var directory: URL { daemon.deletingLastPathComponent() }

    public init(daemon: URL, cli: URL) {
        self.daemon = daemon
        self.cli = cli
    }

    /// The two Homebrew prefixes, Apple silicon first.
    public static let candidateDirectories = ["/opt/homebrew/bin", "/usr/local/bin"]

    /// Both binaries must live in the *same* directory: a Homebrew install and a
    /// stray hand-built `tailscale` next to an unrelated `tailscaled` are not a
    /// working pair, and mixing them across prefixes is how a version skew gets
    /// diagnosed as "Tailscale is broken".
    ///
    /// The returned paths are the stable bin symlinks, not their
    /// `Cellar/<version>` targets, so a Homebrew upgrade repoints the link and
    /// the LaunchAgent keeps working without being rewritten.
    public static func locate(
        candidates: [String] = candidateDirectories,
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> RemoteRouterTools? {
        for directory in candidates {
            let base = directory.hasSuffix("/") ? String(directory.dropLast()) : directory
            let daemon = base + "/tailscaled"
            let cli = base + "/tailscale"
            if isExecutable(daemon), isExecutable(cli) {
                return RemoteRouterTools(
                    daemon: URL(fileURLWithPath: daemon),
                    cli: URL(fileURLWithPath: cli)
                )
            }
        }
        return nil
    }

    public static func missingMessage(candidates: [String] = candidateDirectories) -> String {
        "Homebrew's tailscaled and tailscale were not found in "
            + candidates.joined(separator: " or ")
            + ". Install Tailscale with Homebrew (brew install tailscale) and "
            + "keep a matching pair from one supported release (Tailscale "
            + RemoteRouterVersion.supportedList
            + "), then select Sync Now."
    }
}

// MARK: - Command running

/// The outcome of one short-lived command. A non-zero `status` is an answer, not
/// an exception: `launchctl print` exits 113 for a job that does not exist,
/// `launchctl bootout` exits 3 for one that is not loaded, and `route get`
/// exits 1 for "no route"; each is a distinct answer this code acts on.
public struct RemoteRouterCommandResult: Equatable, Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String

    public init(status: Int32, stdout: String, stderr: String) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
    }

    public var succeeded: Bool { status == 0 }
}

/// Why a command produced no answer at all.
public enum RemoteRouterCommandError: Error, Equatable, LocalizedError {
    case disabledUnderTesting
    case launchFailed(String)
    case timedOut

    public var errorDescription: String? {
        switch self {
        case .disabledUnderTesting:
            return "Remote Access commands are disabled while the tests are running."
        case .launchFailed(let detail):
            return "Could not run the command: \(detail)"
        case .timedOut:
            return "The command did not respond in time."
        }
    }
}

/// Runs one short-lived command. Injected so tests never launch a real binary.
public protocol RemoteRouterCommandRunning: Sendable {
    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> RemoteRouterCommandResult
}

/// `Process`-backed runner. It reuses the Tailscale runner's tested launching,
/// deadline and output-capture primitives, and keeps the same hard refusal
/// under XCTest — including SwiftPM, whose bare `xctest` child does not set
/// `XCTestConfigurationFilePath`. The refusal is a property of the runner, not a
/// convention a future test can forget.
public struct SystemRemoteRouterCommandRunner: RemoteRouterCommandRunning {
    public init() {}

    public func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> RemoteRouterCommandResult {
        guard !SystemTailscaleCommandRunner.isRunningUnderTests else {
            throw RemoteRouterCommandError.disabledUnderTesting
        }
        do {
            let result = try SystemTailscaleCommandRunner.execute(
                executable: executable,
                arguments: arguments,
                timeout: timeout
            )
            return RemoteRouterCommandResult(
                status: result.terminationStatus,
                stdout: result.stdout,
                stderr: result.stderr
            )
        } catch let error as TailscaleCommandError {
            switch error {
            case .disabledUnderTesting:
                throw RemoteRouterCommandError.disabledUnderTesting
            case .timedOut:
                throw RemoteRouterCommandError.timedOut
            case .launchFailed(let detail):
                throw RemoteRouterCommandError.launchFailed(detail)
            case .failed(let status, let message):
                return RemoteRouterCommandResult(status: status, stdout: "", stderr: message)
            }
        } catch {
            throw RemoteRouterCommandError.launchFailed(error.localizedDescription)
        }
    }
}

// MARK: - Scoped CLI invocations

/// One `tailscale` invocation. It can only be built with a socket path, and the
/// `--socket=<ours>` argument is prepended by ``init``: an unscoped call cannot
/// be expressed, so the GUI daemon can never be reached by accident.
public struct RemoteRouterInvocation: Equatable, Sendable {
    public let executable: URL
    public let arguments: [String]
    public let timeout: TimeInterval

    public init(
        executable: URL,
        socket: String,
        subcommand: [String],
        timeout: TimeInterval = 8
    ) throws {
        guard !socket.isEmpty, socket.hasPrefix("/") else {
            throw RemoteRouterError.unsafeDirectory("the socket path must be absolute")
        }
        guard !subcommand.isEmpty else {
            throw RemoteRouterError.commandFailed("an empty tailscale command was requested")
        }
        // A subcommand that carries its own socket would win over ours (Go's
        // flag parser takes the last one) and escape the scope.
        guard !subcommand.contains(where: { $0 == "--socket" || $0.hasPrefix("--socket=") }) else {
            throw RemoteRouterError.commandFailed("the command tried to choose its own socket")
        }
        self.executable = executable
        self.arguments = ["--socket=" + socket] + subcommand
        self.timeout = timeout
    }

    public func run(using runner: RemoteRouterCommandRunning) throws -> RemoteRouterCommandResult {
        try runner.run(executable: executable, arguments: arguments, timeout: timeout)
    }
}

/// Builders for every command this subsystem runs. The CLI ones all go through
/// ``RemoteRouterInvocation``; the rest name absolute binaries.
public enum RemoteRouterCommands {
    public static let launchctl = URL(fileURLWithPath: "/bin/launchctl")
    public static let route = URL(fileURLWithPath: "/sbin/route")
    public static let dig = URL(fileURLWithPath: "/usr/bin/dig")

    /// `status --json`.
    public static func status(executable: URL, socket: String, timeout: TimeInterval) throws -> RemoteRouterInvocation {
        try RemoteRouterInvocation(executable: executable, socket: socket, subcommand: ["status", "--json"], timeout: timeout)
    }

    /// `debug prefs`, which is the only way to read the live preferences (the
    /// daemon applies `set` in memory and does not rewrite a file we can read).
    public static func preferences(executable: URL, socket: String, timeout: TimeInterval) throws -> RemoteRouterInvocation {
        try RemoteRouterInvocation(executable: executable, socket: socket, subcommand: ["debug", "prefs"], timeout: timeout)
    }

    /// The first-use / re-login command. `up` resets every unspecified
    /// preference, so every one this feature depends on is spelled out.
    public static let upArguments: [String] = [
        "up",
        "--hostname=turtlediver-remote",
        "--accept-dns=false",
        "--accept-routes=false",
        "--advertise-routes=",
        "--advertise-exit-node=false",
        "--timeout=5s",
    ]

    /// `set` changes only what it names — used after sign-in, and for every
    /// route change. `--advertise-routes=` with an empty value withdraws all of
    /// them, because the flag replaces the whole list.
    public static func setArguments(routes: [String]) -> [String] {
        [
            "set",
            "--advertise-routes=" + routes.joined(separator: ","),
            "--advertise-exit-node=false",
            "--accept-dns=false",
            "--accept-routes=false",
        ]
    }

    public static func logoutArguments() -> [String] { ["logout"] }

    /// The daemon answers this before any daemon is running, so the audited
    /// version can be refused without starting the thing it protects.
    public static func versionArguments() -> [String] { ["--version"] }

    public static func bootstrapArguments(uid: uid_t, plistPath: String) -> [String] {
        ["bootstrap", "gui/\(uid)", plistPath]
    }

    public static func bootoutArguments(uid: uid_t, label: String) -> [String] {
        ["bootout", "gui/\(uid)/\(label)"]
    }

    public static func printArguments(uid: uid_t, label: String) -> [String] {
        ["print", "gui/\(uid)/\(label)"]
    }

    public static func routeArguments(for address: IPAddress) -> [String] {
        ["-n", "get", address.text]
    }

    /// `dig` options are all `+…`; the name is last and has already passed
    /// ``RemoteRouterTargets/validDomainName(_:)``, so it can never be read as an
    /// option (`@server` would be, if it came from the name).
    public static func digArguments(name: String, servers: [IPAddress], timeout: TimeInterval) -> [String] {
        let seconds = max(1, Int(timeout.rounded(.up)))
        var arguments = ["+short", "+time=\(seconds)", "+tries=1"]
        for server in servers.prefix(2) {
            arguments.append("@" + server.text)
        }
        arguments.append(name)
        return arguments
    }
}

// MARK: - Paths and the support directory

/// Where the router keeps its socket, state and LaunchAgent.
///
/// Tests build one from a temporary directory; production reaches
/// ``standard()``, which refuses under XCTest. There is no default initialiser
/// that quietly points at the real Application Support folder.
public struct RemoteRouterPaths: Equatable, Sendable {
    /// The app's own support folder, then `remote-router`.
    public let supportDirectory: URL
    public let launchAgentPlist: URL

    public static let label = RemoteRouterLaunchAgent.label
    /// The stable label of the one-shot lifecycle guard. It is deliberately a
    /// different job from the retired autoload agent: the guard is bootstrapped
    /// explicitly from the private support directory, never installed into
    /// `~/Library/LaunchAgents`.
    public static let guardLabel = RemoteRouterGuardLaunchAgent.label
    /// `sun_path` on Darwin is 104 bytes *including* the terminating NUL.
    public static let socketPathLimit = 104

    public init(supportDirectory: URL, launchAgentDirectory: URL) {
        self.supportDirectory = supportDirectory
        self.launchAgentPlist = launchAgentDirectory
            .appendingPathComponent(RemoteRouterLaunchAgent.label + ".plist")
    }

    /// The legacy autoload path in `~/Library/LaunchAgents`. Migration reads
    /// and retires it; the new lifecycle never writes here.
    public var legacyPlistURL: URL { launchAgentPlist }
    /// The private guard plist bootstrapped into launchd by this app.
    public var guardPlistURL: URL { supportDirectory.appendingPathComponent("guard.plist") }
    /// The private record of which owner/socket/config the guard was started
    /// with. It is how a relaunch recognises its own healthy runtime instead of
    /// trusting a job that outlived its owner.
    public var runtimeRecordURL: URL { supportDirectory.appendingPathComponent("runtime.json") }
    /// The immutable alpha0 declarative config applied on every daemon start.
    public var configURL: URL { supportDirectory.appendingPathComponent("config.alpha0.json") }
    /// Written while the legacy autoload is being retired, so a crash between
    /// bootout and the file move can be finished on the next launch.
    public var receiptURL: URL { supportDirectory.appendingPathComponent("legacy-retirement.json") }
    /// The pending fence for a retired lifecycle guard. While it exists, no
    /// replacement daemon may start, even if `launchctl` has forgotten the job.
    public var guardRetirementURL: URL { supportDirectory.appendingPathComponent("guard-retirement.json") }

    /// The legacy socket is read only by migration, to withdraw the old
    /// daemon's routes before it is stopped. Every new daemon gets a
    /// generation-specific socket so an in-flight CLI command from a previous
    /// run cannot reach its replacement.
    public var socketURL: URL { supportDirectory.appendingPathComponent("tailscaled.sock") }
    public var socketPath: String { socketURL.path }
    public func socketURL(generation: String) -> URL {
        supportDirectory.appendingPathComponent("tailscaled-\(generation).sock")
    }
    public var stateFile: URL { supportDirectory.appendingPathComponent("tailscaled.state") }
    public var stateDirectory: URL { supportDirectory }

    /// `~/Library/Application Support/TurtleDiver/remote-router` and
    /// `~/Library/LaunchAgents`, with no filesystem work. Refuses under XCTest —
    /// this is the one place the real locations are named.
    public static func standard(
        applicationSupport: URL? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws -> RemoteRouterPaths {
        guard !SystemTailscaleCommandRunner.isRunningUnderTests else {
            throw RemoteRouterError.unavailableUnderTesting
        }
        let base = applicationSupport
            ?? FileManager.default
                .urls(for: .applicationSupportDirectory, in: .userDomainMask)
                .first
                ?? homeDirectory.appendingPathComponent("Library/Application Support", isDirectory: true)
        return RemoteRouterPaths(
            supportDirectory: base
                .appendingPathComponent("TurtleDiver", isDirectory: true)
                .appendingPathComponent("remote-router", isDirectory: true),
            launchAgentDirectory: homeDirectory.appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        )
    }

    /// `sun_path` is a fixed-size C array; a longer path is silently rejected by
    /// `bind`, so it is checked here with a message that says what to move.
    public func validateSocketPath() throws {
        try validateSocketPath(socketURL)
    }

    public func validateSocketPath(_ url: URL) throws {
        let bytes = url.path.utf8.count
        guard bytes < Self.socketPathLimit else {
            throw RemoteRouterError.socketPathTooLong(
                path: url.path,
                bytes: bytes,
                limit: Self.socketPathLimit
            )
        }
    }
}

/// Creating and vetting the one directory this feature owns.
///
/// The directory holds the node's identity key. A symlink would let someone
/// else's directory receive it, and a directory owned by another account is
/// already somebody else's; both are refused rather than repaired. A mode that
/// is merely too broad is tightened, because that is the same directory with a
/// fixable mistake.
public enum RemoteRouterDirectory {
    public static func prepare(
        _ url: URL,
        uid: uid_t = getuid(),
        fileManager: FileManager = .default
    ) throws {
        let path = url.path
        if let values = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]),
           values.isSymbolicLink == true {
            throw RemoteRouterError.unsafeDirectory("\(path) is a symlink")
        }
        if let attributes = try? fileManager.attributesOfItem(atPath: path) {
            try verify(attributes, path: path, uid: uid)
            let permissions = (attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0
            if permissions & 0o077 != 0 {
                try fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
            }
            return
        }
        do {
            try fileManager.createDirectory(
                at: url,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw RemoteRouterError.unsafeDirectory(
                "could not create \(path): \(error.localizedDescription)"
            )
        }
        // umask can narrow or (rarely) widen what createDirectory asked for;
        // state the mode explicitly once the directory exists.
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: path)
        guard let attributes = try? fileManager.attributesOfItem(atPath: path) else {
            throw RemoteRouterError.unsafeDirectory("could not read the attributes of \(path)")
        }
        try verify(attributes, path: path, uid: uid)
    }

    /// Pure over the attributes dictionary, so the refusal is testable without
    /// a real symlink or a second user account.
    public static func verify(_ attributes: [FileAttributeKey: Any], path: String, uid: uid_t) throws {
        let type = attributes[.type] as? FileAttributeType
        guard type == .typeDirectory else {
            throw RemoteRouterError.unsafeDirectory(
                type == .typeSymbolicLink ? "\(path) is a symlink" : "\(path) is not a directory"
            )
        }
        if let owner = (attributes[.ownerAccountID] as? NSNumber)?.uint32Value, owner != uid {
            throw RemoteRouterError.unsafeDirectory("\(path) is owned by another account")
        }
    }
}

// MARK: - /etc/hosts, as vpn-slice writes it

/// The `# vpn-slice-<tundev> AUTOCREATED` lines vpn-slice adds to `/etc/hosts`
/// while a split tunnel is up. They are the only trustworthy record of what the
/// VPN actually routed, which tunnel device it used, and which DNS servers it
/// installed.
public struct VPNSliceHosts: Equatable, Sendable {
    public struct Entry: Equatable, Sendable {
        public let address: IPAddress
        public let names: [String]
        public let tunDevice: String

        public init(address: IPAddress, names: [String], tunDevice: String) {
            self.address = address
            self.names = names
            self.tunDevice = tunDevice
        }
    }

    public let entries: [Entry]

    public init(entries: [Entry]) {
        self.entries = entries
    }

    /// Tunnel devices in first-seen order.
    public var tunDevices: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for entry in entries where seen.insert(entry.tunDevice).inserted {
            result.append(entry.tunDevice)
        }
        return result
    }

    public func entries(for tunDevice: String) -> [Entry] {
        entries.filter { $0.tunDevice == tunDevice }
    }

    /// `dns0.<tundev>`, `dns1.<tundev>` … are vpn-slice's markers for the DNS
    /// servers it installed.
    public func dnsServers(for tunDevice: String) -> [IPAddress] {
        var seen = Set<IPAddress>()
        var result: [IPAddress] = []
        for entry in entries(for: tunDevice)
        where entry.names.contains(where: { Self.isDNSMarker($0, tunDevice: tunDevice) }) {
            if seen.insert(entry.address).inserted { result.append(entry.address) }
        }
        return result
    }

    /// `dns<N>.<dev>` and `nbns<N>.<dev>` are both markers vpn-slice writes;
    /// neither is a host name a person typed.
    public static func isMarkerName(_ name: String, tunDevice: String) -> Bool {
        isDNSMarker(name, tunDevice: tunDevice) || isNBNSMarker(name, tunDevice: tunDevice)
    }

    public static func isDNSMarker(_ name: String, tunDevice: String) -> Bool {
        isIndexedMarker(name, prefix: "dns", tunDevice: tunDevice)
    }

    public static func isNBNSMarker(_ name: String, tunDevice: String) -> Bool {
        isIndexedMarker(name, prefix: "nbns", tunDevice: tunDevice)
    }

    private static func isIndexedMarker(_ name: String, prefix: String, tunDevice: String) -> Bool {
        let lower = name.lowercased()
        guard lower.hasPrefix(prefix) else { return false }
        let suffix = "." + tunDevice.lowercased()
        guard lower.hasSuffix(suffix) else { return false }
        let digits = lower.dropFirst(prefix.count).dropLast(suffix.count)
        return !digits.isEmpty && digits.allSatisfy { $0.isASCII && $0.isNumber }
    }

    /// Every address vpn-slice routed on this device. DNS marker entries are
    /// included: they are addresses it wrote, and they are handled separately.
    public func routedAddresses(for tunDevice: String) -> Set<IPAddress> {
        Set(entries(for: tunDevice).map(\.address))
    }

    /// Host name (lowercased, without a trailing dot) to the addresses vpn-slice
    /// mapped to it. Used as the fallback when a fresh DNS query fails.
    public func names(for tunDevice: String) -> [String: [IPAddress]] {
        var result: [String: [IPAddress]] = [:]
        for entry in entries(for: tunDevice) {
            for name in entry.names {
                let key = Self.normalizedHostName(name)
                guard !key.isEmpty, !Self.isMarkerName(name, tunDevice: tunDevice) else { continue }
                var addresses = result[key] ?? []
                // vpn-slice can repeat a hosts line (a reconnect, a hand edit);
                // a name must not resolve to the same address twice.
                if !addresses.contains(entry.address) {
                    addresses.append(entry.address)
                }
                result[key] = addresses
            }
        }
        return result
    }

    public static func normalizedHostName(_ name: String) -> String {
        var value = name.lowercased()
        while value.hasSuffix(".") { value.removeLast() }
        return value
    }

    /// Strict parse. A line is accepted only when it is
    /// `<ip> <name>…<whitespace># vpn-slice-<tundev> AUTOCREATED` with the marker
    /// at the very end. Anything else — a hand edit, a stale line from another
    /// tool, a comment that nearly matches — is ignored silently: guessing here
    /// would advertise a route the VPN did not install.
    public static func parse(_ text: String) -> VPNSliceHosts {
        var entries: [Entry] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)
            guard let hash = line.firstIndex(of: "#") else { continue }
            let comment = line[line.index(after: hash)...]
                .trimmingCharacters(in: .whitespaces)
            guard comment.hasSuffix(" AUTOCREATED") else { continue }
            let stem = comment.dropLast(" AUTOCREATED".count)
            guard stem.hasPrefix("vpn-slice-") else { continue }
            let tunDevice = String(stem.dropFirst("vpn-slice-".count))
            guard isValidTunDevice(tunDevice) else { continue }

            let body = line[..<hash]
            let fields = body.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard fields.count >= 2 else { continue }
            let addressText = String(fields[0])
            let names = fields.dropFirst().map(String.init)
            // A name with a comment marker or whitespace cannot be a hosts name.
            guard names.allSatisfy({ !$0.isEmpty && !$0.contains("#") }) else { continue }
            guard let address = IPAddress.parse(addressText) else { continue }
            entries.append(Entry(address: address, names: names, tunDevice: tunDevice))
        }
        return VPNSliceHosts(entries: entries)
    }

    /// `utun4`, `tun0`, `ipsec0` … only letters and digits, never empty.
    public static func isValidTunDevice(_ text: String) -> Bool {
        !text.isEmpty && text.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber) }
    }
}

// MARK: - Network arithmetic

/// An address block with its host bits masked. All planning is done on these so
/// "10.1.2.3/24" and "10.1.2.0/24" are the same route, and comparing the
/// daemon's answer with ours cannot fail on spelling.
public struct RemoteNetwork: Equatable, Hashable, Sendable {
    public let address: IPAddress
    public let prefixLength: Int

    /// Parses a bare address (an implicit `/32` or `/128`) or a CIDR. A bare
    /// address never gains a prefix: "advertise exactly as entered".
    public init?(text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if let cidr = CIDRBlock(text: trimmed) {
            self.init(address: cidr.address, prefixLength: cidr.prefixLength)
            return
        }
        guard let address = IPAddress.parse(trimmed) else { return nil }
        self.init(address: address, prefixLength: address.isIPv4 ? 32 : 128)
    }

    public init(address: IPAddress, prefixLength: Int) {
        let maxPrefix = address.isIPv4 ? 32 : 128
        self.address = address
        self.prefixLength = min(max(prefixLength, 0), maxPrefix)
    }

    public var isIPv4: Bool { address.isIPv4 }
    private var byteCount: Int { address.bytes.count }

    /// Zero every bit after the prefix (vpn-slice uses `strict=False`).
    public var maskedAddress: IPAddress {
        IPAddress(bytes: maskBytes(address.bytes, ones: false)) ?? address
    }

    /// The highest address in the block, for the kernel-route check.
    public var lastAddress: IPAddress {
        IPAddress(bytes: maskBytes(address.bytes, ones: true)) ?? address
    }

    public var text: String { "\(maskedAddress.text)/\(prefixLength)" }

    public func contains(_ ip: IPAddress) -> Bool {
        guard ip.isIPv4 == isIPv4 else { return false }
        let lhs = maskedAddress.bytes
        let rhs = ip.bytes
        let fullBytes = prefixLength / 8
        for index in 0..<fullBytes where lhs[index] != rhs[index] { return false }
        let remainder = prefixLength % 8
        if remainder > 0 {
            let mask = UInt8(truncatingIfNeeded: 0xFF << (8 - remainder))
            if lhs[fullBytes] & mask != rhs[fullBytes] & mask { return false }
        }
        return true
    }

    public func overlaps(_ other: RemoteNetwork) -> Bool {
        guard other.isIPv4 == isIPv4 else { return false }
        return contains(other.maskedAddress) || other.contains(maskedAddress)
    }

    private func maskBytes(_ bytes: [UInt8], ones: Bool) -> [UInt8] {
        var result = bytes
        for index in 0..<byteCount {
            let bitsBefore = index * 8
            if prefixLength <= bitsBefore {
                result[index] = ones ? 0xFF : 0x00
            } else if prefixLength < bitsBefore + 8 {
                let keep = prefixLength - bitsBefore
                let networkMask = UInt8(truncatingIfNeeded: 0xFF << (8 - keep))
                if ones {
                    result[index] |= ~networkMask
                } else {
                    result[index] &= networkMask
                }
            }
        }
        return result
    }
}

/// The ranges a subnet route must never cover. A route through the phone's
/// tunnel that covers loopback, link-local or another tailnet's CGNAT range
/// breaks the phone's own networking; 0.0.0.0/0 and ::/0 are caught by the
/// prefix check and named separately so the message can say what happened.
public enum RemoteRouterAddressPolicy {
    private struct Forbidden {
        let network: RemoteNetwork
        let reason: String
    }

    private static let forbidden: [Forbidden] = {
        let v4: [(String, String)] = [
            ("127.0.0.0/8", "loopback"),
            ("169.254.0.0/16", "link-local"),
            ("224.0.0.0/4", "multicast"),
            ("100.64.0.0/10", "the shared 100.64.0.0/10 range used by carrier NAT and Tailscale"),
        ]
        let v6: [(String, String)] = [
            ("::1/128", "loopback"),
            ("fe80::/10", "link-local"),
            ("ff00::/8", "multicast"),
            ("fd7a:115c:a1e0::/48", "Tailscale's own IPv6 range"),
        ]
        return (v4 + v6).compactMap { entry in
            RemoteNetwork(text: entry.0).map { Forbidden(network: $0, reason: entry.1) }
        }
    }()

    /// Why this block must not be advertised, or nil when it may be.
    public static func rejection(for network: RemoteNetwork, macLANAddresses: [IPAddress] = []) -> String? {
        if network.prefixLength == 0 {
            return network.isIPv4
                ? "0.0.0.0/0 would send all IPv4 traffic through this Mac"
                : "::/0 would send all IPv6 traffic through this Mac"
        }
        for rule in forbidden where network.overlaps(rule.network) {
            return "\(network.text) overlaps \(rule.reason)"
        }
        for address in macLANAddresses where network.contains(address) {
            return "\(network.text) covers this Mac's own LAN address (\(address.text))"
        }
        return nil
    }
}

// MARK: - Tunnel selection

public enum RemoteRouterTunnelSelection: Equatable, Sendable {
    case device(String)
    case none
    case ambiguous([String])
}

public enum RemoteRouterTunnel {
    /// vpn-slice normally writes one tunnel device. After a reconnect there can
    /// briefly be two; only an interface that is actually up may be used, and if
    /// even that leaves a choice the plan is abandoned rather than guessed.
    public static func select(
        hosts: VPNSliceHosts,
        isUp: (String) -> Bool
    ) -> RemoteRouterTunnelSelection {
        let devices = hosts.tunDevices
        // Always require an up interface. A stale hosts block plus a reused
        // `utun` number is exactly how a route gets built on a device that no
        // longer carries the VPN.
        let up = devices.filter(isUp)
        if devices.count == 1 {
            return up.first.map(RemoteRouterTunnelSelection.device) ?? .none
        }
        if up.count == 1 { return .device(up[0]) }
        if up.isEmpty { return .none }
        return .ambiguous(up)
    }
}

/// The production answer to "is this interface up": `getifaddrs`, read-only.
public enum RemoteRouterInterfaces {
    public static func isUp(_ name: String) -> Bool {
        var addresses: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addresses) == 0, let first = addresses else { return false }
        defer { freeifaddrs(addresses) }
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let pointer = cursor {
            let flags = Int32(pointer.pointee.ifa_flags)
            if (flags & IFF_UP) != 0, String(cString: pointer.pointee.ifa_name) == name {
                return true
            }
            cursor = pointer.pointee.ifa_next
        }
        return false
    }
}

// MARK: - Split DNS suggestions

public enum RemoteRouterSplitDNS {
    /// Two-label public suffixes that are common enough to name explicitly. The
    /// point is not to be a complete Public Suffix List — it is to refuse to
    /// suggest "co.uk" as a split-DNS domain, which would capture every .co.uk
    /// hostname on the phone. When a parent would be a suffix, or a single
    /// label, the exact host is suggested instead, which is always safe.
    private static let multiLabelSuffixes: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk",
        "com.au", "net.au", "org.au", "edu.au",
        "co.nz", "co.jp", "co.in", "co.za", "co.kr", "co.id",
        "com.br", "com.sg", "com.my", "com.hk", "com.tw", "com.cn",
        "com.mx", "com.ar", "com.tr", "com.pl", "com.ua", "com.ph",
        "com.vn", "com.pk", "com.sa", "com.eg", "com.ng",
        "co.il", "co.th", "co.ve", "co.cr",
    ]

    /// A split-DNS domain for each target, or the exact host when the parent is
    /// a suffix or a bare label.
    public static func suggestions(for domains: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for domain in domains {
            let normalized = VPNSliceHosts.normalizedHostName(domain)
            guard let suggestion = suggestion(for: normalized),
                  seen.insert(suggestion).inserted else { continue }
            result.append(suggestion)
        }
        return result
    }

    public static func suggestion(for domain: String) -> String? {
        guard RemoteRouterTargets.validDomainName(domain) else { return nil }
        let labels = domain.split(separator: ".").map(String.init)
        if labels.count < 3 {
            // Never suggest a public suffix itself ("co.uk"); the exact host
            // would be the suffix, which is exactly what must be avoided.
            return multiLabelSuffixes.contains(domain) ? nil : domain
        }
        let parentLabels = Array(labels.dropFirst())
        let parent = parentLabels.joined(separator: ".")
        // A single-label parent ("com") would capture every .com name. A
        // two-label parent whose last label is two letters is a country
        // suffix (co.uk, com.au, ne.jp); the heuristic below catches suffixes
        // that are not in the list, and the list catches the rest.
        if parentLabels.count == 1 { return domain }
        if parentLabels.count == 2 {
            let last = parentLabels[1]
            let first = parentLabels[0]
            if last.count == 2, first.count <= 3 { return domain }
        }
        if multiLabelSuffixes.contains(parent.lowercased()) { return domain }
        return parent
    }
}

// MARK: - Targets

public enum RemoteRouterTargets {
    public static func validDomainName(_ text: String) -> Bool {
        var name = text.lowercased()
        while name.hasSuffix(".") { name.removeLast() }
        guard !name.isEmpty, name.count <= 253, !name.contains("*") else { return false }
        let labels = name.split(separator: ".", omittingEmptySubsequences: false)
        guard labels.count >= 2 else { return false }
        for label in labels {
            guard !label.isEmpty, label.count <= 63 else { return false }
            guard label.first != "-", label.last != "-" else { return false }
            guard label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                return false
            }
        }
        return true
    }

    public static func isWildcard(_ text: String) -> Bool {
        text.trimmingCharacters(in: .whitespaces).contains("*")
    }

    /// A single DNS label, as /etc/hosts aliases sometimes are (`a=b=10.0.0.5`).
    public static func validHostLabel(_ text: String) -> Bool {
        let label = text.trimmingCharacters(in: .whitespaces)
        guard !label.isEmpty, label.count <= 63 else { return false }
        guard label.first != "-", label.last != "-" else { return false }
        return label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}

// MARK: - The planner

/// One planned route before the daemon has answered. `state` is always
/// `.pending` for a usable route and `.skipped(reason)` for one this planner
/// refused; the controller adds `.advertised` / `.approved` from evidence.
public struct RemoteRouterPlan: Equatable, Sendable {
    public var routes: [RemoteAccessRoute]
    public var warnings: [String]
    /// DNS servers vpn-slice installed, whether or not each could be advertised.
    public var dnsServers: [IPAddress]
    /// The parent domains to suggest for split DNS.
    public var splitDNSDomains: [String]
    public var tunnelDevice: String?
    /// True only when the user has split tunneling off or has entered no
    /// targets. Every other reason nothing can be advertised is in ``failure``,
    /// so the UI does not tell someone to turn on something that is already on.
    public var requiresSplitTunneling: Bool
    /// Domains a caller should resolve; the planner reports them even when the
    /// last DNS answer is stale, so the controller can refresh them.
    public var domainTargets: [String]
    /// A reason nothing can be advertised. This is separate from
    /// ``requiresSplitTunneling``: "vpn-slice has not written /etc/hosts yet"
    /// is a failure to explain, not advice to turn split tunneling on.
    public var failure: String?

    /// The CIDRs to advertise, in stable order, with skipped entries removed.
    public var advertisedCIDRs: [String] {
        routes.compactMap { route in
            guard case .skipped = route.state else { return route.cidr }
            return nil
        }
    }
}

public enum RemoteRouterPlanner {
    public struct Input {
        public var targets: [String]
        public var useTunneling: Bool
        public var vpnConnected: Bool
        public var hostsText: String
        /// Fresh answers from the VPN's own DNS, after the caller's debounce.
        public var resolvedDomains: [String: [IPAddress]]
        public var macLANAddresses: [IPAddress]
        public var tunnelIsUp: (String) -> Bool
        public var interfaceForAddress: (IPAddress) -> String?
        public var maxRoutes: Int

        public init(
            targets: [String],
            useTunneling: Bool,
            vpnConnected: Bool,
            hostsText: String,
            resolvedDomains: [String: [IPAddress]] = [:],
            macLANAddresses: [IPAddress] = [],
            tunnelIsUp: @escaping (String) -> Bool = RemoteRouterInterfaces.isUp,
            interfaceForAddress: @escaping (IPAddress) -> String?,
            maxRoutes: Int = 48
        ) {
            self.targets = targets
            self.useTunneling = useTunneling
            self.vpnConnected = vpnConnected
            self.hostsText = hostsText
            self.resolvedDomains = resolvedDomains
            self.macLANAddresses = macLANAddresses
            self.tunnelIsUp = tunnelIsUp
            self.interfaceForAddress = interfaceForAddress
            self.maxRoutes = maxRoutes
        }
    }

    /// A parsed `settings.vpnSliceURLs` entry.
    private struct Target {
        enum Kind {
            case network(RemoteNetwork, excludes: [RemoteNetwork])
            case exclude(RemoteNetwork)
            case invalidExclude(String)
            case domain(String)
            case wildcard(String)
            case invalid(String)
        }

        let original: String
        let kind: Kind
    }

    public static func plan(_ input: Input) -> RemoteRouterPlan {
        var warnings: [String] = []
        var routes: [RemoteAccessRoute] = []
        var seenIDs = Set<String>()
        var seenCIDRs = Set<String>()
        var splitDNS: [String] = []

        func emptyPlan(
            requiresSplitTunneling: Bool,
            warning: String? = nil,
            failure: String? = nil
        ) -> RemoteRouterPlan {
            var all = warnings
            if let warning { all.append(warning) }
            return RemoteRouterPlan(
                routes: routes,
                warnings: all,
                dnsServers: [],
                splitDNSDomains: splitDNS,
                tunnelDevice: nil,
                requiresSplitTunneling: requiresSplitTunneling,
                domainTargets: [],
                failure: failure
            )
        }

        guard input.useTunneling else {
            return emptyPlan(
                requiresSplitTunneling: true,
                warning: "Remote Access needs split tunneling. A full tunnel has no routed addresses to advertise."
            )
        }
        guard !input.targets.isEmpty else {
            return emptyPlan(
                requiresSplitTunneling: true,
                warning: "Add at least one split-tunnel target in Settings before enabling Remote Access."
            )
        }

        let parsed = input.targets.map(parse)
        // An exclusion is a target of its own (`%10.0.0.0/24`), so it applies
        // to every include in the list, not only the one it sits next to.
        // Collect them all first: a later include must not slip past one it
        // overlaps. A malformed exclusion advertises nothing at all.
        if let malformed = parsed.first(where: { target -> Bool in
            if case .invalidExclude = target.kind { return true }
            return false
        }), case .invalidExclude(let reason) = malformed.kind {
            return emptyPlan(requiresSplitTunneling: false, failure: reason)
        }
        var globalExcludes: [RemoteNetwork] = []
        for target in parsed {
            switch target.kind {
            case .exclude(let network):
                globalExcludes.append(network)
            case .network(_, let excludes):
                globalExcludes.append(contentsOf: excludes)
            default:
                break
            }
        }

        guard input.vpnConnected else {
            return emptyPlan(
                requiresSplitTunneling: false,
                failure: "Connect the VPN before Remote Access can advertise anything."
            )
        }

        let domainTargets = parsed.compactMap { target -> String? in
            if case .domain(let domain) = target.kind { return domain }
            return nil
        }

        let hosts = VPNSliceHosts.parse(input.hostsText)
        let selection = RemoteRouterTunnel.select(hosts: hosts, isUp: input.tunnelIsUp)
        let tunnel: String
        switch selection {
        case .device(let device):
            tunnel = device
        case .none:
            return emptyPlan(
                requiresSplitTunneling: false,
                failure: "vpn-slice has not written an up tunnel device to /etc/hosts. Connect the VPN with split tunneling on."
            )
        case .ambiguous(let devices):
            return RemoteRouterPlan(
                routes: routes,
                warnings: warnings + [
                    "More than one VPN tunnel is up (\(devices.joined(separator: ", "))), so no routes are advertised. Disconnect and reconnect the VPN."
                ],
                dnsServers: [],
                splitDNSDomains: splitDNS,
                tunnelDevice: nil,
                requiresSplitTunneling: false,
                domainTargets: domainTargets,
                failure: "More than one VPN tunnel is up, so no route could be planned."
            )
        }

        let dnsServers = hosts.dnsServers(for: tunnel)
        let hostNames = hosts.names(for: tunnel)
        let routed = hosts.routedAddresses(for: tunnel)
        var capReached = false

        func addRoute(
            kind: RemoteAccessRoute.Kind,
            network: RemoteNetwork,
            source: String,
            notRoutedReason: String
        ) {
            let cidr = network.text
            if seenCIDRs.contains(cidr) { return }
            if let clash = globalExcludes.first(where: { $0.overlaps(network) }) {
                appendSkipped(
                    kind: kind,
                    cidr: cidr,
                    source: source,
                    reason: "\(clash.text) is excluded, and a tunnel route cannot express that hole."
                )
                return
            }
            if let reason = RemoteRouterAddressPolicy.rejection(
                for: network,
                macLANAddresses: input.macLANAddresses
            ) {
                appendSkipped(kind: kind, cidr: cidr, source: source, reason: reason)
                return
            }
            // IPv6 is only advertised when vpn-slice actually wrote the address:
            // a DNS answer alone does not prove the VPN routes it.
            if !network.isIPv4 {
                guard network.prefixLength == 128,
                      routed.contains(network.address) else {
                    appendSkipped(
                        kind: kind,
                        cidr: cidr,
                        source: source,
                        reason: "IPv6 is only advertised for addresses vpn-slice really routed."
                    )
                    return
                }
            }
            guard input.interfaceForAddress(network.maskedAddress) == tunnel,
                  input.interfaceForAddress(network.lastAddress) == tunnel else {
                appendSkipped(kind: kind, cidr: cidr, source: source, reason: notRoutedReason)
                return
            }
            guard seenCIDRs.count < input.maxRoutes else {
                if !capReached {
                    capReached = true
                    warnings.append(
                        "Only the first \(input.maxRoutes) routes are advertised. Narrow the split-tunnel target list."
                    )
                }
                return
            }
            seenCIDRs.insert(cidr)
            let id = "\(kindID(kind)):\(cidr)"
            guard seenIDs.insert(id).inserted else { return }
            routes.append(RemoteAccessRoute(
                id: id,
                cidr: cidr,
                source: source,
                kind: kind,
                state: .pending
            ))
        }

        func appendSkipped(kind: RemoteAccessRoute.Kind, cidr: String?, source: String, reason: String) {
            var id = "skipped:\(kindID(kind)):\(cidr ?? source)"
            var suffix = 2
            while !seenIDs.insert(id).inserted {
                id = "skipped:\(kindID(kind)):\(cidr ?? source):\(suffix)"
                suffix += 1
            }
            routes.append(RemoteAccessRoute(
                id: id,
                cidr: cidr,
                source: source,
                kind: kind,
                state: .skipped(reason)
            ))
        }

        var sharedIPWarningAdded = false

        for target in parsed {
            switch target.kind {
            case .invalid(let reason):
                appendSkipped(kind: .slice, cidr: nil, source: target.original, reason: reason)

            case .exclude, .invalidExclude:
                // Collected above; an exclusion is not a route of its own.
                break

            case .wildcard(let domain):
                appendSkipped(
                    kind: .domain,
                    cidr: nil,
                    source: domain,
                    reason: "Wildcards cannot be listed as tunnel routes. Add the concrete sites instead."
                )

            case .network(let network, let excludes):
                // A subnet route cannot express a hole: if any exclusion
                // overlaps the include, there is no route that means "this but
                // not that", so the include is skipped rather than broadened.
                if let clash = excludes.first(where: { $0.overlaps(network) }) {
                    appendSkipped(
                        kind: .slice,
                        cidr: network.text,
                        source: target.original,
                        reason: "\(clash.text) is excluded from \(network.text), and a tunnel route cannot express that hole."
                    )
                    continue
                }
                addRoute(
                    kind: .slice,
                    network: network,
                    source: target.original,
                    notRoutedReason: "The Mac does not route \(network.text) through \(tunnel). Reconnect the VPN or check the split-tunnel target."
                )

            case .domain(let domain):
                if let suggestion = RemoteRouterSplitDNS.suggestion(for: domain) {
                    splitDNS.append(suggestion)
                }
                let fresh = input.resolvedDomains[domain]
                let fallback = hostNames[domain] ?? []
                // A present-but-empty answer is "DNS says this name has no
                // address" and must not be replaced by a stale hosts entry;
                // absent means the lookup failed, where the hosts entry is the
                // only evidence left.
                let addresses = fresh ?? fallback
                if addresses.isEmpty {
                    appendSkipped(
                        kind: .domain,
                        cidr: nil,
                        source: domain,
                        reason: "No address is known for this name yet. Reconnect the VPN with split tunneling on."
                    )
                }
                var added = false
                for address in addresses {
                    let prefix = address.isIPv4 ? 32 : 128
                    let network = RemoteNetwork(address: address, prefixLength: prefix)
                    let before = seenCIDRs.count
                    addRoute(
                        kind: .domain,
                        network: network,
                        source: domain,
                        notRoutedReason: "The name now resolves to \(address.text), which has no VPN route. Reconnect the VPN to pick up this address."
                    )
                    if seenCIDRs.count > before { added = true }
                }
                if added, !sharedIPWarningAdded {
                    sharedIPWarningAdded = true
                    warnings.append(
                        "Only the resolved addresses are routed. Another site on the same IP address also goes through this Mac."
                    )
                }
            }
        }

        // The VPN's DNS servers are separate /32s. They are only useful to the
        // phone if the Mac can reach them through the tunnel, so they get the
        // same check as any other route.
        for server in dnsServers {
            addRoute(
                kind: .dns,
                network: RemoteNetwork(address: server, prefixLength: server.isIPv4 ? 32 : 128),
                source: "VPN DNS",
                notRoutedReason: "The VPN's DNS server \(server.text) has no tunnel route."
            )
        }

        let usable = routes.contains { route in
            if case .skipped = route.state { return false }
            // DNS servers alone are not a reason to advertise anything: they
            // only help the phone reach whatever else is routed.
            return route.kind != .dns
        }
        if !usable {
            warnings.append("No usable route was found, so nothing is advertised.")
        }
        for suggestion in RemoteRouterSplitDNS.suggestions(for: domainTargets) where !splitDNS.contains(suggestion) {
            splitDNS.append(suggestion)
        }
        var uniqueSplitDNS: [String] = []
        for suggestion in splitDNS where !uniqueSplitDNS.contains(suggestion) {
            uniqueSplitDNS.append(suggestion)
        }

        return RemoteRouterPlan(
            routes: routes,
            warnings: warnings,
            dnsServers: dnsServers,
            splitDNSDomains: uniqueSplitDNS,
            tunnelDevice: tunnel,
            requiresSplitTunneling: false,
            domainTargets: domainTargets,
            failure: usable ? nil : "No usable route was found, so nothing is advertised."
        )
    }

    private static func kindID(_ kind: RemoteAccessRoute.Kind) -> String {
        switch kind {
        case .slice: return "slice"
        case .domain: return "domain"
        case .dns: return "dns"
        }
    }

    /// `ip`, `ip/prefix`, `name=ip`, `ip%excluded`, and domains. Anything else is
    /// reported rather than interpreted.
    private static func parse(_ raw: String) -> Target {
        let text = raw.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else {
            return Target(original: raw, kind: .invalid("Empty target."))
        }
        // Exclusions are checked first: `%10.2.*` is a malformed exclusion that
        // must stop the plan, not a wildcard that can be skipped.
        if !text.contains("%"), RemoteRouterTargets.isWildcard(text) {
            return Target(original: raw, kind: .wildcard(text))
        }

        // vpn-slice's `name=address` alias form, including several aliases
        // (`a=b=10.0.0.5`): everything before the last `=` is a name.
        if let equals = text.lastIndex(of: "=") {
            let namesPart = String(text[..<equals])
            let addressText = String(text[text.index(after: equals)...])
            let names = namesPart.split(separator: "=").map(String.init)
            guard !names.isEmpty,
                  names.allSatisfy({ RemoteRouterTargets.validDomainName($0) || RemoteRouterTargets.validHostLabel($0) }) else {
                return Target(original: raw, kind: .invalid("\(text) is not a host name = address alias."))
            }
            guard let network = parseNetwork(addressText) else {
                return Target(original: raw, kind: .invalid("\(addressText) is not an IP address or CIDR."))
            }
            return Target(original: raw, kind: .network(network, excludes: []))
        }

        // vpn-slice takes an exclusion as its own target: `%10.0.0.0/24`.
        if text.hasPrefix("%") {
            let body = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
            guard let network = RemoteNetwork(text: body) else {
                return Target(
                    original: raw,
                    kind: .invalidExclude("\(text) is not a valid exclusion; nothing will be advertised until it is fixed.")
                )
            }
            return Target(original: raw, kind: .exclude(network))
        }

        if text.contains("%") {
            let parts = text.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                return Target(original: raw, kind: .invalid("\(text) is not a target%exclude pair."))
            }
            let includeText = String(parts[0])
            guard let include = parseNetwork(includeText) else {
                // `%` is only meaningful for a network include.
                if RemoteRouterTargets.validDomainName(includeText) {
                    return Target(
                        original: raw,
                        kind: .invalid("\(includeText)% excludes only apply to IP addresses and subnets.")
                    )
                }
                return Target(original: raw, kind: .invalid("\(includeText) is not an IP address or CIDR."))
            }
            // Every part must parse: dropping one would advertise a range the
            // user asked to keep out.
            guard let excludes = parseExcludes(String(parts[1])) else {
                return Target(
                    original: raw,
                    kind: .invalidExclude("\(text) has an exclusion that is not valid; nothing will be advertised until it is fixed.")
                )
            }
            return Target(original: raw, kind: .network(include, excludes: excludes))
        }

        if let network = parseNetwork(text) {
            return Target(original: raw, kind: .network(network, excludes: []))
        }
        if RemoteRouterTargets.validDomainName(text) {
            return Target(original: raw, kind: .domain(VPNSliceHosts.normalizedHostName(text)))
        }
        return Target(
            original: raw,
            kind: .invalid("\(text) is not an IP address, CIDR or domain name.")
        )
    }

    /// Nil when the list is empty or any entry is malformed.
    private static func parseExcludes(_ text: String) -> [RemoteNetwork]? {
        let parts = text.split(separator: ",", omittingEmptySubsequences: false)
        let networks = parts.compactMap { RemoteNetwork(text: String($0)) }
        return networks.count == parts.count ? networks : nil
    }

    private static func parseNetwork(_ text: String) -> RemoteNetwork? {
        // A bare host name that happens to parse as nothing stays invalid; a
        // string with letters never reaches here as an address.
        RemoteNetwork(text: text)
    }
}

// MARK: - Route evidence helpers

public enum RemoteRouterCIDR {
    /// The daemon spells routes its own way ("10.0.0.1/24"); compare masked
    /// forms so a matching route is never counted as missing.
    public static func normalized(_ text: String) -> String? {
        RemoteNetwork(text: text)?.text
    }

    public static func normalizedSet(_ values: [String]) -> Set<String> {
        Set(values.compactMap(normalized))
    }
}

// MARK: - `tailscale status --json`

/// What our own daemon says about itself. Only the facts this feature acts on
/// are kept: the backend state, the sign-in URL (held privately), our node's
/// user, the routes the tailnet approved for us, key expiry, and the phones.
/// The last-moment check before an advertisement. The VPN flag is not enough:
/// the tunnel that justified the plan may have gone down while DNS and route
/// verification were running.
public enum RemoteRouterAdvertisementGuard {
    public static func stillJustified(
        vpnConnected: Bool,
        tunnelDevice: String?,
        tunnelIsUp: (String) -> Bool
    ) -> Bool {
        guard vpnConnected else { return false }
        if let tunnelDevice {
            return tunnelIsUp(tunnelDevice)
        }
        return true
    }
}

public struct RemoteRouterStatus: Equatable, Sendable {
    public let backendState: String
    /// Present only while a sign-in is needed. Never published or logged.
    public let authURL: String?
    public let selfUserID: Int64?
    /// The node's stable ID. A reinstalled machine gets a new one.
    public let selfID: String?
    public let selfAllowedIPs: [String]
    /// The tailnet's DNS name for this node, without its trailing dot.
    public let selfDNSName: String?
    /// The machine name the admin console lists. Nil when the daemon did not
    /// report one.
    public let selfHostName: String?
    public let keyExpiry: Date?
    public let peers: [RemoteAccessPeer]
    public let otherUserPeers: Int
    public let taggedPeers: Int
    public let health: [String]

    public var needsLogin: Bool { backendState == "NeedsLogin" }
    public var needsMachineAuth: Bool { backendState == "NeedsMachineAuth" }
    public var isRunning: Bool { backendState == "Running" }

    public init(
        backendState: String,
        authURL: String?,
        selfUserID: Int64?,
        selfID: String? = nil,
        selfAllowedIPs: [String],
        selfDNSName: String?,
        selfHostName: String? = nil,
        keyExpiry: Date?,
        peers: [RemoteAccessPeer],
        otherUserPeers: Int,
        taggedPeers: Int,
        health: [String]
    ) {
        self.backendState = backendState
        self.authURL = authURL
        self.selfUserID = selfUserID
        self.selfID = selfID
        self.selfAllowedIPs = selfAllowedIPs
        self.selfDNSName = selfDNSName
        self.selfHostName = selfHostName
        self.keyExpiry = keyExpiry
        self.peers = peers
        self.otherUserPeers = otherUserPeers
        self.taggedPeers = taggedPeers
        self.health = health
    }

    public static func parse(_ json: String) throws -> RemoteRouterStatus {
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RemoteRouterError.commandFailed("The router's status was not valid JSON.")
        }
        let selfNode = root["Self"] as? [String: Any]
        let selfUserID = int64(selfNode?["UserID"])
        var phones: [RemoteAccessPeer] = []
        var otherUsers = 0
        var tagged = 0

        if let peerObjects = root["Peer"] as? [String: Any] {
            for (key, value) in peerObjects {
                guard let peer = value as? [String: Any] else { continue }
                let userID = int64(peer["UserID"])
                let isTagged = !((peer["Tags"] as? [Any])?.isEmpty ?? true)
                if isTagged { tagged += 1 }
                if let userID, let selfUserID, userID != selfUserID { otherUsers += 1 }

                let os = string(peer["OS"]) ?? ""
                guard os.compare("iOS", options: .caseInsensitive) == .orderedSame
                    || os.compare("android", options: .caseInsensitive) == .orderedSame else {
                    continue
                }
                guard !isTagged, let userID, userID == selfUserID else { continue }
                let name = string(peer["DNSName"]).map(stripTrailingDot)
                    ?? string(peer["HostName"])
                    ?? "Device"
                phones.append(RemoteAccessPeer(
                    id: string(peer["ID"]) ?? key,
                    name: name,
                    os: os,
                    online: bool(peer["Online"]) ?? false,
                    lastSeen: date(string(peer["LastSeen"]))
                ))
            }
        }

        phones.sort { lhs, rhs in
            if lhs.online != rhs.online { return lhs.online }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }

        return RemoteRouterStatus(
            backendState: string(root["BackendState"]) ?? "Unknown",
            authURL: string(root["AuthURL"]),
            selfUserID: selfUserID,
            selfID: string(selfNode?["ID"]),
            selfAllowedIPs: (selfNode?["AllowedIPs"] as? [String]) ?? [],
            selfDNSName: string(selfNode?["DNSName"]).map(stripTrailingDot),
            selfHostName: string(selfNode?["HostName"]),
            keyExpiry: date(string(selfNode?["KeyExpiry"])),
            peers: phones,
            otherUserPeers: otherUsers,
            taggedPeers: tagged,
            health: (root["Health"] as? [String]) ?? []
        )
    }

    private static func stripTrailingDot(_ value: String) -> String {
        var result = value
        while result.hasSuffix(".") { result.removeLast() }
        return result
    }

    static func string(_ value: Any?) -> String? {
        if let text = value as? String, !text.isEmpty { return text }
        return nil
    }

    static func bool(_ value: Any?) -> Bool? {
        if let number = value as? NSNumber { return number.boolValue }
        if let text = value as? String {
            if text == "true" { return true }
            if text == "false" { return false }
        }
        return nil
    }

    static func int64(_ value: Any?) -> Int64? {
        if let number = value as? NSNumber { return number.int64Value }
        if let text = value as? String { return Int64(text) }
        return nil
    }

    /// Tailscale writes RFC 3339 with fractional seconds; `0001-01-01…` means
    /// "never expires" and must not become a date in year 1.
    static func date(_ text: String?) -> Date? {
        guard let text, !text.isEmpty, !text.hasPrefix("0001-01-01") else { return nil }
        let withFraction = ISO8601DateFormatter()
        withFraction.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = withFraction.date(from: text) { return date }
        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        return plain.date(from: text)
    }
}

// MARK: - `tailscale debug prefs`

/// The live preferences that decide whether the phone's traffic can surprise
/// the Mac. `set` is allowed to change only these, so every command asserts the
/// three that must stay false and that the advertised list is exactly ours.
public struct RemoteRouterPreferences: Equatable, Sendable {
    public let acceptDNS: Bool?
    public let acceptRoutes: Bool?
    public let advertiseExitNode: Bool
    public let advertiseRoutes: [String]

    public init(acceptDNS: Bool?, acceptRoutes: Bool?, advertiseExitNode: Bool, advertiseRoutes: [String]) {
        self.acceptDNS = acceptDNS
        self.acceptRoutes = acceptRoutes
        self.advertiseExitNode = advertiseExitNode
        self.advertiseRoutes = advertiseRoutes
    }

    /// Nil when the daemon answered something this parser cannot read; the
    /// caller treats that as missing evidence, never as "safe".
    public static func parse(_ text: String) -> RemoteRouterPreferences? {
        guard let start = text.firstIndex(of: "{"),
              let end = text.lastIndex(of: "}") else { return nil }
        let json = String(text[start...end])
        guard let data = json.data(using: .utf8),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let routes = (root["AdvertiseRoutes"] as? [String]) ?? []
        let exitNodeFlag = RemoteRouterStatus.bool(root["AdvertiseExitNode"]) ?? false
        let exitNode = exitNodeFlag
            || routes.contains { RemoteRouterCIDR.normalized($0) == "0.0.0.0/0" }
            || routes.contains { RemoteRouterCIDR.normalized($0) == "::/0" }
        return RemoteRouterPreferences(
            acceptDNS: RemoteRouterStatus.bool(root["CorpDNS"]),
            acceptRoutes: RemoteRouterStatus.bool(root["RouteAll"]),
            advertiseExitNode: exitNode,
            advertiseRoutes: routes
        )
    }

    /// The three promises this feature needs from the daemon.
    public var unsafeReason: String? {
        if acceptDNS != false {
            return "The router is accepting tailnet DNS, which would override the VPN's DNS. Turn Remote Access off and on again."
        }
        if acceptRoutes != false {
            return "The router is accepting tailnet routes. Turn Remote Access off and on again."
        }
        if advertiseExitNode {
            return "The router is offering itself as an exit node. Turn Remote Access off and on again."
        }
        return nil
    }
}

// MARK: - LaunchAgent

/// The user LaunchAgent that keeps our own `tailscaled` alive.
///
/// A user agent, never a system daemon: `tailscaled` runs with the user's
/// privileges on a userspace network stack, and root would give a tailnet node
/// the Mac's own routing table. `KeepAlive` is the persistence; `RunAtLoad`
/// makes a relaunch idempotent; the throttle keeps a crash-looping binary from
/// spinning. The environment is minimal and output goes to `/dev/null` — the
/// daemon's log includes node keys, which must never land in a file this app
/// reads.
public struct RemoteRouterLaunchAgent: Equatable, Sendable {
    public static let label = "com.turtlediver.remote-router"
    public static let throttleInterval = 10

    public let programArguments: [String]
    public let environment: [String: String]

    public init(daemon: URL, paths: RemoteRouterPaths) {
        self.programArguments = [daemon.path] + Self.daemonArguments(paths: paths)
        self.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    }

    /// The daemon's argument list. `--socket` and `--state` point into the
    /// directory only this feature owns; `--port=0` means "pick one"; the
    /// userspace tun needs no kernel extension or root. The legacy form is kept
    /// for recognising the old autoload job during migration.
    public static func daemonArguments(paths: RemoteRouterPaths) -> [String] {
        daemonArguments(paths: paths, socketPath: paths.socketPath, configPath: nil)
    }

    /// The managed daemon's arguments. `socketPath` is generation-specific and
    /// `configPath` is the private alpha0 file; neither may be omitted or
    /// replaced by a fallback at startup.
    public static func daemonArguments(
        paths: RemoteRouterPaths,
        socketPath: String,
        configPath: String?
    ) -> [String] {
        var arguments = [
            "--tun=userspace-networking",
            "--state=" + paths.stateFile.path,
            "--statedir=" + paths.stateDirectory.path,
            "--socket=" + socketPath,
        ]
        if let configPath {
            arguments.append("--config=" + configPath)
        }
        arguments.append(contentsOf: [
            "--port=0",
            "--no-logs-no-support",
        ])
        return arguments
    }

    public var propertyList: [String: Any] {
        [
            "Label": Self.label,
            "ProgramArguments": programArguments,
            "RunAtLoad": true,
            "KeepAlive": true,
            "ThrottleInterval": Self.throttleInterval,
            "EnvironmentVariables": environment,
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
        ]
    }

    public func encoded() throws -> Data {
        do {
            return try PropertyListSerialization.data(
                fromPropertyList: propertyList,
                format: .xml,
                options: 0
            )
        } catch {
            throw RemoteRouterError.commandFailed(
                "Could not encode the launch agent: \(error.localizedDescription)"
            )
        }
    }

    /// Whether an existing plist at our label is the one this app writes.
    ///
    /// Only the program and its arguments decide ownership: those name the
    /// binary and the state directory, and a plist that runs something else
    /// under our label is either an older install with a different layout or
    /// somebody else's agent. Either way it is not overwritten silently.
    public func isOurLayout(_ existing: [String: Any]) -> Bool {
        guard (existing["Label"] as? String) == Self.label else { return false }
        guard let arguments = existing["ProgramArguments"] as? [String] else { return false }
        return arguments == programArguments
    }

    /// Whether a plist at our label runs a `tailscaled` configured for *our*
    /// socket and state directory, regardless of which Homebrew prefix it came
    /// from. Used when the tools may have disappeared: stopping the agent must
    /// still be able to tell ours from a stranger's.
    public static func isOurLayoutAtOurPaths(_ existing: [String: Any], paths: RemoteRouterPaths) -> Bool {
        guard (existing["Label"] as? String) == label else { return false }
        guard let arguments = existing["ProgramArguments"] as? [String],
              arguments.count == daemonArguments(paths: paths).count + 1 else { return false }
        guard let program = arguments.first,
              (program as NSString).lastPathComponent == "tailscaled" else { return false }
        return Array(arguments.dropFirst()) == daemonArguments(paths: paths)
    }

    /// Whole-dictionary equality, for "do I need to rewrite this?".
    public func matches(_ existing: [String: Any]) -> Bool {
        NSDictionary(dictionary: existing).isEqual(NSDictionary(dictionary: propertyList))
    }

    public static func parse(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}

/// Reads, writes and removes the plist. Injected so a test never writes a real
/// LaunchAgent; the system implementation refuses under XCTest, which makes the
/// real `~/Library/LaunchAgents` unreachable from a test process.
// MARK: - Managed lifecycle

/// The immutable declarative configuration the daemon is started with.
///
/// It is written atomically on *every* start and is never replaced by a
/// fallback. `locked: false` still lets the controller change the advertised
/// list with `set`; the empty list is what makes a fresh start safe even when
/// the state file remembers a previous session's routes.
public struct RemoteRouterDaemonConfig: Equatable, Sendable {
    public static let alpha0JSON = #"{"version":"alpha0","locked":false,"advertiseRoutes":[],"acceptDNS":false,"acceptRoutes":false}"#

    public init() {}

    public func encoded() throws -> Data {
        Data(Self.alpha0JSON.utf8)
    }
}

/// The exact Tailscale builds this lifecycle has been verified against.
///
/// The daemon's config/preference surface is version-sensitive, and the audit
/// was pinned to two adjacent releases. There is no range and no fallback: an
/// exact first-line match from the allowlist is required. A different build
/// fails closed with a message the pane can show; silently trying it is how a
/// stale route survives an upgrade.
public struct RemoteRouterVersion: Equatable, Sendable {
    /// The pinned, audited releases. Order is the preferred-newest first.
    public static let supported: [RemoteRouterVersion] = [
        RemoteRouterVersion(text: "1.106.4"),
        RemoteRouterVersion(text: "1.106.3"),
    ]

    /// The newest audited release. Kept for callers that need one name.
    public static var audited: RemoteRouterVersion { supported[0] }

    /// Human-readable allowlist, for errors and the pane.
    public static var supportedList: String {
        supported.map(\.text).joined(separator: " or ")
    }

    public let text: String

    public init(text: String) {
        self.text = text
    }

    public var isSupported: Bool { Self.supported.contains(self) }

    /// `cmd/tailscaled --version` prints the stamped version as its whole first
    /// line, so the entire first non-empty trimmed line is the version.
    ///
    /// Only that line is read, and it must be exactly `x.y.z`. A build suffix
    /// (`1.106.3-t…`), a trailing word (`1.106.3 unexpected`), a bare
    /// development build, or a later numeric line is not an audited release;
    /// scanning past the first line would let a bogus later line pass.
    public static func parse(_ output: String) -> RemoteRouterVersion? {
        let line = output
            .split(whereSeparator: \.isNewline)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { $0.trimmingCharacters(in: .whitespaces) }
        guard let line else { return nil }
        let parts = line.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3,
              parts.allSatisfy({ !$0.isEmpty && $0.allSatisfy(\.isNumber) }) else {
            return nil
        }
        return RemoteRouterVersion(text: line)
    }

    /// What was observed on the first line, bounded for a message. Never empty.
    public static func observed(_ output: String) -> String {
        let line = output
            .split(whereSeparator: \.isNewline)
            .first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
        let bounded = String(line.prefix(80))
        return bounded.isEmpty ? "no version line" : bounded
    }
}

/// Whether the app process encoded in a guard argv tail is still that exact
/// process. A PID alone is not enough; the guard's birth identity decides.
public enum RemoteRouterOwnerLiveness: Equatable, Sendable {
    case alive
    case dead
    case unknown
}

/// The guard helper's argv tail. The implementation lives beside the app entry
/// point and is injected here so the service, the controller and the tests do
/// not depend on how the guard watches its owner.
public protocol RemoteRouterGuardProviding: Sendable {
    /// Returns the argv tail (including `--remote-router-guard`) for a guard
    /// that will supervise `daemon` with `daemonArguments`.
    ///
    /// This must be a pure function of the owner and the daemon arguments: the
    /// service compares the result across launches to tell its own live guard
    /// from one left behind by an owner that has exited.
    func guardArguments(
        daemon: URL,
        daemonArguments: [String],
        paths: RemoteRouterPaths
    ) throws -> [String]

    /// Whether the owner encoded in an existing guard's argv tail is still the
    /// same live process. `.unknown` must be treated as unsafe: the caller may
    /// not stop a job whose owner it cannot prove dead.
    func ownerLiveness(_ guardArguments: [String]) -> RemoteRouterOwnerLiveness
}

/// Production fails closed when the signed app was built without the guard
/// lane. It never falls back to the retired autoload agent.
public struct UnavailableRemoteRouterGuardProvider: RemoteRouterGuardProviding {
    public init() {}

    public func guardArguments(
        daemon: URL,
        daemonArguments: [String],
        paths: RemoteRouterPaths
    ) throws -> [String] {
        throw RemoteRouterError.guardUnavailable(
            "this build does not contain the Remote Access lifecycle helper"
        )
    }

    public func ownerLiveness(_ guardArguments: [String]) -> RemoteRouterOwnerLiveness {
        .unknown
    }
}

/// The link between this service and the guard implemented beside `main.swift`.
/// The guard lane owns `RemoteRouterGuard.swift`; the service only depends on
/// the two public entry points.
public struct SystemRemoteRouterGuardProvider: RemoteRouterGuardProviding {
    public init() {}

    public func guardArguments(
        daemon: URL,
        daemonArguments: [String],
        paths: RemoteRouterPaths
    ) throws -> [String] {
        let owner = try RemoteRouterGuard.Owner.current()
        return RemoteRouterGuard.arguments(
            owner: owner,
            daemon: daemon,
            daemonArguments: daemonArguments
        )
    }

    public func ownerLiveness(_ guardArguments: [String]) -> RemoteRouterOwnerLiveness {
        guard let configuration = try? RemoteRouterGuard.configuration(
            from: ["/app"] + guardArguments
        ) else {
            return .unknown
        }
        guard let current = RemoteRouterGuard.Owner.identity(of: configuration.owner.pid) else {
            return .dead
        }
        return current == configuration.owner ? .alive : .dead
    }
}

/// The one-shot launchd job that owns the daemon.
///
/// It lives in the private support directory, never in `~/Library/LaunchAgents`.
/// `RunAtLoad` makes the explicit `bootstrap` start it; `KeepAlive` is false so
/// an exited guard stays exited; `AbandonProcessGroup` is false so the daemon
/// child dies with the guard. The guard itself exits when the owner app does.
public struct RemoteRouterGuardLaunchAgent: Equatable, Sendable {
    public static let label = "com.turtlediver.remote-router.guard"
    public static let throttleInterval = 10

    public let programArguments: [String]
    public let environment: [String: String]

    public init(appExecutable: URL, guardArguments: [String]) {
        self.programArguments = [appExecutable.path] + guardArguments
        self.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    }

    public var propertyList: [String: Any] {
        [
            "Label": Self.label,
            "ProgramArguments": programArguments,
            "RunAtLoad": true,
            "KeepAlive": false,
            "AbandonProcessGroup": false,
            "ThrottleInterval": Self.throttleInterval,
            "EnvironmentVariables": environment,
            "StandardOutPath": "/dev/null",
            "StandardErrorPath": "/dev/null",
        ]
    }

    public func encoded() throws -> Data {
        do {
            return try PropertyListSerialization.data(
                fromPropertyList: propertyList,
                format: .xml,
                options: 0
            )
        } catch {
            throw RemoteRouterError.commandFailed(
                "Could not encode the lifecycle guard: \(error.localizedDescription)"
            )
        }
    }

    /// Whether an existing job is a guard for *our* support tree. It need not
    /// have this launch's owner token: a relaunch must recognise the previous
    /// owner's job so it can be stopped, not adopted.
    public func isOurLayout(_ existing: [String: Any], paths: RemoteRouterPaths) -> Bool {
        guard (existing["Label"] as? String) == Self.label else { return false }
        guard let arguments = existing["ProgramArguments"] as? [String], arguments.count > 1 else {
            return false
        }
        let tail = Array(arguments.dropFirst())
        guard tail.contains("--remote-router-guard") else { return false }
        guard tail.contains(where: { $0 == "--state=" + paths.stateFile.path })
                || tail.contains(where: { $0.hasPrefix("--state=") && $0.hasSuffix("/tailscaled.state") }) else {
            return false
        }
        return tail.contains(where: { $0.hasPrefix("--socket=" + paths.supportDirectory.path + "/") })
    }

    public func matches(_ existing: [String: Any]) -> Bool {
        NSDictionary(dictionary: existing).isEqual(NSDictionary(dictionary: propertyList))
    }

    public static func parse(_ data: Data) -> [String: Any]? {
        (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String: Any]
    }
}

/// What `launchctl print` says a loaded job runs.
///
/// The private plist on disk is not enough: the loaded job may come from a
/// different path, or the file may have been replaced after it was loaded.
/// Migration therefore proves the loaded program and arguments before it
/// signals anything.
public struct RemoteRouterLoadedJob: Equatable, Sendable {
    public let path: String?
    public let program: String?
    public let pid: Int32?
    public let state: String?
    public let arguments: [String]
    public let raw: String

    public init(
        path: String?,
        program: String?,
        pid: Int32? = nil,
        state: String? = nil,
        arguments: [String],
        raw: String
    ) {
        self.path = path
        self.program = program
        self.pid = pid
        self.state = state
        self.arguments = arguments
        self.raw = raw
    }

    public static func parse(_ text: String) -> RemoteRouterLoadedJob? {
        var path: String?
        var program: String?
        var pid: Int32?
        var state: String?
        var arguments: [String] = []
        var inArguments = false
        for rawLine in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if inArguments {
                if line == "}" {
                    inArguments = false
                    continue
                }
                if line.isEmpty { continue }
                arguments.append(
                    line.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                )
                continue
            }
            if line.hasPrefix("path = ") {
                path = String(line.dropFirst("path = ".count))
            } else if line.hasPrefix("program = ") {
                program = String(line.dropFirst("program = ".count))
            } else if line.hasPrefix("pid = ") {
                pid = Int32(line.dropFirst("pid = ".count))
            } else if line.hasPrefix("state = ") {
                state = String(line.dropFirst("state = ".count))
            } else if line.hasPrefix("arguments = {") {
                inArguments = true
            }
        }
        guard path != nil || program != nil || !arguments.isEmpty else { return nil }
        return RemoteRouterLoadedJob(
            path: path,
            program: program,
            pid: pid,
            state: state,
            arguments: arguments,
            raw: text
        )
    }

    /// The program and its arguments must match the verified data. The raw
    /// print is the tolerant fallback when `launchctl` omits the argument
    /// block; it still has to contain every required path fragment.
    public func matches(programArguments expected: [String], required: [String]) -> Bool {
        guard let expectedProgram = expected.first else { return false }
        let actualProgram = program ?? arguments.first
        guard let actualProgram,
              (actualProgram as NSString).lastPathComponent
                == (expectedProgram as NSString).lastPathComponent else {
            return false
        }
        let tail = Array(expected.dropFirst())
        if !arguments.isEmpty {
            var actual = arguments
            if actual.first == actualProgram { actual.removeFirst() }
            if actual == tail || actual == expected { return true }
        }
        return required.allSatisfy { raw.contains($0) }
    }
}

/// What the service started and where its commands must go. `socketPath` is
/// generation-specific, so a CLI invocation captured before a replacement can
/// only fail against the old socket; it can never reach the new daemon.
public struct RemoteRouterRuntime: Equatable, Sendable {
    public let socketPath: String
    public let generation: String
    public let guardPlistPath: String
    public let configPath: String

    public init(socketPath: String, generation: String, guardPlistPath: String, configPath: String) {
        self.socketPath = socketPath
        self.generation = generation
        self.guardPlistPath = guardPlistPath
        self.configPath = configPath
    }
}

/// The private record that proves a loaded guard belongs to the *current* app
/// process, not to an owner that has exited.
struct RemoteRouterRuntimeRecord: Codable, Equatable, Sendable {
    var version: Int
    var socketPath: String
    var generation: String
    var daemonArguments: [String]
    var guardArguments: [String]
    var startedAt: Date
}

/// A retryable receipt for retiring the old autoload agent.
///
/// `pid` is the daemon's launchd PID, captured **before** the destructive
/// bootout and persisted so a later launch can still prove the old writer is
/// gone even when `launchctl` no longer knows the label. A nil PID with
/// `bootoutAttempted` set means the proof is unknown: the retry must block
/// rather than assume absence.
public struct RemoteRouterLegacyReceipt: Codable, Equatable, Sendable {
    public enum Stage: String, Codable, Sendable {
        case pending
        case done
    }

    public var stage: Stage
    public var plistData: Data?
    public var movedTo: String?
    public var withdrawalAttempted: Bool
    public var updatedAt: Date
    public var pid: Int32?
    public var bootoutAttempted: Bool

    public init(
        stage: Stage,
        plistData: Data?,
        movedTo: String?,
        withdrawalAttempted: Bool,
        updatedAt: Date,
        pid: Int32? = nil,
        bootoutAttempted: Bool = false
    ) {
        self.stage = stage
        self.plistData = plistData
        self.movedTo = movedTo
        self.withdrawalAttempted = withdrawalAttempted
        self.updatedAt = updatedAt
        self.pid = pid
        self.bootoutAttempted = bootoutAttempted
    }

    /// Receipts written by earlier builds may lack the fence fields. A missing
    /// `bootoutAttempted` means "no bootout was recorded", never "proven done".
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        stage = try container.decode(Stage.self, forKey: .stage)
        plistData = try container.decodeIfPresent(Data.self, forKey: .plistData)
        movedTo = try container.decodeIfPresent(String.self, forKey: .movedTo)
        withdrawalAttempted = try container.decodeIfPresent(Bool.self, forKey: .withdrawalAttempted) ?? false
        updatedAt = try container.decodeIfPresent(Date.self, forKey: .updatedAt)
            ?? Date(timeIntervalSince1970: 0)
        pid = try container.decodeIfPresent(Int32.self, forKey: .pid)
        bootoutAttempted = try container.decodeIfPresent(Bool.self, forKey: .bootoutAttempted) ?? false
    }
}

/// A retryable fence for the lifecycle guard: the PID captured before its
/// bootout. While this record is `pending`, no replacement runtime may start,
/// even after the label has disappeared from `launchctl`.
struct RemoteRouterGuardRetirement: Codable, Equatable, Sendable {
    var stage: RemoteRouterLegacyReceipt.Stage
    var pid: Int32?
    var socketPath: String?
    var updatedAt: Date
}

/// What migration found and did. A conflict means the old label is loaded but
/// the app could not prove the job is its own; it is left untouched.
///
/// `blocked` is the stronger state: a known legacy artifact exists and the app
/// cannot prove its old dedicated process stopped. Nothing may be signalled,
/// no replacement may start, and the evidence (plist, receipt) is kept.
public struct RemoteRouterLegacyOutcome: Equatable, Sendable {
    public var retired: Bool
    public var withdrew: Bool
    public var confirmedWithdrawal: Bool
    public var conflict: String?
    public var blocked: String?

    public init(
        retired: Bool = false,
        withdrew: Bool = false,
        confirmedWithdrawal: Bool = false,
        conflict: String? = nil,
        blocked: String? = nil
    ) {
        self.retired = retired
        self.withdrew = withdrew
        self.confirmedWithdrawal = confirmedWithdrawal
        self.conflict = conflict
        self.blocked = blocked
    }
}

public protocol RemoteRouterLaunchAgentStoring: Sendable {
    func read(at url: URL) throws -> Data?
    func write(_ data: Data, at url: URL) throws
    func remove(at url: URL) throws
    /// Atomically move an autoload plist into the private support tree.
    /// Production uses `rename(2)` through `FileManager.moveItem`; the default
    /// is the write-then-remove fallback for in-memory test stores.
    func move(from source: URL, to destination: URL) throws
}

public extension RemoteRouterLaunchAgentStoring {
    func move(from source: URL, to destination: URL) throws {
        guard let data = try read(at: source) else {
            throw RemoteRouterError.migrationFailed("the old plist disappeared before it could be moved")
        }
        try write(data, at: destination)
        try remove(at: source)
    }
}

public struct SystemRemoteRouterLaunchAgentStore: RemoteRouterLaunchAgentStoring {
    public init() throws {
        guard !SystemTailscaleCommandRunner.isRunningUnderTests else {
            throw RemoteRouterError.unavailableUnderTesting
        }
    }

    public func read(at url: URL) throws -> Data? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        return try Data(contentsOf: url)
    }

    /// Atomic (write to a sibling, then replace) and 0644 — the file names the
    /// program LaunchAgent runs, and it is not a secret, but it must not be
    /// writable by another account.
    public func write(_ data: Data, at url: URL) throws {
        let directory = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o755]
        )
        try data.write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
    }

    public func remove(at url: URL) throws {
        guard FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.removeItem(at: url)
    }

    public func move(from source: URL, to destination: URL) throws {
        do {
            try FileManager.default.moveItem(at: source, to: destination)
        } catch {
            throw RemoteRouterError.migrationFailed(
                "could not move the old launch agent plist: \(error.localizedDescription)"
            )
        }
    }
}

// MARK: - The service

/// The filesystem and launchd side of Remote Access.
///
/// The app no longer installs an autoload LaunchAgent. It bootstraps a one-shot
/// guard from its private support directory; the guard keeps the daemon alive
/// only while this app process exists. Every daemon start writes the same
/// alpha0 config with an explicitly empty advertised list, so a state file from
/// a previous session cannot re-advertise through the replacement.
public struct RemoteRouterService: Sendable {
    public let paths: RemoteRouterPaths
    public let tools: RemoteRouterTools?
    public let runner: any RemoteRouterCommandRunning
    public let launchAgentStore: any RemoteRouterLaunchAgentStoring
    public let uid: uid_t
    public let timeout: TimeInterval
    /// The signed app binary the guard belongs to. Injected so tests never
    /// need a real bundle.
    public let appExecutable: URL
    /// The guard lane's argv builder. A nil provider fails closed; there is no
    /// fallback to the retired autoload agent.
    public let guardProvider: (any RemoteRouterGuardProviding)?
    /// Tests pin the audited version without running a real binary.
    public let versionOverride: String?
    /// Tests can prove the legacy socket is this app's without a real Unix
    /// socket. Production uses `lstat` on the private support path.
    public let legacySocketOwned: (@Sendable (String, uid_t) -> Bool)?
    /// Production resolves Homebrew's stable symlinks before the audit. Tests
    /// inject the identity so a developer's installed Tailscale cannot change
    /// what the fakes see.
    public let toolResolver: (@Sendable (RemoteRouterTools) -> RemoteRouterTools)?
    /// `(pid, isProcessGroup) -> isAlive`. Production uses `kill(pid, 0)` /
    /// `kill(-pid, 0)`; tests pin the fence so a bootout-then-fail path is
    /// deterministic without signalling anything.
    public let processProbe: (@Sendable (Int32, Bool) -> Bool)?

    public init(
        paths: RemoteRouterPaths,
        tools: RemoteRouterTools?,
        runner: any RemoteRouterCommandRunning,
        launchAgentStore: any RemoteRouterLaunchAgentStoring,
        uid: uid_t = getuid(),
        timeout: TimeInterval = 8,
        appExecutable: URL? = nil,
        guardProvider: (any RemoteRouterGuardProviding)? = nil,
        versionOverride: String? = nil,
        legacySocketOwned: (@Sendable (String, uid_t) -> Bool)? = nil,
        toolResolver: (@Sendable (RemoteRouterTools) -> RemoteRouterTools)? = nil,
        processProbe: (@Sendable (Int32, Bool) -> Bool)? = nil
    ) {
        self.paths = paths
        self.tools = tools
        self.runner = runner
        self.launchAgentStore = launchAgentStore
        self.uid = uid
        self.timeout = timeout
        self.appExecutable = appExecutable
            ?? Bundle.main.executableURL
            ?? URL(fileURLWithPath: "/")
        self.guardProvider = guardProvider
        self.versionOverride = versionOverride
        self.legacySocketOwned = legacySocketOwned
        self.toolResolver = toolResolver
        self.processProbe = processProbe
    }

    public func prepare() throws {
        try paths.validateSocketPath()
        try RemoteRouterDirectory.prepare(paths.supportDirectory, uid: uid)
    }

    private func requireTools() throws -> RemoteRouterTools {
        guard let tools else {
            throw RemoteRouterError.toolsMissing(RemoteRouterTools.missingMessage())
        }
        if let toolResolver { return toolResolver(tools) }
        // Resolve Homebrew's stable bin symlinks before the audit and before
        // the guard is handed a path. A formula upgrade repoints the symlink; the
        // managed daemon must keep running the audited Cellar binary, and the
        // next start must fail closed if the target is no longer supported.
        return RemoteRouterTools(
            daemon: tools.daemon.resolvingSymlinksInPath(),
            cli: tools.cli.resolvingSymlinksInPath()
        )
    }

    private func requireGuardProvider() throws -> any RemoteRouterGuardProviding {
        guard let guardProvider else {
            throw RemoteRouterError.guardUnavailable(
                "this build does not contain the Remote Access lifecycle helper"
            )
        }
        return guardProvider
    }

    // MARK: Start

    /// Kept for callers that only want the side effect.
    public func ensureRunning() throws {
        _ = try ensureRuntime()
    }

    /// One guarded runtime, started only after the audited version, the private
    /// config and the empty advertised list are all in place.
    ///
    /// A healthy runtime is reused only when the private record proves the
    /// guard was started by *this* app process. A guard left by an exited owner
    /// is stopped and replaced; it is never adopted.
    public func ensureRuntime() throws -> RemoteRouterRuntime {
        let tools = try requireTools()
        try prepare()
        return try withRuntimeLock {
            // A retirement left pending by an earlier launch is settled first,
            // even when `launchctl` no longer reports the label. Its captured
            // PID is the only proof that no second state writer exists.
            try settlePendingGuardRetirement()
            let legacy = try _migrateLegacy(tools: tools)
            // An unprovable legacy writer outranks a foreign-label conflict:
            // the message names the old node and the safe next step.
            if let blocked = legacy.blocked {
                throw RemoteRouterError.migrationFailed(blocked)
            }
            if let conflict = legacy.conflict {
                throw RemoteRouterError.runtimeConflict(conflict)
            }
            if let existing = try healthyRuntime(tools: tools) {
                return existing
            }
            return try startRuntime(tools: tools)
        }
    }

    private func healthyRuntime(tools: RemoteRouterTools) throws -> RemoteRouterRuntime? {
        let plistData = try launchAgentStore.read(at: paths.guardPlistURL)
        let record = readRuntimeRecord()

        guard let plistData else {
            if try isLoaded() {
                throw RemoteRouterError.runtimeConflict(
                    "a lifecycle job is loaded but its private plist is missing"
                )
            }
            if record != nil { try? removeRuntimeRecord() }
            return nil
        }
        guard let existing = RemoteRouterGuardLaunchAgent.parse(plistData) else {
            throw RemoteRouterError.runtimeConflict("the private plist is not a property list")
        }
        let layoutProbe = RemoteRouterGuardLaunchAgent(
            appExecutable: appExecutable,
            guardArguments: []
        )
        guard layoutProbe.isOurLayout(existing, paths: paths) else {
            throw RemoteRouterError.runtimeConflict(
                "the private plist does not run this app's guard for this support directory"
            )
        }
        let expectedArguments = (existing["ProgramArguments"] as? [String]) ?? []
        let loaded = try loadedJob(label: RemoteRouterGuardLaunchAgent.label)

        guard let record else {
            guard loaded == nil else {
                // The plist is ours, but without the record that pins its owner
                // the loaded job cannot be proven to be this process's guard.
                // Do not boot it out and do not start beside it.
                throw RemoteRouterError.runtimeConflict(
                    "a lifecycle job is loaded but its private owner record is missing"
                )
            }
            try? removeRuntimeFilesIfOwned()
            return nil
        }

        guard let loaded else {
            // KeepAlive is false: the job exited. There is nothing to stop.
            try? removeRuntimeFilesIfOwned()
            return nil
        }
        guard loaded.matches(
            programArguments: expectedArguments,
            required: [
                "--state=" + paths.stateFile.path,
                "--socket=" + record.socketPath,
            ]
        ) else {
            throw RemoteRouterError.runtimeConflict(
                "the loaded lifecycle job does not match the private plist"
            )
        }

        let provider = try requireGuardProvider()
        let currentTail = try provider.guardArguments(
            daemon: tools.daemon,
            daemonArguments: record.daemonArguments,
            paths: paths
        )
        guard currentTail == record.guardArguments,
              record.socketPath == paths.socketURL(generation: record.generation).path,
              record.daemonArguments.contains("--socket=" + record.socketPath) else {
            // The owner that started this guard is not this process. A live
            // owner must be left alone; only a proven-dead one is replaced.
            switch provider.ownerLiveness(record.guardArguments) {
            case .alive:
                throw RemoteRouterError.runtimeConflict(
                    "another live app process owns the router"
                )
            case .unknown:
                throw RemoteRouterError.runtimeConflict(
                    "could not prove the previous router owner is gone"
                )
            case .dead:
                try retireOwnedGuard(tools: tools, record: record)
                return nil
            }
        }

        do {
            // An upgrade while the app was open must not leave an unaudited
            // daemon serving routes. Fail closed and stop it before reuse.
            try verifyVersion(tools: tools)
        } catch {
            let original = error
            try retireOwnedGuard(tools: tools, record: record)
            throw original
        }

        switch probeDaemon(socket: record.socketPath) {
        case .absent:
            // The label is loaded but nothing answers on the generation socket.
            try retireOwnedGuard(tools: tools, record: record)
            return nil
        case .unknown:
            throw RemoteRouterError.commandFailed(
                "The router daemon's state could not be determined; it was not replaced."
            )
        case .answering:
            break
        }

        do {
            try confirmSafePreferences(socketPath: record.socketPath)
        } catch {
            let original = error
            try retireOwnedGuard(tools: tools, record: record)
            throw original
        }
        return RemoteRouterRuntime(
            socketPath: record.socketPath,
            generation: record.generation,
            guardPlistPath: paths.guardPlistURL.path,
            configPath: paths.configURL.path
        )
    }

    private func startRuntime(tools: RemoteRouterTools) throws -> RemoteRouterRuntime {
        try verifyVersion(tools: tools)
        try writeConfig()
        let provider = try requireGuardProvider()

        let generation = String(
            UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)
        ).lowercased()
        let socketURL = paths.socketURL(generation: generation)
        try paths.validateSocketPath(socketURL)
        let daemonArguments = RemoteRouterLaunchAgent.daemonArguments(
            paths: paths,
            socketPath: socketURL.path,
            configPath: paths.configURL.path
        )
        let guardArguments = try provider.guardArguments(
            daemon: tools.daemon,
            daemonArguments: daemonArguments,
            paths: paths
        )
        guard guardArguments.contains("--remote-router-guard") else {
            throw RemoteRouterError.guardUnavailable(
                "the lifecycle helper returned no --remote-router-guard entry"
            )
        }
        if try isLoaded() {
            // A loaded job we cannot prove is ours must not be replaced under
            // it. `healthyRuntime` already handled the job this app owns.
            throw RemoteRouterError.runtimeConflict("a lifecycle job is already loaded")
        }

        let agent = RemoteRouterGuardLaunchAgent(
            appExecutable: appExecutable,
            guardArguments: guardArguments
        )
        let plistData = try agent.encoded()
        let record = RemoteRouterRuntimeRecord(
            version: 1,
            socketPath: socketURL.path,
            generation: generation,
            daemonArguments: daemonArguments,
            guardArguments: guardArguments,
            startedAt: Date()
        )

        do {
            try launchAgentStore.write(plistData, at: paths.guardPlistURL)
            try writeRuntimeRecord(record)
            try runLaunchctl(
                RemoteRouterCommands.bootstrapArguments(
                    uid: uid,
                    plistPath: paths.guardPlistURL.path
                )
            )
        } catch {
            let original = error
            try retireOwnedGuard(tools: tools, record: record)
            throw original
        }

        guard waitForDaemon(socketPath: socketURL.path) else {
            let failure = RemoteRouterError.commandFailed(
                "The managed router did not answer on its generation socket."
            )
            try retireOwnedGuard(tools: tools, record: record)
            throw failure
        }
        do {
            try confirmInitialPreferences(socketPath: socketURL.path)
        } catch {
            let original = error
            try retireOwnedGuard(tools: tools, record: record)
            throw original
        }
        return RemoteRouterRuntime(
            socketPath: socketURL.path,
            generation: generation,
            guardPlistPath: paths.guardPlistURL.path,
            configPath: paths.configURL.path
        )
    }

    /// A running daemon this app already verified may legitimately be
    /// advertising the routes it was asked to advertise. Only the safety flags
    /// are re-checked on reuse; the empty-list check is for a *fresh* start.
    private func confirmSafePreferences(socketPath: String) throws {
        guard let prefs = try preferences(socket: socketPath) else {
            throw RemoteRouterError.unsafePreferences(
                "The router did not report its preferences."
            )
        }
        guard prefs.unsafeReason == nil else {
            throw RemoteRouterError.unsafePreferences(
                prefs.unsafeReason ?? "The router has unsafe preferences."
            )
        }
    }

    /// The daemon must answer with the three safe preferences and an explicitly
    /// empty advertised list. A start that violates this is rejected outright;
    /// the caller boots the guard out. Repairing it here and returning success
    /// would hide the invariant violation.
    private func confirmInitialPreferences(socketPath: String) throws {
        guard let prefs = try preferences(socket: socketPath) else {
            throw RemoteRouterError.unsafePreferences(
                "The router did not report its initial preferences."
            )
        }
        guard prefs.unsafeReason == nil, prefs.advertiseRoutes.isEmpty else {
            throw RemoteRouterError.unsafePreferences(
                prefs.unsafeReason
                    ?? "The router started with a non-empty advertised list."
            )
        }
    }

    private func waitForDaemon(socketPath: String) -> Bool {
        for _ in 0..<20 {
            switch probeDaemon(socket: socketPath) {
            case .answering:
                return true
            case .absent:
                Thread.sleep(forTimeInterval: 0.1)
            case .unknown:
                // A launch failure or timeout is not absence.
                return false
            }
        }
        return false
    }

    private func retireOwnedGuard(
        tools: RemoteRouterTools,
        record: RemoteRouterRuntimeRecord?
    ) throws {
        if let record { _ = try? _withdrawRoutes(socket: record.socketPath) }
        if let job = try loadedJob(label: RemoteRouterGuardLaunchAgent.label) {
            guard let data = try launchAgentStore.read(at: paths.guardPlistURL),
                  let plist = RemoteRouterGuardLaunchAgent.parse(data) else {
                throw RemoteRouterError.runtimeConflict(
                    "a lifecycle job is loaded but its private plist is missing"
                )
            }
            let expected = (plist["ProgramArguments"] as? [String]) ?? []
            let required = ["--state=" + paths.stateFile.path]
                + (record.map { ["--socket=" + $0.socketPath] } ?? [])
            guard job.matches(programArguments: expected, required: required) else {
                throw RemoteRouterError.runtimeConflict(
                    "the loaded lifecycle job does not match the private plist"
                )
            }
            guard let pid = job.pid else {
                guard job.state == "not running" else {
                    throw RemoteRouterError.commandFailed(
                        "The lifecycle job is loaded without a PID; its process-group exit cannot be proven."
                    )
                }
                // A job launchd reports as not running has no live process to
                // fence. Booting out our own verified label is safe and keeps a
                // dead job from blocking the next start.
                let result = try runner.run(
                    executable: RemoteRouterCommands.launchctl,
                    arguments: RemoteRouterCommands.bootoutArguments(
                        uid: uid,
                        label: RemoteRouterGuardLaunchAgent.label
                    ),
                    timeout: timeout
                )
                guard result.succeeded || result.status == 3 else {
                    let message = result.stderr.split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .first { !$0.isEmpty } ?? "exit status \(result.status)"
                    throw RemoteRouterError.commandFailed(
                        "Stopping the lifecycle guard failed: \(message)"
                    )
                }
                guard try waitUntilUnloaded() else {
                    throw RemoteRouterError.commandFailed(
                        "The lifecycle guard is still loaded after bootout."
                    )
                }
                try removeRuntimeFilesIfOwned()
                return
            }

            // Persist the fence *before* the destructive step: after bootout
            // `launchctl` may no longer know the label, so this record is the
            // only surviving proof of which group must be gone.
            try writeGuardRetirement(
                RemoteRouterGuardRetirement(
                    stage: .pending,
                    pid: pid,
                    socketPath: record?.socketPath,
                    updatedAt: Date()
                )
            )

            let result = try runner.run(
                executable: RemoteRouterCommands.launchctl,
                arguments: RemoteRouterCommands.bootoutArguments(
                    uid: uid,
                    label: RemoteRouterGuardLaunchAgent.label
                ),
                timeout: timeout
            )
            guard result.succeeded || result.status == 3 else {
                let message = result.stderr.split(whereSeparator: \.isNewline)
                    .map { $0.trimmingCharacters(in: .whitespaces) }
                    .first { !$0.isEmpty } ?? "exit status \(result.status)"
                throw RemoteRouterError.commandFailed(
                    "Stopping the lifecycle guard failed: \(message)"
                )
            }
            guard try waitUntilUnloaded() else {
                throw RemoteRouterError.commandFailed(
                    "The lifecycle guard is still loaded after bootout."
                )
            }
            guard waitForProcessGroupAbsent(pid) else {
                // Keep the pending record: the next launch re-checks this group
                // instead of starting a second state writer.
                throw RemoteRouterError.commandFailed(
                    "The lifecycle guard's process group still exists after bootout."
                )
            }
            if let socket = record?.socketPath {
                switch probeDaemon(socket: socket) {
                case .absent:
                    break
                case .answering:
                    throw RemoteRouterError.commandFailed(
                        "The router daemon is still answering after the guard was unloaded."
                    )
                case .unknown:
                    throw RemoteRouterError.commandFailed(
                        "The router daemon's exit could not be proven after the guard was unloaded."
                    )
                }
            }
            try finishGuardRetirement()
        }
        try removeRuntimeFilesIfOwned()
    }

    /// Settle a retirement left pending by an earlier launch.
    ///
    /// It is checked before any start, and it is decisive even when `launchctl`
    /// no longer reports the label: a missing label is not proof that the old
    /// process group exited.
    private func settlePendingGuardRetirement() throws {
        guard let retirement = readGuardRetirement(),
              retirement.stage == .pending else { return }
        guard let pid = retirement.pid else {
            throw RemoteRouterError.commandFailed(
                "A previous lifecycle retirement has no recorded PID; a second state writer cannot be ruled out."
            )
        }
        guard waitForProcessGroupAbsent(pid) else {
            throw RemoteRouterError.commandFailed(
                "The previous lifecycle guard's process group still exists; no replacement was started."
            )
        }
        if let socket = retirement.socketPath {
            switch probeDaemon(socket: socket) {
            case .absent:
                break
            case .answering, .unknown:
                throw RemoteRouterError.commandFailed(
                    "The previous router daemon's exit could not be proven; no replacement was started."
                )
            }
        }
        try finishGuardRetirement()
        try removeRuntimeFilesIfOwned()
    }

    private func finishGuardRetirement() throws {
        var retirement = readGuardRetirement()
        retirement?.stage = .done
        retirement?.updatedAt = Date()
        guard let retirement else { return }
        try writeGuardRetirement(retirement)
    }

    private func readGuardRetirement() -> RemoteRouterGuardRetirement? {
        guard let data = try? Data(contentsOf: paths.guardRetirementURL) else { return nil }
        return try? JSONDecoder().decode(RemoteRouterGuardRetirement.self, from: data)
    }

    private func writeGuardRetirement(_ retirement: RemoteRouterGuardRetirement) throws {
        do {
            try JSONEncoder().encode(retirement)
                .write(to: paths.guardRetirementURL, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: paths.guardRetirementURL.path
            )
        } catch {
            throw RemoteRouterError.commandFailed(
                "Could not write the lifecycle retirement fence: \(error.localizedDescription)"
            )
        }
    }

    // MARK: Stop

    /// Off, quit or reset: stop the guard and its daemon, confirm the job is
    /// down, and remove only this app's private guard files. The identity in the
    /// state file is kept, so turning the feature back on needs no new sign-in.
    public func stop(expectedSocket: String? = nil) throws {
        let resolvedTools = try? requireTools()
        try prepare()
        try withRuntimeLock {
            let current = currentSocket()
            if let expectedSocket, current != expectedSocket {
                throw RemoteRouterError.runtimeConflict(
                    "the router was replaced while stopping; the replacement was left alone"
                )
            }
            let plistData = try launchAgentStore.read(at: paths.guardPlistURL)
            var isOurs = false
            var expected: [String] = []
            if let plistData {
                guard let existing = RemoteRouterGuardLaunchAgent.parse(plistData) else {
                    throw RemoteRouterError.runtimeConflict(
                        "the private plist is not a property list"
                    )
                }
                let layoutProbe = RemoteRouterGuardLaunchAgent(
                    appExecutable: appExecutable,
                    guardArguments: []
                )
                guard layoutProbe.isOurLayout(existing, paths: paths) else {
                    throw RemoteRouterError.runtimeConflict(
                        "the private plist is not the one this app manages"
                    )
                }
                isOurs = true
                expected = (existing["ProgramArguments"] as? [String]) ?? []
            }

            let socket = currentSocket()
            if let job = try loadedJob(label: RemoteRouterGuardLaunchAgent.label) {
                guard isOurs else {
                    throw RemoteRouterError.runtimeConflict(
                        "a lifecycle job is loaded but its private plist is missing"
                    )
                }
                let required = ["--state=" + paths.stateFile.path]
                    + (socket.map { ["--socket=" + $0] } ?? [])
                guard job.matches(programArguments: expected, required: required) else {
                    throw RemoteRouterError.runtimeConflict(
                        "the loaded lifecycle job does not match the private plist"
                    )
                }
                guard let pid = job.pid else {
                    guard job.state == "not running" else {
                        throw RemoteRouterError.commandFailed(
                            "The lifecycle job is loaded without a PID; its process-group exit cannot be proven."
                        )
                    }
                    // Nothing is running, so there is no group to fence; unload
                    // our own verified label so it cannot block a later start.
                    if let socket, resolvedTools != nil {
                        _ = try? _withdrawRoutes(socket: socket)
                    }
                    let result = try runner.run(
                        executable: RemoteRouterCommands.launchctl,
                        arguments: RemoteRouterCommands.bootoutArguments(
                            uid: uid,
                            label: RemoteRouterGuardLaunchAgent.label
                        ),
                        timeout: timeout
                    )
                    guard result.succeeded || result.status == 3 else {
                        let message = result.stderr.split(whereSeparator: \.isNewline)
                            .map { $0.trimmingCharacters(in: .whitespaces) }
                            .first { !$0.isEmpty } ?? "exit status \(result.status)"
                        throw RemoteRouterError.commandFailed("Stopping the router failed: \(message)")
                    }
                    guard try waitUntilUnloaded() else {
                        throw RemoteRouterError.commandFailed(
                            "The lifecycle guard is still loaded after bootout."
                        )
                    }
                    if isOurs { try removeRuntimeFilesIfOwned() }
                    return
                }
                if let socket, resolvedTools != nil {
                    _ = try? _withdrawRoutes(socket: socket)
                }
                // Persist the fence before the destructive step: a crash after
                // the bootout must not let the next launch start a second writer.
                try writeGuardRetirement(
                    RemoteRouterGuardRetirement(
                        stage: .pending,
                        pid: pid,
                        socketPath: socket,
                        updatedAt: Date()
                    )
                )
                let result = try runner.run(
                    executable: RemoteRouterCommands.launchctl,
                    arguments: RemoteRouterCommands.bootoutArguments(
                        uid: uid,
                        label: RemoteRouterGuardLaunchAgent.label
                    ),
                    timeout: timeout
                )
                guard result.succeeded || result.status == 3 else {
                    let message = result.stderr.split(whereSeparator: \.isNewline)
                        .map { $0.trimmingCharacters(in: .whitespaces) }
                        .first { !$0.isEmpty } ?? "exit status \(result.status)"
                    throw RemoteRouterError.commandFailed("Stopping the router failed: \(message)")
                }
                guard try waitUntilUnloaded() else {
                    throw RemoteRouterError.commandFailed(
                        "The lifecycle guard is still loaded after bootout."
                    )
                }
                guard waitForProcessGroupAbsent(pid) else {
                    throw RemoteRouterError.commandFailed(
                        "The lifecycle guard's process group still exists after bootout."
                    )
                }
                if let socket, resolvedTools != nil {
                    switch probeDaemon(socket: socket) {
                    case .absent:
                        break
                    case .answering:
                        throw RemoteRouterError.commandFailed(
                            "The router daemon is still answering after the guard was unloaded."
                        )
                    case .unknown:
                        throw RemoteRouterError.commandFailed(
                            "The router daemon's exit could not be proven after the guard was unloaded."
                        )
                    }
                }
                try finishGuardRetirement()
            }
            if isOurs { try removeRuntimeFilesIfOwned() }
        }
    }

    public func isLoaded() throws -> Bool {
        try loadedJob(label: RemoteRouterGuardLaunchAgent.label) != nil
    }

    /// `launchctl print` exits 113 when the job does not exist. Any other
    /// non-zero status (permission, invalid domain, launch failure) is not
    /// absence and blocks. Bootout's "not loaded" answer is 3 and is handled
    /// separately at each bootout site.
    private func loadedJob(label: String) throws -> RemoteRouterLoadedJob? {
        let result = try runner.run(
            executable: RemoteRouterCommands.launchctl,
            arguments: RemoteRouterCommands.printArguments(uid: uid, label: label),
            timeout: timeout
        )
        if result.succeeded {
            return RemoteRouterLoadedJob.parse(result.stdout)
                ?? RemoteRouterLoadedJob(
                    path: nil,
                    program: nil,
                    arguments: [],
                    raw: result.stdout
                )
        }
        if result.status == 113 { return nil }
        let message = result.stderr.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty } ?? "exit status \(result.status)"
        throw RemoteRouterError.commandFailed(
            "Could not determine whether the launch job \(label) is loaded: \(message)"
        )
    }

    private func isLegacyLoaded() throws -> Bool {
        try loadedJob(label: RemoteRouterLaunchAgent.label) != nil
    }

    private func waitUntilMissing(label: String) throws -> Bool {
        for _ in 0..<20 {
            if try loadedJob(label: label) == nil { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    private func waitUntilUnloaded() throws -> Bool {
        try waitUntilMissing(label: RemoteRouterGuardLaunchAgent.label)
    }

    private enum DaemonProbe: Equatable {
        case answering
        case absent
        case unknown
    }

    private func probeDaemon(socket: String) -> DaemonProbe {
        do {
            _ = try status(socket: socket)
            return .answering
        } catch let error as RemoteRouterError {
            if case .notRunning = error { return .absent }
            return .unknown
        } catch {
            return .unknown
        }
    }

    /// A launchd job that is its own process-group leader can be proven absent
    /// only when the whole group is gone. An unresponsive socket is not proof:
    /// the daemon could still hold the state file and write to it.
    private func processGroupAbsent(_ pid: Int32) -> Bool {
        guard pid > 1 else { return true }
        if let processProbe { return !processProbe(pid, true) }
        errno = 0
        if kill(-pid, 0) == 0 { return false }
        return errno == ESRCH
    }

    private func processAbsent(_ pid: Int32) -> Bool {
        guard pid > 1 else { return true }
        if let processProbe { return !processProbe(pid, false) }
        errno = 0
        if kill(pid, 0) == 0 { return false }
        return errno == ESRCH
    }

    private func waitForProcessGroupAbsent(_ pid: Int32) -> Bool {
        for _ in 0..<20 {
            if processGroupAbsent(pid) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    private func waitForProcessAbsent(_ pid: Int32) -> Bool {
        for _ in 0..<20 {
            if processAbsent(pid) { return true }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return false
    }

    // MARK: Commands

    public func status(socket: String? = nil) throws -> RemoteRouterStatus {
        let tools = try requireTools()
        let invocation = try RemoteRouterCommands.status(
            executable: tools.cli,
            socket: try resolveSocket(socket),
            timeout: timeout
        )
        let result = try invocation.run(using: runner)
        guard result.succeeded else {
            throw RemoteRouterError.notRunning
        }
        return try RemoteRouterStatus.parse(result.stdout)
    }

    public func preferences(socket: String? = nil) throws -> RemoteRouterPreferences? {
        let tools = try requireTools()
        let invocation = try RemoteRouterCommands.preferences(
            executable: tools.cli,
            socket: try resolveSocket(socket),
            timeout: timeout
        )
        let result = try invocation.run(using: runner)
        guard result.succeeded else { return nil }
        return RemoteRouterPreferences.parse(result.stdout)
    }

    /// First use, or a new sign-in. Only `up` can produce an AuthURL, and the
    /// answer is deliberately not returned: it contains the URL, which must not
    /// travel any further than the controller's private sign-in slot.
    public func startSignIn(socket: String? = nil) throws {
        try withRuntimeLock {
            try _startSignIn(socket: socket)
        }
    }

    private func _startSignIn(socket: String?) throws {
        let tools = try requireTools()
        let invocation = try RemoteRouterInvocation(
            executable: tools.cli,
            socket: try resolveSocket(socket),
            subcommand: RemoteRouterCommands.upArguments,
            timeout: 15
        )
        do {
            _ = try invocation.run(using: runner)
        } catch let error as RemoteRouterCommandError {
            if case .timedOut = error { return }
            throw RemoteRouterError.commandFailed("Sign-in could not start.")
        } catch let error as RemoteRouterError {
            if case .timedOut = error { return }
            throw RemoteRouterError.commandFailed("Sign-in could not start.")
        } catch {
            throw RemoteRouterError.commandFailed("Sign-in could not start.")
        }
    }

    /// Replaces the whole advertised list. Empty withdraws everything.
    ///
    /// The list is re-validated here even though the planner built it. The
    /// confirmation read uses the same socket as the command, so a replacement
    /// run's daemon is never asked to confirm the old run's command.
    public func setRoutes(
        _ cidrs: [String],
        requiringSafePreferences: Bool = true,
        socket: String? = nil
    ) throws {
        // A route change is a writer. It must not overlap a lifecycle start or
        // stop, which would let an old generation's set reach a replacement.
        try withRuntimeLock {
            try _setRoutes(
                cidrs,
                requiringSafePreferences: requiringSafePreferences,
                socket: socket
            )
        }
    }

    private func _setRoutes(
        _ cidrs: [String],
        requiringSafePreferences: Bool,
        socket: String?
    ) throws {
        let tools = try requireTools()
        let socket = try resolveSocket(socket)
        try assertArgumentSafe(cidrs)
        let invocation = try RemoteRouterInvocation(
            executable: tools.cli,
            socket: socket,
            subcommand: RemoteRouterCommands.setArguments(routes: cidrs),
            timeout: timeout
        )
        let result = try invocation.run(using: runner)
        guard result.succeeded else {
            let message = result.stderr.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? "exit status \(result.status)"
            throw RemoteRouterError.commandFailed("Could not update the advertised routes: \(message)")
        }
        guard let preferences = try preferences(socket: socket) else {
            // A withdrawal is only "confirmed" when the daemon says the list is
            // empty. An unreadable answer leaves the durable marker set.
            throw RemoteRouterError.unsafePreferences(
                "The router did not confirm its advertised routes, so the withdrawal is unconfirmed."
            )
        }
        if requiringSafePreferences, let reason = preferences.unsafeReason {
            throw RemoteRouterError.unsafePreferences(reason)
        }
        let confirmed = RemoteRouterCIDR.normalizedSet(preferences.advertiseRoutes)
        let requested = RemoteRouterCIDR.normalizedSet(cidrs)
        guard confirmed == requested else {
            throw RemoteRouterError.unsafePreferences(
                "The router is advertising a different set of routes than requested."
            )
        }
    }

    public func withdrawRoutes(socket: String? = nil) throws {
        try withRuntimeLock {
            try _withdrawRoutes(socket: socket)
        }
    }

    private func _withdrawRoutes(socket: String?) throws {
        try _setRoutes([], requiringSafePreferences: false, socket: socket)
    }

    /// Logout is idempotent: a second call exits non-zero with "not logged in".
    public func logout(socket: String? = nil) throws {
        try withRuntimeLock {
            try _logout(socket: socket)
        }
    }

    private func _logout(socket: String?) throws {
        let tools = try requireTools()
        let invocation = try RemoteRouterInvocation(
            executable: tools.cli,
            socket: try resolveSocket(socket),
            subcommand: RemoteRouterCommands.logoutArguments(),
            timeout: timeout
        )
        let result = try invocation.run(using: runner)
        guard result.succeeded else {
            throw RemoteRouterError.commandFailed("The router could not be signed out.")
        }
    }

    /// Removing the router deletes only the directory this feature created —
    /// after verifying it is still a real directory owned by this account.
    ///
    /// It never deletes evidence of a legacy writer the app cannot account for:
    /// a verified old autoload plist, a pending retrieval record, an unreadable
    /// record, or a completion record without a proven process exit all keep the
    /// directory intact and reuse the actionable migration block.
    public func removeState() throws {
        if let block = legacyEvidenceBlockingDeletion() {
            throw RemoteRouterError.migrationFailed(block)
        }
        let path = paths.supportDirectory.path
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path) else { return }
        try RemoteRouterDirectory.verify(attributes, path: path, uid: uid)
        try FileManager.default.removeItem(atPath: path)
    }

    /// The evidence that makes a full removal unsafe, or nil when there is none.
    /// Read-only: this never moves, signals or deletes anything.
    private func legacyEvidenceBlockingDeletion() -> String? {
        let receiptFile = FileManager.default.fileExists(atPath: paths.receiptURL.path)
        if receiptFile, let receipt = readReceipt() {
            switch receipt.stage {
            case .pending:
                return blockedLegacyOutcome(
                    "a previous retirement attempt is still unfinished"
                ).blocked
            case .done:
                guard verifiedBootoutPID(receipt) != nil else {
                    return blockedLegacyOutcome(
                        "its completion record has no proven process exit"
                    ).blocked
                }
            }
        } else if receiptFile {
            return blockedLegacyOutcome("its retirement record is unreadable").blocked
        }

        if let data = try? launchAgentStore.read(at: paths.legacyPlistURL),
           let existing = RemoteRouterLaunchAgent.parse(data),
           RemoteRouterLaunchAgent.isOurLayoutAtOurPaths(existing, paths: paths) {
            return blockedLegacyOutcome(
                "the old launch agent is still installed"
            ).blocked
        }
        return nil
    }

    public func currentSocket() -> String? {
        readRuntimeRecord()?.socketPath
    }

    private func resolveSocket(_ explicit: String?) throws -> String {
        if let explicit { return explicit }
        if let record = readRuntimeRecord() { return record.socketPath }
        throw RemoteRouterError.notRunning
    }

    // MARK: Version, config and private record

    private func verifyVersion(tools: RemoteRouterTools) throws {
        let text: String
        if let versionOverride {
            text = versionOverride
        } else {
            let result: RemoteRouterCommandResult
            do {
                result = try runner.run(
                    executable: tools.daemon,
                    arguments: RemoteRouterCommands.versionArguments(),
                    timeout: timeout
                )
            } catch {
                throw RemoteRouterError.unsupportedVersion(
                    "Remote Access could not read the Tailscale version. It supports only "
                        + "\(RemoteRouterVersion.supportedList). Use a matching Homebrew "
                        + "tailscaled and tailscale pair from one supported release "
                        + "(see README, Remote Access), then return to Devices \u{25B8} Sync Now."
                )
            }
            guard result.succeeded else {
                throw RemoteRouterError.unsupportedVersion(
                    "The Tailscale daemon did not answer its version query. Remote Access supports only "
                        + "\(RemoteRouterVersion.supportedList). Run `tailscaled --version` in Terminal "
                        + "to see what is installed; the app never installs or upgrades it."
                )
            }
            text = result.stdout.isEmpty ? result.stderr : result.stdout
        }
        guard let parsed = RemoteRouterVersion.parse(text), parsed.isSupported else {
            throw RemoteRouterError.unsupportedVersion(
                "Remote Access supports only Tailscale \(RemoteRouterVersion.supportedList), "
                    + "and the audited lifecycle requires an exact release build. "
                    + "This Mac has: \(RemoteRouterVersion.observed(text)). "
                    + "Use a matching Homebrew tailscaled and tailscale pair from one "
                    + "supported release (see README, Remote Access), then return to "
                    + "Devices \u{25B8} Sync Now."
            )
        }
    }

    private func writeConfig() throws {
        try RemoteRouterDirectory.prepare(paths.supportDirectory, uid: uid)
        do {
            try RemoteRouterDaemonConfig().encoded().write(to: paths.configURL, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: paths.configURL.path
            )
        } catch {
            throw RemoteRouterError.commandFailed(
                "Could not write the router configuration: \(error.localizedDescription)"
            )
        }
    }

    private func readRuntimeRecord() -> RemoteRouterRuntimeRecord? {
        guard let data = try? Data(contentsOf: paths.runtimeRecordURL) else { return nil }
        return try? JSONDecoder().decode(RemoteRouterRuntimeRecord.self, from: data)
    }

    private func writeRuntimeRecord(_ record: RemoteRouterRuntimeRecord) throws {
        do {
            let data = try JSONEncoder().encode(record)
            try data.write(to: paths.runtimeRecordURL, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: paths.runtimeRecordURL.path
            )
        } catch {
            throw RemoteRouterError.commandFailed(
                "Could not write the router runtime record: \(error.localizedDescription)"
            )
        }
    }

    private func removeRuntimeRecord() throws {
        if FileManager.default.fileExists(atPath: paths.runtimeRecordURL.path) {
            try FileManager.default.removeItem(at: paths.runtimeRecordURL)
        }
    }

    private func removeRuntimeFilesIfOwned() throws {
        if let data = try launchAgentStore.read(at: paths.guardPlistURL) {
            guard let existing = RemoteRouterGuardLaunchAgent.parse(data) else {
                throw RemoteRouterError.runtimeConflict("the private plist is not a property list")
            }
            let layoutProbe = RemoteRouterGuardLaunchAgent(
                appExecutable: appExecutable,
                guardArguments: []
            )
            guard layoutProbe.isOurLayout(existing, paths: paths) else {
                throw RemoteRouterError.runtimeConflict(
                    "the private plist is not the one this app manages"
                )
            }
            try launchAgentStore.remove(at: paths.guardPlistURL)
        }
        try removeRuntimeRecord()
    }

    // MARK: Legacy migration

    /// Retire the old autoload agent even when the feature is off.
    ///
    /// The plist is verified against the exact known old layout before anything
    /// is stopped or moved. A plist that is not ours, or a loaded label without
    /// a plist, is left untouched and reported as a conflict. A failed bootout
    /// leaves a receipt so the next launch can retry; the old agent is never
    /// reinstalled.
    @discardableResult
    public func migrateLegacy() throws -> RemoteRouterLegacyOutcome {
        let resolvedTools = try? requireTools()
        let hasPlist = (try? launchAgentStore.read(at: paths.legacyPlistURL)) != nil
        // A receipt file that cannot be decoded is still evidence: do not let a
        // corrupt record make a known legacy state look like a fresh install.
        let hasReceiptFile = FileManager.default.fileExists(atPath: paths.receiptURL.path)
        if !hasPlist && !hasReceiptFile {
            // Even when the feature is off, a loaded legacy label is evidence.
            // Do not create the support tree and do not touch the job; report
            // it. A withdrawal needs a socket proven to be this app's own.
            guard try loadedJob(label: RemoteRouterLaunchAgent.label) != nil else {
                return RemoteRouterLegacyOutcome()
            }
            var outcome = RemoteRouterLegacyOutcome()
            let proven = legacySocketIsOurs()
            if proven, let tools = resolvedTools {
                outcome.withdrew = (try? withdrawLegacy(tools: tools)) ?? false
                outcome.confirmedWithdrawal = confirmedLegacyWithdrawal()
            }
            outcome.conflict = proven
                ? "a legacy job is loaded but its plist is missing"
                : "a legacy job is loaded but its plist is missing and its socket is not provably ours"
            return outcome
        }
        try prepare()
        return try withRuntimeLock {
            try _migrateLegacy(tools: resolvedTools)
        }
    }

    /// Known legacy artifact, no proof that its old dedicated process stopped.
    /// Nothing is signalled or deleted; the receipt and the plist copy stay.
    private func blockedLegacyOutcome(_ evidence: String) -> RemoteRouterLegacyOutcome {
        let message = "The TurtleDiver Remote Access node left a legacy launch agent and "
            + "this app cannot prove its old dedicated process has stopped (\(evidence)). "
            + "No replacement router was started. Keep Remote Access off and contact "
            + "support to verify only the old dedicated router. Keep the files. "
            + "Your main Tailscale app, VNC and the rest of the tailnet are not affected."
        return RemoteRouterLegacyOutcome(conflict: message, blocked: message)
    }

    private func legacySocketIsOurs() -> Bool {
        if let legacySocketOwned {
            return legacySocketOwned(paths.socketPath, uid)
        }
        var info = stat()
        guard lstat(paths.socketPath, &info) == 0 else { return false }
        guard (info.st_mode & S_IFMT) == S_IFSOCK, info.st_uid == uid else { return false }
        return true
    }

    /// A PID is proof only when it names a real process. Absent, 0 and 1 are
    /// sentinels (kernproc/launchd), and negative values are nonsense; none of
    /// them can stand in for "the old writer exited".
    private func validProcessID(_ pid: Int32?) -> Int32? {
        guard let pid, pid > 1 else { return nil }
        return pid
    }

    /// The only PID a receipt may be trusted on: a recorded bootout *and* a
    /// real process identity captured for it.
    private func verifiedBootoutPID(_ receipt: RemoteRouterLegacyReceipt) -> Int32? {
        guard receipt.bootoutAttempted else { return nil }
        return validProcessID(receipt.pid)
    }

    private func _migrateLegacy(tools: RemoteRouterTools?) throws -> RemoteRouterLegacyOutcome {
        var outcome = RemoteRouterLegacyOutcome()
        let legacyURL = paths.legacyPlistURL

        // A receipt file that cannot be decoded is still evidence: it must not
        // be treated as "nothing to migrate", and it is never deleted.
        if FileManager.default.fileExists(atPath: paths.receiptURL.path),
           readReceipt() == nil {
            return blockedLegacyOutcome("its retirement record is unreadable")
        }

        // An old completion record without a proven process exit is not a
        // licence to proceed on a later launch either.
        if let receipt = readReceipt(),
           receipt.stage == .done,
           verifiedBootoutPID(receipt) == nil {
            return blockedLegacyOutcome(
                "its completion record has no proven process exit"
            )
        }

        // A pending receipt is the only authority to finish a retirement whose
        // autoload file may already be gone. It is validated against the plist
        // it was written for; an unvalidated receipt never authorises a signal.
        if var receipt = readReceipt(), receipt.stage == .pending {
            let diskData = try launchAgentStore.read(at: legacyURL)
            if let diskData, diskData != receipt.plistData {
                throw RemoteRouterError.runtimeConflict(
                    "the legacy plist changed since it was verified; refusing to touch the loaded job"
                )
            }
            if diskData != nil {
                guard let movedTo = receipt.movedTo else {
                    throw RemoteRouterError.migrationFailed(
                        "the retirement receipt has no destination; it cannot be retried safely"
                    )
                }
                try launchAgentStore.move(
                    from: legacyURL,
                    to: URL(fileURLWithPath: movedTo)
                )
            }

            if let loaded = try loadedJob(label: RemoteRouterLaunchAgent.label) {
                guard let trusted = receipt.plistData.flatMap({ RemoteRouterLaunchAgent.parse($0) }),
                      let expected = trusted["ProgramArguments"] as? [String],
                      loaded.matches(
                          programArguments: expected,
                          required: [
                              "--state=" + paths.stateFile.path,
                              "--socket=" + paths.socketPath,
                          ]
                      ) else {
                    throw RemoteRouterError.runtimeConflict(
                        "the loaded legacy job does not match the verified receipt"
                    )
                }
                // No PID is not death: a job launchd reports without one (even
                // `state = not running`) cannot exclude a detached writer. Block
                // before any withdrawal or bootout.
                guard let pid = validProcessID(loaded.pid) else {
                    return blockedLegacyOutcome(
                        "launchd reports the old job without a process identity"
                    )
                }
                guard let tools else {
                    return blockedLegacyOutcome(
                        "the Tailscale CLI is unavailable, so the old process identity cannot be checked"
                    )
                }
                outcome.withdrew = (try? withdrawLegacy(tools: tools)) ?? false
                outcome.confirmedWithdrawal = confirmedLegacyWithdrawal()
                // Persist the identity and the fact of the bootout before the
                // destructive step, so a retry that finds the label missing can
                // still fence exactly this process.
                _ = try captureLegacyPID(before: &receipt, loaded: loaded, pid: pid)
                try bootoutLegacyAndConfirm(tools: tools)
                try confirmLegacyWriterGone(pid: pid)
            } else if let pid = verifiedBootoutPID(receipt) {
                // A recorded bootout *and* the PID captured for it. Only that
                // process's death proves the writer is gone; the socket may
                // disprove safety, but never establishes it.
                try confirmLegacyWriterGone(pid: pid)
                try confirmLegacySocketGone()
            } else {
                // A known artifact with no recorded bootout/process identity. Fail
                // closed and keep the receipt and the plist copy untouched.
                return blockedLegacyOutcome(
                    validProcessID(receipt.pid) == nil
                        ? "a previous retirement attempt has no recorded process identity"
                        : "a recorded process identity exists but no bootout was recorded for it"
                )
            }

            var done = receipt
            done.stage = .done
            done.updatedAt = Date()
            try writeReceipt(done)
            outcome.retired = true
            return outcome
        }

        guard let data = try launchAgentStore.read(at: legacyURL) else {
            if try loadedJob(label: RemoteRouterLaunchAgent.label) != nil {
                // No file proves what the loaded label runs. Withdraw on the
                // old socket only when it is independently proven to be this
                // app's own, never bootout an unknown job.
                let proven = legacySocketIsOurs()
                if proven, let tools {
                    outcome.withdrew = (try? withdrawLegacy(tools: tools)) ?? false
                    outcome.confirmedWithdrawal = confirmedLegacyWithdrawal()
                }
                outcome.conflict = proven
                    ? "a legacy job is loaded but its plist is missing"
                    : "a legacy job is loaded but its plist is missing and its socket is not provably ours"
            }
            return outcome
        }

        guard let existing = RemoteRouterLaunchAgent.parse(data),
              RemoteRouterLaunchAgent.isOurLayoutAtOurPaths(existing, paths: paths),
              let expected = existing["ProgramArguments"] as? [String] else {
            outcome.conflict = "the legacy plist is not the one this app writes"
            return outcome
        }

        // Retire the autoload file *before* stopping the job: a crash after the
        // job stops can never reinstall it at login. The receipt is written
        // first, with the PID captured before anything destructive, so a crash
        // between the two writes is retryable and still fenceable.
        let moved = paths.supportDirectory.appendingPathComponent(
            "retired-legacy-\(UUID().uuidString.prefix(8).lowercased()).plist"
        )
        let loaded = try loadedJob(label: RemoteRouterLaunchAgent.label)
        if let loaded {
            guard loaded.matches(
                programArguments: expected,
                required: [
                    "--state=" + paths.stateFile.path,
                    "--socket=" + paths.socketPath,
                ]
            ) else {
                throw RemoteRouterError.runtimeConflict(
                    "the loaded legacy job does not match the verified plist; it was left untouched"
                )
            }
        }

        // Record the evidence before moving anything: the plist copy and the
        // receipt are what a later launch needs to keep this decision.
        var pending = RemoteRouterLegacyReceipt(
            stage: .pending,
            plistData: data,
            movedTo: moved.path,
            withdrawalAttempted: false,
            updatedAt: Date(),
            pid: loaded?.pid,
            bootoutAttempted: false
        )
        try writeReceipt(pending)
        do {
            try launchAgentStore.move(from: legacyURL, to: moved)
        } catch {
            throw RemoteRouterError.migrationFailed(
                "could not retire the old autoload plist: \(error.localizedDescription)"
            )
        }

        if let loaded, let pid = validProcessID(loaded.pid) {
            guard let tools else {
                return blockedLegacyOutcome(
                    "the Tailscale CLI is unavailable, so the old process identity cannot be checked"
                )
            }
            outcome.withdrew = (try? withdrawLegacy(tools: tools)) ?? false
            outcome.confirmedWithdrawal = confirmedLegacyWithdrawal()
            let captured = try captureLegacyPID(before: &pending, loaded: loaded, pid: pid)
            try bootoutLegacyAndConfirm(tools: tools)
            try confirmLegacyWriterGone(pid: captured)
        } else {
            // No process identity: the job is absent, or launchd reports it with
            // no PID (even `state = not running`, which cannot exclude a
            // detached writer). Fail closed before any withdrawal or bootout;
            // the receipt and the moved plist stay as evidence.
            return blockedLegacyOutcome(
                loaded == nil
                    ? "no launchd job was reported for the old label"
                    : "launchd reports the old job without a process identity"
            )
        }

        var done = pending
        done.stage = .done
        done.withdrawalAttempted = outcome.withdrew
        done.updatedAt = Date()
        try writeReceipt(done)
        outcome.retired = true
        return outcome
    }

    /// Records the launchd PID in the receipt *before* the bootout, and refuses
    /// to boot out a job whose group cannot be fenced afterwards.
    private func captureLegacyPID(
        before receipt: inout RemoteRouterLegacyReceipt,
        loaded: RemoteRouterLoadedJob,
        pid: Int32
    ) throws -> Int32 {
        guard let pid = validProcessID(pid), loaded.pid == pid else {
            throw RemoteRouterError.migrationFailed(
                "the legacy job's PID changed between verification and bootout"
            )
        }
        receipt.pid = pid
        receipt.bootoutAttempted = true
        receipt.updatedAt = Date()
        try writeReceipt(receipt)
        return pid
    }

    /// The fence that must pass before any replacement may write the same state
    /// file. A missing label is not evidence; only the captured PID is.
    private func confirmLegacyWriterGone(pid: Int32) throws {
        guard waitForProcessAbsent(pid) else {
            throw RemoteRouterError.migrationFailed(
                "the old router process still exists after its job was unloaded; no replacement was started"
            )
        }
    }

    /// A daemon that still answers on the legacy socket, or whose state cannot
    /// be determined, blocks the replacement. Only a socket that is provably
    /// silent on our own path lets the retirement finish; a silent orphan that
    /// still holds the state file is a known, unfixable-by-probe limit.
    private func confirmLegacySocketGone() throws {
        switch probeDaemon(socket: paths.socketPath) {
        case .absent:
            return
        case .answering:
            throw RemoteRouterError.migrationFailed(
                "the old router daemon still answers; its state writer may still be alive"
            )
        case .unknown:
            throw RemoteRouterError.migrationFailed(
                "the old router daemon's state could not be determined; no replacement was started"
            )
        }
    }

    private func withdrawLegacy(tools: RemoteRouterTools) throws -> Bool {
        let invocation = try RemoteRouterInvocation(
            executable: tools.cli,
            socket: paths.socketPath,
            subcommand: RemoteRouterCommands.setArguments(routes: []),
            timeout: timeout
        )
        let result = try invocation.run(using: runner)
        return result.succeeded
    }

    private func confirmedLegacyWithdrawal() -> Bool {
        guard let prefs = try? preferences(socket: paths.socketPath) else { return false }
        return prefs.advertiseRoutes.isEmpty
    }

    private func bootoutLegacyAndConfirm(tools: RemoteRouterTools?) throws {
        let result = try runner.run(
            executable: RemoteRouterCommands.launchctl,
            arguments: RemoteRouterCommands.bootoutArguments(
                uid: uid,
                label: RemoteRouterLaunchAgent.label
            ),
            timeout: timeout
        )
        guard result.succeeded || result.status == 3 else {
            let message = result.stderr.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? "exit status \(result.status)"
            throw RemoteRouterError.commandFailed("Retiring the old router failed: \(message)")
        }
        guard try waitUntilMissing(label: RemoteRouterLaunchAgent.label) else {
            throw RemoteRouterError.commandFailed("The old router is still loaded after bootout.")
        }
        guard tools != nil else {
            throw RemoteRouterError.migrationFailed(
                "the old router's process group cannot be proven absent without the Tailscale CLI"
            )
        }
        switch probeDaemon(socket: paths.socketPath) {
        case .absent:
            return
        case .answering:
            throw RemoteRouterError.migrationFailed(
                "the old daemon still answers after its job was unloaded; its process group may have survived"
            )
        case .unknown:
            throw RemoteRouterError.migrationFailed(
                "the old daemon's exit could not be proven after its job was unloaded"
            )
        }
    }

    private func readReceipt() -> RemoteRouterLegacyReceipt? {
        guard let data = try? Data(contentsOf: paths.receiptURL) else { return nil }
        return try? JSONDecoder().decode(RemoteRouterLegacyReceipt.self, from: data)
    }

    private func writeReceipt(_ receipt: RemoteRouterLegacyReceipt) throws {
        do {
            let data = try JSONEncoder().encode(receipt)
            try data.write(to: paths.receiptURL, options: [.atomic])
            try? FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: paths.receiptURL.path
            )
        } catch {
            throw RemoteRouterError.migrationFailed(
                "could not write the retirement receipt: \(error.localizedDescription)"
            )
        }
    }

    // MARK: Serialization

    private func withRuntimeLock<T>(_ body: () throws -> T) throws -> T {
        let path = paths.supportDirectory.appendingPathComponent("runtime.lock").path
        let descriptor = open(
            path,
            O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW,
            0o600
        )
        guard descriptor >= 0 else {
            throw RemoteRouterError.runtimeBusy("could not open the runtime lock")
        }
        defer {
            flock(descriptor, LOCK_UN)
            close(descriptor)
        }
        let deadline = Date().addingTimeInterval(max(timeout, 2))
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            if Date() >= deadline {
                throw RemoteRouterError.runtimeBusy("another start or stop is still running")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        return try body()
    }

    private func runLaunchctl(_ arguments: [String]) throws {
        let result = try runner.run(
            executable: RemoteRouterCommands.launchctl,
            arguments: arguments,
            timeout: timeout
        )
        guard result.succeeded else {
            let message = result.stderr.split(whereSeparator: \.isNewline)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .first { !$0.isEmpty } ?? "exit status \(result.status)"
            throw RemoteRouterError.commandFailed("launchctl \(arguments.first ?? "") failed: \(message)")
        }
    }

    private func assertArgumentSafe(_ cidrs: [String]) throws {
        for cidr in cidrs {
            guard !cidr.isEmpty,
                  !cidr.hasPrefix("-"),
                  !cidr.contains(where: { $0.isWhitespace || $0 == "," }),
                  let network = RemoteNetwork(text: cidr) else {
                throw RemoteRouterError.commandFailed("Refusing to advertise a malformed route.")
            }
            if let reason = RemoteRouterAddressPolicy.rejection(for: network) {
                throw RemoteRouterError.commandFailed("Refusing to advertise a route: \(reason).")
            }
        }
    }
}


// MARK: - Kernel route lookup

/// Answers "which interface would this address leave through?" with
/// `/sbin/route -n get`, through the injected runner.
///
/// The lookup is read-only and per address; results are memoized for the life of
/// one probe so a /32 and the two addresses of a /24 do not repeat work within
/// the same sync.
public final class RemoteRouterRouteProbe: @unchecked Sendable {
    private let runner: any RemoteRouterCommandRunning
    private let timeout: TimeInterval
    private let lock = NSLock()
    private var cache: [IPAddress: String] = [:]
    private var missing = Set<IPAddress>()

    public init(runner: any RemoteRouterCommandRunning, timeout: TimeInterval = 4) {
        self.runner = runner
        self.timeout = timeout
    }

    public func interfaceName(for address: IPAddress) -> String? {
        lock.lock()
        if let known = cache[address] { lock.unlock(); return known }
        if missing.contains(address) { lock.unlock(); return nil }
        lock.unlock()

        let value = lookup(address)

        lock.lock()
        if let value { cache[address] = value } else { missing.insert(address) }
        lock.unlock()
        return value
    }

    private func lookup(_ address: IPAddress) -> String? {
        do {
            let result = try runner.run(
                executable: RemoteRouterCommands.route,
                arguments: RemoteRouterCommands.routeArguments(for: address),
                timeout: timeout
            )
            guard result.succeeded else { return nil }
            for rawLine in result.stdout.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard line.hasPrefix("interface:") else { continue }
                let value = line.dropFirst("interface:".count)
                    .trimmingCharacters(in: .whitespaces)
                return value.isEmpty ? nil : value
            }
            return nil
        } catch {
            return nil
        }
    }
}

// MARK: - DNS through the VPN

public struct RemoteRouterDNS: Sendable {
    private let runner: any RemoteRouterCommandRunning
    private let timeout: TimeInterval

    public init(runner: any RemoteRouterCommandRunning, timeout: TimeInterval = 3) {
        self.runner = runner
        self.timeout = timeout
    }

    /// Asks the VPN's own DNS servers. Nil means the lookup did not answer (no
    /// evidence); an empty array is a real "no addresses". Names are validated
    /// before the command is built so a target can never be read as an option.
    public func addresses(for name: String, servers: [IPAddress]) -> [IPAddress]? {
        guard RemoteRouterTargets.validDomainName(name), !servers.isEmpty else { return nil }
        let arguments = RemoteRouterCommands.digArguments(name: name, servers: servers, timeout: timeout)
        do {
            let result = try runner.run(
                executable: RemoteRouterCommands.dig,
                arguments: arguments,
                timeout: timeout + 1
            )
            guard result.succeeded else { return nil }
            var seen = Set<IPAddress>()
            var addresses: [IPAddress] = []
            for rawLine in result.stdout.split(whereSeparator: \.isNewline) {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                guard let address = IPAddress.parse(line),
                      seen.insert(address).inserted else { continue }
                addresses.append(address)
            }
            return addresses
        } catch {
            return nil
        }
    }
}

/// "Add new addresses at once, drop old ones only after two consecutive answers
/// without them." A DNS answer that flickers between two values must not make
/// the tunnel route list flap, but a genuinely new address is usable
/// immediately.
public final class RemoteDomainAnswerCache: @unchecked Sendable {
    private struct Record {
        var current: [IPAddress]
        var misses: [IPAddress: Int]
    }

    private let lock = NSLock()
    private var records: [String: Record] = [:]

    public init() {}

    public func record(domain: String, answers: [IPAddress]) -> [IPAddress] {
        lock.lock()
        defer { lock.unlock() }

        let answerSet = Set(answers)
        var record = records[domain] ?? Record(current: [], misses: [:])

        // An address that is present again is no longer missing, even when it
        // was already in the current list.
        for address in answers {
            record.misses.removeValue(forKey: address)
        }
        for address in answers where !record.current.contains(address) {
            record.current.append(address)
        }
        for address in record.current where !answerSet.contains(address) {
            let misses = (record.misses[address] ?? 0) + 1
            if misses >= 2 {
                record.current.removeAll { $0 == address }
                record.misses.removeValue(forKey: address)
            } else {
                record.misses[address] = misses
            }
        }
        let orphanedMisses = record.misses.keys.filter { !record.current.contains($0) }
        for address in orphanedMisses {
            record.misses.removeValue(forKey: address)
        }

        records[domain] = record
        return record.current
    }

    public func known(domain: String) -> [IPAddress] {
        lock.lock()
        defer { lock.unlock() }
        return records[domain]?.current ?? []
    }

    public func reset() {
        lock.lock()
        records.removeAll()
        lock.unlock()
    }
}

// MARK: - Domain targets

extension RemoteRouterPlanner {
    /// The domains among the configured targets, without touching the VPN. The
    /// controller resolves these before planning, because only fresh answers
    /// prove an address is still routed.
    public static func domainTargets(for targets: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in targets {
            let text = raw.trimmingCharacters(in: .whitespaces)
            guard !text.isEmpty,
                  !RemoteRouterTargets.isWildcard(text),
                  !text.contains("="),
                  !text.contains("%") else { continue }
            guard RemoteNetwork(text: text) == nil,
                  RemoteRouterTargets.validDomainName(text) else { continue }
            let normalized = VPNSliceHosts.normalizedHostName(text)
            if seen.insert(normalized).inserted { result.append(normalized) }
        }
        return result
    }
}

// MARK: - Merging evidence into route states

public enum RemoteRouterRouteStates {
    /// Applies what the daemon said to the planner's list. `.approved` requires
    /// the route to appear in our own node's `AllowedIPs`: a route the tailnet
    /// has not approved is merely advertised, and claiming otherwise would send
    /// the user to their phone to debug a route that is not live yet.
    public static func apply(
        to routes: [RemoteAccessRoute],
        advertised: [String],
        approved: [String]
    ) -> [RemoteAccessRoute] {
        let advertisedSet = RemoteRouterCIDR.normalizedSet(advertised)
        let approvedSet = RemoteRouterCIDR.normalizedSet(approved)
        return routes.map { route in
            if case .skipped = route.state { return route }
            guard let cidr = route.cidr,
                  let normalized = RemoteRouterCIDR.normalized(cidr) else { return route }
            let state: RemoteAccessRoute.State
            if approvedSet.contains(normalized) {
                state = .approved
            } else if advertisedSet.contains(normalized) {
                state = .advertised
            } else {
                state = .pending
            }
            return RemoteAccessRoute(
                id: route.id,
                cidr: route.cidr,
                source: route.source,
                kind: route.kind,
                state: state
            )
        }
    }
}
