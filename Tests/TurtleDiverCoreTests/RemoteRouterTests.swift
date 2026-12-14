import XCTest
import Foundation
@testable import TurtleDiverSystem
import TurtleDiverRules

// MARK: - Shared fakes

/// Records every command and answers from a closure. Core tests are synchronous,
/// so the lock only keeps the `Sendable` conformance honest.
final class RouterFakeRunner: RemoteRouterCommandRunning, @unchecked Sendable {
    struct Call: Equatable {
        let executable: String
        let arguments: [String]
    }

    private let lock = NSLock()
    private var stored: [Call] = []
    private let handler: (String, [String]) throws -> RemoteRouterCommandResult

    init(handler: @escaping (String, [String]) throws -> RemoteRouterCommandResult) {
        self.handler = handler
    }

    var calls: [Call] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    var commands: [String] {
        calls.map { URL(fileURLWithPath: $0.executable).lastPathComponent }
    }

    func run(executable: URL, arguments: [String], timeout: TimeInterval) throws -> RemoteRouterCommandResult {
        lock.lock()
        stored.append(Call(executable: executable.path, arguments: arguments))
        lock.unlock()
        return try handler(executable.path, arguments)
    }
}

final class RouterFakeLaunchAgentStore: RemoteRouterLaunchAgentStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]

    var paths: Set<String> {
        lock.lock(); defer { lock.unlock() }
        return Set(files.keys)
    }

    func data(at url: URL) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return files[url.path]
    }

    func read(at url: URL) throws -> Data? {
        data(at: url)
    }

    func write(_ data: Data, at url: URL) throws {
        lock.lock()
        files[url.path] = data
        lock.unlock()
    }

    func remove(at url: URL) throws {
        lock.lock()
        files.removeValue(forKey: url.path)
        lock.unlock()
    }
}

private func success(_ stdout: String = "") -> RemoteRouterCommandResult {
    RemoteRouterCommandResult(status: 0, stdout: stdout, stderr: "")
}

// MARK: - Tools

final class RemoteRouterToolsTests: XCTestCase {

    func testLocatesBothBinariesOnlyWhenTheyShareADirectory() {
        let present: Set<String> = ["/opt/homebrew/bin/tailscaled", "/opt/homebrew/bin/tailscale"]
        let tools = RemoteRouterTools.locate(isExecutable: { present.contains($0) })
        XCTAssertEqual(tools?.daemon.path, "/opt/homebrew/bin/tailscaled")
        XCTAssertEqual(tools?.cli.path, "/opt/homebrew/bin/tailscale")
    }

    func testFallsBackToTheIntelPrefix() {
        let present: Set<String> = ["/usr/local/bin/tailscaled", "/usr/local/bin/tailscale"]
        let tools = RemoteRouterTools.locate(isExecutable: { present.contains($0) })
        XCTAssertEqual(tools?.directory.path, "/usr/local/bin")
    }

    func testRefusesAPairSplitAcrossPrefixes() {
        let present: Set<String> = ["/opt/homebrew/bin/tailscaled", "/usr/local/bin/tailscale"]
        XCTAssertNil(RemoteRouterTools.locate(isExecutable: { present.contains($0) }))
    }

    /// The GUI app's CLI talks to the GUI daemon. Even when it is installed and
    /// executable, it must never be chosen.
    func testNeverChoosesTheAppBundleCLI() {
        let present: Set<String> = [
            "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            "/Applications/Tailscale.app/Contents/MacOS/tailscaled",
        ]
        XCTAssertNil(RemoteRouterTools.locate(isExecutable: { present.contains($0) }))
    }

    func testMissingMessageNamesBothDirectories() {
        let message = RemoteRouterTools.missingMessage()
        XCTAssertTrue(message.contains("/opt/homebrew/bin"))
        XCTAssertTrue(message.contains("/usr/local/bin"))
    }
}

// MARK: - Scoped invocations

final class RemoteRouterInvocationTests: XCTestCase {

    private let cli = URL(fileURLWithPath: "/opt/homebrew/bin/tailscale")
    private let socket = "/tmp/remote-router/tailscaled.sock"

    func testEveryInvocationCarriesTheSocketFirst() throws {
        let invocation = try RemoteRouterInvocation(executable: cli, socket: socket, subcommand: ["status", "--json"])
        XCTAssertEqual(invocation.arguments.first, "--socket=" + socket)
        XCTAssertEqual(invocation.arguments, ["--socket=" + socket, "status", "--json"])
    }

    func testACommandCannotChooseItsOwnSocket() {
        XCTAssertThrowsError(try RemoteRouterInvocation(
            executable: cli,
            socket: socket,
            subcommand: ["--socket=/var/run/tailscaled.sock", "status"]
        ))
        XCTAssertThrowsError(try RemoteRouterInvocation(
            executable: cli,
            socket: socket,
            subcommand: ["status", "--socket=/var/run/tailscaled.sock"]
        ))
    }

    func testSocketMustBeAbsoluteAndNonEmpty() {
        XCTAssertThrowsError(try RemoteRouterInvocation(executable: cli, socket: "", subcommand: ["status"]))
        XCTAssertThrowsError(try RemoteRouterInvocation(executable: cli, socket: "relative.sock", subcommand: ["status"]))
    }

    func testEmptySubcommandIsRefused() {
        XCTAssertThrowsError(try RemoteRouterInvocation(executable: cli, socket: socket, subcommand: []))
    }

    func testSetWithNoRoutesWithdrawsEverything() {
        let arguments = RemoteRouterCommands.setArguments(routes: [])
        XCTAssertEqual(arguments.first, "set")
        XCTAssertTrue(arguments.contains("--advertise-routes="))
        XCTAssertTrue(arguments.contains("--advertise-exit-node=false"))
        XCTAssertTrue(arguments.contains("--accept-dns=false"))
        XCTAssertTrue(arguments.contains("--accept-routes=false"))
    }

    func testUpSpellsOutEveryPreferenceItDependsOn() {
        let arguments = RemoteRouterCommands.upArguments
        XCTAssertEqual(arguments.first, "up")
        XCTAssertTrue(arguments.contains("--accept-dns=false"))
        XCTAssertTrue(arguments.contains("--accept-routes=false"))
        XCTAssertTrue(arguments.contains("--advertise-routes="))
        XCTAssertTrue(arguments.contains("--advertise-exit-node=false"))
        XCTAssertTrue(arguments.contains(where: { $0.hasPrefix("--hostname=") }))
        XCTAssertTrue(arguments.contains(where: { $0.hasPrefix("--timeout=") }))
    }

    func testDigPutsTheNameLastAndNeverFromAnOption() {
        let arguments = RemoteRouterCommands.digArguments(
            name: "site.example.com",
            servers: [IPAddress.parseIPv4("10.0.0.53")!],
            timeout: 3
        )
        XCTAssertEqual(arguments.last, "site.example.com")
        XCTAssertTrue(arguments.contains("@10.0.0.53"))
        XCTAssertTrue(arguments.contains("+short"))
    }
}

// MARK: - Paths and directory safety

final class RemoteRouterPathsTests: XCTestCase {

    private func shortTemporaryDirectory() -> URL {
        let url = URL(fileURLWithPath: "/tmp/td-router-" + UUID().uuidString.prefix(8).lowercased())
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    func testStandardRefusesUnderXCTest() {
        XCTAssertThrowsError(try RemoteRouterPaths.standard()) { error in
            XCTAssertEqual(error as? RemoteRouterError, .unavailableUnderTesting)
        }
    }

    func testSocketPathLengthIsCheckedWithAClearError() {
        let support = URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 120))
        let paths = RemoteRouterPaths(
            supportDirectory: support,
            launchAgentDirectory: URL(fileURLWithPath: "/tmp")
        )
        XCTAssertThrowsError(try paths.validateSocketPath()) { error in
            guard case .socketPathTooLong(_, let bytes, let limit)? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertGreaterThanOrEqual(bytes, limit)
        }
    }

    func testShortSocketPathPasses() throws {
        let paths = RemoteRouterPaths(
            supportDirectory: shortTemporaryDirectory(),
            launchAgentDirectory: URL(fileURLWithPath: "/tmp")
        )
        XCTAssertNoThrow(try paths.validateSocketPath())
    }

    func testGenerationSocketPathLengthIsChecked() throws {
        let short = RemoteRouterPaths(
            supportDirectory: URL(fileURLWithPath: "/tmp/td"),
            launchAgentDirectory: URL(fileURLWithPath: "/tmp")
        )
        XCTAssertNoThrow(
            try short.validateSocketPath(short.socketURL(generation: "abcdef123456"))
        )
        let long = RemoteRouterPaths(
            supportDirectory: URL(fileURLWithPath: "/tmp/" + String(repeating: "a", count: 120)),
            launchAgentDirectory: URL(fileURLWithPath: "/tmp")
        )
        XCTAssertThrowsError(
            try long.validateSocketPath(long.socketURL(generation: "abcdef123456"))
        ) {
            guard case .socketPathTooLong? = $0 as? RemoteRouterError else {
                return XCTFail("unexpected error: \($0)")
            }
        }
    }

    func testPrepareCreatesAnOwnerOnlyDirectory() throws {
        let url = shortTemporaryDirectory()
        try RemoteRouterDirectory.prepare(url)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeDirectory)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)
    }

    func testPrepareRefusesASymlink() throws {
        let target = shortTemporaryDirectory()
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let link = shortTemporaryDirectory()
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        XCTAssertThrowsError(try RemoteRouterDirectory.prepare(link)) { error in
            guard case .unsafeDirectory(let detail)? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(detail.contains("symlink"))
        }
    }

    func testDirectoryOwnedBySomeoneElseIsRefused() {
        let uid: uid_t = 501
        XCTAssertThrowsError(try RemoteRouterDirectory.verify(
            [.type: FileAttributeType.typeDirectory, .ownerAccountID: NSNumber(value: 502)] as [FileAttributeKey: Any],
            path: "/tmp/other",
            uid: uid
        ))
    }

    func testOrdinaryDirectoryPassesVerification() {
        XCTAssertNoThrow(try RemoteRouterDirectory.verify(
            [.type: FileAttributeType.typeDirectory, .ownerAccountID: NSNumber(value: 501)] as [FileAttributeKey: Any],
            path: "/tmp/mine",
            uid: 501
        ))
    }

    func testNonDirectoryIsRefused() {
        XCTAssertThrowsError(try RemoteRouterDirectory.verify(
            [.type: FileAttributeType.typeRegular, .ownerAccountID: NSNumber(value: 501)] as [FileAttributeKey: Any],
            path: "/tmp/file",
            uid: 501
        ))
    }
}

// MARK: - Hosts parsing and tunnel selection

final class VPNSliceHostsTests: XCTestCase {

    private let hosts = """
    10.1.2.3\tsite.example.com\t\t# vpn-slice-utun4 AUTOCREATED
    10.0.0.53\tdns0.utun4\t\t# vpn-slice-utun4 AUTOCREATED
    10.1.2.3\tsite.example.com\t\t# vpn-slice-utun4 AUTOCREATED
    not-an-address\tname\t\t# vpn-slice-utun4 AUTOCREATED
    10.1.2.4\tname\t\t# vpn-slice-utun4 NOT-A-MARKER
    10.1.2.5\tname\t\t# some-other-tool AUTOCREATED
    10.1.2.6\tname\t\t# vpn-slice-utun4 AUTOCREATED extra
    """

    func testParsesOnlyStrictVpnSliceLines() {
        let parsed = VPNSliceHosts.parse(hosts)
        XCTAssertEqual(parsed.entries.count, 3)
        XCTAssertTrue(parsed.entries.allSatisfy { $0.tunDevice == "utun4" })
    }

    func testFindsDnsServersByMarker() {
        let parsed = VPNSliceHosts.parse(hosts)
        XCTAssertEqual(parsed.dnsServers(for: "utun4"), [IPAddress.parseIPv4("10.0.0.53")!])
    }

    func testReadsEveryDnsServerAndKeepsMarkersOutOfNames() {
        let text = """
        10.0.0.53\tdns0.utun4\t\t# vpn-slice-utun4 AUTOCREATED
        10.0.0.54\tdns1.utun4\t\t# vpn-slice-utun4 AUTOCREATED
        10.0.0.55\tnbns0.utun4\t\t# vpn-slice-utun4 AUTOCREATED
        10.1.2.3\tsite.example.com\t\t# vpn-slice-utun4 AUTOCREATED
        """
        let parsed = VPNSliceHosts.parse(text)
        XCTAssertEqual(
            parsed.dnsServers(for: "utun4"),
            [IPAddress.parseIPv4("10.0.0.53")!, IPAddress.parseIPv4("10.0.0.54")!]
        )
        XCTAssertNil(parsed.names(for: "utun4")["dns0.utun4"])
        XCTAssertNil(parsed.names(for: "utun4")["dns1.utun4"])
        XCTAssertNil(parsed.names(for: "utun4")["nbns0.utun4"])
        XCTAssertNotNil(parsed.names(for: "utun4")["site.example.com"])
    }

    func testMapsNamesToAddressesForFallback() {
        let parsed = VPNSliceHosts.parse(hosts)
        XCTAssertEqual(parsed.names(for: "utun4")["site.example.com"], [IPAddress.parseIPv4("10.1.2.3")!])
    }

