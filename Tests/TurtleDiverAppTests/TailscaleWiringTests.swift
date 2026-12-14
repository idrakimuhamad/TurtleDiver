import XCTest
import Foundation
import Darwin
@testable import TurtleDiverAppGlue
import TurtleDiverCore
import TurtleDiverEngine
import TurtleDiverRules
import TurtleDiverSystem

// MARK: - Controller wiring for the two Tailscale modes
//
// These tests drive `EngineController` through the tailnet listener and the
// exit-node switch with an injected CLI path and a fake command runner, so no
// test ever invokes the real `tailscale` binary or touches this machine's
// Tailscale configuration. The harness mirrors `ShareWithDeviceTests`: a
// disposable profile directory, a throwaway `UserDefaults` suite, per-test
// ports, an in-memory secret store and a stub tunnel.

@MainActor
final class TailscaleWiringTests: XCTestCase {

    // MARK: - Fakes

    /// In-memory `SecretStore`; the Keychain is never opened.
    private final class FakeSecrets: SecretStore, @unchecked Sendable {
        private let lock = NSLock()
        private var items: [String: String] = [:]

        var storedPassword: String? {
            lock.lock(); defer { lock.unlock() }
            return items[KeychainHelper.sharePasswordAccount]
        }

        func retrieve(account: String) -> String? {
            lock.lock(); defer { lock.unlock() }
            return items[account]
        }

        func store(password: String, account: String) {
            lock.lock(); defer { lock.unlock() }
            items[account] = password
        }

        func delete(account: String) {
            lock.lock(); defer { lock.unlock() }
            items.removeValue(forKey: account)
        }

        func lookup(account: String) -> SecretLookup {
            lock.lock(); defer { lock.unlock() }
            return items[account].map(SecretLookup.value) ?? .missing
        }

        func storeReportingFailure(password: String, account: String) -> Bool {
            store(password: password, account: account)
            return true
        }
    }

    /// Answers `networksetup` without shelling out.
    private final class SilentRunner: NetworkSetupRunning, @unchecked Sendable {
        func run(arguments: [String]) throws -> String {
            switch arguments.first {
            case "-listallnetworkservices":
                return "Wi-Fi\n"
            case "-getwebproxy", "-getsecurewebproxy", "-getsocksfirewallproxy":
                return "Enabled: No\nServer: \nPort: 0\nAuthenticated Proxy Enabled: 0\n"
            default:
                return ""
            }
        }
    }

    /// Records every `tailscale` invocation and answers from values the test
    /// sets. Lock-protected because the controller runs it off the main actor.
    private final class RecordingRunner: TailscaleCommandRunning, @unchecked Sendable {
        struct Call: Equatable, Sendable {
            let executable: String
            let arguments: [String]
        }

        private let lock = NSLock()
        private var storedCalls: [Call] = []
        private var _statusJSON = "{}"
        private var _whoisOwners: [String: Int64] = [:]
        private var _setSucceeds = true
        private var _setFailureMessage = "not permitted"
        private var _failWithdraw = false
        private var _enableDelay: TimeInterval = 0
        private var _statusError: TailscaleCommandError?
        private var _finishedSets = 0

        var calls: [Call] {
            lock.lock(); defer { lock.unlock() }
            return storedCalls
        }

        /// `set` invocations that have already returned, successfully or not.
        var finishedSetCalls: Int {
            lock.lock(); defer { lock.unlock() }
            return _finishedSets
        }

        var statusJSON: String {
            get { lock.lock(); defer { lock.unlock() }; return _statusJSON }
            set { lock.lock(); _statusJSON = newValue; lock.unlock() }
        }

        var whoisOwners: [String: Int64] {
            get { lock.lock(); defer { lock.unlock() }; return _whoisOwners }
            set { lock.lock(); _whoisOwners = newValue; lock.unlock() }
        }

