import Foundation

// The Tailscale integration's foundation: reading `tailscale status --json` and
// `tailscale whois --json`, finding the CLI, building its arguments, running it
// with a deadline, and deciding whether a tailnet peer belongs to the same
// Tailscale user as this Mac.
//
// This file is compiled three ways — into the app target, into the SwiftPM
// module `TurtleDiverSystem`, and through that into the privileged
// `TurtleDiverAgent` — so it imports only Foundation and executes nothing at
// load time. Every decision is a pure function over plain values (or an
// injected closure), so the policy can be tested without a real Tailscale
// install and no test can reach the machine's daemon.

// MARK: - Parsing helpers

/// The only way these parsers fail: the text was not a JSON object. Tailscale
/// documents its JSON as unstable, so missing and unknown keys are never an
/// error — a caller that needs a field checks for `nil`.
private enum TailscaleJSONError: Error {
    case notAnObject
}

/// A Tailscale user ID arrives as `tailcfg.UserID`, a JSON number, but the
/// format is undocumented and changes between releases, so a numeric string is
/// accepted too. JSON booleans are `NSNumber`s to `JSONSerialization`; reject
/// them rather than silently reading `true` as user 1.
private func tailscaleUserID(from value: Any?) -> Int64? {
    if let string = value as? String {
        return Int64(string)
    }
    // JSON booleans arrive as `__NSCFBoolean`, but `CFGetTypeID` on the Swift-
    // bridged `NSNumber` does not preserve that; identity against the CFBoolean
    // singletons does. Reject them before `stringValue` would read ``1``/``0``.
    guard let number = value as? NSNumber,
          number !== (true as NSNumber),
          number !== (false as NSNumber) else {
        return nil
    }
    // `stringValue` is the exact decimal spelling of the NSNumber, so Int64
    // either takes every bit of a 64-bit integer or rejects the value. Going
    // through `doubleValue` would collapse distinct IDs above 2^53 into the
    // same value and trap at 2^63, because Double(Int64.max) rounds up.
    return Int64(number.stringValue)
}

/// Whether `address` is written as an IPv4 dotted quad. Tailscale lists both
/// address families in `TailscaleIPs`, and the order is not a contract, so the
/// IPv4 address is found by shape rather than position.
private func isIPv4Address(_ address: String) -> Bool {
    let octets = address.split(separator: ".", omittingEmptySubsequences: false)
    guard octets.count == 4 else { return false }
    return octets.allSatisfy { octet in
        guard !octet.isEmpty, octet.count <= 3, octet.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return false
        }
        guard let value = Int(octet) else { return false }
        return (0...255).contains(value)
    }
}

/// Removes the single trailing dot Tailscale puts on `DNSName` (an FQDN, e.g.
/// `macbook.tailnet.ts.net.`). An empty result is no name at all.
private func tailscaleDNSName(from value: Any?) -> String? {
    guard let name = value as? String else { return nil }
    let stripped = name.hasSuffix(".") ? String(name.dropLast()) : name
    return stripped.isEmpty ? nil : stripped
}

/// Whether a `Self`/`Node` object carries a non-empty `Tags` list.
///
/// Upstream `tailcfg` says a tagged node's `User` "doesn't reflect the ACL
/// identity" when tags are used, and distinct tagged nodes may share one user
/// ID. Reading such an ID as an owner would admit any tagged peer, so a tagged
/// node has no personal identity here.
private func nodeIsTagged(_ node: [String: Any]?) -> Bool {
    guard let tags = node?["Tags"] as? [Any] else { return false }
    return !tags.isEmpty
}

// MARK: - status --json