    func testNamesDedupeAddressesPerNameButShareThemAcrossNames() {
        let text = """
        10.1.2.3\tone.example.com\t\t# vpn-slice-utun4 AUTOCREATED
        10.1.2.4\tone.example.com\t\t# vpn-slice-utun4 AUTOCREATED
        10.1.2.3\tone.example.com\t\t# vpn-slice-utun4 AUTOCREATED
        10.1.2.3\ttwo.example.com\t\t# vpn-slice-utun4 AUTOCREATED
        """
        let names = VPNSliceHosts.parse(text).names(for: "utun4")
        let a = IPAddress.parseIPv4("10.1.2.3")!
        let b = IPAddress.parseIPv4("10.1.2.4")!
        XCTAssertEqual(names["one.example.com"], [a, b])
        XCTAssertEqual(names["two.example.com"], [a])
    }

    func testTunnelDevicesKeepFirstSeenOrder() {
        let text = """
        10.0.0.1\ta\t# vpn-slice-utun4 AUTOCREATED
        10.0.0.2\tb\t# vpn-slice-utun6 AUTOCREATED
        """
        XCTAssertEqual(VPNSliceHosts.parse(text).tunDevices, ["utun4", "utun6"])
    }

    func testSingleTunnelDeviceIsUsedOnlyWhenItIsUp() {
        let parsed = VPNSliceHosts.parse("10.0.0.1\ta\t# vpn-slice-utun4 AUTOCREATED")
        XCTAssertEqual(RemoteRouterTunnel.select(hosts: parsed, isUp: { _ in true }), .device("utun4"))
        XCTAssertEqual(RemoteRouterTunnel.select(hosts: parsed, isUp: { _ in false }), .none)
    }

    func testTwoDevicesUsesTheOneThatIsUp() {
        let text = """
        10.0.0.1\ta\t# vpn-slice-utun4 AUTOCREATED
        10.0.0.2\tb\t# vpn-slice-utun6 AUTOCREATED
        """
        let parsed = VPNSliceHosts.parse(text)
        XCTAssertEqual(
            RemoteRouterTunnel.select(hosts: parsed, isUp: { $0 == "utun6" }),
            .device("utun6")
        )
    }

    func testTwoUpDevicesAreAmbiguous() {
        let text = """
        10.0.0.1\ta\t# vpn-slice-utun4 AUTOCREATED
        10.0.0.2\tb\t# vpn-slice-utun6 AUTOCREATED
        """
        let parsed = VPNSliceHosts.parse(text)
        XCTAssertEqual(
            RemoteRouterTunnel.select(hosts: parsed, isUp: { _ in true }),
            .ambiguous(["utun4", "utun6"])
        )
    }

    func testNoTunnelDevice() {
        XCTAssertEqual(RemoteRouterTunnel.select(hosts: VPNSliceHosts(entries: []), isUp: { _ in true }), .none)
    }
}

// MARK: - Network arithmetic and policy

final class RemoteNetworkTests: XCTestCase {

    func testHostBitsAreMasked() {
        XCTAssertEqual(RemoteNetwork(text: "10.1.2.3/24")?.text, "10.1.2.0/24")
        XCTAssertEqual(RemoteNetwork(text: "2001:db8::1/64")?.text, "2001:db8::/64")
    }

    func testBareAddressKeepsItsFullPrefix() {
        XCTAssertEqual(RemoteNetwork(text: "10.1.2.3")?.text, "10.1.2.3/32")
        XCTAssertEqual(RemoteNetwork(text: "2001:db8::1")?.text, "2001:db8::1/128")
    }

    func testFirstAndLastAddresses() {
        let network = RemoteNetwork(text: "10.1.2.3/24")!
        XCTAssertEqual(network.maskedAddress.text, "10.1.2.0")
        XCTAssertEqual(network.lastAddress.text, "10.1.2.255")
    }

    func testOverlapIsSymmetric() {
        let wide = RemoteNetwork(text: "10.0.0.0/8")!
        let narrow = RemoteNetwork(text: "10.1.0.0/16")!
        XCTAssertTrue(wide.overlaps(narrow))
        XCTAssertTrue(narrow.overlaps(wide))
        XCTAssertFalse(narrow.overlaps(RemoteNetwork(text: "10.2.0.0/16")!))
    }

    func testMalformedInputIsRejected() {
        for text in ["", "10.0.0.1/33", "10.0.0.1/", "10.0.0.256", "site.example.com", "-10.0.0.1"] {
            XCTAssertNil(RemoteNetwork(text: text), text)
        }
    }

    func testPolicyRefusesTheDangerousRanges() {
        let cases = [
            "0.0.0.0/0", "::/0", "127.0.0.1", "127.0.0.0/8", "169.254.1.1",
            "224.0.0.1", "100.64.0.1", "100.100.100.100", "::1",
            "fe80::1", "ff02::1", "fd7a:115c:a1e0::1",
        ]
        for text in cases {
            let network = RemoteNetwork(text: text)!
            XCTAssertNotNil(RemoteRouterAddressPolicy.rejection(for: network), text)
        }
    }

    func testPolicyAllowsPrivateTargets() {
        XCTAssertNil(RemoteRouterAddressPolicy.rejection(for: RemoteNetwork(text: "10.1.2.0/24")!))
        XCTAssertNil(RemoteRouterAddressPolicy.rejection(for: RemoteNetwork(text: "192.168.50.0/24")!))
    }

    func testPolicyRefusesTheMacsOwnLanAddress() {
        let lan = IPAddress.parseIPv4("10.9.9.9")!
        XCTAssertNotNil(
            RemoteRouterAddressPolicy.rejection(
                for: RemoteNetwork(text: "10.9.9.0/24")!,
                macLANAddresses: [lan]
            )
        )
    }
}

// MARK: - Split DNS

final class RemoteRouterSplitDNSTests: XCTestCase {

    func testSuggestsTheParentOfAHost() {
        XCTAssertEqual(RemoteRouterSplitDNS.suggestions(for: ["www.example.com"]), ["example.com"])
    }

    func testNeverSuggestsASingleLabelOrASuffix() {
        XCTAssertEqual(RemoteRouterSplitDNS.suggestions(for: ["example.com"]), ["example.com"])
        XCTAssertEqual(RemoteRouterSplitDNS.suggestions(for: ["host.co.uk"]), ["host.co.uk"])
        XCTAssertEqual(RemoteRouterSplitDNS.suggestions(for: ["www.example.co.uk"]), ["example.co.uk"])
        XCTAssertTrue(RemoteRouterSplitDNS.suggestions(for: ["co.uk"]).isEmpty)
    }

    func testDeduplicatesInOrder() {
        XCTAssertEqual(
            RemoteRouterSplitDNS.suggestions(for: ["a.example.com", "b.example.com", "c.example.org"]),
            ["example.com", "example.org"]
        )
    }

    func testWildcardAndInvalidNamesAreNotSuggested() {
        XCTAssertTrue(RemoteRouterSplitDNS.suggestions(for: ["*.example.com", "-bad.example.com"]).isEmpty)
    }

    func testDomainTargetsIgnoresAddressesAliasesAndExcludes() {
        let targets = [
            "10.0.0.0/24",
            "site.example.com",
            "alias.example.net=10.0.0.5",
            "range.example.com%10.0.0.0/8",
            "*.wild.example.com",
        ]
        XCTAssertEqual(
            RemoteRouterPlanner.domainTargets(for: targets),
            ["site.example.com"]
        )
    }
}

// MARK: - The planner

final class RemoteRouterPlannerTests: XCTestCase {

    private let tunnel = "utun4"

    private func hostsText(_ extra: [String] = []) -> String {
        ([
            "10.0.0.53\tdns0.utun4\t\t# vpn-slice-utun4 AUTOCREATED",
            "10.1.2.3\tsite.example.com\t\t# vpn-slice-utun4 AUTOCREATED",
        ] + extra).joined(separator: "\n")
    }

    private func plan(
        targets: [String],
        hosts: String? = nil,
        resolved: [String: [IPAddress]] = [:],
        interfaces: [String: String] = [:],
        lan: [IPAddress] = [],
        vpnConnected: Bool = true,
        useTunneling: Bool = true,
        maxRoutes: Int = 48
    ) -> RemoteRouterPlan {
        let map = interfaces
        return RemoteRouterPlanner.plan(RemoteRouterPlanner.Input(
            targets: targets,
            useTunneling: useTunneling,
            vpnConnected: vpnConnected,
            hostsText: hosts ?? hostsText(),
            resolvedDomains: resolved,
            macLANAddresses: lan,
            tunnelIsUp: { _ in true },
            interfaceForAddress: { map[$0.text] },
            maxRoutes: maxRoutes
        ))
    }

    private func route(_ plan: RemoteRouterPlan, cidr: String) -> RemoteAccessRoute? {
        plan.routes.first { $0.cidr == cidr }
    }

    func testDisconnectedVPNFailsRatherThanAskingForSplitTunneling() {
        let result = plan(targets: ["10.1.2.0/24"], vpnConnected: false)
        XCTAssertFalse(result.requiresSplitTunneling)
        XCTAssertNotNil(result.failure)
        XCTAssertTrue(result.advertisedCIDRs.isEmpty)
    }

    func testFullTunnelRequiresSplitTunneling() {
        let result = plan(targets: ["10.1.2.0/24"], useTunneling: false)
        XCTAssertTrue(result.requiresSplitTunneling)
        XCTAssertTrue(result.routes.isEmpty)
    }

    func testNoHostsEvidenceExplainsItselfWithoutBlamingSplitTunneling() {
        let result = plan(targets: ["10.1.2.0/24"], hosts: "")
        XCTAssertFalse(result.requiresSplitTunneling)
        XCTAssertNotNil(result.failure)
        XCTAssertTrue(result.failure?.contains("vpn-slice") == true)
    }

    func testAmbiguousTunnelAdvertisesNothing() {
        let hosts = hostsText(["10.0.0.60\tdns0.utun6\t\t# vpn-slice-utun6 AUTOCREATED"])
        let result = RemoteRouterPlanner.plan(RemoteRouterPlanner.Input(
            targets: ["10.1.2.0/24"],
            useTunneling: true,
            vpnConnected: true,
            hostsText: hosts,
            tunnelIsUp: { _ in true },
            interfaceForAddress: { _ in self.tunnel }
        ))
        XCTAssertFalse(result.requiresSplitTunneling)
        XCTAssertNil(result.tunnelDevice)
        XCTAssertNotNil(result.failure)
        XCTAssertTrue(result.warnings.contains { $0.contains("More than one VPN tunnel") })
    }

    func testCidrIsMaskedAndBothEndsAreChecked() {
        var checked: [String] = []
        let result = RemoteRouterPlanner.plan(RemoteRouterPlanner.Input(
            targets: ["10.1.2.3/24"],
            useTunneling: true,
            vpnConnected: true,
            hostsText: hostsText(),
            interfaceForAddress: { address in
                checked.append(address.text)
                return self.tunnel
            }
        ))
        XCTAssertEqual(route(result, cidr: "10.1.2.0/24")?.state, .pending)
        XCTAssertTrue(checked.contains("10.1.2.0"))
        XCTAssertTrue(checked.contains("10.1.2.255"))
    }

    func testBareAddressIsAdvertisedAsHostRoute() {
        let result = plan(
            targets: ["10.1.2.3"],
            interfaces: ["10.1.2.3": tunnel]
        )
        XCTAssertEqual(route(result, cidr: "10.1.2.3/32")?.state, .pending)
    }

    func testRouteThatDoesNotGoThroughTheTunnelIsSkipped() {
        let result = plan(targets: ["10.1.2.0/24"], interfaces: ["10.1.2.0": "en0", "10.1.2.255": "en0"])
        guard case .skipped(let reason)? = route(result, cidr: "10.1.2.0/24")?.state else {
            return XCTFail("expected a skipped route")
        }
        XCTAssertTrue(reason.contains("does not route"))
        XCTAssertTrue(result.advertisedCIDRs.isEmpty)
    }

    func testOnlyOneEndOfTheRangeGoingThroughTheTunnelIsNotEnough() {
        let result = plan(
            targets: ["10.1.2.0/24"],
            interfaces: ["10.1.2.0": tunnel, "10.1.2.255": "en0"]
        )
        XCTAssertEqual(result.advertisedCIDRs, [])
    }

    func testExclusionsThatOverlapTheIncludeAreSkippedWithAReason() {
        let result = plan(
            targets: ["10.1.2.0/24%10.1.2.128/25"],
            interfaces: ["10.1.2.0": tunnel, "10.1.2.255": tunnel]
        )
        guard case .skipped(let reason)? = route(result, cidr: "10.1.2.0/24")?.state else {
            return XCTFail("expected a skipped route")
        }
        XCTAssertTrue(reason.contains("hole"))
    }

    func testLeadingExcludeFromAnotherTargetSkipsTheInclude() {
        // vpn-slice takes an exclusion as its own target, `%10.0.0.0/24`; it
        // applies to every include in the list, including ones that appear
        // before it.
        let result = plan(
            targets: ["10.1.2.0/24", "%10.1.2.128/25"],
            interfaces: ["10.1.2.0": tunnel, "10.1.2.255": tunnel]
        )
        guard case .skipped(let reason)? = route(result, cidr: "10.1.2.0/24")?.state else {
            return XCTFail("expected the include to be skipped")
        }
        XCTAssertTrue(reason.contains("excluded"))
        XCTAssertTrue(result.advertisedCIDRs.isEmpty)
    }

