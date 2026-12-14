import XCTest
import Foundation
import Combine
@testable import TurtleDiverAppGlue
import TurtleDiverCore
import TurtleDiverRules
import TurtleDiverSystem

// MARK: - Fakes

/// The Keychain is never opened by these tests.
private final class FakeSecrets: SecretStore, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String: String] = [:]

    func retrieve(account: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return items[account]
    }

    func store(password: String, account: String) {
        lock.lock(); items[account] = password; lock.unlock()
    }

    func delete(account: String) {
        lock.lock(); items.removeValue(forKey: account); lock.unlock()
    }

    func lookup(account: String) -> SecretLookup {
        lock.lock(); defer { lock.unlock() }
        return items[account].map(SecretLookup.value) ?? .missing
    }

    func storeReportingFailure(password: String, account: String) -> Bool {
        store(password: password, account: account)
        return true
    }

    func deleteEverywhere(account: String) {
        delete(account: account)
    }
}

/// A deterministic stand-in for the guard lane's argv builder. The owner
/// identity in the tail is what the service uses to recognise its own live
/// runtime; changing `pid` models a relaunch by a new app process.
private struct FakeGuardProvider: RemoteRouterGuardProviding {
    var pid: Int32 = 1000
    var liveness: RemoteRouterOwnerLiveness = .dead

    func guardArguments(
        daemon: URL,
        daemonArguments: [String],
        paths: RemoteRouterPaths
    ) throws -> [String] {
        [
            "--remote-router-guard",
            "--owner-pid=\(pid)",
            "--owner-start-sec=1",
            "--owner-start-usec=2",
            "--",
            daemon.path,
        ] + daemonArguments
    }

    func ownerLiveness(_ guardArguments: [String]) -> RemoteRouterOwnerLiveness {
        liveness
    }
}