/// Snapshot of `tailscale status --json`, reduced to what the app needs.
public struct TailscaleStatus: Equatable, Sendable {
    /// Raw `BackendState` string: "Running", "Stopped", "NeedsLogin", "Starting", ...
    public var backendState: String
    /// `Self.UserID`: the Tailscale user who owns this Mac. Nil when the Mac is
    /// tagged (see ``nodeIsTagged``): then no peer can be admitted by ownership.
    public var selfUserID: Int64?
    /// The Mac's tailnet IPv4 address (`100.x.y.z`), the first IPv4 in `Self.TailscaleIPs`.
    public var selfIPv4: String?
    /// `Self.DNSName` without its trailing dot, e.g. "macbook.tailnet.ts.net". Nil
    /// when absent or empty, and when `CurrentTailnet.MagicDNSEnabled` is
    /// explicitly false: the daemon fills the name in anyway, but it does not
    /// resolve on another device then, so callers fall back to ``selfIPv4``.
    public var selfDNSName: String?
    /// `Self.ExitNodeOption`: this Mac offers to be an exit node AND an admin approved it.
    public var selfOffersExitNode: Bool

    public init(backendState: String, selfUserID: Int64?, selfIPv4: String?, selfDNSName: String?, selfOffersExitNode: Bool) {
        self.backendState = backendState
        self.selfUserID = selfUserID
        self.selfIPv4 = selfIPv4
        self.selfDNSName = selfDNSName
        self.selfOffersExitNode = selfOffersExitNode
    }

    /// Parses `tailscale status --json`.
    ///
    /// `Self` is `null` before login, and the documented-unstable format means
    /// a key can disappear or gain siblings at any Tailscale release. Only a
    /// non-object fails: everything else degrades to a `nil` field or `false`.
    public static func parse(_ json: String) throws -> TailscaleStatus {
        guard let data = json.data(using: .utf8) else { throw TailscaleJSONError.notAnObject }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw TailscaleJSONError.notAnObject
        }
        guard let root = object as? [String: Any] else {
            throw TailscaleJSONError.notAnObject
        }

        let node = root["Self"] as? [String: Any]
        let addresses = (node?["TailscaleIPs"] as? [Any])?
            .compactMap { $0 as? String }
        // Absent or `null` keeps the name: only an explicit `false` means the
        // name will not resolve for the phone.
        let currentTailnet = root["CurrentTailnet"] as? [String: Any]
        let magicDNSDisabled = (currentTailnet?["MagicDNSEnabled"] as? Bool) == false

        return TailscaleStatus(
            backendState: root["BackendState"] as? String ?? "",
            selfUserID: nodeIsTagged(node) ? nil : tailscaleUserID(from: node?["UserID"]),
            selfIPv4: addresses?.first(where: isIPv4Address),
            selfDNSName: magicDNSDisabled ? nil : tailscaleDNSName(from: node?["DNSName"]),
            selfOffersExitNode: node?["ExitNodeOption"] as? Bool ?? false
        )
    }

    /// Tailscale reports one of a fixed set of backend states; only "Running"
    /// means the daemon is up and the node has an address.
    public var isRunning: Bool { backendState == "Running" }
}

// MARK: - whois --json

/// Snapshot of `tailscale whois --json <ip>`.
public struct TailscaleWhoIs: Equatable, Sendable {
    /// `Node.User` only: the Tailscale user who owns the node at that address.
    /// Nil for a tagged node (it has no personal owner) and when the field is
    /// absent.
    public var ownerUserID: Int64?

    public init(ownerUserID: Int64?) {
        self.ownerUserID = ownerUserID
    }

    /// Parses `tailscale whois --json <ip>`.
    ///
    /// Authorization trusts only an explicit `Node.User`, which lives in the
    /// same ID space as `Self.UserID`. `UserProfile.ID` is deliberately not a
    /// fallback: this value decides whether a peer may use this Mac's VPN, and
    /// a response that does not name the node's owner must fail closed rather
    /// than borrow an ID from another object. A tagged node has no personal
    /// owner at all (see ``nodeIsTagged``), so it yields `nil` too. Unknown
    /// shapes yield `nil`; only a non-object throws.
    public static func parse(_ json: String) throws -> TailscaleWhoIs {
        guard let data = json.data(using: .utf8) else { throw TailscaleJSONError.notAnObject }
        let object: Any
        do {
            object = try JSONSerialization.jsonObject(with: data)
        } catch {
            throw TailscaleJSONError.notAnObject
        }
        guard let root = object as? [String: Any] else {
            throw TailscaleJSONError.notAnObject
        }

        let node = root["Node"] as? [String: Any]
        return TailscaleWhoIs(
            ownerUserID: nodeIsTagged(node) ? nil : tailscaleUserID(from: node?["User"])
        )
    }
}

