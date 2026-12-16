import Darwin
import XCTest
@testable import TurtleDiverSystem

/// The app control contract and the parts of its lifecycle that can be checked
/// without a socket, a signature or the user's settings.
///
/// Lives in `TurtleDiverCoreTests` because that target already depends on
/// `TurtleDiverSystem`; nothing here binds a socket, reads the Keychain or asks
/// Security to validate a peer. What is pinned is the wire vocabulary, the
/// framing limits, the identity requirement text, the uid rule, the
/// stale-socket decision table and the one-shot lifecycle.
final class AppControlTests: XCTestCase {

    // MARK: - Operations

    /// The raw values are the published wire contract. Changing one is a
    /// protocol break, so the test spells every value out.
    func testOperationRawValues() {
        let expected: [AppOperation: String] = [
            .vpnConnect: "vpn_connect",
            .vpnDisconnect: "vpn_disconnect",
            .vpnStatus: "vpn_status",
            .remoteEnable: "remote_enable",
            .remoteDisable: "remote_disable",
            .remoteStatus: "remote_status",
            .diagnosticsRun: "diagnostics_run"
        ]
        XCTAssertEqual(AppOperation.allCases.count, expected.count)
        for operation in AppOperation.allCases {
            XCTAssertEqual(operation.rawValue, expected[operation])
        }
    }

    func testExactlyTheFourMutationsRequireControl() {
        let mutations = AppOperation.allCases.filter(\.requiresControl)
        XCTAssertEqual(mutations.count, 4)
        XCTAssertEqual(
            Set(mutations),
            Set([.vpnConnect, .vpnDisconnect, .remoteEnable, .remoteDisable])
        )
        XCTAssertFalse(AppOperation.vpnStatus.requiresControl)
        XCTAssertFalse(AppOperation.remoteStatus.requiresControl)
        XCTAssertFalse(AppOperation.diagnosticsRun.requiresControl)
    }

    func testOperationRoundTripsThroughCodable() throws {
        for operation in AppOperation.allCases {
            let data = try JSONEncoder().encode(operation)
            XCTAssertEqual(String(decoding: data, as: UTF8.self), "\"\(operation.rawValue)\"")
            XCTAssertEqual(try JSONDecoder().decode(AppOperation.self, from: data), operation)
        }
    }

    // MARK: - Reply vocabulary

    private let outcomes: [AppReply.Outcome] = [
        .status, .accepted, .unchanged, .denied, .unavailable,
        .untrusted, .timeout, .busy, .failed, .invalid
    ]

    func testOutcomeRawValues() {
        let expected = [
            "status", "accepted", "unchanged", "denied", "unavailable",
            "untrusted", "timeout", "busy", "failed", "invalid"
        ]
        XCTAssertEqual(outcomes.map(\.rawValue), expected)
    }

    func testStatusRawValues() {
        XCTAssertEqual(
            [AppReply.VPN.disconnected, .connecting, .connected, .disconnecting, .failed, .unknown]
                .map(\.rawValue),
            ["disconnected", "connecting", "connected", "disconnecting", "failed", "unknown"]
        )
        XCTAssertEqual(
            [AppReply.Remote.off, .starting, .ready, .attention, .unknown].map(\.rawValue),
            ["off", "starting", "ready", "attention", "unknown"]
        )
    }