    func testExcludeAlsoAppliesToDomainsAndDnsServers() {
        let result = plan(
            targets: ["site.example.com", "%10.0.0.0/8"],
            resolved: ["site.example.com": [IPAddress.parseIPv4("10.1.2.3")!]],
            interfaces: ["10.1.2.3": tunnel, "10.0.0.53": tunnel]
        )
        // Both the domain's /32 and the DNS server /32 are inside the exclude.
        XCTAssertTrue(result.advertisedCIDRs.isEmpty)
    }

    func testMalformedExcludeAdvertisesNothing() {
        let result = plan(
            targets: ["10.1.2.0/24", "%not-a-network"],
            interfaces: ["10.1.2.0": tunnel, "10.1.2.255": tunnel]
        )
        XCTAssertNotNil(result.failure)
        XCTAssertTrue(result.routes.isEmpty)
        XCTAssertTrue(result.advertisedCIDRs.isEmpty)
    }

    func testSeveralAliasesAreAccepted() {
        let result = plan(
            targets: ["first.example.com=second.example.com=10.1.2.3", "a=b=10.1.2.4"],
            interfaces: ["10.1.2.3": tunnel, "10.1.2.4": tunnel]
        )
        XCTAssertEqual(route(result, cidr: "10.1.2.3/32")?.state, .pending)
        XCTAssertEqual(route(result, cidr: "10.1.2.4/32")?.state, .pending)
    }

    func testAliasAdvertisesTheAddressSide() {
        let result = plan(
            targets: ["alias.example.net=10.1.2.3"],
            interfaces: ["10.1.2.3": tunnel]
        )
        XCTAssertEqual(route(result, cidr: "10.1.2.3/32")?.source, "alias.example.net=10.1.2.3")
    }

    func testWildcardIsSkippedAndExplained() {
        let result = plan(targets: ["*.example.com"])
        guard case .skipped(let reason)? = result.routes.first?.state else {
            return XCTFail("expected a skipped route")
        }
        XCTAssertTrue(reason.contains("Wildcards"))
    }

    func testDangerousRoutesAreSkipped() {
        let result = plan(targets: ["0.0.0.0/0", "127.0.0.1", "169.254.1.1"], interfaces: [:])
        XCTAssertTrue(result.advertisedCIDRs.isEmpty)
        for text in ["0.0.0.0/0", "127.0.0.1/32", "169.254.1.1/32"] {
            guard case .skipped? = route(result, cidr: text)?.state else {
                return XCTFail("\(text) was not skipped")
            }
        }
    }

    func testMacLanAddressIsSkipped() {
        let result = plan(
            targets: ["10.9.9.0/24"],
            interfaces: ["10.9.9.0": tunnel, "10.9.9.255": tunnel],
            lan: [IPAddress.parseIPv4("10.9.9.9")!]
        )
        guard case .skipped(let reason)? = route(result, cidr: "10.9.9.0/24")?.state else {
            return XCTFail("expected a skipped route")
        }
        XCTAssertTrue(reason.contains("LAN address"))
    }

    func testDomainUsesFreshDnsAnswers() {
        let result = plan(
            targets: ["site.example.com"],
            resolved: ["site.example.com": [IPAddress.parseIPv4("10.1.2.3")!]],
            interfaces: ["10.1.2.3": tunnel]
        )
        XCTAssertEqual(route(result, cidr: "10.1.2.3/32")?.kind, .domain)
        XCTAssertTrue(result.warnings.contains { $0.contains("same IP address") })
    }

    func testDomainFallsBackToHostsEntries() {
        let result = plan(
            targets: ["site.example.com"],
            interfaces: ["10.1.2.3": tunnel]
        )
        XCTAssertEqual(route(result, cidr: "10.1.2.3/32")?.state, .pending)
    }

    func testAnEmptyFreshAnswerDoesNotResurrectAStaleHostsEntry() {
        let result = plan(
            targets: ["site.example.com"],
            resolved: ["site.example.com": []],
            interfaces: ["10.1.2.3": tunnel]
        )
        XCTAssertTrue(result.advertisedCIDRs.isEmpty)
        XCTAssertTrue(result.routes.contains { $0.cidr == nil })
    }

    func testNewDnsAnswerWithoutATunnelRouteIsSkippedWithReconnectAdvice() {
        let result = plan(
            targets: ["site.example.com"],
            resolved: ["site.example.com": [IPAddress.parseIPv4("10.5.5.5")!]],
            interfaces: ["10.5.5.5": "en0"]
        )
        guard case .skipped(let reason)? = route(result, cidr: "10.5.5.5/32")?.state else {
            return XCTFail("expected a skipped route")
        }
        XCTAssertTrue(reason.contains("Reconnect the VPN"))
    }

    func testDnsServersAreAdvertisedAsHostRoutesWhenRouted() {
        let result = plan(
            targets: ["10.1.2.3"],
            interfaces: ["10.1.2.3": tunnel, "10.0.0.53": tunnel]
        )
        XCTAssertEqual(result.dnsServers.map(\.text), ["10.0.0.53"])
        XCTAssertEqual(route(result, cidr: "10.0.0.53/32")?.kind, .dns)
    }

    func testDnsServerWithoutATunnelRouteIsSkipped() {
        let result = plan(
            targets: ["10.1.2.3"],
            interfaces: ["10.1.2.3": tunnel, "10.0.0.53": "en0"]
        )
        guard case .skipped? = route(result, cidr: "10.0.0.53/32")?.state else {
            return XCTFail("expected a skipped DNS route")
        }
    }

    func testIPv6IsOnlyAdvertisedWhenVpnSliceRoutedIt() {
        let withoutEvidence = plan(
            targets: ["2001:db8::1"],
            interfaces: ["2001:db8::1": tunnel]
        )
        XCTAssertTrue(withoutEvidence.advertisedCIDRs.isEmpty)

        let withEvidence = plan(
            targets: ["2001:db8::1"],
            hosts: hostsText(["2001:db8::1\thost.example.com\t\t# vpn-slice-utun4 AUTOCREATED"]),
            interfaces: ["2001:db8::1": tunnel]
        )
        XCTAssertEqual(route(withEvidence, cidr: "2001:db8::1/128")?.state, .pending)
    }

    func testRoutesAreNeverAggregated() {
        let result = plan(
            targets: ["10.1.2.0/24", "10.1.2.3"],
            interfaces: ["10.1.2.0": tunnel, "10.1.2.255": tunnel, "10.1.2.3": tunnel]
        )
        XCTAssertEqual(Set(result.advertisedCIDRs), ["10.1.2.0/24", "10.1.2.3/32"])
    }

    func testDuplicateTargetsProduceOneRouteWithStableId() {
        let result = plan(
            targets: ["10.1.2.0/24", "10.1.2.3/24"],
            interfaces: ["10.1.2.0": tunnel, "10.1.2.255": tunnel]
        )
        XCTAssertEqual(result.advertisedCIDRs, ["10.1.2.0/24"])
        // The VPN DNS server is listed separately, as a skipped route.
        XCTAssertEqual(result.routes.filter { $0.kind == .slice }.map(\.id), ["slice:10.1.2.0/24"])
    }

    func testAPartlyMalformedEmbeddedExcludeAdvertisesNothing() {
        let result = plan(
            targets: ["10.1.0.0/16%10.1.5.0/24,garbage", "10.2.0.0/16"],
            interfaces: ["10.2.0.0": tunnel, "10.2.255.255": tunnel]
        )
        XCTAssertTrue(result.advertisedCIDRs.isEmpty)
        XCTAssertNotNil(result.failure)
    }

    func testAWildcardInAnExcludeIsMalformedNotIgnored() {
        let result = plan(
            targets: ["%10.2.*", "10.2.0.0/16"],
            interfaces: ["10.2.0.0": tunnel, "10.2.255.255": tunnel]
        )
        XCTAssertTrue(result.advertisedCIDRs.isEmpty)
        XCTAssertNotNil(result.failure)
    }

    func testRouteCountIsCappedWithAMessage() {
        let result = plan(
            targets: ["10.1.2.0/24", "10.1.3.0/24"],
            interfaces: [
                "10.1.2.0": tunnel, "10.1.2.255": tunnel,
                "10.1.3.0": tunnel, "10.1.3.255": tunnel,
            ],
            maxRoutes: 1
        )
        XCTAssertEqual(result.advertisedCIDRs.count, 1)
        XCTAssertTrue(result.warnings.contains { $0.contains("Only the first 1 routes") })
    }

    func testSplitDnsSuggestsParentsOfDomainTargets() {
        let result = plan(
            targets: ["www.example.com"],
            resolved: ["www.example.com": [IPAddress.parseIPv4("10.1.2.3")!]],
            interfaces: ["10.1.2.3": tunnel]
        )
        XCTAssertEqual(result.splitDNSDomains, ["example.com"])
    }

    func testSplitDnsHeuristicCoversUnlistedCountrySuffixes() {
        XCTAssertEqual(RemoteRouterSplitDNS.suggestion(for: "host.com.au"), "host.com.au")
        XCTAssertEqual(RemoteRouterSplitDNS.suggestion(for: "host.foo.com.au"), "foo.com.au")
        XCTAssertEqual(RemoteRouterSplitDNS.suggestion(for: "host.example.co.uk"), "example.co.uk")
    }

    func testNoUsableRouteExplainsItselfWithoutBlamingSplitTunneling() {
        let result = plan(targets: ["10.1.2.0/24"], interfaces: [:])
        XCTAssertFalse(result.requiresSplitTunneling)
        XCTAssertNotNil(result.failure)
        XCTAssertTrue(result.warnings.contains { $0.contains("No usable route") })
    }

    func testSkipsHaveNilCidrForNamesAndRealCidrsForNetworks() {
        let result = plan(targets: ["*.example.com", "127.0.0.1"])
        let wildcard = result.routes.first { $0.source == "*.example.com" }
        XCTAssertNil(wildcard?.cidr)
        let loopback = result.routes.first { $0.cidr == "127.0.0.1/32" }
        XCTAssertNotNil(loopback)
    }
}

// MARK: - Status and preferences

final class RemoteRouterStatusTests: XCTestCase {

    private func json(_ object: [String: Any]) -> String {
        String(data: try! JSONSerialization.data(withJSONObject: object), encoding: .utf8)!
    }

    func testParsesSelfRoutesKeyExpiryAndPhones() throws {
        let peer: [String: Any] = [
            "ID": "peer-1",
            "UserID": 7,
            "OS": "iOS",
            "DNSName": "phone.example.ts.net.",
            "Online": true,
            "LastSeen": "2026-01-02T03:04:05Z",
        ]
        let status = try RemoteRouterStatus.parse(json([
            "BackendState": "Running",
            "Self": [
                "UserID": 7,
                "AllowedIPs": ["10.1.2.0/24", "100.64.0.1"],
                "KeyExpiry": "2027-01-02T03:04:05Z",
            ],
            "Peer": ["peer-1": peer],
        ]))
        XCTAssertTrue(status.isRunning)
        XCTAssertEqual(status.selfUserID, 7)
        XCTAssertEqual(status.selfAllowedIPs, ["10.1.2.0/24", "100.64.0.1"])
        XCTAssertNotNil(status.keyExpiry)
        XCTAssertEqual(status.peers.count, 1)
        XCTAssertEqual(status.peers.first?.name, "phone.example.ts.net")
        XCTAssertEqual(status.peers.first?.os, "iOS")
        XCTAssertEqual(status.otherUserPeers, 0)
        XCTAssertEqual(status.taggedPeers, 0)
    }

    func testNeverExpiryIsNil() throws {
        let status = try RemoteRouterStatus.parse(json([
            "BackendState": "Running",
            "Self": ["UserID": 7, "KeyExpiry": "0001-01-01T00:00:00Z"],
        ]))
        XCTAssertNil(status.keyExpiry)
    }

    func testReadsTheMachineNameAndDNSNameTheAdminConsoleShows() throws {
        let status = try RemoteRouterStatus.parse(json([
            "BackendState": "Running",
            "Self": [
                "ID": "node-abc",
                "HostName": "mac-mini",
                "DNSName": "mac-mini.tail1234.ts.net.",
            ],
        ]))
        XCTAssertEqual(status.selfID, "node-abc")
        XCTAssertEqual(status.selfHostName, "mac-mini")
        XCTAssertEqual(status.selfDNSName, "mac-mini.tail1234.ts.net")
    }

    func testPeersFromOtherUsersAndTaggedPeersAreCounted() throws {
        let status = try RemoteRouterStatus.parse(json([
            "BackendState": "Running",
            "Self": ["UserID": 7],
            "Peer": [
                "a": ["UserID": 8, "OS": "iOS"],
                "b": ["UserID": 7, "OS": "linux", "Tags": ["tag:server"]],
                "c": ["UserID": 7, "OS": "macOS"],
            ],
        ]))
        XCTAssertEqual(status.otherUserPeers, 1)
        XCTAssertEqual(status.taggedPeers, 1)
        XCTAssertTrue(status.peers.isEmpty, "only same-user untagged phones are phones")
    }

    func testAndroidIsAPhone() throws {
        let status = try RemoteRouterStatus.parse(json([
            "BackendState": "Running",
            "Self": ["UserID": 7],
            "Peer": ["a": ["UserID": 7, "OS": "android", "Online": false]],
        ]))
        XCTAssertEqual(status.peers.count, 1)
        XCTAssertFalse(status.peers[0].online)
    }