// MARK: - Locating and invoking the CLI

/// How the app talks to the Tailscale daemon.
public enum TailscaleCLI {
    /// The CLI inside the Mac App Store build of Tailscale.
    ///
    /// Invoked directly, that binary may believe it is being double-clicked and
    /// launch the GUI, hence `environment` below. It finds the running daemon
    /// on its own, so no `--socket` is ever passed: a socket path would pin the
    /// app to one installation's launchd layout.
    public static let appBundlePath = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"

    /// A usable `tailscale` executable: the user's `$PATH` and the usual tool
    /// directories first, because a Homebrew install is the user's explicit
    /// choice, then the app bundle. Nil when neither exists.
    public static func locate(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: String = NSHomeDirectory(),
        isExecutable: (String) -> Bool = { FileManager.default.isExecutableFile(atPath: $0) }
    ) -> String? {
        let searchPath = ToolResolver.searchPath(environment: environment, home: home)
        if let found = ToolResolver.path(for: "tailscale", searchPath: searchPath, isExecutable: isExecutable) {
            return found
        }
        return isExecutable(appBundlePath) ? appBundlePath : nil
    }

    /// `tailscale status --json`.
    public static let statusArguments: [String] = ["status", "--json"]

    /// `tailscale whois --json <ip>`. The flag precedes the address: `whois`
    /// takes the address positionally and the JSON flag is not recognised after it.
    public static func whoIsArguments(ipAddress: String) -> [String] {
        ["whois", "--json", ipAddress]
    }

    /// `tailscale set --advertise-exit-node=<true|false>`. `set` changes only
    /// this preference; `up` would reset every unspecified one. Go's boolean
    /// flags require the `=` form and reject a separate `false` argument.
    public static func advertiseExitNodeArguments(_ advertising: Bool) -> [String] {
        ["set", "--advertise-exit-node=" + (advertising ? "true" : "false")]
    }

    /// Added to the child's environment for every call. Without it the app
    /// bundle's binary may launch the GUI instead of acting as a CLI.
    public static let environment: [String: String] = ["TAILSCALE_BE_CLI": "1"]
}

/// The outcome of one `tailscale` command that exited on its own.
public struct TailscaleCommandResult: Equatable, Sendable {
    public let terminationStatus: Int32
    /// True when the deadline expired and the child had to be signalled. The
    /// status is then meaningless — check this first.
    public let timedOut: Bool
    public let stdout: String
    public let stderr: String

