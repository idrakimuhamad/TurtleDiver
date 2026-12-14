import XCTest
@testable import TurtleDiverCore
@testable import TurtleDiverRules
@testable import TurtleDiverEngine

#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// "Share over Tailscale": a second shared HTTP listener bound to the Mac's
/// tailnet address. A real `100.x.y.z` address cannot be bound in a test, so the
/// listener runs on loopback (or `0.0.0.0` when a test needs two distinct peer
/// addresses) — and, by design, loopback is treated as an ordinary client there,
/// exactly as the LAN share tests do.
///
/// The same-user check is a caller-supplied closure, so the test models "same
/// user" and "other user" purely by what the closure returns for the address
/// the client actually connects from.
final class TailnetShareTests: XCTestCase {

    private var engines: [ProxyEngine] = []

    override func tearDownWithError() throws {
        for engine in engines { engine.stop() }
        engines.removeAll()
        try super.tearDownWithError()
    }

    // MARK: - Harness

    private func makeEngine(
        rules: [ProfileRule],
        proxies: [ProxyDefinition] = [],
        groups: [ProxyGroup] = []
    ) throws -> (engine: ProxyEngine, httpPort: Int) {
        var profile = Profile(name: "tailnet-share-test")
        profile.general.testInterval = 3600
        profile.rules = rules
        profile.proxies = proxies
        profile.groups = groups
        let httpPort = try freePort()
        let socksPort = try freePort()
        profile.general.httpListen = "127.0.0.1:\(httpPort)"
        profile.general.socks5Listen = "127.0.0.1:\(socksPort)"
        let engine = ProxyEngine(profile: profile, requestLog: RequestLog())
        try engine.start(profile: profile)
        engines.append(engine)
        return (engine, httpPort)
    }

    @discardableResult
    private func startShare(
        _ engine: ProxyEngine,
        host: String = "127.0.0.1",
        user: String = "phone",
        pass: String = "secret",
        allowed: Set<String> = []
    ) throws -> Int {
        let sharePort = try freePort()
        try engine.startSharing(ShareConfiguration(
            host: host, port: sharePort, username: user, password: pass,
            allowedClients: allowed
        ))
        return sharePort
    }

    @discardableResult
    private func startTailnet(
        _ engine: ProxyEngine,
        host: String = "127.0.0.1",
        pacHost: String? = nil,
        user: String = "owner",
        pass: String = "secret",
        allowed: Set<String> = [],
        tunnelMode: SharePACGenerator.TunnelMode = .fullTunnel,
        isSameUser: @escaping @Sendable (String) -> Bool = { _ in false }
    ) throws -> Int {
        let port = try freePort()
        try engine.startTailnetSharing(TailnetShareConfiguration(
            host: host,
            port: port,
            pacHost: pacHost ?? host,
            username: user,
            password: pass,
            allowedClients: allowed,
            tunnelMode: tunnelMode,
            isSameUser: isSameUser
        ))
        return port
    }

    private func basic(_ user: String, _ pass: String) -> String {
        "Basic " + Data("\(user):\(pass)".utf8).base64EncodedString()
    }

    private func get(
        _ port: Int,
        originPort: Int,
        path: String,
        auth: String? = nil,
        host: String = "127.0.0.1"
    ) throws -> String {
        let client = try connect(host: host, port: port)
        defer { TCPClient.closeSocket(client) }
        var request = "GET http://127.0.0.1:\(originPort)\(path) HTTP/1.1\r\nHost: 127.0.0.1:\(originPort)\r\n"
        if let auth { request += "Proxy-Authorization: \(auth)\r\n" }
        request += "\r\n"
        try send(client, request)
        return String(bytes: try readSome(client, minBytes: 1), encoding: .utf8) ?? ""
    }

    // MARK: - Admission

    /// 1. A peer the same-user check vouches for is served without credentials.
    func testTailnetPeerAdmittedBySameUserCheckWithoutCredentials() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let seen = AddressRecorder()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let tailnetPort = try startTailnet(engine, isSameUser: { address in
            seen.record(address)
            return true
        })