    func testReplyEncodesOnlyTheNamedFields() throws {
        let full = AppReply(.status, vpn: .connected, remote: .ready, enabled: true)
        let data = try JSONEncoder().encode(full)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])

        XCTAssertEqual(Set(object.keys), ["outcome", "vpn", "remote", "enabled"])
        XCTAssertEqual(object["outcome"] as? String, "status")
        XCTAssertEqual(object["vpn"] as? String, "connected")
        XCTAssertEqual(object["remote"] as? String, "ready")
        XCTAssertEqual(object["enabled"] as? Bool, true)

        let minimal = try JSONEncoder().encode(AppReply(.busy))
        let minimalObject = try XCTUnwrap(JSONSerialization.jsonObject(with: minimal) as? [String: Any])
        XCTAssertEqual(Set(minimalObject.keys), ["outcome"])
        XCTAssertEqual(minimalObject["outcome"] as? String, "busy")
    }

    func testReplyRoundTripsAndDefaultsToNoDetail() throws {
        let reply = AppReply(.accepted, vpn: .connecting, remote: .starting, enabled: false)
        let data = try JSONEncoder().encode(reply)
        XCTAssertEqual(try JSONDecoder().decode(AppReply.self, from: data), reply)

        XCTAssertEqual(AppReply(.busy), AppReply(.busy, vpn: nil, remote: nil, enabled: nil))
        XCTAssertEqual(
            try JSONDecoder().decode(AppReply.self, from: Data("{\"outcome\":\"timeout\"}".utf8)),
            AppReply(.timeout)
        )
        XCTAssertNotEqual(AppReply(.status, enabled: true), AppReply(.status, enabled: false))
    }

    // MARK: - Wire

    func testRequestLineIsExactAndBounded() throws {
        let line = try XCTUnwrap(AppControlWire.encodeRequest(.vpnConnect))
        XCTAssertEqual(String(decoding: line, as: UTF8.self), "{\"operation\":\"vpn_connect\"}\n")
        XCTAssertLessThanOrEqual(line.count, AppControlProtocol.requestLineLimit)
        XCTAssertEqual(try AppControlWire.decodeRequest(Data(line.dropLast())).get(), .vpnConnect)
    }

    func testEveryOperationFitsAndRoundTrips() throws {
        for operation in AppOperation.allCases {
            let line = try XCTUnwrap(AppControlWire.encodeRequest(operation))
            XCTAssertLessThanOrEqual(line.count, AppControlProtocol.requestLineLimit)
            XCTAssertEqual(try AppControlWire.decodeRequest(Data(line.dropLast())).get(), operation)
        }
    }

    func testRequestDecoderRefusesEverythingElse() {
        assertRequestFailure(Data(), .empty)
        assertRequestFailure(
            Data(repeating: 0x41, count: AppControlProtocol.requestLineLimit + 1),
            .tooLong
        )
        assertRequestFailure(
            Data("{\"operation\":\"vpn_connect\",\"extra\":1}".utf8),
            .unknownField("extra")
        )
        assertRequestFailure(Data("{\"op\":\"vpn_connect\"}".utf8), .unknownField("op"))
        assertRequestFailure(Data("{\"operation\":1}".utf8), .malformed)
        assertRequestFailure(Data("[]".utf8), .malformed)
        assertRequestFailure(Data("\"vpn_connect\"".utf8), .malformed)
        assertRequestFailure(
            Data("{\"operation\":\"vpn_connect\"}{}".utf8),
            .malformed
        )
        assertRequestFailure(
            Data("{\"operation\":\"vpn_connect\\n\"}".utf8),
            .unknownOperation("vpn_connect\n")
        )
        assertRequestFailure(Data("{\"operation\":\"reload\"}".utf8), .unknownOperation("reload"))
    }

    func testReplyLineRoundTripsWithinItsBound() throws {
        for outcome in outcomes {
            let reply = AppReply(outcome, vpn: .unknown, remote: .attention, enabled: false)
            let line = try XCTUnwrap(AppControlWire.encodeReply(reply))
            XCTAssertLessThanOrEqual(line.count, AppControlProtocol.replyLineLimit)
            XCTAssertEqual(line.last, 0x0A)
            XCTAssertEqual(try AppControlWire.decodeReply(Data(line.dropLast())).get(), reply)
        }
    }

    func testReplyDecoderRefusesEverythingElse() {
        assertReplyFailure(Data(), .empty)
        assertReplyFailure(
            Data(repeating: 0x20, count: AppControlProtocol.replyLineLimit + 1),
            .tooLong
        )
        assertReplyFailure(Data("{}".utf8), .malformed)
        assertReplyFailure(Data("[]".utf8), .malformed)
        assertReplyFailure(Data("{\"outcome\":\"nope\"}".utf8), .malformed)
        assertReplyFailure(Data("{\"outcome\":\"status\",\"vpn\":7}".utf8), .malformed)
        assertReplyFailure(Data("{\"outcome\":\"status\",\"enabled\":\"yes\"}".utf8), .malformed)
        assertReplyFailure(
            Data("{\"outcome\":\"status\",\"extra\":true}".utf8),
            .unknownField("extra")
        )
    }

    private func assertRequestFailure(
        _ data: Data,
        _ expected: AppControlWire.CodecError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch AppControlWire.decodeRequest(data) {
        case .success(let value):
            XCTFail("expected \(expected), got \(value)", file: file, line: line)
        case .failure(let actual):
            XCTAssertEqual(actual, expected, file: file, line: line)
        }
    }

    private func assertReplyFailure(
        _ data: Data,
        _ expected: AppControlWire.CodecError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch AppControlWire.decodeReply(data) {
        case .success(let value):
            XCTFail("expected \(expected), got \(value)", file: file, line: line)
        case .failure(let actual):
            XCTAssertEqual(actual, expected, file: file, line: line)
        }
    }

    // MARK: - Identity policy

    /// The ids must be the ones `publish.sh` signs, and the app id must be the
    /// bundle id the rest of the app uses.
    func testIdentifiersMatchTheShippingSignature() {
        XCTAssertEqual(AppControlIdentity.applicationIdentifier, "com.xvii.kurakura.vpn")
        XCTAssertEqual(AppControlIdentity.applicationIdentifier, AppIdentity.bundleIdentifier)
        XCTAssertEqual(AppControlIdentity.commandLineIdentifier, "turtlediver")
    }

    func testServerRequirementPinsAppleAnchorTeamAndTheCLIOnly() throws {
        let policy = try XCTUnwrap(AppControlIdentity.serverPolicy(teamIdentifier: "KT7QU923S8"))
        XCTAssertEqual(policy.requirementStrings, [
            "anchor apple generic and certificate leaf[subject.OU] = \"KT7QU923S8\" and identifier \"turtlediver\""
        ])
        XCTAssertEqual(policy.identifiers, [AppControlIdentity.commandLineIdentifier])
    }

    /// The server is the app; admitting the app identifier would only ever let
    /// a second copy of the app through.
    func testServerRefusesTheAppIdentifier() throws {
        let policy = try XCTUnwrap(AppControlIdentity.serverPolicy(teamIdentifier: "KT7QU923S8"))
        XCTAssertFalse(
            policy.allows(
                identifier: AppControlIdentity.applicationIdentifier,
                teamIdentifier: "KT7QU923S8"
            )
        )
        XCTAssertTrue(policy.allows(identifier: "turtlediver", teamIdentifier: "KT7QU923S8"))
    }

    func testClientOnlyAcceptsTheApp() throws {
        let policy = try XCTUnwrap(AppControlIdentity.clientPolicy(teamIdentifier: "KT7QU923S8"))
        XCTAssertEqual(policy.identifiers, [AppControlIdentity.applicationIdentifier])
        XCTAssertEqual(policy.requirementStrings.count, 1)
        XCTAssertFalse(policy.allows(identifier: "turtlediver", teamIdentifier: "KT7QU923S8"))
    }

    func testPolicyFailsClosedWithoutATrustworthyTeam() {
        XCTAssertNil(AppControlIdentity.policy(teamIdentifier: nil, identifiers: ["turtlediver"]))
        XCTAssertNil(AppControlIdentity.policy(teamIdentifier: "", identifiers: ["turtlediver"]))
        XCTAssertNil(AppControlIdentity.policy(teamIdentifier: "kt7qu923s8", identifiers: ["turtlediver"]))
        XCTAssertNil(AppControlIdentity.policy(teamIdentifier: "KT7QU923S8\"", identifiers: ["turtlediver"]))
        XCTAssertNil(AppControlIdentity.policy(teamIdentifier: "KT7QU923S8", identifiers: []))
        XCTAssertNil(AppControlIdentity.policy(teamIdentifier: "KT7QU923S8", identifiers: ["with space"]))
        XCTAssertNil(AppControlIdentity.policy(teamIdentifier: "KT7QU923S8", identifiers: ["a\"b"]))
        XCTAssertNotNil(AppControlIdentity.policy(teamIdentifier: "KT7QU923S8", identifiers: ["turtlediver"]))
    }

    func testAllowsRequiresIdentifierAndTeam() throws {
        let policy = try XCTUnwrap(AppControlIdentity.serverPolicy(teamIdentifier: "KT7QU923S8"))
        XCTAssertTrue(policy.allows(identifier: "turtlediver", teamIdentifier: "KT7QU923S8"))
        XCTAssertFalse(policy.allows(identifier: "turtlediver", teamIdentifier: "OTHER"))
        XCTAssertFalse(policy.allows(identifier: "com.example.evil", teamIdentifier: "KT7QU923S8"))
        XCTAssertFalse(policy.allows(identifier: nil, teamIdentifier: "KT7QU923S8"))
        XCTAssertFalse(policy.allows(identifier: "turtlediver", teamIdentifier: nil))
    }

    /// The uid gate runs before any signature work, on both ends: the peer must
    /// be the same account, with no root exception.
    func testPeerMustShareOurEUID() {
        XCTAssertTrue(AppControlPeer.sameUser(peerEUID: 501, ourEUID: 501))
        XCTAssertFalse(AppControlPeer.sameUser(peerEUID: 502, ourEUID: 501))
        XCTAssertFalse(AppControlPeer.sameUser(peerEUID: 0, ourEUID: 501))
        XCTAssertFalse(AppControlPeer.sameUser(peerEUID: 501, ourEUID: 0))
    }

    // MARK: - Socket path and stale rules

    func testSocketPathLimitMatchesSockaddrUn() {
        XCTAssertEqual(AppControlSocket.pathLimit, 103)
        XCTAssertTrue(AppControlSocket.isValidPath("/tmp/x.sock"))
        XCTAssertTrue(
            AppControlSocket.isValidPath(
                "/" + String(repeating: "a", count: AppControlSocket.pathLimit - 1)
            )
        )
        XCTAssertFalse(
            AppControlSocket.isValidPath(
                "/" + String(repeating: "a", count: AppControlSocket.pathLimit)
            )
        )
        XCTAssertFalse(AppControlSocket.isValidPath(""))
        XCTAssertFalse(AppControlSocket.isValidPath("a\u{0}b"))
    }

    func testStandardSocketIsInOurSupportDirectory() {
        XCTAssertEqual(AppControlSocket.standardURL.lastPathComponent, AppControlSocket.fileName)
        XCTAssertEqual(
            AppControlSocket.standardURL.deletingLastPathComponent().lastPathComponent,
            "TurtleDiver"
        )
    }

    /// A live server is never replaced; only a socket this user owns and the
    /// kernel actively refuses may be unlinked.
    func testStaleSocketVerdicts() {
        let me: uid_t = 501
        let other: uid_t = 502

        func verdict(
            exists: Bool,
            isSocket: Bool,
            owner: uid_t?,
            probe: AppControlSocket.Probe
        ) -> AppControlSocketPolicy.Verdict {
            AppControlSocketPolicy.verdict(
                exists: exists,
                isSocket: isSocket,
                owner: owner,
                ourUID: me,
                probe: probe
            )
        }

        XCTAssertEqual(
            verdict(exists: false, isSocket: false, owner: nil, probe: .vanished),
            .fresh
        )
        XCTAssertEqual(
            verdict(exists: true, isSocket: true, owner: me, probe: .refused),
            .stale
        )
        XCTAssertEqual(
            verdict(exists: true, isSocket: true, owner: me, probe: .vanished),
            .fresh
        )
        XCTAssertEqual(
            verdict(exists: true, isSocket: true, owner: me, probe: .live),
            .refuse
        )
        XCTAssertEqual(
            verdict(exists: true, isSocket: true, owner: other, probe: .refused),
            .refuse
        )
        XCTAssertEqual(
            verdict(exists: true, isSocket: false, owner: me, probe: .refused),
            .refuse
        )
        XCTAssertEqual(
            verdict(exists: true, isSocket: true, owner: me, probe: .failed(EPERM)),
            .refuse
        )
        XCTAssertEqual(
            verdict(exists: true, isSocket: true, owner: me, probe: .failed(ETIMEDOUT)),
            .refuse
        )
    }

    // MARK: - Transport (process-local socketpair)

    /// An unnamed AF_UNIX stream pair. Nothing here touches the filesystem, a
    /// real listener, the network or a code signature: both ends live in this
    /// process and only the framing and descriptor rules are exercised.
    private func makeSocketPair() -> (first: Int32, second: Int32)? {
        var descriptors = [Int32](repeating: -1, count: 2)
        let status = descriptors.withUnsafeMutableBufferPointer { buffer in
            socketpair(AF_UNIX, SOCK_STREAM, 0, buffer.baseAddress)
        }
        guard status == 0 else { return nil }
        addTeardownBlock {
            close(descriptors[0])
            close(descriptors[1])
        }
        return (descriptors[0], descriptors[1])
    }

    /// A pair for transport tests: the teardown closes only the client end and
    /// any descriptor the session still owns, because the serving side closes
    /// its own descriptor when it returns.
    private func makeTransportPair() -> (client: Int32, server: Int32, session: AppControlSession)? {
        var descriptors = [Int32](repeating: -1, count: 2)
        let status = descriptors.withUnsafeMutableBufferPointer { buffer in
            socketpair(AF_UNIX, SOCK_STREAM, 0, buffer.baseAddress)
        }
        guard status == 0 else { return nil }
        guard AppControlSocket.configure(descriptor: descriptors[0]),
              AppControlSocket.configure(descriptor: descriptors[1]) else {
            close(descriptors[0])
            close(descriptors[1])
            return nil
        }
        let session = AppControlSession(
            descriptor: descriptors[1],
            pendingUntil: AppControlSocket.deadline(after: 60)
        )
        addTeardownBlock {
            close(descriptors[0])
            let remaining = session.descriptor
            if remaining >= 0 {
                close(remaining)
            }
        }
        return (descriptors[0], descriptors[1], session)
    }

    func testConfigureSetsTheThreeDescriptorFlags() throws {
        let pair = try XCTUnwrap(makeSocketPair())
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.first))
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.second))

        let descriptorFlags = fcntl(pair.first, F_GETFD, 0)
        XCTAssertGreaterThanOrEqual(descriptorFlags, 0)
        XCTAssertNotEqual(descriptorFlags & FD_CLOEXEC, 0)

        let statusFlags = fcntl(pair.first, F_GETFL, 0)
        XCTAssertGreaterThanOrEqual(statusFlags, 0)
        XCTAssertNotEqual(statusFlags & O_NONBLOCK, 0)

        var noSignal: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        XCTAssertEqual(
            getsockopt(pair.first, SOL_SOCKET, SO_NOSIGPIPE, &noSignal, &length),
            0
        )
        XCTAssertNotEqual(noSignal, 0)
    }

    func testBoundedRequestAndReplyFraming() throws {
        let pair = try XCTUnwrap(makeSocketPair())
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.first))
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.second))

        let request = try XCTUnwrap(AppControlWire.encodeRequest(.remoteEnable))
        XCTAssertTrue(
            AppControlSocket.sendAll(
                fd: pair.first,
                bytes: [UInt8](request),
                deadline: AppControlSocket.deadline(after: 1)
            )
        )
        let received = try AppControlSocket.readLine(
            fd: pair.second,
            limit: AppControlProtocol.requestLineLimit,
            deadline: AppControlSocket.deadline(after: 1)
        ).get()
        XCTAssertEqual(try AppControlWire.decodeRequest(received).get(), .remoteEnable)

        let reply = AppReply(.accepted, vpn: .connected, remote: .ready, enabled: true)
        XCTAssertTrue(AppControlSocket.writeLine(reply, fd: pair.second, timeout: 1))
        let replyLine = try AppControlSocket.readLine(
            fd: pair.first,
            limit: AppControlProtocol.replyLineLimit,
            deadline: AppControlSocket.deadline(after: 1)
        ).get()
        XCTAssertEqual(try AppControlWire.decodeReply(replyLine).get(), reply)
    }

    func testReadLineRefusesAnOverLongLine() throws {
        let pair = try XCTUnwrap(makeSocketPair())
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.first))
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.second))

        let overlong = [UInt8](repeating: 0x41, count: AppControlProtocol.requestLineLimit + 1)
        XCTAssertTrue(
            AppControlSocket.sendAll(
                fd: pair.first,
                bytes: overlong,
                deadline: AppControlSocket.deadline(after: 1)
            )
        )
        switch AppControlSocket.readLine(
            fd: pair.second,
            limit: AppControlProtocol.requestLineLimit,
            deadline: AppControlSocket.deadline(after: 1)
        ) {
        case .success(let data):
            XCTFail("expected a refusal, got \(data.count) bytes")
        case .failure(let failure):
            XCTAssertEqual(failure, .tooLong)
        }
    }

    func testLivenessRefusesTrailingBytesAndSeesPeerClosure() throws {
        let pair = try XCTUnwrap(makeSocketPair())
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.first))
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.second))

        XCTAssertTrue(AppControlSocket.isLive(pair.second))

        var trailing: UInt8 = 0x0A
        XCTAssertEqual(write(pair.first, &trailing, 1), 1)
        XCTAssertFalse(AppControlSocket.isLive(pair.second))

        var consumed: UInt8 = 0
        XCTAssertEqual(read(pair.second, &consumed, 1), 1)
        XCTAssertTrue(AppControlSocket.isLive(pair.second))

        XCTAssertEqual(shutdown(pair.first, SHUT_WR), 0)
        XCTAssertFalse(AppControlSocket.isLive(pair.second))
    }

    func testReadLineReportsPeerClosure() throws {
        let pair = try XCTUnwrap(makeSocketPair())
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.first))
        XCTAssertTrue(AppControlSocket.configure(descriptor: pair.second))

        XCTAssertEqual(shutdown(pair.first, SHUT_WR), 0)
        switch AppControlSocket.readLine(
            fd: pair.second,
            limit: AppControlProtocol.requestLineLimit,
            deadline: AppControlSocket.deadline(after: 1)
        ) {
        case .success(let data):
            XCTFail("expected closure, got \(data.count) bytes")
        case .failure(let failure):
            XCTAssertEqual(failure, .closed)
        }
    }

    // MARK: - Pairing frames

    func testPairFrameIsStrict() throws {
        let request = try XCTUnwrap(AppControlWire.encodePairRequest())
        XCTAssertEqual(String(decoding: request, as: UTF8.self), "{\"pair\":true}\n")
        XCTAssertEqual(try AppControlWire.decodeFrame(Data(request.dropLast())).get(), .pair)
        XCTAssertEqual(
            try AppControlWire.decodeFrame(Data("{\"operation\":\"vpn_status\"}".utf8)).get(),
            .operation(.vpnStatus)
        )

        // A fingerprint on the wire is not part of any request. The server
        // generates it; accepting one here would be session forgery.
        assertFrameFailure(
            Data("{\"pair\":true,\"fingerprint\":\"x\"}".utf8),
            .unknownField("fingerprint")
        )
        assertFrameFailure(Data("{\"pair\":false}".utf8), .malformed)
        assertFrameFailure(
            Data("{\"pair\":true,\"operation\":\"vpn_status\"}".utf8),
            .malformed
        )
        assertFrameFailure(Data("{\"pair\":true,\"x\":1}".utf8), .unknownField("x"))
    }

    func testPairReplyIsStrict() throws {
        let fingerprint = UUID()
        let pending = try XCTUnwrap(AppControlWire.encodePairReply(.pending(fingerprint)))
        XCTAssertEqual(
            try AppControlWire.decodePairReply(Data(pending.dropLast())).get(),
            .pending(fingerprint)
        )

        let refused = try XCTUnwrap(AppControlWire.encodePairReply(.refused(.busy)))
        XCTAssertEqual(
            try AppControlWire.decodePairReply(Data(refused.dropLast())).get(),
            .refused(.busy)
        )

        assertPairReplyFailure(Data("{\"pair\":\"pending\"}".utf8), .malformed)
        assertPairReplyFailure(
            Data("{\"pair\":\"pending\",\"fingerprint\":\"not-a-uuid\"}".utf8),
            .malformed
        )
        assertPairReplyFailure(Data("{\"pair\":\"refused\",\"outcome\":\"nope\"}".utf8), .malformed)
        assertPairReplyFailure(
            Data("{\"pair\":\"refused\",\"outcome\":\"busy\",\"fingerprint\":\"x\"}".utf8),
            .malformed
        )
        assertPairReplyFailure(
            Data("{\"pair\":\"refused\",\"outcome\":\"busy\",\"extra\":1}".utf8),
            .unknownField("extra")
        )
    }

    private func assertFrameFailure(
        _ data: Data,
        _ expected: AppControlWire.CodecError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch AppControlWire.decodeFrame(data) {
        case .success(let frame):
            XCTFail("expected \(expected), got \(frame)", file: file, line: line)
        case .failure(let actual):
            XCTAssertEqual(actual, expected, file: file, line: line)
        }
    }

    private func assertPairReplyFailure(
        _ data: Data,
        _ expected: AppControlWire.CodecError,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        switch AppControlWire.decodePairReply(data) {
        case .success(let result):
            XCTFail("expected \(expected), got \(result)", file: file, line: line)
        case .failure(let actual):
            XCTAssertEqual(actual, expected, file: file, line: line)
        }
    }

    // MARK: - Session state

    func testPendingSessionIsLiveButNotAdmitted() throws {
        var descriptors = [Int32](repeating: -1, count: 2)
        let status = descriptors.withUnsafeMutableBufferPointer { buffer in
            socketpair(AF_UNIX, SOCK_STREAM, 0, buffer.baseAddress)
        }
        XCTAssertEqual(status, 0)
        guard status == 0 else { return }
        defer { close(descriptors[0]) }

        let session = AppControlSession(
            descriptor: descriptors[1],
            pendingUntil: AppControlSocket.deadline(after: 60)
        )
        XCTAssertTrue(session.isLive())
        XCTAssertFalse(session.isAdmitted)
        XCTAssertFalse(session.isAdmittedLive())

        XCTAssertTrue(session.admit(until: AppControlSocket.deadline(after: 60)))
        XCTAssertTrue(session.isAdmitted)
        XCTAssertTrue(session.isAdmittedLive())
        XCTAssertTrue(session.isAdmittedIdle())

        // A queued extra byte is still "connected", but it must fail the gate.
        var queued: UInt8 = 0x0A
        XCTAssertEqual(write(descriptors[0], &queued, 1), 1)
        XCTAssertTrue(session.isAdmittedLive())
        XCTAssertFalse(session.isAdmittedIdle())
        var consumed: UInt8 = 0
        XCTAssertEqual(read(descriptors[1], &consumed, 1), 1)
        XCTAssertTrue(session.isAdmittedIdle())

        session.touch(until: AppControlSocket.deadline(after: 60))
        session.invalidate()
        XCTAssertFalse(session.isLive())
        XCTAssertFalse(session.isAdmittedLive())
        session.invalidate()

        let owned = session.takeDescriptor()
        XCTAssertEqual(owned, descriptors[1])
        XCTAssertEqual(session.takeDescriptor(), -1)
        close(owned)
    }

    func testExpiredSessionIsNotLive() throws {
        var descriptors = [Int32](repeating: -1, count: 2)
        let status = descriptors.withUnsafeMutableBufferPointer { buffer in
            socketpair(AF_UNIX, SOCK_STREAM, 0, buffer.baseAddress)
        }
        XCTAssertEqual(status, 0)
        guard status == 0 else { return }
        defer { close(descriptors[0]) }

        let session = AppControlSession(
            descriptor: descriptors[1],
            pendingUntil: AppControlSocket.deadline(after: 60)
        )
        XCTAssertTrue(session.admit(until: AppControlSocket.deadline(after: -1)))
        XCTAssertFalse(session.isLive())
        XCTAssertFalse(session.isAdmittedLive())

        let owned = session.takeDescriptor()
        XCTAssertEqual(owned, descriptors[1])
        close(owned)
    }

    // MARK: - Retained transport

    /// One retained connection, driven exactly as the server drives it.
    ///
    /// `AppControlServer.serve` consumes and validates the initial pair frame
    /// before it hands the connection to the transport; the transport starts at
    /// the first *request*. Every test here reads that initial pair frame from
    /// the server end with ``acceptPairRequest(on:)`` before calling `run` — a
    /// test that skipped it would let the transport consume the unread pair
    /// frame as its first request, and every negative assertion below would
    /// then pass for the wrong reason.
    func testRetainedRoundTrip() throws {
        let fixture = try XCTUnwrap(makeTransportPair())
        let session = fixture.session

        let seenSession = Locked<AppControlSession?>(nil)
        let operations = Locked<[AppOperation]>([])
        let verifyCalls = Locked<Int>(0)
        let ended = Locked<Int>(0)
        let errors = Locked<[String]>([])
        let fingerprint = Locked<UUID?>(nil)
        let nothingSentBeforeAdmission = Locked<Bool>(false)

        let configuration = AppControlRetainedConfiguration(
            pair: { received in
                // The pending reply is written after this answer, so the
                // client's receive side must still be empty here.
                nothingSentBeforeAdmission.update {
                    $0 = AppControlSocket.peerState(fixture.client) == .idle
                }
                seenSession.update { $0 = received }
                return true
            },
            ended: { _ in ended.update { $0 += 1 } },
            handler: { operation, received, gate in
                operations.update { $0.append(operation) }
                XCTAssertTrue(received === session)
                XCTAssertTrue(gate())
                return AppReply(.status, vpn: .connected)
            },
            verifyPeer: { _ in
                verifyCalls.update { $0 += 1 }
                return true
            },
            pendingBudget: 5,
            idleBudget: 5
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer {
                _ = shutdown(fixture.client, SHUT_WR)
                done.signal()
            }
            guard sendPairRequest(from: fixture.client) else {
                errors.update { $0.append("pair send") }
                return
            }
            guard let result = readPairReply(from: fixture.client),
                  case .pending(let uuid) = result else {
                errors.update { $0.append("pair reply") }
                return
            }
            fingerprint.update { $0 = uuid }
            // Pending is written only after admission, so no wait is needed:
            // once the reply is in hand, admission has already happened.
            if !session.isAdmitted {
                errors.update { $0.append("pending before admission") }
            }
            guard let frame = AppControlWire.encodeRequest(.vpnStatus),
                  AppControlSocket.sendAll(
                      fd: fixture.client,
                      bytes: [UInt8](frame),
                      deadline: AppControlSocket.deadline(after: 1)
                  ) else {
                errors.update { $0.append("request send") }
                return
            }
            guard case .success(let replyLine) = transportResult(
                fixture.client,
                limit: AppControlProtocol.replyLineLimit,
                timeout: 3
            ), case .success(let reply) = AppControlWire.decodeReply(replyLine) else {
                errors.update { $0.append("reply") }
                return
            }
            if reply.outcome != .status {
                errors.update { $0.append("outcome \(reply.outcome.rawValue)") }
            }
        }

        XCTAssertTrue(acceptPairRequest(on: fixture.server))
        AppControlRetainedTransport.run(session: session, configuration: configuration)

        XCTAssertEqual(done.wait(timeout: .now() + 8), .success)
        XCTAssertEqual(errors.value, [])
        XCTAssertEqual(fingerprint.value, session.fingerprint)
        XCTAssertTrue(seenSession.value === session)
        XCTAssertTrue(nothingSentBeforeAdmission.value)
        XCTAssertEqual(verifyCalls.value, 1)
        XCTAssertEqual(operations.value, [.vpnStatus])
        XCTAssertEqual(ended.value, 1)
    }

    func testRefusedPairingServesNothing() throws {
        let fixture = try XCTUnwrap(makeTransportPair())
        let operations = Locked<[AppOperation]>([])
        let ended = Locked<Int>(0)
        let verifyCalls = Locked<Int>(0)
        let refusal = Locked<String?>(nil)
        let dangling = Locked<Bool>(false)
        let refusalClosed = Locked<Bool>(false)

        let configuration = AppControlRetainedConfiguration(
            pair: { _ in false },
            ended: { _ in ended.update { $0 += 1 } },
            handler: { operation, _, _ in
                operations.update { $0.append(operation) }
                return AppReply(.accepted)
            },
            verifyPeer: { _ in
                verifyCalls.update { $0 += 1 }
                return true
            },
            pendingBudget: 5,
            idleBudget: 5
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer {
                _ = shutdown(fixture.client, SHUT_WR)
                done.signal()
            }
            guard sendPairRequest(from: fixture.client) else { return }

            // A refusal is the one and only reply: no pending frame first, and
            // nothing left behind to be mistaken for a request answer.
            guard case .success(let line) = transportResult(
                fixture.client,
                limit: AppControlProtocol.replyLineLimit,
                timeout: 2
            ), case .success(.refused(let outcome)) = AppControlWire.decodePairReply(line) else {
                return
            }
            refusal.update { $0 = outcome.rawValue }
            switch transportResult(
                fixture.client,
                limit: AppControlProtocol.replyLineLimit,
                timeout: 1
            ) {
            case .success:
                dangling.update { $0 = true }
            case .failure(let failure):
                refusalClosed.update { $0 = failure == .closed }
            }
        }

        XCTAssertTrue(acceptPairRequest(on: fixture.server))
        AppControlRetainedTransport.run(session: fixture.session, configuration: configuration)

        XCTAssertEqual(done.wait(timeout: .now() + 8), .success)
        XCTAssertEqual(refusal.value, "denied")
        XCTAssertFalse(dangling.value)
        XCTAssertTrue(refusalClosed.value)
        XCTAssertEqual(verifyCalls.value, 0)
        XCTAssertEqual(operations.value, [])
        XCTAssertEqual(ended.value, 1)
    }

    func testRetainedRequestRevalidatesThePeer() throws {
        let fixture = try XCTUnwrap(makeTransportPair())
        let operations = Locked<[AppOperation]>([])
        let ended = Locked<Int>(0)
        let handshake = Locked<Bool>(false)
        let badFrameSent = Locked<Bool>(false)
        let closed = Locked<Bool>(false)
        let timedOut = Locked<Bool>(false)
        let gotReply = Locked<Bool>(false)
        let verifyCalls = Locked<Int>(0)

        let configuration = AppControlRetainedConfiguration(
            pair: { _ in true },
            ended: { _ in ended.update { $0 += 1 } },
            handler: { operation, _, _ in
                operations.update { $0.append(operation) }
                return AppReply(.accepted)
            },
            verifyPeer: { _ in
                verifyCalls.update { $0 += 1 }
                return false
            },
            pendingBudget: 5,
            idleBudget: 5
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer {
                _ = shutdown(fixture.client, SHUT_WR)
                done.signal()
            }
            guard sendPairRequest(from: fixture.client) else { return }
            guard let result = readPairReply(from: fixture.client),
                  case .pending = result else { return }
            handshake.update { $0 = fixture.session.isAdmitted }

            guard let frame = AppControlWire.encodeRequest(.vpnStatus) else { return }
            badFrameSent.update {
                $0 = AppControlSocket.sendAll(
                    fd: fixture.client,
                    bytes: [UInt8](frame),
                    deadline: AppControlSocket.deadline(after: 1)
                )
            }
            switch transportResult(
                fixture.client,
                limit: AppControlProtocol.replyLineLimit,
                timeout: 2
            ) {
            case .success:
                gotReply.update { $0 = true }
            case .failure(let failure):
                closed.update { $0 = failure == .closed }
                timedOut.update { $0 = failure == .timedOut }
            }
        }

        XCTAssertTrue(acceptPairRequest(on: fixture.server))
        AppControlRetainedTransport.run(session: fixture.session, configuration: configuration)

        XCTAssertEqual(done.wait(timeout: .now() + 8), .success)
        XCTAssertTrue(handshake.value)
        XCTAssertTrue(badFrameSent.value)
        XCTAssertTrue(closed.value)
        XCTAssertFalse(timedOut.value)
        XCTAssertFalse(gotReply.value)
        XCTAssertEqual(verifyCalls.value, 1)
        XCTAssertEqual(operations.value, [])
        XCTAssertEqual(ended.value, 1)
    }

    func testPipelinedRequestEndsTheSession() throws {
        let fixture = try XCTUnwrap(makeTransportPair())
        let operations = Locked<[AppOperation]>([])
        let ended = Locked<Int>(0)
        let handshake = Locked<Bool>(false)
        let pipelineSent = Locked<Bool>(false)
        let closed = Locked<Bool>(false)
        let timedOut = Locked<Bool>(false)
        let gotReply = Locked<Bool>(false)
        let verifyCalls = Locked<Int>(0)

        let configuration = AppControlRetainedConfiguration(
            pair: { _ in true },
            ended: { _ in ended.update { $0 += 1 } },
            handler: { operation, _, _ in
                operations.update { $0.append(operation) }
                return AppReply(.accepted)
            },
            verifyPeer: { _ in
                verifyCalls.update { $0 += 1 }
                return true
            },
            pendingBudget: 5,
            idleBudget: 5
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer {
                _ = shutdown(fixture.client, SHUT_WR)
                done.signal()
            }
            guard sendPairRequest(from: fixture.client) else { return }
            guard let result = readPairReply(from: fixture.client),
                  case .pending = result else { return }
            handshake.update { $0 = fixture.session.isAdmitted }

            guard let first = AppControlWire.encodeRequest(.vpnStatus),
                  let second = AppControlWire.encodeRequest(.vpnDisconnect) else { return }
            var pipelined = [UInt8](first)
            pipelined.append(contentsOf: second)
            pipelineSent.update {
                $0 = AppControlSocket.sendAll(
                    fd: fixture.client,
                    bytes: pipelined,
                    deadline: AppControlSocket.deadline(after: 1)
                )
            }
            switch transportResult(
                fixture.client,
                limit: AppControlProtocol.replyLineLimit,
                timeout: 2
            ) {
            case .success:
                gotReply.update { $0 = true }
            case .failure(let failure):
                closed.update { $0 = failure == .closed }
                timedOut.update { $0 = failure == .timedOut }
            }
        }

        XCTAssertTrue(acceptPairRequest(on: fixture.server))
        AppControlRetainedTransport.run(session: fixture.session, configuration: configuration)

        XCTAssertEqual(done.wait(timeout: .now() + 8), .success)
        XCTAssertTrue(handshake.value)
        XCTAssertTrue(pipelineSent.value)
        XCTAssertTrue(closed.value)
        XCTAssertFalse(timedOut.value)
        XCTAssertFalse(gotReply.value)
        XCTAssertEqual(verifyCalls.value, 0)
        XCTAssertEqual(operations.value, [])
        XCTAssertEqual(ended.value, 1)
    }

    func testPairFrameOnARetainedConnectionEndsIt() throws {
        let fixture = try XCTUnwrap(makeTransportPair())
        let operations = Locked<[AppOperation]>([])
        let ended = Locked<Int>(0)
        let handshake = Locked<Bool>(false)
        let forgedSent = Locked<Bool>(false)
        let closed = Locked<Bool>(false)
        let timedOut = Locked<Bool>(false)
        let gotReply = Locked<Bool>(false)
        let verifyCalls = Locked<Int>(0)

        let configuration = AppControlRetainedConfiguration(
            pair: { _ in true },
            ended: { _ in ended.update { $0 += 1 } },
            handler: { operation, _, _ in
                operations.update { $0.append(operation) }
                return AppReply(.accepted)
            },
            verifyPeer: { _ in
                verifyCalls.update { $0 += 1 }
                return true
            },
            pendingBudget: 5,
            idleBudget: 5
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer {
                _ = shutdown(fixture.client, SHUT_WR)
                done.signal()
            }
            guard sendPairRequest(from: fixture.client) else { return }
            guard let result = readPairReply(from: fixture.client),
                  case .pending = result else { return }
            handshake.update { $0 = fixture.session.isAdmitted }

            forgedSent.update { $0 = sendPairRequest(from: fixture.client) }
            switch transportResult(
                fixture.client,
                limit: AppControlProtocol.replyLineLimit,
                timeout: 2
            ) {
            case .success:
                gotReply.update { $0 = true }
            case .failure(let failure):
                closed.update { $0 = failure == .closed }
                timedOut.update { $0 = failure == .timedOut }
            }
        }

        XCTAssertTrue(acceptPairRequest(on: fixture.server))
        AppControlRetainedTransport.run(session: fixture.session, configuration: configuration)

        XCTAssertEqual(done.wait(timeout: .now() + 8), .success)
        XCTAssertTrue(handshake.value)
        XCTAssertTrue(forgedSent.value)
        XCTAssertTrue(closed.value)
        XCTAssertFalse(timedOut.value)
        XCTAssertFalse(gotReply.value)
        XCTAssertEqual(verifyCalls.value, 0)
        XCTAssertEqual(operations.value, [])
        XCTAssertEqual(ended.value, 1)
    }

    func testInvalidatingASessionUnblocksServing() throws {
        let fixture = try XCTUnwrap(makeTransportPair())
        let operations = Locked<[AppOperation]>([])
        let ended = Locked<Int>(0)
        let handshake = Locked<Bool>(false)
        let revoked = Locked<Bool>(false)
        let closed = Locked<Bool>(false)

        let configuration = AppControlRetainedConfiguration(
            pair: { _ in true },
            ended: { _ in ended.update { $0 += 1 } },
            handler: { operation, _, _ in
                operations.update { $0.append(operation) }
                return AppReply(.accepted)
            },
            verifyPeer: { _ in true },
            pendingBudget: 5,
            idleBudget: 5
        )

        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            defer { done.signal() }
            guard sendPairRequest(from: fixture.client) else { return }
            guard let result = readPairReply(from: fixture.client),
                  case .pending = result else { return }
            handshake.update { $0 = fixture.session.isAdmitted }
            fixture.session.invalidate()
            revoked.update { $0 = true }
            if case .failure(let failure) = transportResult(
                fixture.client,
                limit: AppControlProtocol.replyLineLimit,
                timeout: 2
            ) {
                closed.update { $0 = failure == .closed }
            }
        }

        XCTAssertTrue(acceptPairRequest(on: fixture.server))
        let started = DispatchTime.now()
        AppControlRetainedTransport.run(session: fixture.session, configuration: configuration)
        let elapsed = DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds

        XCTAssertEqual(done.wait(timeout: .now() + 8), .success)
        XCTAssertTrue(handshake.value)
        XCTAssertTrue(revoked.value)
        XCTAssertTrue(closed.value)
        XCTAssertLessThan(Double(elapsed) / 1_000_000_000, 2)
        XCTAssertEqual(operations.value, [])
        XCTAssertEqual(ended.value, 1)
    }
    // MARK: - Lifecycle

    func testBudgetsAreBounded() {
        XCTAssertEqual(AppControlProtocol.handlerBudget, 30)
        XCTAssertEqual(AppControlProtocol.pairAdmissionBudget, 4)
        XCTAssertEqual(AppControlProtocol.pendingBudget, 120)
        XCTAssertEqual(AppControlProtocol.idleBudget, 186 * 24 * 60 * 60)
        XCTAssertGreaterThan(AppControlProtocol.responseBudget, AppControlProtocol.handlerBudget)
        XCTAssertLessThanOrEqual(AppControlProtocol.connectTimeout, 5)
        XCTAssertLessThanOrEqual(
            AppControlProtocol.requestLineLimit,
            AppControlProtocol.replyLineLimit
        )
    }

    func testMCPClientCannotSendBeforePairing() {
        let client = AppControlMCPClient()
        XCTAssertFalse(client.isConnected)
        XCTAssertEqual(client.send(.vpnStatus), AppReply(.unavailable))
        client.close()
        client.close()
        XCTAssertFalse(client.isConnected)
        XCTAssertEqual(client.send(.vpnStatus), AppReply(.unavailable))
    }

    /// `stop` before `start` is allowed and makes `start` refuse. This is the
    /// whole retry guard: the server is one-shot, so a stopped instance can
    /// never be mistaken for a live one.
    func testStopIsIdempotentAndPreventsStart() {
        let server = AppControlServer()
        server.stop()
        server.stop()

        XCTAssertThrowsError(
            try server.start(
                pair: { _ in false },
                ended: { _ in },
                handler: { _, _, _ in AppReply(.failed) }
            )
        ) { error in
            XCTAssertEqual(error as? AppControlError, AppControlError.stopped)
        }
        XCTAssertEqual(
            AppControlError.stopped.description,
            "The app control server has been stopped and cannot be restarted."
        )
    }

    func testErrorsSayWhatWentWrong() {
        XCTAssertEqual(
            AppControlError.liveServer("/tmp/x").description,
            "Another process is already serving the app control socket at /tmp/x."
        )
        XCTAssertEqual(
            AppControlError.identityUnavailable.description,
            "The app's own code signature could not be read, so callers cannot be verified."
        )
        XCTAssertEqual(
            AppControlError.socketPathTooLong("/tmp/x").description,
            "The app control socket path is too long for a Unix socket: /tmp/x."
        )
    }
}