/// Answers every executable the controller and the service run, and records the
/// calls. All state is locked because commands run off the main actor.
private final class WiredRunner: RemoteRouterCommandRunning, @unchecked Sendable {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
    }

    private let lock = NSLock()
    private var stored: [Call] = []

    // Scripted daemon state.
    private var backendState = "Running"
    private var authURL: String?
    private var advertised: [String] = []
    private var approved: [String] = []
    private var approveAutomatically = true
    private var loadedLabels: Set<String> = []
    private var loadedJobData: [String: Data] = [:]
    private var version = "1.106.4"
    private var daemonDown = false
    private var attachedStore: InMemoryLaunchAgentStore?
    private var attachedPaths: RemoteRouterPaths?
    private var failWithdraw = false
    private var failBootout = false
    private var unsafeDNS = false
    private var unsafeDNSAfterBootstrap = false
    private var upSignsIn = true
    private var routeInterface = "utun4"
    private var digOutput = "10.1.2.3\n"
    private var digDelay: TimeInterval = 0
    private var setDelay: TimeInterval = 0
    private var logoutFails = false
    private var upFails = false
    private var failAdvertise = false
    private var bootstrapCalls = 0
    private var bootoutCalls = 0
    private var upCalls = 0
    private var logoutCalls = 0

    struct PrefsObservation {
        let socket: String?
        let routes: [String]
    }

    struct SetObservation {
        let socket: String?
        let advertised: String
    }

    private var debugObservations: [PrefsObservation] = []
    private var setObservations: [SetObservation] = []

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    var tailscaleCalls: [Call] {
        calls.filter { $0.executable.hasSuffix("/tailscale") }
    }

    var advertisedRoutes: [String] {
        lock.lock(); defer { lock.unlock() }
        return advertised
    }

    var upCount: Int { lock.lock(); defer { lock.unlock() }; return upCalls }
    var logoutCount: Int { lock.lock(); defer { lock.unlock() }; return logoutCalls }
    var bootstrapCount: Int { lock.lock(); defer { lock.unlock() }; return bootstrapCalls }
    var bootoutCount: Int { lock.lock(); defer { lock.unlock() }; return bootoutCalls }

    var prefsObservations: [PrefsObservation] {
        lock.lock(); defer { lock.unlock() }
        return debugObservations
    }

    var routeSetObservations: [SetObservation] {
        lock.lock(); defer { lock.unlock() }
        return setObservations
    }

    func seedLoadedLabels(_ labels: Set<String>) {
        lock.lock()
        loadedLabels = labels
        if let paths = attachedPaths, let store = attachedStore {
            for label in labels {
                let url = label == RemoteRouterLaunchAgent.label
                    ? paths.legacyPlistURL
                    : paths.guardPlistURL
                if let data = try? store.read(at: url) { loadedJobData[label] = data }
            }
        }
        lock.unlock()
    }

    func attach(store: InMemoryLaunchAgentStore, paths: RemoteRouterPaths) {
        lock.lock(); attachedStore = store; attachedPaths = paths; lock.unlock()
    }

    private func printOutput(label: String) -> RemoteRouterCommandResult {
        guard let paths = attachedPaths,
              let store = attachedStore else { return ok("") }
        let url = label == RemoteRouterLaunchAgent.label
            ? paths.legacyPlistURL
            : paths.guardPlistURL
        guard let data = loadedJobData[label] ?? (try? store.read(at: url)),
              let plist = RemoteRouterGuardLaunchAgent.parse(data),
              let arguments = plist["ProgramArguments"] as? [String] else {
            return ok("")
        }
        let body = arguments.map { "\t\t\($0)" }.joined(separator: "\n")
        return ok("""
        gui/501/\(label) = {
        \tpath = \(url.path)
        \tpid = 999999
        \tstate = running
        \tprogram = \(arguments.first ?? "")
        \targuments = {
        \(body)
        \t}
        }
        """)
    }

    /// `--advertise-routes=` values in call order, for ordering regressions.
    var setRouteArguments: [String] {
        calls.compactMap { call in
            guard call.executable.hasSuffix("/tailscale") else { return nil }
            return call.arguments.first { $0.hasPrefix("--advertise-routes=") }
        }
    }

    var launchctlArguments: [[String]] {
        calls.filter { $0.executable.hasSuffix("/launchctl") }.map(\.arguments)
    }

    func configure(
        backendState: String? = nil,
        version: String? = nil,
        authURL: String? = nil,
        advertised: [String]? = nil,
        approveAutomatically: Bool? = nil,
        failWithdraw: Bool? = nil,
        failBootout: Bool? = nil,
        unsafeDNS: Bool? = nil,
        unsafeDNSAfterBootstrap: Bool? = nil,
        upSignsIn: Bool? = nil,
        digDelay: TimeInterval? = nil,
        setDelay: TimeInterval? = nil,
        logoutFails: Bool? = nil,
        upFails: Bool? = nil,
        failAdvertise: Bool? = nil
    ) {
        lock.lock()
        if let backendState { self.backendState = backendState }
        if let version { self.version = version }
        if let authURL { self.authURL = authURL }
        if let advertised { self.advertised = advertised; self.approved = [] }
        if let approveAutomatically { self.approveAutomatically = approveAutomatically }
        if let failWithdraw { self.failWithdraw = failWithdraw }
        if let failBootout { self.failBootout = failBootout }
        if let unsafeDNS { self.unsafeDNS = unsafeDNS }
        if let unsafeDNSAfterBootstrap { self.unsafeDNSAfterBootstrap = unsafeDNSAfterBootstrap }
        if let upSignsIn { self.upSignsIn = upSignsIn }
        if let digDelay { self.digDelay = digDelay }
        if let setDelay { self.setDelay = setDelay }
        if let logoutFails { self.logoutFails = logoutFails }
        if let upFails { self.upFails = upFails }
        if let failAdvertise { self.failAdvertise = failAdvertise }
        lock.unlock()
    }

    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> RemoteRouterCommandResult {
        lock.lock()
        stored.append(Call(executable: executable.path, arguments: arguments))
        lock.unlock()

        switch executable.lastPathComponent {
        case "launchctl":
            return launchctl(arguments)
        case "tailscale":
            return tailscale(arguments)
        case "tailscaled":
            return daemon(arguments)
        case "route":
            lock.lock()
            let name = routeInterface
            lock.unlock()
            return ok("   route to: 10.1.2.3\n  interface: \(name)\n")
        case "dig":
            lock.lock()
            let output = digOutput
            let delay = digDelay
            lock.unlock()
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
            return ok(output)
        default:
            return ok("")
        }
    }

    private func daemon(_ arguments: [String]) -> RemoteRouterCommandResult {
        lock.lock()
        let reportedVersion = version
        lock.unlock()
        if arguments == ["--version"] { return ok(reportedVersion + "\n") }
        return ok("")
    }

    private func launchctl(_ arguments: [String]) -> RemoteRouterCommandResult {
        lock.lock()
        defer { lock.unlock() }
        let label = arguments.last?
            .split(separator: "/")
            .last
            .map(String.init) ?? ""
        switch arguments.first {
        case "print":
            guard loadedLabels.contains(label) else {
                return RemoteRouterCommandResult(
                    status: 113,
                    stdout: "",
                    stderr: "Could not find service"
                )
            }
            return printOutput(label: label)
        case "bootstrap":
            bootstrapCalls += 1
            loadedLabels.insert(RemoteRouterGuardLaunchAgent.label)
            if let paths = attachedPaths,
               let store = attachedStore,
               let data = try? store.read(at: paths.guardPlistURL) {
                loadedJobData[RemoteRouterGuardLaunchAgent.label] = data
            }
            // The managed daemon starts from the private alpha0 config, which
            // names the advertised list explicitly empty. Model that here so a
            // stale state file cannot leak into the first preference read.
            advertised = []
            unsafeDNS = false
            if unsafeDNSAfterBootstrap { unsafeDNS = true }
            daemonDown = false
            return ok("")
        case "bootout":
            if failBootout {
                return RemoteRouterCommandResult(status: 1, stdout: "", stderr: "bootout failed")
            }
            bootoutCalls += 1
            loadedLabels.remove(label)
            daemonDown = true
            return ok("")
        default:
            return ok("")
        }
    }

    private func tailscale(_ arguments: [String]) -> RemoteRouterCommandResult {
        if arguments.count >= 2, arguments[1] == "set" {
            lock.lock()
            let delay = setDelay
            lock.unlock()
            if delay > 0 { Thread.sleep(forTimeInterval: delay) }
        }
        let socket = arguments.first { $0.hasPrefix("--socket=") }
            .map { String($0.dropFirst("--socket=".count)) }
        lock.lock()
        defer { lock.unlock() }
        guard arguments.count >= 2 else { return ok("{}") }
        switch arguments[1] {
        case "status":
            guard !daemonDown else {
                return RemoteRouterCommandResult(status: 1, stdout: "", stderr: "not running")
            }
            return ok(statusJSON())
        case "debug":
            debugObservations.append(PrefsObservation(socket: socket, routes: advertised))
            let routes = advertised.map { "\"\($0)\"" }.joined(separator: ",")
            return ok("""
            {"CorpDNS":\(unsafeDNS),"RouteAll":false,"AdvertiseRoutes":[\(routes)],"AdvertiseExitNode":false}
            """)
        case "set":
            if let flag = arguments.first(where: { $0.hasPrefix("--advertise-routes=") }) {
                let value = String(flag.dropFirst("--advertise-routes=".count))
                setObservations.append(SetObservation(socket: socket, advertised: value))
                let next = value.isEmpty ? [] : value.split(separator: ",").map(String.init)
                if next.isEmpty && failWithdraw {
                    return RemoteRouterCommandResult(status: 1, stdout: "", stderr: "withdrawal refused")
                }
                if !next.isEmpty && failAdvertise {
                    return RemoteRouterCommandResult(status: 1, stdout: "", stderr: "advertise refused")
                }
                advertised = next
                // A real `set` also restores the three preferences; emulate it
                // so a repair pass converges instead of looping.
                unsafeDNS = false
                if approveAutomatically { approved = next }
            }
            return ok("")
        case "up":
            upCalls += 1
            if upFails {
                // `up --timeout=…` exits non-zero while it waits for a browser.
                return RemoteRouterCommandResult(status: 1, stdout: "", stderr: "waiting for login")
            }
            if upSignsIn { backendState = "Running" }
            return ok("")
        case "logout":
            logoutCalls += 1
            if logoutFails {
                return RemoteRouterCommandResult(status: 1, stdout: "", stderr: "not logged in")
            }
            return ok("")
        default:
            return ok("{}")
        }
    }

    /// Only called with the lock held.
    private func statusJSON() -> String {
        let allowed = approved.map { "\"\($0)\"" }.joined(separator: ",")
        let peer = """
        {"ID":"phone-1","UserID":7,"OS":"iOS","DNSName":"phone.example.ts.net.","Online":true,"LastSeen":"2026-01-02T03:04:05Z"}
        """
        var fields: [String] = [
            "\"BackendState\":\"\(backendState)\"",
            "\"Self\":{\"UserID\":7,\"AllowedIPs\":[\(allowed)],\"KeyExpiry\":\"2027-01-02T03:04:05Z\"}",
            "\"Peer\":{\"phone-1\":\(peer)}",
        ]
        if let authURL { fields.append("\"AuthURL\":\"\(authURL)\"") }
        return "{" + fields.joined(separator: ",") + "}"
    }

    private func ok(_ stdout: String) -> RemoteRouterCommandResult {
        RemoteRouterCommandResult(status: 0, stdout: stdout, stderr: "")
    }
}