    func testNeedsLoginAndAuthURL() throws {
        let status = try RemoteRouterStatus.parse(json([
            "BackendState": "NeedsLogin",
            "AuthURL": "https://login.example.com/session",
            "Self": ["UserID": 7],
        ]))
        XCTAssertTrue(status.needsLogin)
        XCTAssertEqual(status.authURL, "https://login.example.com/session")
    }

    func testInvalidJSONIsAnError() {
        XCTAssertThrowsError(try RemoteRouterStatus.parse("not json"))
    }
}

final class RemoteRouterPreferencesTests: XCTestCase {

    func testSafePreferences() {
        let preferences = RemoteRouterPreferences.parse("""
        {"CorpDNS":false,"RouteAll":false,"AdvertiseRoutes":["10.1.2.0/24"],"AdvertiseExitNode":false}
        """)
        XCTAssertNotNil(preferences)
        XCTAssertNil(preferences?.unsafeReason)
    }

    func testAcceptingDnsIsUnsafe() {
        let preferences = RemoteRouterPreferences.parse("""
        {"CorpDNS":true,"RouteAll":false,"AdvertiseRoutes":[]}
        """)
        XCTAssertNotNil(preferences?.unsafeReason)
    }

    func testAcceptingRoutesIsUnsafe() {
        let preferences = RemoteRouterPreferences.parse("""
        {"CorpDNS":false,"RouteAll":true,"AdvertiseRoutes":[]}
        """)
        XCTAssertNotNil(preferences?.unsafeReason)
    }

    func testExitNodeOfferIsUnsafeEvenWithoutTheFlag() {
        let preferences = RemoteRouterPreferences.parse("""
        {"CorpDNS":false,"RouteAll":false,"AdvertiseRoutes":["0.0.0.0/0"]}
        """)
        XCTAssertNotNil(preferences?.unsafeReason)
    }

    func testUnreadablePreferencesAreNotSafeByDefault() {
        let preferences = RemoteRouterPreferences.parse("{}")
        XCTAssertNotNil(preferences?.unsafeReason)
        XCTAssertNil(RemoteRouterPreferences.parse("nope"))
    }
}

// MARK: - LaunchAgent

final class RemoteRouterLaunchAgentTests: XCTestCase {

    private func paths() -> RemoteRouterPaths {
        RemoteRouterPaths(
            supportDirectory: URL(fileURLWithPath: "/tmp/td-router-agent"),
            launchAgentDirectory: URL(fileURLWithPath: "/tmp/td-router-agents")
        )
    }

    private var agent: RemoteRouterLaunchAgent {
        RemoteRouterLaunchAgent(
            daemon: URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled"),
            paths: paths()
        )
    }

    func testDaemonArguments() {
        let arguments = RemoteRouterLaunchAgent.daemonArguments(paths: paths())
        XCTAssertTrue(arguments.contains("--tun=userspace-networking"))
        XCTAssertTrue(arguments.contains("--state=/tmp/td-router-agent/tailscaled.state"))
        XCTAssertTrue(arguments.contains("--statedir=/tmp/td-router-agent"))
        XCTAssertTrue(arguments.contains("--socket=/tmp/td-router-agent/tailscaled.sock"))
        XCTAssertTrue(arguments.contains("--port=0"))
        XCTAssertTrue(arguments.contains("--no-logs-no-support"))
        XCTAssertEqual(agent.programArguments, ["/opt/homebrew/bin/tailscaled"] + arguments)
    }

    func testPropertyListShape() {
        let plist = agent.propertyList
        XCTAssertEqual(plist["Label"] as? String, "com.turtlediver.remote-router")
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
        XCTAssertNotNil(plist["ThrottleInterval"])
        XCTAssertEqual(plist["StandardOutPath"] as? String, "/dev/null")
        XCTAssertEqual(plist["StandardErrorPath"] as? String, "/dev/null")
        let environment = plist["EnvironmentVariables"] as? [String: String]
        XCTAssertEqual(environment?.keys.sorted(), ["PATH"])
    }

    func testRoundTripAndLayoutOwnership() throws {
        let data = try agent.encoded()
        let parsed = RemoteRouterLaunchAgent.parse(data)
        XCTAssertNotNil(parsed)
        XCTAssertTrue(agent.matches(parsed!))
        XCTAssertTrue(agent.isOurLayout(parsed!))
    }

    func testAForeignProgramUnderOurLabelIsNotOurs() throws {
        let foreign: [String: Any] = [
            "Label": "com.turtlediver.remote-router",
            "ProgramArguments": ["/usr/local/bin/other-daemon", "--socket=/tmp/x"],
        ]
        XCTAssertFalse(agent.isOurLayout(foreign))
        XCTAssertFalse(agent.matches(foreign))
    }

    func testAnotherLabelIsNotOurs() {
        let foreign: [String: Any] = [
            "Label": "com.example.something",
            "ProgramArguments": agent.programArguments,
        ]
        XCTAssertFalse(agent.isOurLayout(foreign))
    }

    func testSystemStoreRefusesUnderXCTest() {
        XCTAssertThrowsError(try SystemRemoteRouterLaunchAgentStore()) { error in
            XCTAssertEqual(error as? RemoteRouterError, .unavailableUnderTesting)
        }
    }
}

// MARK: - Service

final class RemoteRouterAdvertisementGuardTests: XCTestCase {

    func testAdvertisementIsBlockedByVPNOrTunnelLoss() {
        XCTAssertFalse(RemoteRouterAdvertisementGuard.stillJustified(
            vpnConnected: false,
            tunnelDevice: "utun4",
            tunnelIsUp: { _ in true }
        ))
        XCTAssertFalse(RemoteRouterAdvertisementGuard.stillJustified(
            vpnConnected: true,
            tunnelDevice: "utun4",
            tunnelIsUp: { _ in false }
        ))
        XCTAssertTrue(RemoteRouterAdvertisementGuard.stillJustified(
            vpnConnected: true,
            tunnelDevice: "utun4",
            tunnelIsUp: { $0 == "utun4" }
        ))
        // A plan without a tunnel device is covered by the VPN flag alone.
        XCTAssertTrue(RemoteRouterAdvertisementGuard.stillJustified(
            vpnConnected: true,
            tunnelDevice: nil,
            tunnelIsUp: { _ in false }
        ))
    }
}

final class RemoteRouterGuardLaunchAgentTests: XCTestCase {

    private func agent() -> RemoteRouterGuardLaunchAgent {
        RemoteRouterGuardLaunchAgent(
            appExecutable: URL(
                fileURLWithPath: "/Applications/TurtleDiver.app/Contents/MacOS/TurtleDiver"
            ),
            guardArguments: [
                "--remote-router-guard",
                "--owner-pid=123",
                "--owner-start-sec=1",
                "--owner-start-usec=2",
                "--",
                "/opt/homebrew/bin/tailscaled",
                "--state=/tmp/td/tailscaled.state",
                "--socket=/tmp/td/tailscaled-abc.sock",
            ]
        )
    }

    func testManagedGuardIsOneShotAndOwnedByTheApp() throws {
        let plist = agent().propertyList
        XCTAssertEqual(plist["Label"] as? String, RemoteRouterGuardLaunchAgent.label)
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, false)
        XCTAssertEqual(plist["AbandonProcessGroup"] as? Bool, false)
        XCTAssertEqual((plist["ProgramArguments"] as? [String])?.first,
                       "/Applications/TurtleDiver.app/Contents/MacOS/TurtleDiver")
        XCTAssertEqual(plist["StandardOutPath"] as? String, "/dev/null")
        XCTAssertEqual(plist["StandardErrorPath"] as? String, "/dev/null")
    }

    func testOurLayoutRequiresThisSupportTree() {
        let paths = RemoteRouterPaths(
            supportDirectory: URL(fileURLWithPath: "/tmp/td"),
            launchAgentDirectory: URL(fileURLWithPath: "/tmp/LaunchAgents")
        )
        let foreign: [String: Any] = [
            "Label": RemoteRouterGuardLaunchAgent.label,
            "ProgramArguments": [
                "/tmp/somebody",
                "--remote-router-guard",
                "--state=/tmp/elsewhere/tailscaled.state",
                "--socket=/tmp/elsewhere/tailscaled.sock",
            ],
        ]
        XCTAssertFalse(agent().isOurLayout(foreign, paths: paths))

        let own: [String: Any] = [
            "Label": RemoteRouterGuardLaunchAgent.label,
            "ProgramArguments": [
                "/Applications/TurtleDiver.app/Contents/MacOS/TurtleDiver",
                "--remote-router-guard",
                "--state=/tmp/td/tailscaled.state",
                "--socket=/tmp/td/tailscaled-abc.sock",
            ],
        ]
        XCTAssertTrue(agent().isOurLayout(own, paths: paths))
    }
}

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

final class RemoteRouterVersionTests: XCTestCase {

    func testAllowlistIsExactlyTheTwoPinnedBuilds() {
        XCTAssertEqual(
            RemoteRouterVersion.supported.map(\.text),
            ["1.106.4", "1.106.3"]
        )
        XCTAssertEqual(RemoteRouterVersion.supportedList, "1.106.4 or 1.106.3")
        XCTAssertTrue(RemoteRouterVersion(text: "1.106.4").isSupported)
        XCTAssertTrue(RemoteRouterVersion(text: "1.106.3").isSupported)
        // No range, no fallback.
        XCTAssertFalse(RemoteRouterVersion(text: "1.106.2").isSupported)
        XCTAssertFalse(RemoteRouterVersion(text: "1.106.5").isSupported)
        XCTAssertFalse(RemoteRouterVersion(text: "1.107.0").isSupported)
    }

    func testParseReadsOnlyTheFirstNonEmptyLine() {
        XCTAssertEqual(RemoteRouterVersion.parse("1.106.4\n")?.text, "1.106.4")
        XCTAssertEqual(RemoteRouterVersion.parse("1.106.3")?.text, "1.106.3")
        XCTAssertEqual(
            RemoteRouterVersion.parse("\n\n  1.106.4  \nextra lines\n")?.text,
            "1.106.4"
        )
        // A bogus numeric line after the first is never consulted.
        XCTAssertEqual(
            RemoteRouterVersion.parse("1.106.3\n1.9999.0\n")?.text,
            "1.106.3"
        )
    }

    func testSuffixAndDevelopmentBuildsAreRejected() {
        XCTAssertNil(RemoteRouterVersion.parse("1.106.3-t7e9e9a5\n"))
        XCTAssertNil(RemoteRouterVersion.parse("1.106.4-dev\n"))
        XCTAssertNil(RemoteRouterVersion.parse("devel\n1.106.4\n"))
        XCTAssertNil(RemoteRouterVersion.parse(""))
        XCTAssertNil(RemoteRouterVersion.parse("\n\n"))
        XCTAssertNil(RemoteRouterVersion.parse("1.106\n"))
        XCTAssertNil(RemoteRouterVersion.parse("1.106.4.1\n"))
        // The whole first line is the version, so a trailing word invalidates it.
        XCTAssertNil(RemoteRouterVersion.parse("1.106.3 unexpected\n"))
        XCTAssertNil(RemoteRouterVersion.parse("1.106.4 " + "(Homebrew)\n"))

        // The message reports exactly what was observed on the first line.
        XCTAssertEqual(RemoteRouterVersion.observed("\n 1.106.5\n"), "1.106.5")
        XCTAssertEqual(RemoteRouterVersion.observed("1.106.3 unexpected\n"), "1.106.3 unexpected")
        XCTAssertEqual(RemoteRouterVersion.observed("\n"), "no version line")
    }
}

final class RemoteRouterServiceTests: XCTestCase {

    private func makePaths() -> RemoteRouterPaths {
        let root = URL(fileURLWithPath: "/tmp/td-service-" + UUID().uuidString.prefix(8).lowercased())
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return RemoteRouterPaths(
            supportDirectory: root.appendingPathComponent("remote-router"),
            launchAgentDirectory: root.appendingPathComponent("LaunchAgents")
        )
    }

    private var tools: RemoteRouterTools {
        RemoteRouterTools(
            daemon: URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled"),
            cli: URL(fileURLWithPath: "/opt/homebrew/bin/tailscale")
        )
    }

    private func makeService(
        paths: RemoteRouterPaths,
        store: RouterFakeLaunchAgentStore,
        runner: RouterFakeRunner,
        toolsInstalled: Bool = true,
        guardProvider: any RemoteRouterGuardProviding = FakeGuardProvider(),
        version: String = "1.106.4",
        processProbe: (@Sendable (Int32, Bool) -> Bool)? = nil
    ) -> RemoteRouterService {
        RemoteRouterService(
            paths: paths,
            tools: toolsInstalled ? tools : nil,
            runner: runner,
            launchAgentStore: store,
            timeout: 2,
            appExecutable: URL(fileURLWithPath: "/Applications/TurtleDiver.app/Contents/MacOS/TurtleDiver"),
            guardProvider: guardProvider,
            versionOverride: version,
            legacySocketOwned: { _, _ in true },
            toolResolver: { $0 },
            processProbe: processProbe
        )
    }

    /// A test-controlled process fence: a set of PIDs reported as alive.
    private final class ProcessFence: @unchecked Sendable {
        private let lock = NSLock()
        private var alive: Set<Int32>