        let reply = try get(tailnetPort, originPort: origin.port, path: "/same-user")
        XCTAssertTrue(reply.contains("200"), "a same-user peer needs no credentials, got: \(reply)")
        XCTAssertTrue(reply.contains("hello-from-origin"))
        XCTAssertEqual(seen.addresses, ["127.0.0.1"], "the check sees the accepted peer address")
        XCTAssertTrue(engine.refusedClients.isEmpty)
    }

    /// 2. A peer the same-user check rejects, with no credentials, is refused
    /// before any destination is contacted.
    func testTailnetPeerRefusedWhenSameUserCheckFails() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let seen = AddressRecorder()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let tailnetPort = try startTailnet(engine, isSameUser: { address in
            seen.record(address)
            return false
        })

        let reply = try get(tailnetPort, originPort: origin.port, path: "/other-user")
        XCTAssertTrue(reply.contains("403"), "a peer the check rejects is forbidden, got: \(reply)")
        XCTAssertFalse(reply.contains("Proxy-Authenticate"),
                       "the tailnet must not challenge for a password that can never work: \(reply)")
        XCTAssertTrue(reply.contains("not signed in"), "the body must say why, got: \(reply)")
        XCTAssertTrue(origin.receivedRequests.isEmpty, "the origin must not be contacted: \(origin.receivedRequests)")
        XCTAssertEqual(seen.addresses, ["127.0.0.1"])
    }

    /// 3. Valid Basic credentials do not override ownership: the same-user check
    /// is the tailnet listener's sole authorization for forwarding.
    func testTailnetCredentialsDoNotOverrideOwnership() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let seen = AddressRecorder()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let tailnetPort = try startTailnet(engine, user: "owner", pass: "secret", isSameUser: { address in
            seen.record(address)
            return false
        })

        let reply = try get(
            tailnetPort, originPort: origin.port, path: "/credentials",
            auth: basic("owner", "secret")
        )
        XCTAssertTrue(reply.contains("403"), "credentials must not override a rejected owner, got: \(reply)")
        XCTAssertTrue(origin.receivedRequests.isEmpty, "the origin must not be contacted: \(origin.receivedRequests)")
        XCTAssertEqual(seen.addresses, ["127.0.0.1"], "ownership is checked even for a credential-bearing peer")
    }

    /// 4. The LAN allow-list does not grant tailnet forwarding: ownership is the
    /// sole authorization there, so an allow-listed peer is still refused.
    func testTailnetAllowListedPeerIsStillRefusedWithoutOwnership() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let seen = AddressRecorder()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let tailnetPort = try startTailnet(engine, allowed: ["127.0.0.1"], isSameUser: { address in
            seen.record(address)
            return false
        })

        let reply = try get(tailnetPort, originPort: origin.port, path: "/allowed")
        XCTAssertTrue(reply.contains("403"), "the allow-list must not override ownership, got: \(reply)")
        XCTAssertTrue(origin.receivedRequests.isEmpty, "the origin must not be contacted: \(origin.receivedRequests)")
        XCTAssertEqual(seen.addresses, ["127.0.0.1"], "ownership is checked even for an allow-listed peer")
        XCTAssertEqual(waitForRefusal(engine, attempts: 1)?.address, "127.0.0.1")
    }

    /// 5a. Ownership is consulted for every proxied request, and neither the
    /// allow-list nor valid credentials are a fallback when it rejects.
    func testTailnetDeniesCredentialsAndAllowListWithoutOwnership() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let seen = AddressRecorder()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let tailnetPort = try startTailnet(engine, allowed: ["127.0.0.1"], isSameUser: { address in
            seen.record(address)
            return false
        })

        XCTAssertTrue(try get(tailnetPort, originPort: origin.port, path: "/allow").contains("403"),
                      "an allow-listed peer must still pass the ownership check")
        XCTAssertEqual(seen.addresses, ["127.0.0.1"])

        engine.updateTailnetShareAccess(
            username: "owner", password: "secret",
            allowedClients: [], tunnelMode: .fullTunnel
        )
        XCTAssertTrue(try get(
            tailnetPort, originPort: origin.port, path: "/cred",
            auth: basic("owner", "secret")
        ).contains("403"), "valid credentials must not override a rejected owner")
        XCTAssertEqual(seen.addresses, ["127.0.0.1", "127.0.0.1"],
                       "the ownership check must run for allow-listed and credentialed peers alike")
        XCTAssertTrue(origin.receivedRequests.isEmpty)
    }

    /// 5b. A LAN listener started through `startSharing` has no same-user check
    /// at all; traffic on it must never reach the tailnet closure.
    func testTailnetSameUserCheckIsNeverCalledForTheLanListener() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let seen = AddressRecorder()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let tailnetPort = try startTailnet(engine, isSameUser: { address in
            seen.record(address)
            return true
        })
        let lanPort = try startShare(engine, allowed: ["127.0.0.1"])

        XCTAssertTrue(try get(lanPort, originPort: origin.port, path: "/lan").contains("200"))
        XCTAssertEqual(seen.addresses.count, 0, "the LAN listener must not consult the tailnet check")
        XCTAssertTrue(try get(tailnetPort, originPort: origin.port, path: "/tailnet").contains("200"))
        XCTAssertEqual(seen.addresses, ["127.0.0.1"])
    }

    /// 6. The tailnet PAC names `pacHost`; a concurrently running LAN PAC still
    /// names the LAN host.
    func testTailnetPACNamesPacHostWhileLanPACNamesLanHost() throws {
        let (engine, _) = try makeEngine(rules: [
            ProfileRule(type: .domainSuffix, value: "example.com", policy: "DIRECT"),
        ])
        let lanPort = try startShare(engine, pass: "secret")
        let tailnetPort = try startTailnet(
            engine, pacHost: "macbook.tailnet.ts.net", pass: "secret"
        )
        let token = SharePACGenerator.token(password: "secret")
        let request = "GET /\(token)/proxy.pac HTTP/1.1\r\nHost: macbook.tailnet.ts.net\r\nConnection: close\r\n\r\n"

        let lan = try rawResponse(lanPort, request)
        let tailnet = try rawResponse(tailnetPort, request)

        XCTAssertTrue(lan.contains("200"), "got: \(lan)")
        XCTAssertTrue(
            lan.contains("\"PROXY \" + \"127.0.0.1\" + \":\(lanPort)\""),
            "the LAN PAC must keep naming the LAN host, got: \(lan)"
        )

        XCTAssertTrue(tailnet.contains("200"), "got: \(tailnet)")
        XCTAssertTrue(
            tailnet.contains("\"PROXY \" + \"macbook.tailnet.ts.net\" + \":\(tailnetPort)\""),
            "the tailnet PAC must name pacHost, got: \(tailnet)"
        )
        XCTAssertFalse(
            tailnet.contains("\"PROXY \" + \"127.0.0.1\""),
            "the tailnet PAC must not name the bind address, got: \(tailnet)"
        )
    }

    /// 7. There is no device limit: two distinct peer addresses that both pass
    /// the same-user check are admitted.
    func testTailnetAdmitsMultipleDistinctSameUserPeers() throws {
        // A second, reachable local address is needed for a second peer address.
        // The loopback alias `127.0.0.2` is not routable on macOS, so use a real
        // interface address and bind the listener to `0.0.0.0`.
        guard let otherAddress = Self.nonLoopbackIPv4() else {
            throw XCTSkip("no non-loopback IPv4 address to source a second peer from")
        }

        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let seen = AddressRecorder()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        // `0.0.0.0` makes every interface reachable for a moment, so the check
        // must admit exactly the two peers this test drives, not every address.
        let admitted: Set<String> = ["127.0.0.1", otherAddress]
        let tailnetPort = try startTailnet(engine, host: "0.0.0.0", isSameUser: { address in
            seen.record(address)
            return admitted.contains(address)
        })

        let first = try get(tailnetPort, originPort: origin.port, path: "/peer-one")
        XCTAssertTrue(first.contains("200"), "first same-user peer, got: \(first)")

        let second = try get(
            tailnetPort, originPort: origin.port, path: "/peer-two", host: otherAddress
        )
        XCTAssertTrue(second.contains("200"), "second same-user peer from \(otherAddress), got: \(second)")

        XCTAssertEqual(Set(seen.addresses).count, 2, "two distinct peers, got: \(seen.addresses)")
        XCTAssertTrue(engine.refusedClients.isEmpty)
    }

    /// 8. The two listeners are independent: stopping one leaves the other
    /// serving, and the engine's own `stop()` closes both.
    func testStoppingEitherListenerLeavesTheOtherServing() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let lanPort = try startShare(engine, allowed: ["127.0.0.1"])
        let tailnetPort = try startTailnet(engine, isSameUser: { $0 == "127.0.0.1" })

        XCTAssertTrue(try get(lanPort, originPort: origin.port, path: "/lan").contains("200"))
        XCTAssertTrue(try get(tailnetPort, originPort: origin.port, path: "/tailnet").contains("200"))

        engine.stopTailnetSharing()
        XCTAssertNil(engine.tailnetSharingAddress)
        XCTAssertNotNil(engine.sharingAddress)
        XCTAssertTrue(try get(lanPort, originPort: origin.port, path: "/lan-after").contains("200"),
                      "the LAN listener must keep serving")
        XCTAssertThrowsError(try connect(host: "127.0.0.1", port: tailnetPort),
                             "the tailnet listener must be gone")

        // Restart the tailnet listener on the same port, then stop the LAN one.
        try engine.startTailnetSharing(TailnetShareConfiguration(
            host: "127.0.0.1", port: tailnetPort, pacHost: "127.0.0.1",
            username: "owner", password: "secret", allowedClients: [],
            tunnelMode: .fullTunnel, isSameUser: { $0 == "127.0.0.1" }
        ))
        XCTAssertTrue(try get(tailnetPort, originPort: origin.port, path: "/tailnet-again").contains("200"))

        engine.stopSharing()
        XCTAssertNil(engine.sharingAddress)
        XCTAssertNotNil(engine.tailnetSharingAddress)
        XCTAssertTrue(try get(tailnetPort, originPort: origin.port, path: "/tailnet-after").contains("200"),
                      "the tailnet listener must keep serving")
        XCTAssertThrowsError(try connect(host: "127.0.0.1", port: lanPort),
                             "the LAN listener must be gone")

        engine.stop()
        XCTAssertNil(engine.tailnetSharingAddress)
        XCTAssertNil(engine.sharingAddress)
        XCTAssertThrowsError(try connect(host: "127.0.0.1", port: tailnetPort))
    }

    /// 9. Rotating the tailnet password rotates the PAC token (the PAC endpoint
    /// stays token-authenticated) without rebinding; the bound address disappears
    /// on stop.
    func testTailnetAddressIsNilAfterStopAndPacTokenRotation() throws {
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let tailnetPort = try startTailnet(engine, pass: "oldpass", isSameUser: { _ in false })

        let before = try XCTUnwrap(engine.tailnetSharingAddress)
        XCTAssertEqual(before.host, "127.0.0.1")
        XCTAssertEqual(before.port, tailnetPort)

        let oldRequest = pacRequest(password: "oldpass")
        XCTAssertTrue(try rawResponse(tailnetPort, oldRequest).hasPrefix("HTTP/1.1 200 OK"),
                      "the old PAC token must be served")

        engine.updateTailnetShareAccess(
            username: "owner", password: "newpass",
            allowedClients: [], tunnelMode: .fullTunnel
        )
        let after = try XCTUnwrap(engine.tailnetSharingAddress)
        XCTAssertEqual(before.host, after.host)
        XCTAssertEqual(before.port, after.port, "the access swap must not rebind")

        XCTAssertFalse(try rawResponse(tailnetPort, oldRequest).hasPrefix("HTTP/1.1 200 OK"),
                       "the old PAC token must stop working")
        XCTAssertTrue(try rawResponse(tailnetPort, pacRequest(password: "newpass"))
            .hasPrefix("HTTP/1.1 200 OK"),
                      "the new PAC token must work on the same listener")

        engine.stopTailnetSharing()
        XCTAssertNil(engine.tailnetSharingAddress)
        XCTAssertThrowsError(try connect(host: "127.0.0.1", port: tailnetPort))
    }

    /// 10. A refused tailnet peer goes through the same `refusedClients` /
    /// `onRefusedClient` bookkeeping as a refused LAN peer.
    func testRefusedTailnetPeerIsReportedThroughRefusedClients() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let notified = AddressRecorder()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        engine.onRefusedClient = { address in notified.record(address) }
        let tailnetPort = try startTailnet(engine, isSameUser: { _ in false })

        let reply = try get(tailnetPort, originPort: origin.port, path: "/refused")
        XCTAssertTrue(reply.contains("403"), "got: \(reply)")

        let recorded = try XCTUnwrap(waitForRefusal(engine, attempts: 1), "the refused peer was not recorded")
        XCTAssertEqual(recorded.address, "127.0.0.1")
        XCTAssertTrue(recorded.viaTailnet, "a tailnet refusal must be marked as one")
        XCTAssertEqual(notified.addresses, ["127.0.0.1"])
        XCTAssertTrue(origin.receivedRequests.isEmpty)
    }

    /// The same address can be refused by both listeners for different reasons,
    /// so the record keeps them apart: the LAN refusal is approvable with Allow,
    /// the tailnet one needs a Tailscale sign-in.
    func testSameAddressRefusedOnBothListenersIsRecordedSeparately() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let lanPort = try startShare(engine, allowed: [])
        let tailnetPort = try startTailnet(engine, isSameUser: { _ in false })

        XCTAssertTrue(try get(lanPort, originPort: origin.port, path: "/lan-refused").contains("407"))
        XCTAssertTrue(try get(tailnetPort, originPort: origin.port, path: "/tailnet-refused").contains("403"))

        let recorded = waitForRefusedClients(engine, count: 2)
        XCTAssertEqual(recorded.count, 2, "two refusals for one address must both be kept: \(recorded)")
        XCTAssertEqual(Set(recorded.map(\.address)), ["127.0.0.1"])
        XCTAssertEqual(recorded.filter(\.viaTailnet).count, 1, "one tailnet refusal: \(recorded)")
        XCTAssertEqual(recorded.filter { !$0.viaTailnet }.count, 1, "one LAN refusal: \(recorded)")
        XCTAssertTrue(origin.receivedRequests.isEmpty)
    }

    /// 11. The LAN and tailnet listeners can share a port number on different
    /// addresses, and each still serves its own peer.
    func testLanAndTailnetListenersShareAPortOnDifferentAddresses() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let second = try secondLocalAddress()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let port = try freeSharedPort(on: ["127.0.0.1", second])

        try engine.startSharing(ShareConfiguration(
            host: "127.0.0.1", port: port, username: "phone", password: "secret",
            allowedClients: ["127.0.0.1"]
        ))
        try engine.startTailnetSharing(TailnetShareConfiguration(
            host: second, port: port, pacHost: second,
            username: "owner", password: "secret", allowedClients: [],
            tunnelMode: .fullTunnel, isSameUser: { $0 == second }
        ))

        XCTAssertEqual(engine.sharingAddress?.host, "127.0.0.1")
        XCTAssertEqual(engine.sharingAddress?.port, port)
        XCTAssertEqual(engine.tailnetSharingAddress?.host, second)
        XCTAssertEqual(engine.tailnetSharingAddress?.port, port)

        XCTAssertTrue(try get(port, originPort: origin.port, path: "/lan", host: "127.0.0.1").contains("200"))
        XCTAssertTrue(try get(port, originPort: origin.port, path: "/tailnet", host: second).contains("200"))
        XCTAssertTrue(origin.receivedRequests.contains { $0.hasPrefix("GET /lan ") })
        XCTAssertTrue(origin.receivedRequests.contains { $0.hasPrefix("GET /tailnet ") })
    }

    /// 12. A non-owner is refused even when it presents (wrong) credentials; the
    /// origin is never contacted.
    func testTailnetListenerRefusesWrongCredentials() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let tailnetPort = try startTailnet(engine, pass: "secret", isSameUser: { _ in false })

        let reply = try get(
            tailnetPort, originPort: origin.port, path: "/wrong",
            auth: basic("owner", "wrong")
        )
        XCTAssertTrue(reply.contains("403"), "wrong credentials must be refused, got: \(reply)")
        XCTAssertEqual(waitForRefusal(engine, attempts: 1)?.address, "127.0.0.1")
        XCTAssertTrue(origin.receivedRequests.isEmpty)
    }

    /// 13. `updateTailnetShareAccess` does not rebind or drop the ownership
    /// check; credentials and the allow-list still cannot grant forwarding.
    func testUpdateTailnetShareAccessKeepsOwnershipCheckWithoutRebinding() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let seen = AddressRecorder()
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let tailnetPort = try startTailnet(engine, isSameUser: { address in
            seen.record(address)
            return address == "127.0.0.1"
        })

        XCTAssertTrue(try get(tailnetPort, originPort: origin.port, path: "/before").contains("200"))

        let before = try XCTUnwrap(engine.tailnetSharingAddress)
        engine.updateTailnetShareAccess(
            username: "owner", password: "newpass",
            allowedClients: ["127.0.0.1"], tunnelMode: .fullTunnel
        )
        let after = try XCTUnwrap(engine.tailnetSharingAddress)
        XCTAssertEqual(before.host, after.host)
        XCTAssertEqual(before.port, after.port, "the access swap must not rebind")

        XCTAssertTrue(
            try get(tailnetPort, originPort: origin.port, path: "/after").contains("200"),
            "the ownership check must still admit its peer after an access update"
        )
        XCTAssertEqual(seen.addresses.count, 2)
    }

    /// 14. A tailnet bind that fails throws, publishes no address, and leaves the
    /// LAN listener serving.
    func testTailnetBindFailureLeavesNoAddressAndLanServing() throws {
        let origin = RecordingHTTPOrigin()
        defer { origin.stop() }
        let (engine, _) = try makeEngine(rules: [ProfileRule(type: .final, value: "", policy: "DIRECT")])
        let lanPort = try startShare(engine, allowed: ["127.0.0.1"])

        XCTAssertThrowsError(try engine.startTailnetSharing(TailnetShareConfiguration(
            host: "127.0.0.1", port: lanPort, pacHost: "127.0.0.1",
            username: "owner", password: "secret", allowedClients: [],
            tunnelMode: .fullTunnel, isSameUser: { _ in false }
        )))
        XCTAssertNil(engine.tailnetSharingAddress)
        XCTAssertNotNil(engine.sharingAddress)
        XCTAssertTrue(try get(lanPort, originPort: origin.port, path: "/lan").contains("200"))
    }

    // MARK: - PAC helpers

    private func pacRequest(password: String) -> String {
        "GET /\(SharePACGenerator.token(password: password))/proxy.pac HTTP/1.1\r\nHost: proxy\r\nConnection: close\r\n\r\n"
    }

    private func rawResponse(_ port: Int, _ request: String) throws -> String {
        let client = try connect(host: "127.0.0.1", port: port)
        defer { TCPClient.closeSocket(client) }
        try send(client, request)
        return readAll(client, timeout: 5)
    }

    // MARK: - Generic helpers

    private func waitForRefusal(_ engine: ProxyEngine, attempts: Int, timeout: TimeInterval = 5) -> RefusedClient? {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let first = engine.refusedClients.first, first.attempts == attempts { return first }
            Thread.sleep(forTimeInterval: 0.02)
        }
        return engine.refusedClients.first
    }

    private func waitForRefusedClients(
        _ engine: ProxyEngine,
        count: Int,
        timeout: TimeInterval = 5
    ) -> [RefusedClient] {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, engine.refusedClients.count < count {
            Thread.sleep(forTimeInterval: 0.02)
        }
        return engine.refusedClients
    }

    private func readAll(_ fd: Int32, timeout: TimeInterval) -> String {
        String(bytes: readUntilEOF(fd, timeout: timeout), encoding: .utf8) ?? ""
    }

    private func readUntilEOF(_ fd: Int32, timeout: TimeInterval) -> [UInt8] {
        var out: [UInt8] = []
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let slice = max(min(deadline.timeIntervalSinceNow, 0.2), 0.01)
            guard TCPClient.waitForReadable(fd: fd, timeoutSeconds: slice) else { continue }
            var chunk = [UInt8](repeating: 0, count: 65536)
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, 65536, 0) }
            if n > 0 {
                out.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                break
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                break
            }
        }
        return out
    }

    private func freePort() throws -> Int {
        let (fd, port) = TestSockets.listenOnEphemeralLoopback()
        TestSockets.closeFD(fd)
        return port
    }

    private func connect(host: String, port: Int) throws -> Int32 {
        try TCPClient.connect(host: host, port: port, timeoutSeconds: 5)
    }

    private func send(_ fd: Int32, _ string: String) throws {
        try TCPClient.sendAll(fd: fd, Array(string.utf8), timeoutSeconds: 5)
    }

    private func readSome(_ fd: Int32, minBytes: Int) throws -> [UInt8] {
        var out: [UInt8] = []
        let deadline = Date().addingTimeInterval(5)
        while out.count < minBytes && Date() < deadline {
            guard TCPClient.waitForReadable(fd: fd, timeoutSeconds: max(deadline.timeIntervalSinceNow, 0.1)) else { break }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = chunk.withUnsafeMutableBytes { recv(fd, $0.baseAddress, 4096, 0) }
            if n > 0 {
                out.append(contentsOf: chunk[0..<n])
            } else if n == 0 {
                break
            } else if errno != EAGAIN && errno != EWOULDBLOCK && errno != EINTR {
                break
            }
        }
        return out
    }

    /// First non-loopback, up IPv4 address, or nil when the host has none.
    private static func nonLoopbackIPv4() -> String? {
        nonLoopbackIPv4Addresses().first
    }

    /// All up, non-loopback IPv4 addresses, excluding link-local.
    private static func nonLoopbackIPv4Addresses() -> [String] {
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return [] }
        defer { freeifaddrs(addrs) }

        var result: [String] = []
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
            if text.hasPrefix("169.254.") || result.contains(text) { continue }
            result.append(text)
        }
        return result
    }

    /// A second local address to stand in for the Mac's tailnet address. The
    /// loopback alias `127.0.0.2` works only when the kernel assigns the whole
    /// of `127.0.0.0/8`; macOS usually assigns just `127.0.0.1`, so a connectable
    /// non-loopback IPv4 stands in — and the test skips if there is none.
    private func secondLocalAddress() throws -> String {
        if selfConnects("127.0.0.2") { return "127.0.0.2" }
        for address in Self.nonLoopbackIPv4Addresses() where selfConnects(address) {
            return address
        }
        throw XCTSkip("127.0.0.2 is not bindable and this host has no other connectable IPv4 address")
    }

    private func selfConnects(_ host: String) -> Bool {
        guard let fd = try? ProxyEngine.makeListenerFD(host: host, port: 0) else { return false }
        defer { TCPClient.closeSocket(fd) }
        var addr = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &length)
            }
        }
        guard ok == 0 else { return false }
        let port = Int(UInt16(bigEndian: addr.sin_port))
        guard let client = try? TCPClient.connect(host: host, port: port, timeoutSeconds: 2) else {
            return false
        }
        TCPClient.closeSocket(client)
        return true
    }

    /// A port free on every listed address, so two listeners can share it.
    private func freeSharedPort(on hosts: [String]) throws -> Int {
        guard !hosts.isEmpty else { throw XCTSkip("no addresses to bind") }
        for _ in 0..<30 {
            let candidate = try freePort()
            if hosts.allSatisfy({ canBind(host: $0, port: candidate) }) { return candidate }
        }
        throw XCTSkip("could not find a port free on every address in \(hosts)")
    }

    private func canBind(host: String, port: Int) -> Bool {
        guard let fd = try? ProxyEngine.makeListenerFD(host: host, port: port) else { return false }
        TCPClient.closeSocket(fd)
        return true
    }
}