        var setSucceeds: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _setSucceeds }
            set { lock.lock(); _setSucceeds = newValue; lock.unlock() }
        }

        var setFailureMessage: String {
            get { lock.lock(); defer { lock.unlock() }; return _setFailureMessage }
            set { lock.lock(); _setFailureMessage = newValue; lock.unlock() }
        }

        /// When true, only `--advertise-exit-node=false` is refused, so a test
        /// can exercise a failed withdrawal while the advertise still works.
        var failWithdraw: Bool {
            get { lock.lock(); defer { lock.unlock() }; return _failWithdraw }
            set { lock.lock(); _failWithdraw = newValue; lock.unlock() }
        }

        /// Artificial delay for a `...=true` command, to leave it in flight when
        /// `shutdown()` is called.
        var enableDelay: TimeInterval {
            get { lock.lock(); defer { lock.unlock() }; return _enableDelay }
            set { lock.lock(); _enableDelay = newValue; lock.unlock() }
        }

        /// When set, `status` throws it instead of answering, so a test can
        /// exercise a timeout without a real deadline.
        var statusError: TailscaleCommandError? {
            get { lock.lock(); defer { lock.unlock() }; return _statusError }
            set { lock.lock(); _statusError = newValue; lock.unlock() }
        }

        var setCalls: [Call] {
            calls.filter { $0.arguments.first == "set" }
        }

        func calls(matching arguments: [String]) -> [Call] {
            calls.filter { $0.arguments == arguments }
        }

        func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> TailscaleCommandResult {
            lock.lock()
            storedCalls.append(Call(executable: executable.path, arguments: arguments))
            lock.unlock()

            switch arguments.first {
            case "status":
                if let error = statusError { throw error }
                return result(stdout: statusJSON)
            case "whois":
                let address = arguments.last ?? ""
                guard let owner = whoisOwners[address] else {
                    throw TailscaleCommandError.failed(status: 1, message: "no node for \(address)")
                }
                return result(stdout: "{\"Node\":{\"User\":\(owner)}}")
            case "set":
                defer { lock.lock(); _finishedSets += 1; lock.unlock() }
                if arguments.contains(where: { $0.hasSuffix("=true") }) {
                    let delay = enableDelay
                    if delay > 0 { Thread.sleep(forTimeInterval: delay) }
                }
                if failWithdraw, arguments.contains(where: { $0.hasSuffix("=false") }) {
                    throw TailscaleCommandError.failed(status: 1, message: setFailureMessage)
                }
                guard setSucceeds else {
                    throw TailscaleCommandError.failed(status: 1, message: setFailureMessage)
                }
                return result(stdout: "")
            default:
                return result(stdout: "")
            }
        }

        private func result(stdout: String) -> TailscaleCommandResult {
            TailscaleCommandResult(terminationStatus: 0, timedOut: false, stdout: stdout, stderr: "")
        }

        /// Builds the subset of `status --json` the controller reads.
        static func statusJSON(
            state: String = "Running",
            userID: Int64 = 7,
            ipv4: String? = nil,
            dnsName: String? = "mac.tailnet.ts.net.",
            exitNodeOption: Bool = false
        ) -> String {
            var fields = ["\"UserID\":\(userID)"]
            if let ipv4 { fields.append("\"TailscaleIPs\":[\"\(ipv4)\"]") }
            if let dnsName { fields.append("\"DNSName\":\"\(dnsName)\"") }
            fields.append("\"ExitNodeOption\":\(exitNodeOption)")
            return "{\"BackendState\":\"\(state)\",\"Self\":{\(fields.joined(separator: ","))}}"
        }
    }

    private struct Harness {
        let controller: EngineController
        let manager: ProfileManager
        let settings: SettingsManager
        let tunnel: StubTunnelStatus
        let runner: RecordingRunner
        let suiteName: String
    }

    /// Distinct high ports per harness so tests never fight each other (or a
    /// stray service) for a listener.
    private static var portCounter = 19100
    private static func nextPorts() -> (http: Int, socks: Int) {
        portCounter += 2
        return (portCounter, portCounter + 1)
    }

    private func makeHarness(
        lanAddress: @escaping ([String]) -> String?,
        cliPath: @escaping @Sendable () -> String? = { "/usr/local/bin/tailscale" },
        runner: RecordingRunner = RecordingRunner(),
        timeout: TimeInterval = 3,
        configure: (SettingsManager) -> Void = { _ in }
    ) -> Harness {
        let suiteName = "turtlediver.tailscale.tests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        addTeardownBlock { defaults.removePersistentDomain(forName: suiteName) }

        let directory = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("tailscale-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }

        let manager = ProfileManager(profilesDirectory: directory, defaults: defaults)
        let ports = Self.nextPorts()
        var profile = manager.activeProfile
        profile.general.httpListen = "127.0.0.1:\(ports.http)"
        profile.general.socks5Listen = "127.0.0.1:\(ports.socks)"
        profile.general.systemProxy = false
        _ = manager.saveAndActivate(profile)

        let secrets = FakeSecrets()
        let settings = SettingsManager(preferences: .suite(suiteName), secrets: secrets)
        configure(settings)

        let systemProxy = SystemProxyManager(
            runner: SilentRunner(),
            defaults: defaults,
            snapshotURL: directory.appendingPathComponent("proxy-snapshot.json")
        )
        let tunnel = StubTunnelStatus()
        let controller = EngineController(
            profileManager: manager,
            settings: settings,
            systemProxy: systemProxy,
            secrets: secrets,
            tunnel: tunnel,
            lanAddress: lanAddress,
            tailscaleCLIPath: cliPath,
            tailscaleRunner: runner,
            tailscaleTimeout: timeout
        )
        return Harness(
            controller: controller,
            manager: manager,
            settings: settings,
            tunnel: tunnel,
            runner: runner,
            suiteName: suiteName
        )
    }

    /// Polls a main-actor condition while yielding so Combine-delivered changes
    /// (hops onto the main queue) and detached command tasks can land.
    private func waitUntil(
        _ description: String,
        timeout: TimeInterval = 5,
        _ condition: () -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        XCTAssertTrue(condition(), "timed out waiting for: \(description)")
    }

    private func isShareFailed(_ state: ShareState) -> Bool {
        if case .failed = state { return true }
        return false
    }

    private func isExitNodeFailed(_ state: ExitNodeState) -> Bool {
        if case .failed = state { return true }
        return false
    }

    /// The tailnet listener is up and has a PAC URL to hand out.
    private func isTailnetServing(_ h: Harness) -> Bool {
        guard case .active = h.controller.tailnetShareState else { return false }
        return h.controller.engine.tailnetSharingAddress != nil && h.controller.tailnetPACURL != nil
    }

    /// Brings up an active tailnet listener with the periodic status loop parked
    /// on a long interval, so only the test's manual reconciles issue queries.
    private func activeTailnetHarness() async throws -> (Harness, String, Int) {
        guard let address = Self.nonLoopbackIPv4() else {
            throw XCTSkip("no non-loopback IPv4 address to bind the tailnet listener")
        }
        let h = makeHarness(lanAddress: { _ in nil })
        h.controller.tailscaleStatusRefreshInterval = 3600
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: address)
        h.controller.setEngineEnabled(true)
        XCTAssertTrue(h.controller.engineRunning, h.controller.lastError ?? "")
        h.tunnel.set(.connected)
        h.settings.shareWithDevice = true

        await waitUntil("an active tailnet listener") {
            if case .active = h.controller.tailnetShareState { return true }
            return false
        }
        if case .failed(let message) = h.controller.tailnetShareState {
            throw XCTSkip("could not bind the tailnet listener on \(address): \(message)")
        }
        return (h, address, try XCTUnwrap(h.controller.httpPort))
    }

    /// Expire the cache for one synchronous reconcile only. Yielding before
    /// restoring the interval lets path or settings changes spend extra timeouts.
    private func answerNextStatus(_ h: Harness) async {
        guard isStatusQueryInFlight(h) == false else {
            return XCTFail("Expected an idle controller; tailscaleStatusInFlight was true or unavailable")
        }

        let before = h.runner.calls(matching: ["status", "--json"]).count
        let parkedInterval = h.controller.tailscaleStatusRefreshInterval
        h.controller.tailscaleStatusRefreshInterval = 0
        h.controller.reconcileSharing()
        h.controller.tailscaleStatusRefreshInterval = parkedInterval

        XCTAssertEqual(isStatusQueryInFlight(h), true, "the manual reconcile must start a query")
        // The runner records issuance, not completion. applyTailscaleStatus clears
        // this flag and finishes reconciling in the same main-actor turn.
        await waitUntil("the status answer to be applied") {
            isStatusQueryInFlight(h) == false
        }
        XCTAssertEqual(
            h.runner.calls(matching: ["status", "--json"]).count,
            before + 1,
            "one status query per answer: \(h.runner.calls)"
        )
    }

    private func isStatusQueryInFlight(_ h: Harness) -> Bool? {
        Mirror(reflecting: h.controller).children
            .first { $0.label == "tailscaleStatusInFlight" }?.value as? Bool
    }

    private func isExitNodeCommandInFlight(_ h: Harness) -> Bool {
        Mirror(reflecting: h.controller).children
            .first { $0.label == "exitNodeCommandInFlight" }?.value as? Bool ?? false
    }

    /// The machine's own non-loopback IPv4 (copied from `TailnetShareTests`):
    /// the only address a tailnet listener can actually bind here.
    private static func nonLoopbackIPv4() -> String? {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return nil }
        defer { freeifaddrs(addrs) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0,
                  let sa = entry.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) else {
                continue
            }
            let addr = UnsafeRawPointer(sa).assumingMemoryBound(to: sockaddr_in.self).pointee
            var sin = addr.sin_addr
            var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil else { continue }
            let text = String(cString: buffer)
            if text.hasPrefix("169.254.") { continue }
            return text
        }
        return nil
    }

    /// Sends one raw HTTP request to `host:port` and returns everything read
    /// until the peer closes (or the socket timeout fires). Used to exercise
    /// the tailnet listener's admission over a real connection.
    private func rawRequest(host: String, port: Int, _ request: String) -> String {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return "" }
        defer { close(fd) }

        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(UInt16(port).bigEndian)
        address.sin_addr.s_addr = inet_addr(host)

        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let connected = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0 else { return "" }

        _ = request.withCString { send(fd, $0, strlen($0), 0) }

        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let count = recv(fd, &buffer, buffer.count, 0)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return String(decoding: data, as: UTF8.self)
    }

    // MARK: - Installing / not installing

    /// No CLI: neither mode shows anything, and no `tailscale` command is ever
    /// run — not even a status query.
    func testNoCLIPathRunsNoCommandsAndReportsNotInstalled() async {
        let h = makeHarness(lanAddress: { _ in "127.0.0.3" }, cliPath: { nil })
        h.controller.setEngineEnabled(true)
        XCTAssertTrue(h.controller.engineRunning, h.controller.lastError ?? "")
        h.tunnel.set(.connected)
        h.settings.shareWithDevice = true

        await waitUntil("tailnet not installed") {
            h.controller.tailnetShareState == .notInstalled
        }

        h.settings.shareWithDevice = false
        h.settings.tailscaleExitNode = true
        await waitUntil("exit node not installed") {
            h.controller.exitNodeState == .notInstalled
        }

        XCTAssertTrue(h.runner.calls.isEmpty, "no command may run without a CLI: \(h.runner.calls)")
    }

    /// With both switches off the controller never even asks Tailscale for its
    /// status.
    func testBothSwitchesOffNeverRunsStatus() async {
        let h = makeHarness(lanAddress: { _ in nil })
        try? await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertTrue(h.runner.calls.isEmpty, "unexpected command: \(h.runner.calls)")
    }

    // MARK: - Mode A: share over the tailnet

    func testStatusStoppedReportsTailscaleNotRunning() async {
        let h = makeHarness(lanAddress: { _ in "127.0.0.3" })
        h.runner.statusJSON = RecordingRunner.statusJSON(state: "Stopped", ipv4: nil)
        h.controller.setEngineEnabled(true)
        XCTAssertTrue(h.controller.engineRunning, h.controller.lastError ?? "")
        h.tunnel.set(.connected)
        h.settings.shareWithDevice = true

        await waitUntil("tailscale not running") {
            h.controller.tailnetShareState == .tailscaleNotRunning
        }
    }

    /// A running daemon with an address yields an active listener at the
    /// MagicDNS name, on the loopback HTTP port, and a PAC URL carrying the same
    /// password-derived token as the LAN share.
    func testActiveTailnetListenerUsesMagicDNSAndTheLoopbackPort() async throws {
        guard let address = Self.nonLoopbackIPv4() else {
            throw XCTSkip("no non-loopback IPv4 address to bind the tailnet listener")
        }
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: address)
        h.controller.setEngineEnabled(true)
        XCTAssertTrue(h.controller.engineRunning, h.controller.lastError ?? "")
        h.tunnel.set(.connected)
        h.settings.shareWithDevice = true

        await waitUntil("an active tailnet listener") {
            switch h.controller.tailnetShareState {
            case .active, .failed: return true
            default: return false
            }
        }
        if case .failed(let message) = h.controller.tailnetShareState {
            throw XCTSkip("could not bind the tailnet listener on \(address): \(message)")
        }

        let port = try XCTUnwrap(h.controller.httpPort)
        XCTAssertEqual(
            h.controller.tailnetShareState,
            .active(host: address, port: port, pacHost: "mac.tailnet.ts.net")
        )
        XCTAssertEqual(h.controller.engine.tailnetSharingAddress?.host, address)
        XCTAssertEqual(h.controller.engine.tailnetSharingAddress?.port, port)

        let pacURL = try XCTUnwrap(h.controller.tailnetPACURL)
        XCTAssertTrue(pacURL.hasPrefix("http://mac.tailnet.ts.net:\(port)/"), pacURL)

        let password = try XCTUnwrap(h.controller.sharePassword)
        let lanURL = SharePACGenerator.pacURL(host: "127.0.0.3", port: port, password: password)
        XCTAssertEqual(URL(string: pacURL)?.path, URL(string: lanURL)?.path,
                       "the tailnet URL must carry the same token as the LAN URL")
    }

    /// A same-user peer is admitted; a different user's peer is forbidden with
    /// 403 and recorded. `whois` is asked about the address the connection
    /// actually came from.
    func testTailnetAdmissionDistinguishesUsersOverTheWire() async throws {
        guard let address = Self.nonLoopbackIPv4() else {
            throw XCTSkip("no non-loopback IPv4 address to bind the tailnet listener")
        }

        func startHarness(owner: Int64) async throws -> (Harness, Int) {
            let h = makeHarness(lanAddress: { _ in nil })
            h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: address)
            h.runner.whoisOwners = [address: owner]
            h.controller.setEngineEnabled(true)
            XCTAssertTrue(h.controller.engineRunning, h.controller.lastError ?? "")
            h.tunnel.set(.connected)
            h.settings.shareWithDevice = true
            await waitUntil("an active tailnet listener") {
                if case .active = h.controller.tailnetShareState { return true }
                return false
            }
            if case .failed(let message) = h.controller.tailnetShareState {
                throw XCTSkip("could not bind the tailnet listener on \(address): \(message)")
            }
            return (h, try XCTUnwrap(h.controller.httpPort))
        }

        let request = "CONNECT 127.0.0.1:1 HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n"

        let (sameUser, samePort) = try await startHarness(owner: 7) // equals Self.UserID
        let admitted = rawRequest(host: address, port: samePort, request)
        XCTAssertFalse(admitted.contains("403"), "a same-user peer must be admitted, got: \(admitted)")
        XCTAssertFalse(admitted.contains("407"), "a same-user peer needs no credentials, got: \(admitted)")
        XCTAssertTrue(sameUser.runner.calls(matching: ["whois", "--json", address]).count >= 1,
                      "whois must be asked about the peer address")
        XCTAssertTrue(sameUser.controller.shareRefusedClients.isEmpty)

        let (otherUser, otherPort) = try await startHarness(owner: 8)
        let refused = rawRequest(host: address, port: otherPort, request)
        XCTAssertTrue(refused.contains("403"), "a different-user peer must be forbidden, got: \(refused)")
        XCTAssertFalse(refused.contains("Proxy-Authenticate"),
                       "the tailnet must not ask for a password: \(refused)")
        await waitUntil("the refused client to be recorded") {
            otherUser.controller.shareRefusedClients.contains { $0.address == address }
        }
    }

    /// Renaming the Mac, or toggling MagicDNS, changes the PAC host without
    /// changing the bound address or port. The listener must restart: keeping it
    /// would leave a setup URL and a PAC that name a host nothing answers for.
    func testChangedPACHostRestartsTheListener() async throws {
        let (h, address, port) = try await activeTailnetHarness()
        let originalURL = try XCTUnwrap(h.controller.tailnetPACURL)
        XCTAssertTrue(originalURL.hasPrefix("http://mac.tailnet.ts.net:\(port)/"), originalURL)

        h.runner.statusJSON = RecordingRunner.statusJSON(
            ipv4: address, dnsName: "renamed.tailnet.ts.net."
        )
        await answerNextStatus(h)

        await waitUntil("the renamed PAC host to be published") {
            h.controller.tailnetPACURL?.hasPrefix("http://renamed.tailnet.ts.net:\(port)/") == true
        }
        XCTAssertEqual(
            h.controller.tailnetShareState,
            .active(host: address, port: port, pacHost: "renamed.tailnet.ts.net")
        )
        XCTAssertEqual(h.controller.engine.tailnetSharingAddress?.host, address)
        XCTAssertEqual(h.controller.engine.tailnetSharingAddress?.port, port)
    }

    /// One slow `status` answer (polled every 30 s) must not tear down the
    /// listener and every live connection. Two consecutive timeouts are
    /// tolerated, and a success resets the count.
    func testStatusTimeoutsAreToleratedTwice() async throws {
        let (h, address, port) = try await activeTailnetHarness()
        h.runner.whoisOwners = [address: 7] // Self.UserID from the status fixture

        h.runner.statusError = .timedOut
        await answerNextStatus(h)
        XCTAssertTrue(isTailnetServing(h), "the first timeout must keep the share")

        await answerNextStatus(h)
        XCTAssertTrue(isTailnetServing(h), "the second timeout must keep the share")

        let request = "CONNECT 127.0.0.1:1 HTTP/1.1\r\nHost: 127.0.0.1:1\r\n\r\n"
        let admitted = rawRequest(host: address, port: port, request)
        XCTAssertFalse(admitted.contains("403"),
                       "the owner's identity must survive a tolerated timeout: \(admitted)")

        // A success resets the count, so two more timeouts are tolerated again.
        h.runner.statusError = nil
        await answerNextStatus(h)
        h.runner.statusError = .timedOut
        await answerNextStatus(h)
        await answerNextStatus(h)
        XCTAssertTrue(isTailnetServing(h), "a success must reset the timeout count")
    }

    /// The third consecutive timeout behaves as today: the status is dropped and
    /// the listener goes with it.
    func testThirdStatusTimeoutTearsTheShareDown() async throws {
        let (h, _, _) = try await activeTailnetHarness()
        h.runner.statusError = .timedOut
        await answerNextStatus(h)
        await answerNextStatus(h)
        XCTAssertTrue(isTailnetServing(h), "two timeouts are tolerated")

        await answerNextStatus(h)
        await waitUntil("the third timeout to stop the listener") {
            h.controller.engine.tailnetSharingAddress == nil && h.controller.tailnetPACURL == nil
        }
        guard case .failed(let message) = h.controller.tailnetShareState else {
            return XCTFail("expected a failure, got \(h.controller.tailnetShareState)")
        }
        XCTAssertTrue(message.contains("did not respond"), message)
    }

    /// The two listeners are independent: an unbindable LAN address fails the
    /// LAN share without stopping an active tailnet listener.
    func testLANBindFailureLeavesTheTailnetListenerActive() async throws {
        guard let address = Self.nonLoopbackIPv4() else {
            throw XCTSkip("no non-loopback IPv4 address to bind the tailnet listener")
        }
        let h = makeHarness(lanAddress: { _ in "192.168.1.50" })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: address)
        h.controller.setEngineEnabled(true)
        XCTAssertTrue(h.controller.engineRunning, h.controller.lastError ?? "")
        h.tunnel.set(.connected)
        h.settings.shareWithDevice = true

        await waitUntil("the LAN share to fail") { self.isShareFailed(h.controller.shareState) }
        await waitUntil("the tailnet share to become active") {
            if case .active = h.controller.tailnetShareState { return true }
            return false
        }
        if case .failed(let message) = h.controller.tailnetShareState {
            throw XCTSkip("could not bind the tailnet listener on \(address): \(message)")
        }
        XCTAssertEqual(h.controller.engine.tailnetSharingAddress?.host, address)
    }

    /// The mirror image: a stopped Tailscale leaves a bindable LAN share alone.
    func testTailnetNotRunningLeavesTheLANShareActive() async throws {
        guard let lan = Self.nonLoopbackIPv4() else {
            throw XCTSkip("no non-loopback IPv4 address to bind a LAN share")
        }
        let h = makeHarness(lanAddress: { _ in lan })
        h.runner.statusJSON = RecordingRunner.statusJSON(state: "Stopped", ipv4: nil)
        h.controller.setEngineEnabled(true)
        XCTAssertTrue(h.controller.engineRunning, h.controller.lastError ?? "")
        h.tunnel.set(.connected)
        h.settings.shareWithDevice = true

        await waitUntil("the LAN share to become active") {
            if case .active(let host, _) = h.controller.shareState { return host == lan }
            return false
        }
        await waitUntil("tailscale not running") {
            h.controller.tailnetShareState == .tailscaleNotRunning
        }
        XCTAssertEqual(
            h.controller.shareState,
            .active(host: lan, port: h.controller.httpPort ?? -1)
        )
    }

    /// Dropping the tunnel stops the tailnet listener and clears its PAC URL.
    func testTunnelDropStopsTheTailnetListener() async throws {
        guard let address = Self.nonLoopbackIPv4() else {
            throw XCTSkip("no non-loopback IPv4 address to bind the tailnet listener")
        }
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: address)
        h.controller.setEngineEnabled(true)
        h.tunnel.set(.connected)
        h.settings.shareWithDevice = true

        await waitUntil("an active tailnet listener") {
            if case .active = h.controller.tailnetShareState { return true }
            return false
        }
        if case .failed(let message) = h.controller.tailnetShareState {
            throw XCTSkip("could not bind the tailnet listener on \(address): \(message)")
        }
        XCTAssertNotNil(h.controller.engine.tailnetSharingAddress)
        XCTAssertNotNil(h.controller.tailnetPACURL)

        h.tunnel.set(.disconnected)

        await waitUntil("the tailnet listener to stop") {
            h.controller.engine.tailnetSharingAddress == nil && h.controller.tailnetPACURL == nil
        }
    }

    /// Switching sharing off stops the tailnet listener and clears its PAC URL.
    func testSwitchingSharingOffStopsTheTailnetListener() async throws {
        guard let address = Self.nonLoopbackIPv4() else {
            throw XCTSkip("no non-loopback IPv4 address to bind the tailnet listener")
        }
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: address)
        h.controller.setEngineEnabled(true)
        h.tunnel.set(.connected)
        h.settings.shareWithDevice = true

        await waitUntil("an active tailnet listener") {
            if case .active = h.controller.tailnetShareState { return true }
            return false
        }
        if case .failed(let message) = h.controller.tailnetShareState {
            throw XCTSkip("could not bind the tailnet listener on \(address): \(message)")
        }

        h.settings.shareWithDevice = false

        await waitUntil("the tailnet listener to stop") {
            h.controller.engine.tailnetSharingAddress == nil && h.controller.tailnetPACURL == nil
        }
    }

    /// Regenerating the password rotates the tailnet PAC URL too.
    func testRegeneratingThePasswordRotatesTheTailnetPACURL() async throws {
        guard let address = Self.nonLoopbackIPv4() else {
            throw XCTSkip("no non-loopback IPv4 address to bind the tailnet listener")
        }
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: address)
        h.controller.setEngineEnabled(true)
        h.tunnel.set(.connected)
        h.settings.shareWithDevice = true

        await waitUntil("an active tailnet listener") {
            if case .active = h.controller.tailnetShareState { return true }
            return false
        }
        if case .failed(let message) = h.controller.tailnetShareState {
            throw XCTSkip("could not bind the tailnet listener on \(address): \(message)")
        }
        let oldURL = try XCTUnwrap(h.controller.tailnetPACURL)

        h.controller.regenerateSharePassword()

        let newURL = try XCTUnwrap(h.controller.tailnetPACURL)
        XCTAssertNotEqual(newURL, oldURL, "a new password must revoke the old tailnet URL")
    }

    // MARK: - Mode B: exit node

    /// One successful advertise, no repeats across reconciles, and the app waits
    /// for an admin until `ExitNodeOption` flips.
    func testExitNodeAdvertisesOnceAndWaitsForApproval() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        await waitUntil("waiting for approval") {
            h.controller.exitNodeState == .waitingForApproval
        }

        h.controller.tailscaleStatusRefreshInterval = 3600
        for _ in 0..<4 { h.controller.reconcileExitNode() }
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(
            h.runner.calls(matching: ["set", "--advertise-exit-node=true"]).count,
            1,
            "the advertise command must not be re-run on every reconcile: \(h.runner.setCalls)"
        )
    }

    /// An already-approved offer reports `advertising`.
    func testExitNodeReportsAdvertisingWhenApproved() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: true)
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        await waitUntil("advertising") {
            h.controller.exitNodeState == .advertising
        }
        XCTAssertEqual(h.runner.calls(matching: ["set", "--advertise-exit-node=true"]).count, 1)
    }

    /// A tunnel drop withdraws the offer exactly once.
    func testTunnelDropWithdrawsTheExitNode() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        await waitUntil("an advertised exit node") {
            h.controller.exitNodeState == .waitingForApproval
        }
        h.controller.tailscaleStatusRefreshInterval = 3600

        h.tunnel.set(.disconnected)

        await waitUntil("the withdrawal command") {
            h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).count == 1
        }
        XCTAssertEqual(h.runner.calls(matching: ["set", "--advertise-exit-node=true"]).count, 1)
        XCTAssertEqual(h.controller.exitNodeState, .waitingForTunnel)
    }

    /// Switching the exit node off withdraws the offer even when the tunnel is
    /// still up.
    func testSwitchingTheExitNodeOffWithdrawsTheOffer() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        await waitUntil("an advertised exit node") {
            h.controller.exitNodeState == .waitingForApproval
        }
        h.controller.tailscaleStatusRefreshInterval = 3600

        h.settings.tailscaleExitNode = false

        await waitUntil("the withdrawal command") {
            h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).count == 1
        }
        XCTAssertEqual(h.controller.exitNodeState, .off)
    }

    /// A refused command is surfaced and not retried inside the back-off window.
    func testRefusedSetReportsFailureAndBacksOff() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        h.runner.setSucceeds = false
        h.runner.setFailureMessage = "not permitted"
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        await waitUntil("a refusal") { self.isExitNodeFailed(h.controller.exitNodeState) }
        guard case .failed(let message) = h.controller.exitNodeState else {
            return XCTFail("expected a failure")
        }
        XCTAssertTrue(message.contains("not permitted"), message)

        h.controller.tailscaleStatusRefreshInterval = 3600
        for _ in 0..<4 { h.controller.reconcileExitNode() }
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertEqual(
            h.runner.calls(matching: ["set", "--advertise-exit-node=true"]).count,
            1,
            "a refused command must not be retried during the back-off: \(h.runner.setCalls)"
        )
    }

    /// Quit withdraws synchronously: the `false` command is recorded before
    /// `shutdown()` returns.
    func testShutdownWithdrawsAnAdvertisedExitNodeSynchronously() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        await waitUntil("an advertised exit node") {
            h.controller.exitNodeState == .waitingForApproval
        }
        h.controller.tailscaleStatusRefreshInterval = 3600
        XCTAssertTrue(h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).isEmpty)

        h.controller.shutdown()

        XCTAssertEqual(
            h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).count,
            1,
            "shutdown must withdraw the exit node before it returns"
        )
    }

    /// Launch recovery: a switch left on from a previous run withdraws before it
    /// ever advertises.
    func testLaunchRecoveryWithdrawsBeforeAdvertising() async {
        let runner = RecordingRunner()
        runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        let h = makeHarness(
            lanAddress: { _ in nil },
            runner: runner,
            configure: { $0.tailscaleExitNode = true }
        )

        await waitUntil("the launch-recovery withdrawal") {
            runner.calls(matching: ["set", "--advertise-exit-node=false"]).count == 1
        }

        h.tunnel.set(.connected)
        await waitUntil("the advertise command after recovery") {
            runner.calls(matching: ["set", "--advertise-exit-node=true"]).count == 1
        }

        let setCalls = runner.setCalls
        let firstTrue = setCalls.firstIndex { $0.arguments == ["set", "--advertise-exit-node=true"] }
        let firstFalse = setCalls.firstIndex { $0.arguments == ["set", "--advertise-exit-node=false"] }
        XCTAssertNotNil(firstFalse)
        if let firstTrue, let firstFalse {
            XCTAssertLessThan(firstFalse, firstTrue, "the withdrawal must be the first set: \(setCalls)")
        }
    }

    // MARK: - Review regressions

    /// A refused withdrawal stays visible after the switch is off, does not
    /// re-run immediately, is retried on the configured delay, and stops after a
    /// bounded number of automatic attempts while keeping the debt marker.
    func testFailedWithdrawalStaysVisibleAndBacksOff() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        await waitUntil("an advertised exit node") {
            h.controller.exitNodeState == .waitingForApproval
        }
        h.controller.tailscaleStatusRefreshInterval = 3600
        h.controller.exitNodeRetryDelay = 0.15
        h.runner.failWithdraw = true
        h.runner.setFailureMessage = "withdraw refused"

        h.settings.tailscaleExitNode = false

        await waitUntil("the withdrawal refusal") {
            if case .failed(let message) = h.controller.exitNodeState {
                return message.contains("withdraw refused")
            }
            return false
        }

        XCTAssertEqual(
            h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).count,
            1,
            "a refused withdrawal must not loop immediately: \(h.runner.setCalls)"
        )
        XCTAssertTrue(h.settings.exitNodeWithdrawalOwed, "the debt must survive a failed withdrawal")

        // The switch being off must not overwrite the failure with `.off`.
        h.controller.reconcileExitNode()
        try? await Task.sleep(nanoseconds: 50_000_000)
        guard case .failed(let stillVisible) = h.controller.exitNodeState else {
            return XCTFail("the withdrawal failure must stay visible, got \(h.controller.exitNodeState)")
        }
        XCTAssertTrue(stillVisible.contains("withdraw refused"))
        XCTAssertEqual(h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).count, 1)

        // The delayed retry actually runs while the app keeps running.
        await waitUntil("a delayed retry") {
            h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).count >= 2
        }

        // Retries are bounded, so a permanent refusal cannot loop forever.
        try? await Task.sleep(nanoseconds: 800_000_000)
        XCTAssertLessThanOrEqual(
            h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).count,
            6,
            "automatic withdrawal retries must be bounded: \(h.runner.setCalls)"
        )
        XCTAssertTrue(h.settings.exitNodeWithdrawalOwed)
    }

    /// Once the automatic retries are used up, later reconciles (the periodic
    /// status refresh) must not keep re-running a refused command; flipping the
    /// switch is what re-arms it.
    func testExhaustedRetriesStayStoppedUntilTheSwitchIsFlipped() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        h.runner.setSucceeds = false
        h.runner.setFailureMessage = "not permitted"
        h.controller.exitNodeRetryDelay = 0.05
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        let enable = ["set", "--advertise-exit-node=true"]
        await waitUntil("the automatic retries to run out") {
            h.runner.calls(matching: enable).count >= 5
        }
        try? await Task.sleep(nanoseconds: 200_000_000)
        let exhausted = h.runner.calls(matching: enable).count

        for _ in 0..<4 {
            h.controller.reconcileExitNode()
            try? await Task.sleep(nanoseconds: 80_000_000)
        }
        XCTAssertEqual(
            h.runner.calls(matching: enable).count,
            exhausted,
            "reconciles after the cap must not re-run the command: \(h.runner.setCalls)"
        )
        guard case .failed = h.controller.exitNodeState else {
            return XCTFail("the refusal must stay visible, got \(h.controller.exitNodeState)")
        }

        h.settings.tailscaleExitNode = false
        h.settings.tailscaleExitNode = true
        await waitUntil("flipping the switch to re-arm the command") {
            h.runner.calls(matching: enable).count > exhausted
        }
    }

    /// Quitting while an enable is still in flight waits for it, then withdraws
    /// synchronously; the durable debt is cleared only by that successful
    /// withdrawal.
    func testShutdownWaitsForInFlightEnableAndWithdraws() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        h.runner.enableDelay = 0.3
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        // The command is recorded as soon as the worker starts; the delay keeps
        // it in flight.
        await waitUntil("the advertise command to start") {
            h.runner.calls(matching: ["set", "--advertise-exit-node=true"]).count == 1
        }
        XCTAssertTrue(
            h.settings.exitNodeWithdrawalOwed,
            "the debt must be marked before the enable is issued"
        )

        h.controller.shutdown()

        XCTAssertEqual(
            h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).count,
            1,
            "shutdown must record the final withdrawal before returning: \(h.runner.setCalls)"
        )
        XCTAssertFalse(h.settings.exitNodeWithdrawalOwed, "a successful withdrawal clears the debt")

        let setCalls = h.runner.setCalls
        let firstTrue = setCalls.firstIndex { $0.arguments == ["set", "--advertise-exit-node=true"] }
        let firstFalse = setCalls.firstIndex { $0.arguments == ["set", "--advertise-exit-node=false"] }
        XCTAssertNotNil(firstTrue)
        XCTAssertNotNil(firstFalse)
        if let firstTrue, let firstFalse {
            XCTAssertLessThan(firstTrue, firstFalse, "the final withdrawal must follow the in-flight enable")
        }
    }

    /// A `set` that outlives its own deadline must not be raced by shutdown: a
    /// withdrawal issued then could be followed by the overdue enable, leaving
    /// the node advertising with the durable debt already cleared. Shutdown skips
    /// its own command instead, keeps the debt for the next launch and still
    /// stops the engine.
    func testShutdownRetainsDebtRatherThanRaceAnOverdueEnable() async {
        let h = makeHarness(lanAddress: { _ in nil }, timeout: 0.2)
        h.controller.exitNodeCommandCompletionGrace = 0.05
        h.runner.statusJSON = RecordingRunner.statusJSON(ipv4: nil, exitNodeOption: false)
        // Outlives the 0.2 s child deadline plus the 0.05 s grace, so the wait
        // times out and the enable is still running when shutdown gives up.
        h.runner.enableDelay = 0.6
        h.tunnel.set(.connected)
        h.settings.tailscaleExitNode = true

        await waitUntil("the advertise command to start") {
            h.runner.calls(matching: ["set", "--advertise-exit-node=true"]).count == 1
        }
        XCTAssertTrue(
            h.settings.exitNodeWithdrawalOwed,
            "the debt must be marked before the enable is issued"
        )

        let started = Date()
        h.controller.shutdown()

        XCTAssertLessThan(
            Date().timeIntervalSince(started), 1.5,
            "shutdown must be bounded by the command's own deadline, not a fixed 2 s wait"
        )
        XCTAssertTrue(
            h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).isEmpty,
            "shutdown must not overlap a `set` that is still in flight: \(h.runner.setCalls)"
        )
        XCTAssertTrue(
            h.settings.exitNodeWithdrawalOwed,
            "the debt must survive a skipped withdrawal so the next launch withdraws"
        )
        XCTAssertFalse(h.controller.engineRunning, "shutdown must still stop the engine")

        // The overdue enable lands after shutdown returned: it must issue nothing
        // more and must leave the debt set.
        await waitUntil("the overdue enable to finish") {
            h.runner.finishedSetCalls == 1 && self.isExitNodeCommandInFlight(h) == false
        }
        XCTAssertTrue(
            h.runner.calls(matching: ["set", "--advertise-exit-node=false"]).isEmpty,
            "a late enable must not be followed by a withdrawal: \(h.runner.setCalls)"
        )
        XCTAssertTrue(
            h.settings.exitNodeWithdrawalOwed,
            "a late enable must not clear the debt"
        )
    }

    /// The status answer is refreshed periodically while a toggle is on, instead
    /// of waiting for an unrelated tunnel or network event.
    func testStatusRefreshRunsPeriodicallyWhileAToggleIsOn() async {
        let h = makeHarness(lanAddress: { _ in nil })
        h.runner.statusJSON = RecordingRunner.statusJSON(state: "Stopped", ipv4: nil)
        h.controller.tailscaleStatusRefreshInterval = 0.1
        h.settings.tailscaleExitNode = true

        await waitUntil("periodic status refreshes") {
            h.runner.calls(matching: ["status", "--json"]).count >= 3
        }
    }
}