private final class BoolBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Bool
    init(_ value: Bool) { self.stored = value }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return stored }
    func set(_ value: Bool) { lock.lock(); stored = value; lock.unlock() }
}

private final class URLBox: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    var captured: [URL] { lock.lock(); defer { lock.unlock() }; return urls }
    func append(_ url: URL) { lock.lock(); urls.append(url); lock.unlock() }
}

private final class InMemoryLaunchAgentStore: RemoteRouterLaunchAgentStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]

    var storedPaths: Set<String> { lock.lock(); defer { lock.unlock() }; return Set(files.keys) }

    func read(at url: URL) throws -> Data? {
        lock.lock(); defer { lock.unlock() }
        return files[url.path]
    }

    func write(_ data: Data, at url: URL) throws {
        lock.lock(); files[url.path] = data; lock.unlock()
    }

    func remove(at url: URL) throws {
        lock.lock(); files.removeValue(forKey: url.path); lock.unlock()
    }
}

// MARK: - Harness

private enum RemoteAccessFixture {
    static let hosts = """
    10.1.2.3\tsite.example.com\t\t# vpn-slice-utun4 AUTOCREATED
    10.0.0.53\tdns0.utun4\t\t# vpn-slice-utun4 AUTOCREATED
    """
}

@MainActor
private struct Harness {
    let controller: RemoteAccessController
    let settings: SettingsManager
    let runner: WiredRunner
    let store: InMemoryLaunchAgentStore
    let paths: RemoteRouterPaths
    let vpn: BoolBox
    let vpnChanges: PassthroughSubject<Bool, Never>
    let opened: URLBox
    let toolsAvailable: BoolBox
    let suiteName: String
}

@MainActor
final class RemoteAccessControllerTests: XCTestCase {

    private func makeHarness(
        autoEnable: Bool = true,
        vpnConnected: Bool = true,
        toolsPresent: Bool = true,
        hosts: String? = nil,
        tools: RemoteRouterTools? = RemoteRouterTools(
            daemon: URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled"),
            cli: URL(fileURLWithPath: "/opt/homebrew/bin/tailscale")
        ),
        configureRunner: (WiredRunner) -> Void = { _ in },
        seedStore: (InMemoryLaunchAgentStore, RemoteRouterPaths) -> Void = { _, _ in },
        loadedLabels: Set<String> = [],
        guardProvider: any RemoteRouterGuardProviding = FakeGuardProvider(),
        configureSettings: (SettingsManager) -> Void = { _ in }
    ) -> Harness {
        let suiteName = "turtlediver.remote.runtime.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let root = URL(fileURLWithPath: "/tmp/td-controller-" + UUID().uuidString.prefix(8).lowercased())
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }

        let settings = SettingsManager(
            preferences: .suite(suiteName),
            secrets: FakeSecrets()
        )
        settings.useTunneling = true
        settings.vpnSliceURLs = ["site.example.com"]
        configureSettings(settings)
        if autoEnable { settings.remoteAccessEnabled = true }

        let runner = WiredRunner()
        configureRunner(runner)
        let store = InMemoryLaunchAgentStore()
        let vpn = BoolBox(vpnConnected)
        let toolsAvailable = BoolBox(toolsPresent)
        let changes = PassthroughSubject<Bool, Never>()
        let opened = URLBox()
        let paths = RemoteRouterPaths(
            supportDirectory: root.appendingPathComponent("remote-router", isDirectory: true),
            launchAgentDirectory: root.appendingPathComponent("LaunchAgents", isDirectory: true)
        )
        seedStore(store, paths)
        runner.attach(store: store, paths: paths)
        runner.seedLoadedLabels(loadedLabels)

        var configuration = RemoteAccessController.Configuration()
        configuration.paths = paths
        configuration.tools = nil
        configuration.locateTools = { toolsAvailable.value ? tools : nil }
        configuration.runner = runner
        configuration.launchAgentStore = store
        configuration.isVPNConnected = { vpn.value }
        configuration.vpnStatusChanges = changes.eraseToAnyPublisher()
        configuration.hostsText = { hosts ?? RemoteAccessFixture.hosts }
        configuration.macLANAddresses = { [] }
        configuration.tunnelIsUp = { _ in true }
        configuration.openURL = { url in opened.append(url) }
        configuration.commandTimeout = 2
        configuration.guardProvider = guardProvider
        configuration.appExecutable = URL(
            fileURLWithPath: "/Applications/TurtleDiver.app/Contents/MacOS/TurtleDiver"
        )
        configuration.toolResolver = { $0 }