        init(alive: Set<Int32>) { self.alive = alive }
        func set(_ pids: Set<Int32>) { lock.lock(); alive = pids; lock.unlock() }
        var probe: @Sendable (Int32, Bool) -> Bool {
            { [self] pid, _ in
                lock.lock(); defer { lock.unlock() }
                return alive.contains(pid)
            }
        }
    }

    private final class LaunchState: @unchecked Sendable {
        private let lock = NSLock()
        private let store: RouterFakeLaunchAgentStore
        private let paths: RemoteRouterPaths
        private var loadedLabels: Set<String> = []
        private var stoppedLabels: Set<String> = []
        private var loadedJobData: [String: Data] = [:]
        private var bootstraps = 0
        private var bootouts = 0
        private var failBootstrap = false
        private var daemonDown = false

        init(store: RouterFakeLaunchAgentStore, paths: RemoteRouterPaths) {
            self.store = store
            self.paths = paths
        }

        func configure(failBootstrap: Bool = false) {
            lock.lock(); self.failBootstrap = failBootstrap; lock.unlock()
        }
        func seedLoaded(_ label: String) {
            lock.lock()
            loadedLabels.insert(label)
            let url = label == RemoteRouterLaunchAgent.label
                ? paths.legacyPlistURL
                : paths.guardPlistURL
            if let data = store.data(at: url) { loadedJobData[label] = data }
            lock.unlock()
        }

        /// launchd knows the label but reports the job loaded with no running
        /// process: `state = not running`, no `pid` line.
        func seedLoadedStopped(_ label: String) {
            seedLoaded(label)
            lock.lock(); stoppedLabels.insert(label); lock.unlock()
        }
        var bootstrapCount: Int { lock.lock(); defer { lock.unlock() }; return bootstraps }
        var bootoutCount: Int { lock.lock(); defer { lock.unlock() }; return bootouts }
        var isDaemonDown: Bool { lock.lock(); defer { lock.unlock() }; return daemonDown }
        func isLoaded(_ label: String) -> Bool {
            lock.lock(); defer { lock.unlock() }; return loadedLabels.contains(label)
        }