    public init(terminationStatus: Int32, timedOut: Bool, stdout: String, stderr: String) {
        self.terminationStatus = terminationStatus
        self.timedOut = timedOut
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Why a `tailscale` command produced no usable answer.
public enum TailscaleCommandError: Error, Equatable, LocalizedError {
    /// The real runner was asked to run inside a test process.
    case disabledUnderTesting
    case launchFailed(String)
    case timedOut
    /// Non-zero exit; carries the status and the first non-empty line of stderr.
    case failed(status: Int32, message: String)

    public var errorDescription: String? {
        switch self {
        case .disabledUnderTesting:
            return "Tailscale commands are disabled while the tests are running."
        case .launchFailed(let detail):
            return "Could not run Tailscale: \(detail)"
        case .timedOut:
            return "Tailscale did not respond in time."
        case .failed(_, let message):
            return "Tailscale refused: \(message)"
        }
    }
}

/// Runs one short-lived `tailscale` command. Injected so tests never run the
/// real binary.
public protocol TailscaleCommandRunning: Sendable {
    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> TailscaleCommandResult
}

/// `Process`-backed runner: the child gets `TailscaleCLI.environment` merged
/// into the current environment, a closed stdin, and a deadline (terminate,
/// then SIGKILL after a short grace).
///
/// Output goes to two temporary files rather than pipes. A pipe holds 64 KB;
/// a `status --json` for a tailnet with a few dozen devices can exceed that,
/// and the child then blocks on write while the parent waits for it until the
/// deadline. A pipe is also held open by any descendant the child leaves
/// behind, so draining it to EOF after the child exits would let those
/// descendants defeat the deadline. A regular file neither blocks the writer
/// nor waits on inherited descriptors.
public struct SystemTailscaleCommandRunner: TailscaleCommandRunning {
    /// How long a killed child is given to be reaped before `SIGKILL`.
    public static let reapGrace: TimeInterval = 2

    public init() {}

    public func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> TailscaleCommandResult {
        // A hard guarantee, checked before anything else: the test process must
        // never invoke the real `tailscale` binary or change this machine's
        // Tailscale configuration, even if a future test forgets to inject a
        // fake runner.
        guard !Self.isRunningUnderTests else {
            throw TailscaleCommandError.disabledUnderTesting
        }
        return try Self.execute(executable: executable, arguments: arguments, timeout: timeout)
    }

    /// The unguarded primitive behind ``run``: launch, deadline, capture.
    ///
    /// Internal so the draining and deadline behaviour can be exercised with a
    /// harmless shell command. ``run`` is the only production caller and keeps
    /// the XCTest refusal in front of it, so a test still cannot reach the real
    /// `tailscale` binary.
    static func execute(executable: URL, arguments: [String], timeout: TimeInterval) throws -> TailscaleCommandResult {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("turtlediver-tailscale-\(UUID().uuidString)", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw TailscaleCommandError.launchFailed(
                "Could not create a temporary output directory: \(error.localizedDescription)"
            )
        }
        defer { try? FileManager.default.removeItem(at: directory) }

        let stdoutURL = directory.appendingPathComponent("stdout")
        let stderrURL = directory.appendingPathComponent("stderr")
        guard FileManager.default.createFile(atPath: stdoutURL.path, contents: nil),
              FileManager.default.createFile(atPath: stderrURL.path, contents: nil) else {
            throw TailscaleCommandError.launchFailed("Could not create the temporary output files.")
        }

        let outHandle: FileHandle
        let errHandle: FileHandle
        do {
            outHandle = try FileHandle(forWritingTo: stdoutURL)
            errHandle = try FileHandle(forWritingTo: stderrURL)
        } catch {
            throw TailscaleCommandError.launchFailed(
                "Could not open the temporary output files: \(error.localizedDescription)"
            )
        }

        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // `TAILSCALE_BE_CLI` must win over whatever the parent environment says.
        process.environment = ProcessInfo.processInfo.environment
            .merging(TailscaleCLI.environment) { _, new in new }
        process.standardOutput = outHandle
        process.standardError = errHandle
        // A child that cannot prompt is a child that cannot hang on a prompt.
        process.standardInput = FileHandle.nullDevice

        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }

        do {
            try process.run()
        } catch {
            try? outHandle.close()
            try? errHandle.close()
            throw TailscaleCommandError.launchFailed(error.localizedDescription)
        }
        // The child holds its own descriptors; the parent must let go of its
        // copies so the files are complete when they are read below.
        try? outHandle.close()
        try? errHandle.close()

        var timedOut = false
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if finished.wait(timeout: .now() + Self.reapGrace) == .timedOut {
                kill(process.processIdentifier, SIGKILL)
                _ = finished.wait(timeout: .now() + Self.reapGrace)
            }
        }

        // Regular-file reads stop at the current end of file, so a descendant
        // still holding an inherited descriptor cannot extend this wait.
        let stdout = String(decoding: (try? Data(contentsOf: stdoutURL)) ?? Data(), as: UTF8.self)
        let stderr = String(decoding: (try? Data(contentsOf: stderrURL)) ?? Data(), as: UTF8.self)

        if timedOut {
            throw TailscaleCommandError.timedOut
        }
        let status = process.terminationStatus
        guard status == 0 else {
            let message = Self.firstNonEmptyLine(in: stderr) ?? "exit status \(status)"
            throw TailscaleCommandError.failed(status: status, message: message)
        }
        return TailscaleCommandResult(
            terminationStatus: status,
            timedOut: false,
            stdout: stdout,
            stderr: stderr
        )
    }

    /// The app's Dashboard shows one line, not a stack of daemon chatter.
    private static func firstNonEmptyLine(in text: String) -> String? {
        text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { !$0.isEmpty }
    }