// MARK: - Retained transport fixtures

private final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value

    init(_ value: Value) {
        stored = value
    }

    var value: Value {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }

    func update(_ body: (inout Value) -> Void) {
        lock.lock()
        body(&stored)
        lock.unlock()
    }
}

private func transportResult(
    _ fd: Int32,
    limit: Int,
    timeout: TimeInterval
) -> Result<Data, AppControlSocket.ReadFailure> {
    AppControlSocket.readLine(
        fd: fd,
        limit: limit,
        deadline: AppControlSocket.deadline(after: timeout)
    )
}

/// The client half of the pair handshake.
private func sendPairRequest(from client: Int32) -> Bool {
    guard let frame = AppControlWire.encodePairRequest() else { return false }
    return AppControlSocket.sendAll(
        fd: client,
        bytes: [UInt8](frame),
        deadline: AppControlSocket.deadline(after: 1)
    )
}

private func readPairReply(from client: Int32, timeout: TimeInterval = 2) -> AppPairResult? {
    guard case .success(let line) = transportResult(
        client,
        limit: AppControlProtocol.replyLineLimit,
        timeout: timeout
    ), case .success(let result) = AppControlWire.decodePairReply(line) else {
        return nil
    }
    return result
}

/// The server half of the pre-dispatch: mirror `AppControlServer.serve` by
/// reading the client's single pair frame from the server end, requiring it to
/// be exactly a pair frame, and requiring nothing queued behind it. Only then
/// may a test call the retained transport, which begins at the first request.
/// Passing that check is also the evidence that the handshake under test
/// actually happened.
private func acceptPairRequest(on server: Int32, timeout: TimeInterval = 2) -> Bool {
    switch transportResult(server, limit: AppControlProtocol.requestLineLimit, timeout: timeout) {
    case .success(let line):
        guard case .success(.pair) = AppControlWire.decodeFrame(line) else { return false }
        return AppControlSocket.peerState(server) == .idle
    case .failure:
        return false
    }
}