        func handle(_ arguments: [String]) -> RemoteRouterCommandResult {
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
                let url = label == RemoteRouterLaunchAgent.label
                    ? paths.legacyPlistURL
                    : paths.guardPlistURL
                guard let data = loadedJobData[label] ?? store.data(at: url),
                      let plist = RemoteRouterGuardLaunchAgent.parse(data),
                      let programArguments = plist["ProgramArguments"] as? [String] else {
                    return success("")
                }
                let body = programArguments.map { "\t\t\($0)" }.joined(separator: "\n")
                let identity = stoppedLabels.contains(label)
                    ? "\tstate = not running\n"
                    : "\tpid = 999999\n\tstate = running\n"
                return success("""
                gui/1/\(label) = {
                \tpath = \(url.path)
                \(identity)\tprogram = \(programArguments.first ?? "")
                \targuments = {
                \(body)
                \t}
                }
                """)
            case "bootstrap":
                if failBootstrap {
                    return RemoteRouterCommandResult(status: 1, stdout: "", stderr: "load failed")
                }
                bootstraps += 1
                loadedLabels.insert(RemoteRouterGuardLaunchAgent.label)
                if let data = store.data(at: paths.guardPlistURL) {
                    loadedJobData[RemoteRouterGuardLaunchAgent.label] = data
                }
                daemonDown = false
                return success()
            case "bootout":
                bootouts += 1
                loadedLabels.remove(label)
                daemonDown = true
                return success()
            default:
                return success()
            }
        }
    }

    func testEnsureRunningWritesThePlistAndBootstrapsOnce() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let cli = ScriptedCLI()
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            XCTAssertEqual(executable, "/opt/homebrew/bin/tailscale")
            XCTAssertTrue(arguments.first?.hasPrefix("--socket=") == true)
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)

        try service.ensureRunning()
        XCTAssertEqual(state.bootstrapCount, 1)
        XCTAssertEqual(store.paths, [paths.guardPlistURL.path])
        let attributes = try FileManager.default.attributesOfItem(atPath: paths.supportDirectory.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o700)

        // A second pass sees a loaded guard, a matching record and a matching
        // owner: no restart.
        try service.ensureRunning()
        XCTAssertEqual(state.bootstrapCount, 1)
    }

    func testAForeignPlistIsRefusedAndLeftUntouched() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let foreign: [String: Any] = [
            "Label": RemoteRouterGuardLaunchAgent.label,
            "ProgramArguments": [
                "/tmp/not-our-daemon",
                "--remote-router-guard",
                "--state=/tmp/elsewhere/tailscaled.state",
                "--socket=/tmp/elsewhere/tailscaled.sock",
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: foreign, format: .xml, options: 0)
        try store.write(data, at: paths.guardPlistURL)
        let state = LaunchState(store: store, paths: paths)
        let runner = RouterFakeRunner { _, arguments in state.handle(arguments) }
        let service = makeService(paths: paths, store: store, runner: runner)

        XCTAssertThrowsError(try service.ensureRunning()) { error in
            guard case .runtimeConflict? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(store.data(at: paths.guardPlistURL), data)
        XCTAssertEqual(state.bootstrapCount, 0)
    }

    func testBootstrapFailureRollsBackThePlistThisCallWrote() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        state.configure(failBootstrap: true)
        let runner = RouterFakeRunner { _, arguments in state.handle(arguments) }
        let service = makeService(paths: paths, store: store, runner: runner)

        XCTAssertThrowsError(try service.ensureRunning())
        XCTAssertTrue(store.paths.isEmpty)
    }

    func testStopBootsOutAndRemovesThePlistButKeepsTheIdentity() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let cli = ScriptedCLI()
        cli.isDaemonDown = { state.isDaemonDown }
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)

        try service.ensureRunning()
        try Data("state".utf8).write(to: paths.stateFile)
        try service.stop()

        XCTAssertEqual(state.bootoutCount, 1)
        XCTAssertTrue(store.paths.isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.stateFile.path))
    }

    func testStopRefusesAForeignPlistAndDoesNotBootItOut() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let runner = RouterFakeRunner { _, arguments in state.handle(arguments) }
        let service = makeService(paths: paths, store: store, runner: runner)
        try service.prepare()

        let foreign: [String: Any] = [
            "Label": RemoteRouterGuardLaunchAgent.label,
            "ProgramArguments": [
                "/tmp/somebody-elses-daemon",
                "--remote-router-guard",
                "--state=/tmp/elsewhere/tailscaled.state",
                "--socket=/tmp/elsewhere/tailscaled.sock",
            ],
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: foreign, format: .xml, options: 0)
        try store.write(data, at: paths.guardPlistURL)

        XCTAssertThrowsError(try service.stop()) { error in
            guard case .runtimeConflict? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(state.bootoutCount, 0)
        XCTAssertEqual(store.data(at: paths.guardPlistURL), data)
    }

    func testStopWithoutTheHomebrewToolsStillRemovesOurAgent() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let runner = RouterFakeRunner { _, arguments in state.handle(arguments) }
        let daemon = URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled")
        let daemonArguments = RemoteRouterLaunchAgent.daemonArguments(
            paths: paths,
            socketPath: paths.socketPath,
            configPath: paths.configURL.path
        )
        let guardArguments = try FakeGuardProvider().guardArguments(
            daemon: daemon,
            daemonArguments: daemonArguments,
            paths: paths
        )
        let agent = RemoteRouterGuardLaunchAgent(
            appExecutable: URL(fileURLWithPath: "/Applications/TurtleDiver.app/Contents/MacOS/TurtleDiver"),
            guardArguments: guardArguments
        )
        try store.write(agent.encoded(), at: paths.guardPlistURL)
        state.seedLoaded(RemoteRouterGuardLaunchAgent.label)

        let service = makeService(paths: paths, store: store, runner: runner, toolsInstalled: false)
        try service.stop()

        XCTAssertEqual(state.bootoutCount, 1)
        XCTAssertTrue(store.paths.isEmpty)
    }

    func testEnsureRunningWithoutToolsIsAUsefulError() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let runner = RouterFakeRunner { _, _ in success() }
        let service = makeService(paths: paths, store: store, runner: runner, toolsInstalled: false)
        XCTAssertThrowsError(try service.ensureRunning()) { error in
            guard case .toolsMissing? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    /// A scripted daemon: `set` remembers the advertised list, and `debug prefs`
    /// reports exactly that list with the three safe preferences.
    private final class ScriptedCLI: @unchecked Sendable {
        private let lock = NSLock()
        private var routes: [String] = []
        private var unsafePreferences = false
        private var failSet = false
        var isDaemonDown: (@Sendable () -> Bool)?

        func configure(unsafePreferences: Bool = false, failSet: Bool = false) {
            lock.lock(); self.unsafePreferences = unsafePreferences; self.failSet = failSet; lock.unlock()
        }
        func seedRoutes(_ routes: [String]) {
            lock.lock(); self.routes = routes; lock.unlock()
        }
        var advertised: [String] { lock.lock(); defer { lock.unlock() }; return routes }
        var setCount: Int { lock.lock(); defer { lock.unlock() }; return setCalls }
        private var setCalls = 0

        /// Only called from `handle`, with the lock already held.
        private func prefsJSON() -> String {
            let list = routes.map { "\"\($0)\"" }.joined(separator: ",")
            return """
            {"CorpDNS":\(unsafePreferences),"RouteAll":false,"AdvertiseRoutes":[\(list)],"AdvertiseExitNode":false}
            """
        }

        func handle(_ arguments: [String]) -> RemoteRouterCommandResult {
            lock.lock()
            defer { lock.unlock() }
            guard arguments.count >= 2 else { return success("{}") }
            if let isDaemonDown, isDaemonDown(), arguments[1] == "status" {
                return RemoteRouterCommandResult(status: 1, stdout: "", stderr: "not running")
            }
            switch arguments[1] {
            case "status":
                return success(#"{"BackendState":"Running","Self":{"UserID":7,"AllowedIPs":[]}}"#)
            case "set":
                setCalls += 1
                if failSet {
                    return RemoteRouterCommandResult(status: 1, stdout: "", stderr: "refused")
                }
                if let flag = arguments.first(where: { $0.hasPrefix("--advertise-routes=") }) {
                    let value = String(flag.dropFirst("--advertise-routes=".count))
                    routes = value.isEmpty ? [] : value.split(separator: ",").map(String.init)
                }
                return success()
            case "debug":
                return success(prefsJSON())
            default:
                return success("{}")
            }
        }
    }

    func testSetRoutesIsScopedAndConfirmedByPreferences() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let cli = ScriptedCLI()
        let state = LaunchState(store: store, paths: paths)
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            XCTAssertEqual(executable, "/opt/homebrew/bin/tailscale")
            XCTAssertTrue(arguments.first?.hasPrefix("--socket=") == true)
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)
        try service.ensureRunning()

        try service.setRoutes(["10.1.2.0/24"])
        XCTAssertEqual(cli.advertised, ["10.1.2.0/24"])

        try service.withdrawRoutes()
        XCTAssertEqual(cli.advertised, [])
    }

    func testUnsafePreferencesMakeAnAdvertiseFail() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let cli = ScriptedCLI()
        let state = LaunchState(store: store, paths: paths)
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)
        try service.ensureRunning()

        // The daemon can become unsafe after a verified start (an outside
        // `tailscale set`, a tampered state). A `set` that silently accepted it
        // must not be treated as an advertisement.
        cli.configure(unsafePreferences: true)
        XCTAssertThrowsError(try service.setRoutes(["10.1.2.0/24"])) { error in
            guard case .unsafePreferences? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
    }

    func testMalformedOrDangerousRouteIsRefusedBeforeTheCommandRuns() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let cli = ScriptedCLI()
        let state = LaunchState(store: store, paths: paths)
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)
        try service.ensureRunning()

        for value in ["--advertise-everything", "10.0.0.0/8 127.0.0.1", "0.0.0.0/0", "127.0.0.1"] {
            XCTAssertThrowsError(try service.setRoutes([value]), value)
        }
        XCTAssertEqual(cli.setCount, 0)
    }

    func testUnsupportedVersionFailsClosedBeforeAnyGuardOrConfig() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let runner = RouterFakeRunner { _, arguments in state.handle(arguments) }
        let service = makeService(
            paths: paths,
            store: store,
            runner: runner,
            version: "1.107.0"
        )

        XCTAssertThrowsError(try service.ensureRunning()) { error in
            guard case .unsupportedVersion? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(state.bootstrapCount, 0)
        XCTAssertTrue(store.paths.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.configURL.path))
    }

    func testNeighbouringUnknownAndDevelopmentBuildsAreRejectedWithTheObservedBuild() throws {
        for observed in ["1.106.5", "1.106.2", "1.106.3-t7e9e9a5"] {
            let paths = makePaths()
            let store = RouterFakeLaunchAgentStore()
            let state = LaunchState(store: store, paths: paths)
            let runner = RouterFakeRunner { _, arguments in state.handle(arguments) }
            let service = makeService(
                paths: paths,
                store: store,
                runner: runner,
                version: observed
            )

            XCTAssertThrowsError(try service.ensureRunning(), observed) { error in
                guard case .unsupportedVersion(let message)? = error as? RemoteRouterError else {
                    return XCTFail("unexpected error: \(error)")
                }
                XCTAssertTrue(message.contains(observed), message)
                XCTAssertTrue(message.contains("1.106.4"), message)
                XCTAssertTrue(message.contains("1.106.3"), message)
                XCTAssertTrue(message.contains("README"), message)
                XCTAssertTrue(
                    message.contains("matching Homebrew tailscaled and tailscale"),
                    message
                )
                XCTAssertTrue(message.contains("Sync Now"), message)
                XCTAssertFalse(message.lowercased().contains("update tailscale"), message)
                XCTAssertFalse(message.contains("brew upgrade"), message)
            }
            XCTAssertEqual(state.bootstrapCount, 0, observed)
            XCTAssertTrue(store.paths.isEmpty, observed)
            XCTAssertFalse(FileManager.default.fileExists(atPath: paths.configURL.path), observed)
        }
    }

    func testPinnedOlderBuildStartsWithEmptyPrefsAndCanAdvertiseAfterwards() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let cli = ScriptedCLI()
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(
            paths: paths,
            store: store,
            runner: runner,
            version: "1.106.3"
        )

        let runtime = try service.ensureRuntime()
        XCTAssertEqual(state.bootstrapCount, 1)
        XCTAssertEqual(cli.advertised, [], "the daemon starts with an explicitly empty list")
        let startup = try XCTUnwrap(try service.preferences(socket: runtime.socketPath))
        XCTAssertEqual(startup.advertiseRoutes, [])
        XCTAssertNil(startup.unsafeReason)

        // `locked:false` is what keeps the dynamic edit legal on this build.
        try service.setRoutes(["10.1.2.0/24"], socket: runtime.socketPath)
        XCTAssertEqual(cli.advertised, ["10.1.2.0/24"])
    }

    func testStartWritesTheAlpha0ConfigAndAOneShotGuard() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let cli = ScriptedCLI()
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)
        let runtime = try service.ensureRuntime()

        let config = try String(contentsOf: paths.configURL, encoding: .utf8)
        XCTAssertEqual(config, RemoteRouterDaemonConfig.alpha0JSON)
        let object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(config.utf8)) as? [String: Any]
        )
        XCTAssertEqual(
            Set(object.keys),
            ["version", "locked", "advertiseRoutes", "acceptDNS", "acceptRoutes"]
        )
        XCTAssertEqual(object["version"] as? String, "alpha0")
        XCTAssertEqual(object["locked"] as? Bool, false)
        XCTAssertEqual(object["advertiseRoutes"] as? [String], [])
        XCTAssertEqual(object["acceptDNS"] as? Bool, false)
        XCTAssertEqual(object["acceptRoutes"] as? Bool, false)

        let data = try XCTUnwrap(store.data(at: paths.guardPlistURL))
        let plist = try XCTUnwrap(RemoteRouterGuardLaunchAgent.parse(data))
        XCTAssertEqual(plist["Label"] as? String, RemoteRouterGuardLaunchAgent.label)
        XCTAssertEqual(plist["RunAtLoad"] as? Bool, true)
        XCTAssertEqual(plist["KeepAlive"] as? Bool, false)
        XCTAssertEqual(plist["AbandonProcessGroup"] as? Bool, false)
        let arguments = try XCTUnwrap(plist["ProgramArguments"] as? [String])
        XCTAssertEqual(
            arguments.first,
            "/Applications/TurtleDiver.app/Contents/MacOS/TurtleDiver"
        )
        XCTAssertTrue(arguments.contains("--remote-router-guard"))
        XCTAssertTrue(arguments.contains("--config=" + paths.configURL.path))
        XCTAssertTrue(arguments.contains("--socket=" + runtime.socketPath))
        XCTAssertNotEqual(runtime.socketPath, paths.socketPath)
        XCTAssertEqual(service.currentSocket(), runtime.socketPath)
    }

    // MARK: Legacy retirement that cannot be proven

    /// An owned autoload plist is a known legacy artifact. `launchctl` has no
    /// job for the label and the CLI cannot answer on the legacy socket. A
    /// non-zero CLI result is not proof that the old state writer exited, so
    /// the retirement must not complete and no replacement may start.
    func testOwnedLegacyPlistWhoseWriterCannotBeProvenIsNotRetired() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let legacy = RemoteRouterLaunchAgent(
            daemon: URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled"),
            paths: paths
        )
        try store.write(legacy.encoded(), at: paths.legacyPlistURL)
        // No seeded label: launchd does not report the old job at all.

        let cli = ScriptedCLI()
        cli.isDaemonDown = { true }
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)

        XCTAssertFalse(
            try service.migrateLegacy().retired,
            "an unprovable writer must not be marked retired"
        )
        if let data = try? Data(contentsOf: paths.receiptURL),
           let receipt = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            XCTAssertNotEqual(receipt["stage"] as? String, "done")
        }

        XCTAssertThrowsError(try service.ensureRuntime())
        XCTAssertEqual(state.bootstrapCount, 0, "no replacement may start")
        XCTAssertEqual(state.bootoutCount, 0, "nothing was proven loaded, so nothing may be signalled")
    }

    /// A pending receipt written before any bootout, with no recorded PID, and
    /// no job loaded any more. A silent CLI is not proof of an exited writer.
    func testPendingReceiptWithoutABootoutOrPIDDoesNotCompleteOnASilentCLI() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let legacy = RemoteRouterLaunchAgent(
            daemon: URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled"),
            paths: paths
        )
        try RemoteRouterDirectory.prepare(paths.supportDirectory)
        let moved = paths.supportDirectory.appendingPathComponent("retired-legacy-stale.plist")
        let receipt = RemoteRouterLegacyReceipt(
            stage: .pending,
            plistData: try legacy.encoded(),
            movedTo: moved.path,
            withdrawalAttempted: false,
            updatedAt: Date(),
            pid: nil,
            bootoutAttempted: false
        )
        try JSONEncoder().encode(receipt).write(to: paths.receiptURL, options: [.atomic])
        // The autoload file was already moved out by the crashed run.
        try store.write(try legacy.encoded(), at: moved)

        let cli = ScriptedCLI()
        cli.isDaemonDown = { true }
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)

        XCTAssertFalse(
            try service.migrateLegacy().retired,
            "a silent CLI must not complete a retirement with no recorded PID"
        )

        XCTAssertThrowsError(try service.ensureRuntime())
        XCTAssertEqual(state.bootstrapCount, 0, "no replacement may start")
        XCTAssertEqual(state.bootoutCount, 0, "nothing may be signalled")
    }

    /// The ordinary fresh install: nothing to retire, nothing loaded. It must
    /// not be blocked by the fences above and must not create the support tree.
    func testFreshInstallWithoutLegacyArtifactsIsNotBlocked() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let cli = ScriptedCLI()
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)

        let outcome = try service.migrateLegacy()
        XCTAssertFalse(outcome.retired)
        XCTAssertNil(outcome.conflict)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: paths.supportDirectory.path),
            "a fresh install must not create the support tree to discover nothing"
        )
        XCTAssertTrue(
            runner.calls.allSatisfy { $0.arguments.first == "print" },
            "only the presence probe may run: \(runner.calls)"
        )

        let runtime = try service.ensureRuntime()
        XCTAssertEqual(state.bootstrapCount, 1)
        XCTAssertFalse(runtime.socketPath.isEmpty)
    }

    /// An unreadable retirement record is evidence, not a fresh install. It
    /// must not be erased, and it must not authorise a start.
    func testUnreadableLegacyReceiptBlocksInsteadOfLookingFresh() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let cli = ScriptedCLI()
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        try RemoteRouterDirectory.prepare(paths.supportDirectory)
        try Data("not a receipt".utf8).write(to: paths.receiptURL)

        let service = makeService(paths: paths, store: store, runner: runner)
        let outcome = try service.migrateLegacy()

        XCTAssertFalse(outcome.retired)
        let blocked = try XCTUnwrap(outcome.blocked)
        XCTAssertTrue(blocked.contains("TurtleDiver Remote Access node"), blocked)
        XCTAssertTrue(blocked.contains("VNC"), blocked)
        XCTAssertTrue(blocked.contains("not affected"), blocked)
        XCTAssertTrue(blocked.lowercased().contains("contact support"), blocked)
        XCTAssertTrue(blocked.contains("retirement record is unreadable"), blocked)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: paths.receiptURL.path),
            "the unreadable record is kept, never deleted"
        )

        XCTAssertThrowsError(try service.ensureRuntime())
        XCTAssertEqual(state.bootstrapCount, 0)
        XCTAssertEqual(state.bootoutCount, 0)
    }

    /// launchd reports the old label as loaded with `state = not running` and no
    /// PID, and the CLI is silent. That is not proof of an exited writer: nothing
    /// may be signalled, withdrawn, booted out or started, on this attempt or a
    /// retry.
    func testInactiveLegacyJobWithoutAPIDBlocksWithoutAnySignal() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let legacy = RemoteRouterLaunchAgent(
            daemon: URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled"),
            paths: paths
        )
        try store.write(legacy.encoded(), at: paths.legacyPlistURL)
        state.seedLoadedStopped(RemoteRouterLaunchAgent.label)

        let cli = ScriptedCLI()
        cli.isDaemonDown = { true }
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)

        let first = try service.migrateLegacy()
        XCTAssertFalse(first.retired, "an inactive job with no PID is not retired")
        XCTAssertNotNil(first.blocked)

        let receipt = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: paths.receiptURL)) as? [String: Any]
        )
        XCTAssertEqual(receipt["stage"] as? String, "pending")

        // The same evidence reaches the same answer on a retry.
        let second = try service.migrateLegacy()
        XCTAssertFalse(second.retired)
        XCTAssertNotNil(second.blocked)

        XCTAssertThrowsError(try service.ensureRuntime())
        XCTAssertEqual(state.bootstrapCount, 0, "no replacement router may start")
        XCTAssertEqual(state.bootoutCount, 0, "a job with no process identity is never booted out")
        XCTAssertEqual(cli.setCount, 0, "nothing is withdrawn without proof")
        let launchctlCalls = runner.calls.filter { $0.executable == "/bin/launchctl" }
        XCTAssertTrue(
            launchctlCalls.allSatisfy { $0.arguments.first == "print" },
            "\(launchctlCalls)"
        )
    }

    /// Nil, 0, 1 and negative PIDs are not process identities, and a PID with no
    /// recorded bootout proves nothing. A `.done` record built from any of them
    /// must not be trusted, and must not let Remove Router delete the evidence.
    func testDoneReceiptWithoutARealFencedPIDIsNeverTrusted() throws {
        let cases: [(pid: Int32?, bootoutAttempted: Bool)] = [
            (nil, true),
            (0, true),
            (1, true),
            (-7, true),
            (4242, false),
        ]
        for (pid, bootoutAttempted) in cases {
            let paths = makePaths()
            let store = RouterFakeLaunchAgentStore()
            let runner = RouterFakeRunner { _, _ in success() }
            let service = makeService(paths: paths, store: store, runner: runner)
            try RemoteRouterDirectory.prepare(paths.supportDirectory)
            let receipt = RemoteRouterLegacyReceipt(
                stage: .done,
                plistData: nil,
                movedTo: nil,
                withdrawalAttempted: true,
                updatedAt: Date(),
                pid: pid,
                bootoutAttempted: bootoutAttempted
            )
            try JSONEncoder().encode(receipt).write(to: paths.receiptURL, options: [.atomic])

            let label = "pid \(String(describing: pid)), bootout \(bootoutAttempted)"
            let outcome = try service.migrateLegacy()
            XCTAssertFalse(outcome.retired, label)
            XCTAssertNotNil(outcome.blocked, label)
            XCTAssertThrowsError(try service.removeState(), label)
            XCTAssertTrue(
                FileManager.default.fileExists(atPath: paths.receiptURL.path),
                label
            )
        }
    }

    /// Devices' Remove Router must not delete the support directory while a
    /// pending legacy retirement is still unresolved: that directory holds the
    /// receipt and the node identity.
    func testRemoveStateKeepsTheDirectoryWhenABlockedRetirementIsPending() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let runner = RouterFakeRunner { _, _ in success() }
        try RemoteRouterDirectory.prepare(paths.supportDirectory)
        let identity = Data("identity".utf8)
        try identity.write(to: paths.stateFile)
        let receipt = RemoteRouterLegacyReceipt(
            stage: .pending,
            plistData: nil,
            movedTo: nil,
            withdrawalAttempted: false,
            updatedAt: Date(),
            pid: nil,
            bootoutAttempted: false
        )
        try JSONEncoder().encode(receipt).write(to: paths.receiptURL, options: [.atomic])

        let service = makeService(paths: paths, store: store, runner: runner)

        XCTAssertThrowsError(try service.removeState()) { error in
            guard case .migrationFailed(let message)? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
            XCTAssertTrue(message.contains("No replacement router was started"), message)
            XCTAssertTrue(message.contains("Keep Remote Access off"), message)
            XCTAssertTrue(message.contains("Keep the files"), message)
        }
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: paths.supportDirectory.path),
            "the support directory must survive"
        )
        XCTAssertEqual(try Data(contentsOf: paths.stateFile), identity)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.receiptURL.path))
    }

    func testMigrationWithdrawsAndRetiresTheLegacyAgentBeforeTheGuardStarts() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let legacy = RemoteRouterLaunchAgent(
            daemon: URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled"),
            paths: paths
        )
        try store.write(legacy.encoded(), at: paths.legacyPlistURL)
        state.seedLoaded(RemoteRouterLaunchAgent.label)

        let cli = ScriptedCLI()
        cli.seedRoutes(["10.9.0.0/24"])
        cli.isDaemonDown = { state.isDaemonDown }
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)
        try service.ensureRunning()

        let calls = runner.calls
        let legacyWithdrawal = calls.firstIndex {
            $0.arguments.contains("--socket=" + paths.socketPath)
                && $0.arguments.contains("--advertise-routes=")
        }
        let bootstrap = calls.firstIndex {
            $0.executable == "/bin/launchctl" && $0.arguments.first == "bootstrap"
        }
        XCTAssertNotNil(legacyWithdrawal)
        XCTAssertNotNil(bootstrap)
        if let legacyWithdrawal, let bootstrap {
            XCTAssertLessThan(legacyWithdrawal, bootstrap)
        }
        XCTAssertEqual(cli.advertised, [])
        XCTAssertEqual(state.bootoutCount, 1)
        XCTAssertFalse(state.isLoaded(RemoteRouterLaunchAgent.label))
        XCTAssertNil(store.data(at: paths.legacyPlistURL))
        XCTAssertNotNil(store.data(at: paths.guardPlistURL))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.receiptURL.path))
    }

    func testALoadedLegacyLabelWithoutItsPlistIsNotBootedOut() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        state.seedLoaded(RemoteRouterLaunchAgent.label)
        let cli = ScriptedCLI()
        cli.seedRoutes(["10.9.0.0/24"])
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)

        XCTAssertThrowsError(try service.ensureRunning()) { error in
            guard case .runtimeConflict? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(state.bootoutCount, 0)
        XCTAssertTrue(state.isLoaded(RemoteRouterLaunchAgent.label))
        XCTAssertEqual(cli.advertised, [], "the safety half still withdrew on the old socket")
    }

    func testDisabledMigrationInspectsALoadedLegacyLabel() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        state.seedLoaded(RemoteRouterLaunchAgent.label)
        let cli = ScriptedCLI()
        cli.seedRoutes(["10.9.0.0/24"])
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(paths: paths, store: store, runner: runner)

        let outcome = try service.migrateLegacy()

        XCTAssertEqual(
            outcome.conflict,
            "a legacy job is loaded but its plist is missing"
        )
        XCTAssertEqual(state.bootoutCount, 0, "a loaded job without its plist is never booted out")
        XCTAssertEqual(cli.advertised, [], "the safety half still withdrew on the proven socket")
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: paths.supportDirectory.path),
            "the disabled path does not create the support tree"
        )
    }

    func testAHealthyGuardIsReusedOnlyByItsOwner() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let cli = ScriptedCLI()
        cli.isDaemonDown = { state.isDaemonDown }
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let first = makeService(
            paths: paths,
            store: store,
            runner: runner,
            guardProvider: FakeGuardProvider(pid: 1000)
        )
        _ = try first.ensureRuntime()
        XCTAssertEqual(state.bootstrapCount, 1)

        let second = makeService(
            paths: paths,
            store: store,
            runner: runner,
            guardProvider: FakeGuardProvider(pid: 2000)
        )
        _ = try second.ensureRuntime()
        XCTAssertEqual(state.bootoutCount, 1)
        XCTAssertEqual(state.bootstrapCount, 2)
    }

    func testAnotherLiveOwnerIsNotStoppedOrOverlapped() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let cli = ScriptedCLI()
        cli.isDaemonDown = { state.isDaemonDown }
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let first = makeService(
            paths: paths,
            store: store,
            runner: runner,
            guardProvider: FakeGuardProvider(pid: 1000)
        )
        _ = try first.ensureRuntime()

        let second = makeService(
            paths: paths,
            store: store,
            runner: runner,
            guardProvider: FakeGuardProvider(pid: 2000, liveness: .alive)
        )
        XCTAssertThrowsError(try second.ensureRuntime()) { error in
            guard case .runtimeConflict? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(state.bootoutCount, 0, "a live other owner must not be stopped")
        XCTAssertEqual(state.bootstrapCount, 1)
    }

    func testBootedOutGuardWithASurvivingGroupBlocksTheReplacementUntilItIsGone() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let cli = ScriptedCLI()
        cli.isDaemonDown = { state.isDaemonDown }
        let fence = ProcessFence(alive: [999_999])
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(
            paths: paths,
            store: store,
            runner: runner,
            processProbe: fence.probe
        )
        _ = try service.ensureRuntime()
        XCTAssertEqual(state.bootstrapCount, 1)

        // The bootout succeeds, but the guard's process group outlives it.
        XCTAssertThrowsError(try service.stop())
        XCTAssertEqual(state.bootoutCount, 1)
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: paths.guardRetirementURL.path),
            "the fence must survive the failed stop"
        )

        // `launchctl` no longer knows the label. A missing label is not proof of
        // an exited writer, so the next start must refuse until the group dies.
        XCTAssertThrowsError(try service.ensureRuntime()) { error in
            guard case .commandFailed? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(state.bootstrapCount, 1, "no second state writer may start")

        fence.set([])
        let runtime = try service.ensureRuntime()
        XCTAssertEqual(state.bootstrapCount, 2)
        XCTAssertFalse(runtime.socketPath.isEmpty)
    }

    func testLegacyRetirementWithASurvivingProcessBlocksRetryAfterTheLabelDisappears() throws {
        let paths = makePaths()
        let store = RouterFakeLaunchAgentStore()
        let state = LaunchState(store: store, paths: paths)
        let legacy = RemoteRouterLaunchAgent(
            daemon: URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled"),
            paths: paths
        )
        try store.write(legacy.encoded(), at: paths.legacyPlistURL)
        state.seedLoaded(RemoteRouterLaunchAgent.label)
        let cli = ScriptedCLI()
        cli.seedRoutes(["10.9.0.0/24"])
        cli.isDaemonDown = { state.isDaemonDown }
        let fence = ProcessFence(alive: [999_999])
        let runner = RouterFakeRunner { executable, arguments in
            if executable == "/bin/launchctl" { return state.handle(arguments) }
            return cli.handle(arguments)
        }
        let service = makeService(
            paths: paths,
            store: store,
            runner: runner,
            processProbe: fence.probe
        )

        // Bootout succeeds, the PID fence fails: the receipt keeps the PID.
        XCTAssertThrowsError(try service.ensureRuntime())
        XCTAssertEqual(state.bootoutCount, 1)
        XCTAssertEqual(state.bootstrapCount, 0, "the replacement daemon must not start")
        let receipt = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: Data(contentsOf: paths.receiptURL)) as? [String: Any]
        )
        XCTAssertEqual(receipt["stage"] as? String, "pending")
        XCTAssertEqual(receipt["pid"] as? Int, 999_999)
        XCTAssertEqual(receipt["bootoutAttempted"] as? Bool, true)

        // The label is gone now. The retry must still refuse, from the receipt.
        XCTAssertFalse(state.isLoaded(RemoteRouterLaunchAgent.label))
        XCTAssertThrowsError(try service.ensureRuntime()) { error in
            guard case .migrationFailed? = error as? RemoteRouterError else {
                return XCTFail("unexpected error: \(error)")
            }
        }
        XCTAssertEqual(state.bootstrapCount, 0)

        fence.set([])
        _ = try service.ensureRuntime()
        XCTAssertEqual(state.bootstrapCount, 1)
    }

    func testRouteProbeParsesTheInterfaceAndCachesIt() {
        let runner = RouterFakeRunner { executable, arguments in
            XCTAssertEqual(executable, "/sbin/route")
            XCTAssertEqual(arguments.first, "-n")
            return success("   route to: 10.1.2.3\n  interface: utun4\n")
        }
        let probe = RemoteRouterRouteProbe(runner: runner)
        XCTAssertEqual(probe.interfaceName(for: IPAddress.parseIPv4("10.1.2.3")!), "utun4")
        XCTAssertEqual(probe.interfaceName(for: IPAddress.parseIPv4("10.1.2.3")!), "utun4")
        XCTAssertEqual(runner.calls.count, 1)
    }

    func testRouteProbeTreatsAFailedLookupAsNoRoute() {
        let runner = RouterFakeRunner { _, _ in
            RemoteRouterCommandResult(status: 1, stdout: "", stderr: "not found")
        }
        let probe = RemoteRouterRouteProbe(runner: runner)
        XCTAssertNil(probe.interfaceName(for: IPAddress.parseIPv4("10.1.2.3")!))
        XCTAssertNil(probe.interfaceName(for: IPAddress.parseIPv4("10.1.2.3")!))
        XCTAssertEqual(runner.calls.count, 1)
    }

    func testDnsQueryValidatesTheNameBeforeRunningAnything() {
        let runner = RouterFakeRunner { _, _ in success("10.1.2.3\n") }
        let dns = RemoteRouterDNS(runner: runner)
        XCTAssertNil(dns.addresses(for: "-evil", servers: [IPAddress.parseIPv4("10.0.0.53")!]))
        XCTAssertTrue(runner.calls.isEmpty)
        XCTAssertEqual(
            dns.addresses(for: "site.example.com", servers: [IPAddress.parseIPv4("10.0.0.53")!]),
            [IPAddress.parseIPv4("10.1.2.3")!]
        )
    }
}