    /// Whether this process is a test runner. `xcodebuild` sets
    /// `XCTestConfigurationFilePath`, but the bare `xctest` binary SwiftPM
    /// launches does not, so the linked XCTest framework is the second signal.
    /// Either one is enough to keep the real binary out of every test.
    ///
    /// Shared rather than private so the remote-router runners, the default
    /// file locations and the app-side controller can share the one detection
    /// instead of growing a second, subtly different copy.
    public static var isRunningUnderTests: Bool {
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
            return true
        }
        return NSClassFromString("XCTestCase") != nil
    }
}

// MARK: - Same-user admission

/// Answers whether a tailnet peer address belongs to the same Tailscale user as
/// this Mac.
///
/// The gate is what makes mode A safe: a listener bound to the Tailscale address
/// is reachable by every node in the tailnet, but only nodes owned by the same
/// user may use it. Failing closed (unknown owner means no) is deliberate — a
/// `whois` failure must never widen access.
public final class TailnetPeerGate: @unchecked Sendable {
    private struct CacheEntry {
        let owner: Int64?
        let timestamp: Date
    }

    private let selfUserID: @Sendable () -> Int64?
    private let whoIs: @Sendable (String) -> Int64?
    private let now: @Sendable () -> Date
    private let cacheLifetime: TimeInterval
    private let negativeCacheLifetime: TimeInterval

    private let cacheLock = NSLock()
    private var cache: [String: CacheEntry] = [:]
    /// Serializes the slow `whois` lookups only. Cache hits never take it, so an
    /// unknown peer's lookup (up to the CLI's whole deadline) cannot delay the
    /// owner's already-cached device.
    private let lookupLock = NSLock()

    public init(
        selfUserID: @escaping @Sendable () -> Int64?,
        whoIs: @escaping @Sendable (String) -> Int64?,
        now: @escaping @Sendable () -> Date = { Date() },
        cacheLifetime: TimeInterval = 300,
        negativeCacheLifetime: TimeInterval = 30
    ) {
        self.selfUserID = selfUserID
        self.whoIs = whoIs
        self.now = now
        self.cacheLifetime = cacheLifetime
        self.negativeCacheLifetime = negativeCacheLifetime
    }

    /// Fails closed: true only when `whoIs` names an owner and it equals the
    /// current `selfUserID()`.
    ///
    /// Called from a network I/O queue. A cached owner is answered under the
    /// cache lock alone; only a miss takes ``lookupLock``, re-checks the cache
    /// (so concurrent misses for one address share one `whois`), runs the
    /// lookup *outside* the cache lock, and then stores the answer. The
    /// comparison against `selfUserID()` happens on every call: signing in as a
    /// different Tailscale user takes effect immediately without flushing the
    /// cache.
    ///
    /// A failed lookup is cached too, for the shorter `negativeCacheLifetime`.
    /// An address that is not a tailnet node (or a daemon that is down) must not
    /// spawn one `whois` per request; a short negative entry keeps the listener
    /// responsive without hiding a node that joins a moment later.
    public func isSameUser(_ address: String) -> Bool {
        let address = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !address.isEmpty else { return false }

        if let entry = freshEntry(for: address) {
            guard let owner = entry.owner else { return false }
            return owner == selfUserID()
        }

        lookupLock.lock()
        defer { lookupLock.unlock() }
        // Another request may have answered this address while this one waited.
        if let entry = freshEntry(for: address) {
            guard let owner = entry.owner else { return false }
            return owner == selfUserID()
        }

        let owner = whoIs(address)
        cacheLock.lock()
        cache[address] = CacheEntry(owner: owner, timestamp: now())
        cacheLock.unlock()

        guard let owner else { return false }
        return owner == selfUserID()
    }

    /// The cache entry for `address` while it is still fresh, or `nil` when it
    /// must be looked up. Takes only the cache lock.
    private func freshEntry(for address: String) -> CacheEntry? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let entry = cache[address],
              now().timeIntervalSince(entry.timestamp)
                < (entry.owner == nil ? negativeCacheLifetime : cacheLifetime) else {
            return nil
        }
        return entry
    }
}