        let controller = RemoteAccessController(settings: settings, configuration: configuration)
        controller.signInPollInterval = 0.1
        controller.signInPollDuration = 2
        return Harness(
            controller: controller,
            settings: settings,
            runner: runner,
            store: store,
            paths: paths,
            vpn: vpn,
            vpnChanges: changes,
            opened: opened,
            toolsAvailable: toolsAvailable,
            suiteName: suiteName
        )
    }

    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 8,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), "timed out waiting for: \(description)")
    }

    // MARK: Happy path

    func testEnablingReachesReadyAndEveryTailscaleCallIsScoped() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }

        XCTAssertEqual(harness.controller.routes.count, 2)
        XCTAssertTrue(harness.controller.routes.allSatisfy {
            if case .approved = $0.state { return true }
            return false
        }, "\(harness.controller.routes.map(\.state))")

        XCTAssertEqual(harness.controller.checks.map(\.id), RemoteAccessCheckIDs.all)
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "phone" })?.state, .unknown)
        XCTAssertTrue(harness.controller.checks.first(where: { $0.id == "phone" })?
            .detail.contains("does not verify iPhone setup") == true)
        let toolsCheck = harness.controller.checks.first(where: { $0.id == "tools" })
        XCTAssertEqual(toolsCheck?.state, .ok)
        XCTAssertTrue(toolsCheck?.detail.contains("found") == true)
        XCTAssertFalse(toolsCheck?.detail.localizedCaseInsensitiveContains("version") == true)
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "router" })?.state, .ok)
        XCTAssertTrue(harness.controller.checks.first(where: { $0.id == "router" })?
            .detail.contains("separate router daemon is answering") == true)

        let socketPrefix = "--socket=" + harness.paths.supportDirectory.path + "/"
        XCTAssertFalse(harness.runner.tailscaleCalls.isEmpty)
        for call in harness.runner.tailscaleCalls {
            XCTAssertTrue(call.arguments.first?.hasPrefix(socketPrefix) == true, "\(call.arguments)")
            XCTAssertNotEqual(call.arguments.first, "--socket=" + harness.paths.socketPath)
            XCTAssertFalse(call.executable.contains("Tailscale.app"))
        }
        XCTAssertEqual(harness.runner.advertisedRoutes.sorted(), ["10.0.0.53/32", "10.1.2.3/32"].sorted())
        XCTAssertTrue(harness.settings.remoteRouterWithdrawalOwed, "the durable marker stays while advertised")
    }

    func testUnapprovedRoutesWaitForApproval() async {
        let harness = makeHarness(configureRunner: { $0.configure(approveAutomatically: false) })
        await waitUntil("waiting for approval") { harness.controller.phase == .waitingForApproval }
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "approval" })?.state, .waiting)
        XCTAssertTrue(harness.controller.routes.allSatisfy {
            if case .advertised = $0.state { return true }
            return false
        })
    }

    func testNoEvidenceUsesUnknownAndNeverOk() async {
        let harness = makeHarness(autoEnable: false)
        // The disabled controller starts no router, so every evidence-based row
        // must be unknown rather than a hopeful ok. The legacy-label probe is
        // read-only and starts nothing.
        XCTAssertEqual(harness.controller.phase, .off)
        XCTAssertEqual(harness.controller.checks.map(\.id), RemoteAccessCheckIDs.all)
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "router" })?.state, .unknown)
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "signin" })?.state, .unknown)
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "approval" })?.state, .unknown)
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "phone" })?.state, .unknown)
        XCTAssertTrue(harness.runner.tailscaleCalls.isEmpty)
    }

    func testMissingToolsIsItsOwnPhase() async {
        let harness = makeHarness(tools: nil)
        await waitUntil("tools missing") { harness.controller.phase == .toolsMissing }
        let toolsCheck = harness.controller.checks.first(where: { $0.id == "tools" })
        XCTAssertEqual(toolsCheck?.state, .failed)
        XCTAssertTrue(toolsCheck?.detail.contains("tailscaled") == true)
        XCTAssertTrue(toolsCheck?.detail.contains("tailscale") == true)
        XCTAssertTrue(toolsCheck?.detail.contains("Install Tailscale with Homebrew") == true)
        XCTAssertTrue(harness.runner.tailscaleCalls.isEmpty)
    }

    func testLaunchWithTheFeatureOffStartsNothingAndTouchesNoFiles() async {
        let harness = makeHarness(autoEnable: false)
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(harness.controller.phase, .off)
        XCTAssertTrue(harness.runner.tailscaleCalls.isEmpty, "\(harness.runner.calls)")
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.paths.supportDirectory.path))
        XCTAssertTrue(harness.store.storedPaths.isEmpty)
    }

    func testMissingHostsExplainsTheRealReasonInsteadOfSplitTunneling() async {
        let harness = makeHarness(hosts: "")
        await waitUntil("failed", timeout: 8) {
            if case .failed = harness.controller.phase { return true }
            return false
        }
        if case .failed(let message) = harness.controller.phase {
            XCTAssertTrue(message.contains("vpn-slice"), message)
        }
        XCTAssertNotEqual(harness.controller.phase, .needsSplitTunneling)
    }

    func testSplitTunnelingOffAsksForIt() async {
        let harness = makeHarness(configureSettings: { $0.useTunneling = false })
        await waitUntil("needs split tunneling") { harness.controller.phase == .needsSplitTunneling }
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "vpn" })?.state, .failed)
        XCTAssertFalse(harness.runner.tailscaleCalls.contains { $0.arguments.contains("set") })
    }

    // MARK: Turning it off

    func testDisableWithdrawsBootsOutAndKeepsTheIdentity() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }

        // Give the router an identity file; turning the feature off must not
        // delete it, so re-enabling needs no new sign-in.
        let stateFile = harness.paths.stateFile
        try? Data("identity".utf8).write(to: stateFile)

        harness.controller.setEnabled(false)
        await waitUntil("off") {
            harness.controller.phase == .off && harness.runner.bootoutCount >= 1
        }
        XCTAssertEqual(harness.runner.advertisedRoutes, [])
        XCTAssertFalse(harness.settings.remoteAccessEnabled)
        XCTAssertTrue(FileManager.default.fileExists(atPath: stateFile.path))
        XCTAssertTrue(harness.store.storedPaths.isEmpty)
    }

    func testRemoveRouterLogsOutAndDeletesOnlyItsDirectory() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }
        XCTAssertTrue(FileManager.default.fileExists(atPath: harness.paths.supportDirectory.path))

        await harness.controller.removeRouter()

        XCTAssertEqual(harness.runner.logoutCount, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.paths.supportDirectory.path))
        XCTAssertTrue(harness.store.storedPaths.isEmpty)
        XCTAssertFalse(harness.settings.remoteAccessEnabled)
        XCTAssertEqual(harness.controller.phase, .off)

        // Logout has to happen while the daemon is still running; a bootout
        // first would make it fail and leave the node in the tailnet.
        let calls = harness.runner.calls
        let logoutIndex = calls.firstIndex { $0.executable.hasSuffix("/tailscale")
            && $0.arguments.count > 1 && $0.arguments[1] == "logout" }
        let bootoutIndex = calls.firstIndex { $0.executable.hasSuffix("/launchctl")
            && $0.arguments.first == "bootout" }
        XCTAssertNotNil(logoutIndex)
        XCTAssertNotNil(bootoutIndex)
        if let logoutIndex, let bootoutIndex {
            XCTAssertLessThan(logoutIndex, bootoutIndex)
        }
    }

    func testDisableDuringASlowSyncDoesNotRebootstrapAfterTheStop() async {
        var domains: [String] = []
        for index in 0..<30 { domains.append("site\(index).example.com") }
        let harness = makeHarness(
            configureRunner: { $0.configure(digDelay: 0.05) },
            configureSettings: { $0.vpnSliceURLs = domains }
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        harness.controller.setEnabled(false)
        await waitUntil("stopped", timeout: 6) { harness.runner.bootoutCount >= 1 }
        let bootstrapsAtStop = harness.runner.bootstrapCount

        // Any pass that began before the disable must not start the agent again.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertEqual(harness.runner.bootstrapCount, bootstrapsAtStop)
        XCTAssertTrue(harness.runner.advertisedRoutes.isEmpty)
        XCTAssertTrue(harness.store.storedPaths.isEmpty)
    }

    func testReEnablingWhileTheTeardownIsRunningConverges() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }

        harness.controller.setEnabled(false)
        harness.controller.setEnabled(true)
        await waitUntil("ready again", timeout: 10) { harness.controller.phase == .ready }
        XCTAssertFalse(harness.runner.advertisedRoutes.isEmpty)
    }

    func testResetSwitchesTheFeatureOffAndAwaitsTheTeardown() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }

        await harness.settings.resetAllSettings()

        XCTAssertFalse(harness.settings.remoteAccessEnabled)
        XCTAssertEqual(harness.runner.advertisedRoutes, [])
        XCTAssertGreaterThanOrEqual(harness.runner.bootoutCount, 1)
        XCTAssertFalse(harness.controller.isEnabled)
        XCTAssertEqual(harness.controller.phase, .off)
    }

    func testDisconnectWithdrawsTheRoutes() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }

        harness.vpn.set(false)
        harness.vpnChanges.send(false)
        await waitUntil("withdrawn") {
            harness.controller.phase == .waitingForVPN && harness.runner.advertisedRoutes.isEmpty
        }
        XCTAssertFalse(harness.settings.remoteRouterWithdrawalOwed)
    }

    func testStaleRoutesAreWithdrawnAtLaunchWhenTheVPNDiffers() async {
        let harness = makeHarness(
            autoEnable: false,
            vpnConnected: false,
            configureRunner: { $0.configure(advertised: ["10.9.0.0/24"]) },
            configureSettings: {
                $0.remoteAccessEnabled = true
                $0.remoteRouterWithdrawalOwed = true
            }
        )
        await waitUntil("withdrawn") {
            harness.controller.phase == .waitingForVPN && harness.runner.advertisedRoutes.isEmpty
        }
        XCTAssertFalse(harness.settings.remoteRouterWithdrawalOwed)
    }

    /// A crash skips the quit path, so the router's state file still carries the
    /// previous session's advertised slice and DNS host routes, and the retired
    /// autoload job is already running when the app next opens. Migration must
    /// withdraw that old socket before the managed daemon starts, and the first
    /// preference read from the managed daemon must be the explicitly empty
    /// alpha0 list — even when this session's plan produces the same CIDRs.
    func testRoutesPersistedByACrashAreWithdrawnAtLaunchBeforeTheyAreReused() async {
        let persisted = ["10.0.0.53/32", "10.1.2.3/32"]
        let harness = makeHarness(
            // The retired autoload job is up (launchd started it at login) with
            // the previous session's list in its state.
            configureRunner: { $0.configure(advertised: persisted) },
            seedStore: { store, paths in
                let legacy = RemoteRouterLaunchAgent(
                    daemon: URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled"),
                    paths: paths
                )
                try? store.write(legacy.encoded(), at: paths.legacyPlistURL)
            },
            loadedLabels: [RemoteRouterLaunchAgent.label],
            configureSettings: {
                $0.remoteAccessEnabled = true
                $0.remoteRouterWithdrawalOwed = true
            }
        )
        await waitUntil("first pass finished") {
            harness.controller.phase == .waitingForApproval
                || harness.controller.phase == .ready
        }
        try? await Task.sleep(nanoseconds: 500_000_000)

        let calls = harness.runner.calls
        let legacySocket = harness.paths.socketPath
        let legacyWithdrawal = calls.firstIndex {
            $0.arguments.contains("--socket=" + legacySocket)
                && $0.arguments.contains("--advertise-routes=")
        }
        XCTAssertNotNil(
            legacyWithdrawal,
            "the old socket was never withdrawn: \(calls)"
        )

        let firstManagedDebug = calls.firstIndex {
            $0.arguments.contains(where: {
                $0.hasPrefix("--socket=") && $0 != "--socket=" + legacySocket
            }) && $0.arguments.dropFirst().first == "debug"
        }
        XCTAssertNotNil(
            firstManagedDebug,
            "the managed daemon was never asked for its startup preferences: \(calls)"
        )
        if let legacyWithdrawal, let firstManagedDebug {
            XCTAssertLessThan(
                legacyWithdrawal,
                firstManagedDebug,
                "the persisted advertisement was reused before it was withdrawn"
            )
        }

        let startupPrefs = harness.runner.prefsObservations.first {
            $0.socket != legacySocket
        }
        XCTAssertEqual(
            startupPrefs?.routes,
            [],
            "the first managed-daemon preference read was not empty"
        )
    }

    func testDisconnectDuringASlowSyncWithdrawsAtOnceAndTheStalePassCannotAdvertise() async {
        var domains: [String] = []
        for index in 0..<30 { domains.append("site\(index).example.com") }
        let harness = makeHarness(
            configureRunner: { $0.configure(digDelay: 0.05) },
            configureSettings: { $0.vpnSliceURLs = domains }
        )
        // Let the first pass get into its serial DNS lookups.
        try? await Task.sleep(nanoseconds: 300_000_000)
        let started = Date()
        harness.vpn.set(false)
        harness.vpnChanges.send(false)
        await waitUntil("withdrawn during sync", timeout: 2) {
            harness.runner.advertisedRoutes.isEmpty
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2,
                          "the withdrawal waited for the slow sync")
        // The stale pass must not advertise when it eventually finishes.
        try? await Task.sleep(nanoseconds: 2_000_000_000)
        XCTAssertTrue(harness.runner.advertisedRoutes.isEmpty)
    }

    func testAdvertiseThatFinishesAfterDisconnectIsWithdrawnImmediately() async {
        let harness = makeHarness(configureRunner: { $0.configure(setDelay: 0.4) })
        await waitUntil("advertise started") {
            harness.runner.setRouteArguments.contains { !$0.hasSuffix("--advertise-routes=") }
        }
        harness.vpn.set(false)
        harness.vpnChanges.send(false)
        let started = Date()
        await waitUntil("withdraw after command", timeout: 3) {
            harness.runner.setRouteArguments.last == "--advertise-routes="
                && harness.runner.advertisedRoutes.isEmpty
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 2.5)
    }

    func testFailedAdvertiseAfterDisconnectIsStillWithdrawn() async {
        let harness = makeHarness(
            configureRunner: { $0.configure(setDelay: 0.3, failAdvertise: true) }
        )
        await waitUntil("advertise started") {
            harness.runner.setRouteArguments.contains { !$0.hasSuffix("--advertise-routes=") }
        }
        harness.vpn.set(false)
        harness.vpnChanges.send(false)
        await waitUntil("withdraw after failed advertise", timeout: 3) {
            harness.runner.setRouteArguments.last == "--advertise-routes="
        }
    }

    func testUnsafeStartupPreferencesAreRejectedAndTheRouterStops() async {
        let harness = makeHarness(
            configureRunner: { $0.configure(unsafeDNSAfterBootstrap: true) }
        )
        await waitUntil("rejected") {
            if case .failed = harness.controller.phase { return true }
            return false
        }
        XCTAssertTrue(harness.runner.advertisedRoutes.isEmpty)
        XCTAssertGreaterThanOrEqual(harness.runner.bootoutCount, 1)
        XCTAssertTrue(harness.store.storedPaths.isEmpty)
        if case .failed(let message) = harness.controller.phase {
            XCTAssertFalse(message.isEmpty)
        }
    }

    func testTeardownWithAnUnloadedAgentKeepsTheMarkerWithoutAnError() async {
        let harness = makeHarness(
            autoEnable: false,
            configureSettings: {
                $0.remoteRouterWithdrawalOwed = true
                $0.remoteAccessEnabled = false
            }
        )
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(harness.controller.phase, .off)
        XCTAssertTrue(harness.settings.remoteRouterWithdrawalOwed,
                      "an unloaded agent still remembers its routes; the marker stays")
        XCTAssertTrue(harness.store.storedPaths.isEmpty)
    }

    func testTeardownWithoutASocketAndAFailedStopKeepsTheDebt() async {
        let harness = makeHarness(
            configureRunner: { $0.configure(failBootout: true) }
        )
        await waitUntil("ready") { harness.controller.phase == .ready }
        // A loaded guard whose private owner record was lost: there is no
        // socket to target and no withdrawal command can run.
        try? FileManager.default.removeItem(at: harness.paths.runtimeRecordURL)

        harness.controller.setEnabled(false)
        await waitUntil("stop failed", timeout: 6) {
            if case .failed = harness.controller.phase { return true }
            return false
        }
        XCTAssertEqual(harness.runner.bootoutCount, 0, "the fake refused the bootout")
        XCTAssertTrue(
            harness.settings.remoteRouterWithdrawalOwed,
            "no withdrawal ran and the stop failed; the durable debt must stay"
        )
    }

    func testReEnablingAfterACrashStartsWithAnEmptyManagedDaemon() async {
        let harness = makeHarness(
            autoEnable: false,
            configureRunner: { $0.configure(advertised: ["10.9.0.0/24"]) },
            configureSettings: { $0.remoteRouterWithdrawalOwed = true }
        )
        try? await Task.sleep(nanoseconds: 300_000_000)
        harness.controller.setEnabled(true)
        await waitUntil("ready after re-enable", timeout: 8) { harness.controller.phase == .ready }
        let sets = harness.runner.setRouteArguments
        XCTAssertFalse(sets.isEmpty)
        XCTAssertNotEqual(
            sets.first,
            "--advertise-routes=",
            "a fresh guarded daemon starts empty; no pre-advertise withdrawal is needed: \(sets)"
        )
        XCTAssertTrue(sets.contains { !$0.hasSuffix("--advertise-routes=") })
        XCTAssertEqual(harness.runner.prefsObservations.first?.routes, [])
    }

    func testShutdownKeepsTheMarkerWhenAnInFlightCommandDoesNotFinish() async {
        let harness = makeHarness(configureRunner: { $0.configure(setDelay: 3) })
        await waitUntil("advertise started") {
            harness.runner.setRouteArguments.contains { !$0.hasSuffix("--advertise-routes=") }
        }
        harness.controller.shutdown()
        XCTAssertTrue(harness.settings.remoteRouterWithdrawalOwed)
    }

    func testToolsDisappearingStillBootsOutAndRemovesTheAgent() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }
        harness.toolsAvailable.set(false)
        harness.controller.setEnabled(false)
        await waitUntil("agent removed", timeout: 5) {
            harness.runner.bootoutCount >= 1 && harness.store.storedPaths.isEmpty
        }
        XCTAssertFalse(harness.settings.remoteAccessEnabled)
    }

    /// The tools can vanish between an advertisement and the withdrawal that
    /// follows a VPN loss. That withdrawal cannot build a sync snapshot, but it
    /// must still fail closed through the tool-free lifecycle stop, and it must
    /// keep the durable debt because no withdrawal was confirmed.
    func testWithdrawalWithMissingToolsStopsTheRouterAndKeepsTheDebt() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }
        XCTAssertFalse(harness.runner.advertisedRoutes.isEmpty)

        harness.toolsAvailable.set(false)
        harness.vpn.set(false)
        harness.vpnChanges.send(false)

        await waitUntil("loaded router stopped", timeout: 6) {
            harness.runner.bootoutCount >= 1 && harness.store.storedPaths.isEmpty
        }
        XCTAssertTrue(
            harness.settings.remoteRouterWithdrawalOwed,
            "no withdrawal was confirmed, so the durable debt must stay"
        )
        if case .failed(let message) = harness.controller.phase {
            XCTAssertTrue(message.contains("being stopped"), message)
        } else {
            XCTFail("expected a failed phase, got \(harness.controller.phase)")
        }
    }

    func testInstallingToolsWhileTheAppIsOpenStartsWorking() async {
        let harness = makeHarness(toolsPresent: false)
        await waitUntil("tools missing") { harness.controller.phase == .toolsMissing }
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "tools" })?.state, .failed)

        harness.toolsAvailable.set(true)
        harness.controller.syncNow()
        await waitUntil("ready after tools appear", timeout: 8) {
            harness.controller.phase == .ready
        }
    }

    func testFoundToolsStayUnknownUntilGuardedRuntimeCheckSucceeds() async {
        let harness = makeHarness(autoEnable: false)
        let initialTools = harness.controller.checks.first(where: { $0.id == "tools" })
        XCTAssertEqual(initialTools?.state, .unknown)
        XCTAssertTrue(initialTools?.detail.contains("version not checked yet") == true)

        harness.controller.setEnabled(true)
        await waitUntil("ready after guarded runtime check") { harness.controller.phase == .ready }
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "tools" })?.state, .ok)
    }

    func testUnsupportedVersionIsAnActionableToolsFailureAndClearsAfterRecovery() async {
        let harness = makeHarness(configureRunner: { $0.configure(version: "9.9.9") })
        await waitUntil("unsupported tools version") {
            if case .failed = harness.controller.phase { return true }
            return false
        }

        let tools = harness.controller.checks.first(where: { $0.id == "tools" })
        XCTAssertEqual(tools?.state, .failed)
        XCTAssertTrue(tools?.detail.contains("9.9.9") == true)
        XCTAssertFalse(tools?.detail.localizedCaseInsensitiveContains("CLI version") == true)

        harness.toolsAvailable.set(false)
        harness.controller.syncNow()
        await waitUntil("missing tools take precedence") { harness.controller.phase == .toolsMissing }
        let missingTools = harness.controller.checks.first(where: { $0.id == "tools" })
        XCTAssertEqual(missingTools?.state, .failed)
        XCTAssertTrue(missingTools?.detail.contains("Install Tailscale with Homebrew") == true)

        harness.toolsAvailable.set(true)
        harness.runner.configure(version: "1.106.4")
        harness.controller.syncNow()
        await waitUntil("ready after supported tools return") { harness.controller.phase == .ready }
        XCTAssertEqual(harness.controller.checks.first(where: { $0.id == "tools" })?.state, .ok)
    }

    func testRemoveRouterLogoutFailureStillFinishesAndAdvises() async {
        let harness = makeHarness(configureRunner: { $0.configure(logoutFails: true) })
        await waitUntil("ready") { harness.controller.phase == .ready }
        await harness.controller.removeRouter()
        XCTAssertEqual(harness.controller.phase, .off)
        XCTAssertFalse(FileManager.default.fileExists(atPath: harness.paths.supportDirectory.path))
        XCTAssertTrue(harness.controller.warnings.contains { $0.contains("admin console") })
    }

    func testRefreshDoesNotLeaveReadyForSyncing() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }
        var phases: [RemoteAccessPhase] = []
        let subscription = harness.controller.$phase
            .sink { phases.append($0) }
        defer { subscription.cancel() }

        harness.controller.syncNow()
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertFalse(phases.contains(.syncing), "\(phases)")
        XCTAssertEqual(harness.controller.phase, .ready)
    }

    /// A pass that runs out of its DNS budget has not been cancelled by a
    /// disable or a VPN loss; its generation is still current. Treating that
    /// as a cancellation left the previous advertisement up indefinitely, so
    /// the expiry must reach the main actor and withdraw what is advertised.
    func testDNSDeadlineExpiryWithdrawsThePreviousAdvertisement() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }
        XCTAssertFalse(harness.runner.advertisedRoutes.isEmpty)

        harness.controller.dnsPassBudget = 0
        harness.controller.syncNow()

        await waitUntil("previous advertisement withdrawn") {
            harness.runner.advertisedRoutes.isEmpty
                && !harness.settings.remoteRouterWithdrawalOwed
        }
        XCTAssertEqual(harness.runner.setRouteArguments.last, "--advertise-routes=")
        await waitUntil("lookups retry on the next pass") {
            harness.controller.phase == .starting
        }
    }

    func testVpnCheckClaimsVpnSliceOnlyWhenTheTunnelWasFound() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }
        let detail = harness.controller.checks.first(where: { $0.id == "vpn" })?.detail ?? ""
        XCTAssertTrue(detail.contains("vpn-slice"))
    }

    // MARK: Quit

    func testShutdownWithdrawsSynchronouslyAndClearsTheMarker() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }
        XCTAssertTrue(harness.settings.remoteRouterWithdrawalOwed)

        harness.controller.shutdown()

        XCTAssertEqual(harness.runner.advertisedRoutes, [])
        XCTAssertFalse(harness.settings.remoteRouterWithdrawalOwed)
    }

    func testFailedWithdrawalLeavesTheMarkerForTheNextLaunch() async {
        let harness = makeHarness(configureRunner: { $0.configure(failWithdraw: true) })
        // Without approval the daemon still advertises, so the marker is set
        // and the app is in waitingForApproval.
        await waitUntil("advertised") { !harness.runner.advertisedRoutes.isEmpty }

        harness.controller.shutdown()

        XCTAssertTrue(harness.settings.remoteRouterWithdrawalOwed)
        XCTAssertFalse(harness.runner.advertisedRoutes.isEmpty)
    }

    func testARefusedWithdrawalIsNotRetriedInATightLoop() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }
        harness.runner.configure(failWithdraw: true)
        harness.vpn.set(false)
        harness.vpnChanges.send(false)
        try? await Task.sleep(nanoseconds: 1_500_000_000)

        let withdrawals = harness.runner.setRouteArguments.filter { $0 == "--advertise-routes=" }.count
        XCTAssertGreaterThanOrEqual(withdrawals, 1)
        XCTAssertLessThanOrEqual(withdrawals, 2)
        XCTAssertTrue(harness.settings.remoteRouterWithdrawalOwed)

        // Sync Now is the user's way past the back-off.
        harness.runner.configure(failWithdraw: false)
        harness.controller.syncNow()
        await waitUntil("withdrawn") { harness.runner.advertisedRoutes.isEmpty }
    }

    func testSyncNowClearsTheAdvertiseBackOff() async {
        let harness = makeHarness(configureRunner: { $0.configure(failAdvertise: true) })
        await waitUntil("failed") {
            if case .failed = harness.controller.phase { return true }
            return false
        }
        harness.runner.configure(failAdvertise: false)
        harness.controller.syncNow()
        await waitUntil("ready") { harness.controller.phase == .ready }
    }

    func testVPNLossWhileOffNeitherLoopsNorShowsAnError() async {
        let harness = makeHarness(
            autoEnable: false,
            configureSettings: { $0.remoteRouterWithdrawalOwed = true }
        )
        try? await Task.sleep(nanoseconds: 400_000_000)
        harness.vpn.set(false)
        harness.vpnChanges.send(false)
        try? await Task.sleep(nanoseconds: 600_000_000)
        XCTAssertEqual(harness.controller.phase, .off)
        XCTAssertTrue(harness.runner.tailscaleCalls.isEmpty)
        XCTAssertTrue(harness.settings.remoteRouterWithdrawalOwed)
    }

    func testRemovingARouterThatWasNeverSetUpGivesNoAdvice() async {
        let harness = makeHarness(autoEnable: false)
        await harness.controller.removeRouter()
        XCTAssertEqual(harness.controller.phase, .off)
        XCTAssertEqual(harness.runner.logoutCount, 0)
        XCTAssertTrue(harness.controller.warnings.isEmpty)
    }

    // MARK: Sign-in

    func testSignInProducesAnHttpsPageAndNeverUpsAgain() async {
        let harness = makeHarness(
            configureRunner: {
                $0.configure(
                    backendState: "NeedsLogin",
                    authURL: "https://login.example.com/session",
                    upSignsIn: false
                )
            },
            configureSettings: { $0.remoteAccessEnabled = false }
        )
        harness.settings.remoteAccessEnabled = true
        harness.controller.setEnabled(true)
        await waitUntil("needs sign in") { harness.controller.phase == .needsSignIn }
        XCTAssertFalse(harness.controller.canOpenSignIn)

        harness.controller.beginSignIn()
        await waitUntil("sign-in page") { harness.controller.canOpenSignIn }
        XCTAssertEqual(harness.runner.upCount, 1)

        harness.controller.openSignInPage()
        XCTAssertEqual(harness.opened.captured.map(\.absoluteString), ["https://login.example.com/session"])

        // No key, state or URL is ever shown in the check list.
        for check in harness.controller.checks {
            XCTAssertFalse(check.detail.contains("login.example.com"))
        }
    }

    func testUpExitingNonZeroWhileWaitingForTheBrowserStillYieldsThePage() async {
        let harness = makeHarness(
            configureRunner: {
                $0.configure(
                    backendState: "NeedsLogin",
                    authURL: "https://login.example.com/session",
                    upSignsIn: false,
                    upFails: true
                )
            }
        )
        await waitUntil("needs sign in") { harness.controller.phase == .needsSignIn }

        harness.controller.beginSignIn()
        await waitUntil("up attempted") { harness.runner.upCount == 1 }
        await waitUntil("sign-in page") { harness.controller.canOpenSignIn }
        XCTAssertEqual(
            harness.opened.captured,
            [],
            "the page is only opened by openSignInPage"
        )
        harness.controller.openSignInPage()
        XCTAssertEqual(harness.opened.captured.count, 1)
        for check in harness.controller.checks {
            XCTAssertFalse(check.detail.contains("waiting for login"), "CLI output must not leak")
        }
    }

    func testMachineApprovalWaitsForTheDeviceItself() async {
        let harness = makeHarness(
            configureRunner: { $0.configure(backendState: "NeedsMachineAuth") }
        )
        await waitUntil("machine approval") { harness.controller.phase == .waitingForApproval }
        let signin = harness.controller.checks.first(where: { $0.id == "signin" })
        XCTAssertEqual(signin?.state, .waiting)
        XCTAssertTrue(signin?.detail.lowercased().contains("device itself") == true)

        harness.controller.beginSignIn()
        try? await Task.sleep(nanoseconds: 500_000_000)
        XCTAssertEqual(harness.runner.upCount, 0, "NeedsMachineAuth is not a new sign-in")
    }

    func testNoStateIsStartingNotNeedsSignIn() async {
        let harness = makeHarness(
            configureRunner: { $0.configure(backendState: "NoState") }
        )
        await waitUntil("starting") { harness.controller.phase == .starting }
        XCTAssertFalse(harness.controller.canOpenSignIn)
    }

    func testSignedInStatusClearsThePage() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }
        XCTAssertFalse(harness.controller.canOpenSignIn)
    }

    func testANonHttpsSignInPageIsNotOpened() async {
        let harness = makeHarness(
            configureRunner: {
                $0.configure(
                    backendState: "NeedsLogin",
                    authURL: "http://login.example.com/session",
                    upSignsIn: false
                )
            }
        )
        await waitUntil("needs sign in") { harness.controller.phase == .needsSignIn }

        harness.controller.beginSignIn()
        await waitUntil("poll finished") { harness.runner.upCount == 1 }
        try? await Task.sleep(nanoseconds: 1_200_000_000)

        XCTAssertFalse(harness.controller.canOpenSignIn)
        harness.controller.openSignInPage()
        XCTAssertTrue(harness.opened.captured.isEmpty)
    }

    func testBeginSignInDoesNotUseUpWhenAlreadyRunning() async {
        let harness = makeHarness()
        await waitUntil("ready") { harness.controller.phase == .ready }

        harness.controller.beginSignIn()
        try? await Task.sleep(nanoseconds: 800_000_000)

        XCTAssertEqual(harness.runner.upCount, 0)
    }

    // MARK: Settings

    func testSharedControllerIsInertUnderXCTest() {
        // The shared instance must not touch the app's real preferences, the
        // real Application Support folder, launchctl or tailscale in a test
        // process. It is built on a disposable suite and a configuration with
        // no paths, tools or writer, so it can only report itself off.
        let suite = "turtlediver.remote.shared.under-test"
        UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        addTeardownBlock { UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite) }

        let shared = RemoteAccessController.shared
        XCTAssertFalse(shared.isEnabled)
        XCTAssertEqual(shared.phase, .off)
        XCTAssertTrue(shared.routes.isEmpty)
    }

    func testSettingsPersistRemoteAccessAndMainSection() {
        let suiteName = "turtlediver.remote.settings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let first = SettingsManager(preferences: .suite(suiteName), secrets: FakeSecrets())
        XCTAssertFalse(first.remoteAccessEnabled)
        XCTAssertEqual(first.mainSection, "")
        first.remoteAccessEnabled = true
        first.mainSection = "devices"

        let second = SettingsManager(preferences: .suite(suiteName), secrets: FakeSecrets())
        XCTAssertTrue(second.remoteAccessEnabled)
        XCTAssertEqual(second.mainSection, "devices")
    }

    /// Fresh install: no update preference has ever been written, and an absent
    /// key is not the answer "off". Reading the default must also not create the
    /// key, so a first launch leaves the plist as empty as it found it.
    func testAFreshInstallChecksForUpdatesAndUsesTheSystemTheme() {
        let suiteName = "turtlediver.settings.fresh.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let settings = SettingsManager(preferences: .suite(suiteName), secrets: FakeSecrets())

        XCTAssertTrue(settings.updatesCheckEnabled,
                      "an install that never answered must still be told about updates")
        XCTAssertEqual(settings.theme.rawValue, AppTheme.system.rawValue)
        XCTAssertNil(defaults.object(forKey: "updatesCheckEnabled"),
                     "reading the default must not write it")
    }

    /// Upgrade: an existing install has answered, and an answer of `false` must
    /// survive. `bool(forKey:)` cannot tell it apart from an absent key, which is
    /// exactly why the opt-out flags read through `object(forKey:)`.
    func testAnUpgradeKeepsAStoredUpdatesOffAndAStoredTheme() {
        let suiteName = "turtlediver.settings.upgrade.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set(false, forKey: "updatesCheckEnabled")
        defaults.set("dark", forKey: "appTheme")

        let settings = SettingsManager(preferences: .suite(suiteName), secrets: FakeSecrets())

        XCTAssertFalse(settings.updatesCheckEnabled,
                       "an explicit off is an answer, not an absent key")
        XCTAssertEqual(settings.theme.rawValue, AppTheme.dark.rawValue)
    }

    /// Upgrade across the bundle-identifier rename: what the launch migration
    /// copies out of a legacy domain is what a manager built on the current
    /// domain must read back. The domain-migration suite proves the copy; this
    /// proves the two halves meet at the same keys.
    func testMigratedLegacySettingsAreReadByANewManager() {
        let legacyName = "turtlediver.settings.legacy.migration.\(UUID().uuidString)"
        let suiteName = "turtlediver.settings.current.migration.\(UUID().uuidString)"
        let legacy = UserDefaults(suiteName: legacyName)!
        let current = UserDefaults(suiteName: suiteName)!
        legacy.removePersistentDomain(forName: legacyName)
        current.removePersistentDomain(forName: suiteName)
        addTeardownBlock {
            legacy.removePersistentDomain(forName: legacyName)
            current.removePersistentDomain(forName: suiteName)
        }

        legacy.set("vpn.example.com", forKey: "vpnHost")
        legacy.set(false, forKey: "updatesCheckEnabled")
        legacy.set(SettingsRoute.advanced.rawValue, forKey: "settingsPane")
        legacy.synchronize()

        let copied = SettingsDomainMigration.copyLegacyDomains(into: current, from: [legacyName])
        XCTAssertTrue(copied.contains("vpnHost"), "the legacy domain was not found: \(copied)")

        let settings = SettingsManager(preferences: .suite(suiteName), secrets: FakeSecrets())

        XCTAssertEqual(settings.vpnHost, "vpn.example.com")
        XCTAssertFalse(settings.updatesCheckEnabled)
        XCTAssertEqual(settings.settingsPane, SettingsRoute.advanced.rawValue)
    }
}