// MARK: - Domain answer debounce

final class RemoteDomainAnswerCacheTests: XCTestCase {

    private let a = IPAddress.parseIPv4("10.1.2.3")!
    private let b = IPAddress.parseIPv4("10.1.2.4")!

    func testNewAddressesAppearAtOnce() {
        let cache = RemoteDomainAnswerCache()
        XCTAssertEqual(cache.record(domain: "site.example.com", answers: [a]), [a])
        XCTAssertEqual(cache.record(domain: "site.example.com", answers: [a, b]), [a, b])
    }

    func testAnAddressIsDroppedOnlyAfterTwoAnswersWithoutIt() {
        let cache = RemoteDomainAnswerCache()
        _ = cache.record(domain: "site.example.com", answers: [a, b])
        XCTAssertEqual(cache.record(domain: "site.example.com", answers: [a]), [a, b])
        XCTAssertEqual(cache.record(domain: "site.example.com", answers: [a]), [a])
        XCTAssertEqual(cache.record(domain: "site.example.com", answers: [a, b]), [a, b])
    }

    func testTwoEmptyAnswersDropEverything() {
        let cache = RemoteDomainAnswerCache()
        _ = cache.record(domain: "site.example.com", answers: [a])
        _ = cache.record(domain: "site.example.com", answers: [])
        XCTAssertEqual(cache.known(domain: "site.example.com"), [a])
        XCTAssertEqual(cache.record(domain: "site.example.com", answers: []), [])
    }
}

// MARK: - Route state merge

final class RemoteRouterRouteStatesTests: XCTestCase {

    private func route(_ cidr: String, state: RemoteAccessRoute.State = .pending) -> RemoteAccessRoute {
        RemoteAccessRoute(id: "slice:\(cidr)", cidr: cidr, source: cidr, kind: .slice, state: state)
    }

    func testApprovedRequiresOurOwnAllowedIPs() {
        let routes = [route("10.1.2.0/24"), route("10.1.3.0/24")]
        let merged = RemoteRouterRouteStates.apply(
            to: routes,
            advertised: ["10.1.2.0/24", "10.1.3.0/24"],
            approved: ["10.1.2.1/24"]
        )
        XCTAssertEqual(merged[0].state, .approved)
        XCTAssertEqual(merged[1].state, .advertised)
    }

    func testPartiallyApprovedRoutesKeepTheirRealStates() {
        let routes = [route("10.1.2.0/24"), route("10.1.3.0/24"), route("10.1.4.0/24")]
        let merged = RemoteRouterRouteStates.apply(
            to: routes,
            advertised: ["10.1.2.0/24", "10.1.3.0/24", "10.1.4.0/24"],
            approved: ["10.1.2.0/24"]
        )
        XCTAssertEqual(merged.map(\.state), [.approved, .advertised, .advertised])
    }

    func testNotAdvertisedStaysPending() {
        let merged = RemoteRouterRouteStates.apply(
            to: [route("10.1.2.0/24")],
            advertised: [],
            approved: []
        )
        XCTAssertEqual(merged[0].state, .pending)
    }

    func testSkippedRoutesKeepTheirReason() {
        let skipped = RemoteAccessRoute(
            id: "skipped",
            cidr: nil,
            source: "*.example.com",
            kind: .domain,
            state: .skipped("no wildcards")
        )
        let merged = RemoteRouterRouteStates.apply(to: [skipped], advertised: [], approved: [])
        XCTAssertEqual(merged.first?.state, .skipped("no wildcards"))
    }
}

// MARK: - The setup guide's model

final class RemoteAccessSetupProgressTests: XCTestCase {

    private func context(
        router: String? = "mac-mini",
        sites: [String] = ["app.example.com", "wiki.example.com"],
        routes: [String] = ["10.1.2.3/32", "10.1.3.4/32"],
        dns: [String] = ["10.0.0.53"],
        splitDNS: [String] = ["example.com"],
        account: String? = "42",
        node: String? = "node-1"
    ) -> RemoteAccessSetupContext {
        RemoteAccessSetupContext(
            routerName: router,
            websites: sites,
            routes: routes,
            dnsServers: dns,
            splitDNSDomains: splitDNS,
            account: account,
            nodeID: node
        )
    }

    /// A guide the user walked into the network steps, with one site chosen.
    private func sample() -> RemoteAccessSetupProgress {
        RemoteAccessSetupProgress(
            step: 4,
            dnsConfirmed: true,
            phoneConfirmed: true,
            cellularConfirmed: true,
            wifiConfirmed: false,
            website: "app.example.com"
        )
    }

    /// The same guide with the Wi-Fi step confirmed too: nothing is left.
    private func completed() -> RemoteAccessSetupProgress {
        var progress = sample()
        progress.wifiConfirmed = true
        return progress
    }

    private func roundTrip(
        _ progress: RemoteAccessSetupProgress,
        for context: RemoteAccessSetupContext?
    ) -> RemoteAccessSetupProgress {
        let stored = progress.encoded(for: context)
        return RemoteAccessSetupProgress.load(stored, for: context)
    }

    func testRoundTripKeepsEveryConfirmation() {
        let ctx = context()
        XCTAssertEqual(roundTrip(sample(), for: ctx), sample())
    }

    func testBlankDataIsBlankProgress() {
        XCTAssertEqual(RemoteAccessSetupProgress.load(Data(), for: context()), RemoteAccessSetupProgress())
    }

    func testUnreadableDataIsBlankProgressInsteadOfAnError() {
        let data = Data("not json".utf8)
        XCTAssertEqual(RemoteAccessSetupProgress.load(data, for: context()), RemoteAccessSetupProgress())
    }

    func testStepIsClampedAndZeroStaysAutomatic() {
        let ctx = context()
        XCTAssertEqual(roundTrip(RemoteAccessSetupProgress(step: 9), for: ctx).step, 6)
        XCTAssertEqual(roundTrip(RemoteAccessSetupProgress(step: -3), for: ctx).step, 0)
        XCTAssertEqual(roundTrip(RemoteAccessSetupProgress(step: 0), for: ctx).step, 0)
    }

    func testWebsitesAreDeduplicated() {
        let ctx = context(sites: [
            "app.example.com", "App.Example.com", "app.example.com", "wiki.example.com",
        ])
        XCTAssertEqual(ctx.websites, ["app.example.com", "wiki.example.com"])
    }

    func testChangedEvidenceHidesConfirmationsButKeepsTheStep() {
        let saved = sample().encoded(for: context())
        // A fresh DNS answer moved one of the advertised routes.
        let changed = context(routes: ["10.1.2.3/32"], dns: ["10.0.0.54"])
        let restored = RemoteAccessSetupProgress.load(saved, for: changed)
        XCTAssertEqual(restored.step, 4)
        XCTAssertFalse(restored.dnsConfirmed)
        XCTAssertFalse(restored.phoneConfirmed)
        XCTAssertFalse(restored.cellularConfirmed)
        XCTAssertFalse(restored.wifiConfirmed)
        // The site is still configured, so the selection itself survives.
        XCTAssertEqual(restored.website, "app.example.com")
    }

    func testAReinstalledNodeWithTheSameNameHidesConfirmations() {
        let saved = sample().encoded(for: context())
        let reinstalled = context(node: "node-2")
        XCTAssertNotEqual(context().storageIdentity, reinstalled.storageIdentity)
        let restored = RemoteAccessSetupProgress.load(saved, for: reinstalled)
        XCTAssertEqual(restored.step, 4)
        XCTAssertFalse(restored.dnsConfirmed)
        XCTAssertFalse(restored.phoneConfirmed)
    }

    func testAnotherMachineOrAccountHidesConfirmations() {
        let saved = sample().encoded(for: context())
        let restored = RemoteAccessSetupProgress.load(
            saved,
            for: context(router: "office-imac", account: "99")
        )
        XCTAssertEqual(restored.step, 4)
        XCTAssertFalse(restored.dnsConfirmed)
        XCTAssertFalse(restored.phoneConfirmed)
    }

    func testRemovingTheSelectedSiteClearsItAndTheNetworkFlags() {
        let saved = sample().encoded(for: context())
        let restored = RemoteAccessSetupProgress.load(saved, for: context(sites: ["wiki.example.com"]))
        XCTAssertEqual(restored.website, "")
        XCTAssertFalse(restored.cellularConfirmed)
        XCTAssertFalse(restored.wifiConfirmed)
        XCTAssertEqual(restored.step, 4)
    }

    func testSelectingASiteResetsOnlyTheNetworkFlags() {
        var progress = sample()
        progress.selectWebsite("wiki.example.com")
        XCTAssertEqual(progress.website, "wiki.example.com")
        XCTAssertFalse(progress.cellularConfirmed)
        XCTAssertFalse(progress.wifiConfirmed)
        XCTAssertTrue(progress.dnsConfirmed)
        XCTAssertTrue(progress.phoneConfirmed)
        XCTAssertEqual(progress.step, 4)
    }

    func testReselectingTheSameSiteKeepsBothNetworkFlags() {
        var progress = sample()
        progress.wifiConfirmed = true
        progress.selectWebsite("app.example.com")
        XCTAssertTrue(progress.cellularConfirmed)
        XCTAssertTrue(progress.wifiConfirmed)
        XCTAssertEqual(progress.step, 4)
    }

    func testSavingWithoutASiteDropsBothNetworkFlags() {
        var progress = sample()
        progress.website = ""
        let restored = roundTrip(progress, for: context())
        XCTAssertEqual(restored.website, "")
        XCTAssertFalse(restored.cellularConfirmed)
        XCTAssertFalse(restored.wifiConfirmed)
        XCTAssertTrue(restored.dnsConfirmed)
    }

    func testLoadingASiteThatIsNoLongerOfferedDropsItAndTheNetworkFlags() {
        let progress = RemoteAccessSetupProgress(
            step: 5,
            cellularConfirmed: true,
            wifiConfirmed: true,
            website: "gone.example.com"
        )
        let saved = progress.encoded(for: context(sites: ["gone.example.com"]))
        let restored = RemoteAccessSetupProgress.load(saved, for: context())
        XCTAssertEqual(restored.website, "")
        XCTAssertFalse(restored.cellularConfirmed)
        XCTAssertFalse(restored.wifiConfirmed)
        XCTAssertEqual(restored.step, 5)
    }

    func testCellularAndWifiConfirmationsAreIndependent() {
        var progress = RemoteAccessSetupProgress(website: "app.example.com")
        progress.cellularConfirmed = true
        XCTAssertFalse(progress.wifiConfirmed)
        progress.wifiConfirmed = true
        XCTAssertTrue(progress.cellularConfirmed)

        let restored = roundTrip(progress, for: context())
        XCTAssertTrue(restored.cellularConfirmed)
        XCTAssertTrue(restored.wifiConfirmed)
    }

    func testAnUnstampedProgressIsBoundByItsFirstSave() {
        var progress = RemoteAccessSetupProgress(step: 2)
        progress.dnsConfirmed = true
        XCTAssertEqual(roundTrip(progress, for: context()), progress)
    }

    // MARK: Nil context (the guide is still on screen)

    func testAnUnboundGuideHidesEveryConfirmationButKeepsTheStep() {
        let saved = sample().encoded(for: context())
        let hidden = RemoteAccessSetupProgress.load(saved, for: nil)
        XCTAssertEqual(hidden.step, 4)
        XCTAssertFalse(hidden.dnsConfirmed)
        XCTAssertFalse(hidden.phoneConfirmed)
        XCTAssertFalse(hidden.cellularConfirmed)
        XCTAssertFalse(hidden.wifiConfirmed)
        XCTAssertEqual(hidden.website, "")
    }

    func testAStepEditWhileUnboundChangesOnlyTheStep() {
        let ctx = context()
        let saved = sample().encoded(for: ctx)
        var hidden = RemoteAccessSetupProgress.load(saved, for: nil)
        hidden.step = 5
        let rewritten = hidden.encoded(for: nil, preserving: saved)

        let restored = RemoteAccessSetupProgress.load(rewritten, for: ctx)
        XCTAssertEqual(restored.step, 5)
        XCTAssertTrue(restored.dnsConfirmed)
        XCTAssertTrue(restored.phoneConfirmed)
        XCTAssertTrue(restored.cellularConfirmed)
        XCTAssertFalse(restored.wifiConfirmed)
        XCTAssertEqual(restored.website, "app.example.com")
    }

    func testTheUnboundSaveFallsBackToTheVisibleProgressWithoutData() {
        var hidden = RemoteAccessSetupProgress(step: 2)
        hidden.step = 3
        let data = hidden.encoded(for: nil, preserving: Data())
        let restored = RemoteAccessSetupProgress.load(data, for: nil)
        XCTAssertEqual(restored.step, 3)
        XCTAssertFalse(restored.dnsConfirmed)
    }

    func testThePreservingEncodeWithAContextIsTheOrdinaryEncode() {
        let ctx = context()
        let saved = sample().encoded(for: ctx)
        XCTAssertEqual(sample().encoded(for: ctx, preserving: saved), saved)
    }

    func testEncodingForAnotherContextNeverWritesStaleConfirmations() {
        let saved = sample().encoded(for: context())
        let visible = RemoteAccessSetupProgress.load(saved, for: context())
        let other = context(routes: ["10.9.9.9/32"])
        let restored = RemoteAccessSetupProgress.load(visible.encoded(for: other), for: other)
        XCTAssertFalse(restored.dnsConfirmed)
        XCTAssertFalse(restored.phoneConfirmed)
    }

    // MARK: Collapsing a finished guide

    func testACompleteStampedRecordCollapsesOnRelaunch() {
        let saved = completed().encoded(for: context())
        XCTAssertTrue(RemoteAccessSetupProgress.shouldCollapse(saved, for: context()))
    }

    func testNilContextKeepsACompletedStampedRecordCollapsedWithoutRevealingIt() {
        let ctx = context()
        let saved = completed().encoded(for: ctx)

        // The outage does not reset the presentation...
        XCTAssertTrue(RemoteAccessSetupProgress.shouldCollapse(saved, for: nil))
        // ...but it still vouches for nothing, and the stored record is untouched.
        let hidden = RemoteAccessSetupProgress.load(saved, for: nil)
        XCTAssertEqual(hidden.step, completed().step)
        XCTAssertFalse(hidden.dnsConfirmed)
        XCTAssertFalse(hidden.phoneConfirmed)
        XCTAssertFalse(hidden.cellularConfirmed)
        XCTAssertFalse(hidden.wifiConfirmed)
        XCTAssertEqual(hidden.website, "")
        XCTAssertEqual(saved, completed().encoded(for: ctx))

        // When the context returns, the record both reveals and collapses again.
        XCTAssertTrue(RemoteAccessSetupProgress.shouldCollapse(saved, for: ctx))
        XCTAssertTrue(RemoteAccessSetupProgress.load(saved, for: ctx).wifiConfirmed)
    }

    func testAChangedConfigurationDoesNotCollapse() {
        let saved = completed().encoded(for: context())
        let changed = context(routes: ["10.1.2.3/32"], dns: ["10.0.0.54"])
        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(saved, for: changed))
        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(
            saved,
            for: context(node: "node-2")
        ))
    }

    func testAMissingConfirmationDoesNotCollapse() {
        let ctx = context()
        var noDNS = completed()
        noDNS.dnsConfirmed = false
        var noPhone = completed()
        noPhone.phoneConfirmed = false
        var noCellular = completed()
        noCellular.cellularConfirmed = false
        var noWifi = completed()
        noWifi.wifiConfirmed = false

        for progress in [noDNS, noPhone, noCellular, noWifi] {
            XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(progress.encoded(for: ctx), for: ctx))
        }
        // The same incomplete record does not collapse while the guide is unbound either.
        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(noWifi.encoded(for: ctx), for: nil))
    }

    func testAMissingOrNoLongerOfferedSiteDoesNotCollapse() throws {
        let ctx = context()
        // The encoder would drop the network flags too, so strip the site out of
        // a stamped, otherwise complete record to test the site gate itself.
        let saved = completed().encoded(for: ctx)
        var object = try XCTUnwrap(
            JSONSerialization.jsonObject(with: saved) as? [String: Any]
        )
        object["website"] = ""
        let noSite = try JSONSerialization.data(withJSONObject: object)
        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(noSite, for: ctx))
        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(noSite, for: nil))

        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(
            saved,
            for: context(sites: ["wiki.example.com"])
        ))
    }

    func testAnUnstampedOrCorruptRecordDoesNotCollapse() {
        // A record that was never bound to a context may carry flags but no stamp.
        let unstamped = completed().encoded(for: nil)
        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(unstamped, for: nil))
        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(unstamped, for: context()))

        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(Data(), for: nil))
        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(Data("not json".utf8), for: context()))
        XCTAssertFalse(RemoteAccessSetupProgress.shouldCollapse(Data("not json".utf8), for: nil))
    }
}


// MARK: - The XCTest guard

final class RemoteRouterTestGuardTests: XCTestCase {

    func testSystemRunnerRefusesUnderXCTest() {
        let runner = SystemRemoteRouterCommandRunner()
        XCTAssertThrowsError(try runner.run(
            executable: URL(fileURLWithPath: "/bin/echo"),
            arguments: ["hello"],
            timeout: 1
        )) { error in
            XCTAssertEqual(error as? RemoteRouterCommandError, .disabledUnderTesting)
        }
    }

    func testDefaultLocationsAndWriterRefuseUnderXCTest() {
        XCTAssertThrowsError(try RemoteRouterPaths.standard())
        XCTAssertThrowsError(try SystemRemoteRouterLaunchAgentStore())
    }
}
