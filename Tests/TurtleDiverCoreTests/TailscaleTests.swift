import XCTest
import Foundation
@testable import TurtleDiverSystem

/// The Tailscale foundation: lenient parsing of the two JSON payloads, CLI
/// location and argument construction, the deadline-honouring runner's test
/// guard, and the same-user admission gate. Nothing here touches the network, a
/// process, or the real Tailscale installation.
final class TailscaleTests: XCTestCase {

    // MARK: - status --json

    func testStatusParsesFullFixture() throws {
        let status = try TailscaleStatus.parse(Self.fullStatusJSON)

        XCTAssertEqual(status.backendState, "Running")
        XCTAssertEqual(status.selfUserID, 12345)
        // IPv6 comes first in the array; the IPv4 address must still be found.
        XCTAssertEqual(status.selfIPv4, "100.101.102.103")
        XCTAssertEqual(status.selfDNSName, "macbook.tailnet.ts.net")
        XCTAssertTrue(status.selfOffersExitNode)
        XCTAssertTrue(status.isRunning)
    }

    func testStatusToleratesNullSelf() throws {
        let status = try TailscaleStatus.parse("""
        {
          "BackendState": "NeedsLogin",
          "Self": null
        }
        """)

        XCTAssertEqual(status.backendState, "NeedsLogin")
        XCTAssertNil(status.selfUserID)
        XCTAssertNil(status.selfIPv4)
        XCTAssertNil(status.selfDNSName)
        XCTAssertFalse(status.selfOffersExitNode)
    }

    func testStatusWithoutIPv4AddressHasNilIPv4() throws {
        let status = try TailscaleStatus.parse("""
        {
          "BackendState": "Running",
          "Self": {
            "UserID": 7,
            "DNSName": "mac.tailnet.ts.net.",
            "TailscaleIPs": ["fd7a:115c:a1e0::42"],
            "ExitNodeOption": false
          }
        }
        """)

        XCTAssertNil(status.selfIPv4)
        XCTAssertEqual(status.selfDNSName, "mac.tailnet.ts.net")
    }

    func testStatusEmptyDNSNameIsNil() throws {
        let status = try TailscaleStatus.parse("""
        {
          "BackendState": "Running",
          "Self": {
            "UserID": 7,
            "DNSName": "",
            "TailscaleIPs": ["100.64.0.7"]
          }
        }
        """)

        XCTAssertNil(status.selfDNSName)
        XCTAssertEqual(status.selfIPv4, "100.64.0.7")
    }

    /// `Self.DNSName` is populated even with MagicDNS off, but the name does not
    /// resolve on another device then, so it must not become the PAC host. An
    /// absent flag (an older Tailscale) keeps the name.
    func testStatusMagicDNSDisabledDropsDNSName() throws {
        let disabled = try TailscaleStatus.parse("""
        {
          "BackendState": "Running",
          "Self": {
            "UserID": 7,
            "DNSName": "mac.tailnet.ts.net.",
            "TailscaleIPs": ["100.64.0.7"]
          },
          "CurrentTailnet": { "Name": "example.ts.net", "MagicDNSEnabled": false }
        }
        """)

        XCTAssertNil(disabled.selfDNSName, "a MagicDNS name that the phone cannot resolve must be dropped")
        XCTAssertEqual(disabled.selfIPv4, "100.64.0.7", "the IPv4 fallback must survive")
    }

    func testStatusMagicDNSAbsentOrEnabledKeepsDNSName() throws {
        let enabled = try TailscaleStatus.parse("""
        {
          "BackendState": "Running",
          "Self": { "UserID": 7, "DNSName": "mac.tailnet.ts.net." },
          "CurrentTailnet": { "Name": "example.ts.net", "MagicDNSEnabled": true }
        }
        """)
        XCTAssertEqual(enabled.selfDNSName, "mac.tailnet.ts.net")

        let older = try TailscaleStatus.parse("""
        {
          "BackendState": "Running",
          "Self": { "UserID": 7, "DNSName": "mac.tailnet.ts.net." },
          "CurrentTailnet": { "Name": "example.ts.net" }
        }
        """)
        XCTAssertEqual(older.selfDNSName, "mac.tailnet.ts.net",
                       "an absent MagicDNS flag must keep the name")
    }

    /// A tagged node's `Self.UserID` is not a personal identity (upstream
    /// `tailcfg` says it "doesn't reflect the ACL identity" when tags are used),
    /// so it must not be read as this Mac's owner. No empty tag list changes.
    func testStatusTaggedSelfHasNoUserID() throws {
        let tagged = try TailscaleStatus.parse("""
        {
          "BackendState": "Running",
          "Self": {
            "UserID": 7,
            "DNSName": "build.tailnet.ts.net.",
            "TailscaleIPs": ["100.64.0.7"],
            "Tags": ["tag:server"]
          }
        }
        """)

        XCTAssertNil(tagged.selfUserID, "a tagged Mac has no personal user to match")
        XCTAssertEqual(tagged.selfIPv4, "100.64.0.7")

        let personal = try TailscaleStatus.parse("""
        {
          "BackendState": "Running",
          "Self": { "UserID": 7, "Tags": [] }
        }
        """)
        XCTAssertEqual(personal.selfUserID, 7, "an empty tag list is a personal node")
    }

    func testStatusStoppedIsNotRunning() throws {
        let status = try TailscaleStatus.parse("""
        {
          "BackendState": "Stopped",
          "Self": { "UserID": 7 }
        }
        """)

        XCTAssertEqual(status.backendState, "Stopped")
        XCTAssertFalse(status.isRunning)
    }

    func testStatusAcceptsNumericStringUserID() throws {
        let status = try TailscaleStatus.parse("""
        {
          "BackendState": "Running",
          "Self": {
            "UserID": "12345",
            "TailscaleIPs": ["100.64.0.7"]
          }
        }
        """)

        XCTAssertEqual(status.selfUserID, 12345)
    }

    /// User IDs above 2^53 must survive as their exact integers. A parser that
    /// went through `Double` would collapse these two into one value.
    func testStatusKeepsLargeUserIDsDistinct() throws {
        let first = try TailscaleStatus.parse(Self.statusJSON(userID: "9007199254740993"))
        let second = try TailscaleStatus.parse(Self.statusJSON(userID: "9007199254740995"))

        XCTAssertEqual(first.selfUserID, 9_007_199_254_740_993)
        XCTAssertEqual(second.selfUserID, 9_007_199_254_740_995)
        XCTAssertNotEqual(first.selfUserID, second.selfUserID)
    }

    /// The exact limits, and one past each: conversion must neither trap at
    /// 2^63 nor wrap an unsigned value into a negative ID.
    func testStatusUserIDAtInt64LimitsDoesNotTrap() throws {
        XCTAssertEqual(try TailscaleStatus.parse(Self.statusJSON(userID: "9223372036854775807")).selfUserID,
                       Int64.max)
        XCTAssertEqual(try TailscaleStatus.parse(Self.statusJSON(userID: "-9223372036854775808")).selfUserID,
                       Int64.min)
        XCTAssertNil(try TailscaleStatus.parse(Self.statusJSON(userID: "9223372036854775808")).selfUserID)
    }

    func testStatusRejectsFractionalAndBooleanUserID() throws {
        XCTAssertNil(try TailscaleStatus.parse(Self.statusJSON(userID: "1.5")).selfUserID)
        XCTAssertNil(try TailscaleStatus.parse(Self.statusJSON(userID: "true")).selfUserID)
    }

    func testStatusMalformedJSONThrows() {
        XCTAssertThrowsError(try TailscaleStatus.parse("not json at all"))
        XCTAssertThrowsError(try TailscaleStatus.parse("[]"))
    }

    // MARK: - whois --json

    func testWhoIsUsesNodeUser() throws {
        let whoIs = try TailscaleWhoIs.parse("""
        {
          "Node": {
            "ID": "n123",
            "User": 12345,
            "Name": "peer.tailnet.ts.net."
          },
          "UserProfile": {
            "ID": 999,
            "LoginName": "someone@example.com",
            "DisplayName": "Someone"
          },
          "CapMap": {}
        }
        """)

        XCTAssertEqual(whoIs.ownerUserID, 12345)
    }

    /// Tagged peers carry no personal owner in `Node.User`, and distinct tagged
    /// nodes may share one user ID, so admitting on it would admit any tagged
    /// peer. An empty tag list is a personal node and is unchanged.
    func testWhoIsTaggedNodeHasNoOwner() throws {
        let tagged = try TailscaleWhoIs.parse("""
        {
          "Node": {
            "ID": "n123",
            "User": 12345,
            "Name": "peer.tailnet.ts.net.",
            "Tags": ["tag:ci", "tag:build"]
          },
          "UserProfile": { "ID": 12345, "LoginName": "someone@example.com" }
        }
        """)

        XCTAssertNil(tagged.ownerUserID, "a tagged node has no personal owner to admit")

        let personal = try TailscaleWhoIs.parse("""
        { "Node": { "ID": "n123", "User": 12345, "Tags": [] } }
        """)
        XCTAssertEqual(personal.ownerUserID, 12345)
    }

    func testWhoIsDoesNotFallBackToUserProfile() throws {
        let whoIs = try TailscaleWhoIs.parse("""
        {
          "Node": { "ID": "n123", "Name": "peer.tailnet.ts.net." },
          "UserProfile": { "ID": 777, "LoginName": "ada@example.com" }
        }
        """)

        XCTAssertNil(whoIs.ownerUserID,
                     "only an explicit Node.User may authorize a peer; a profile ID is not the node's owner")
    }

    func testWhoIsWithNoOwnerGivesNil() throws {
        XCTAssertNil(try TailscaleWhoIs.parse("{}").ownerUserID)
        XCTAssertNil(try TailscaleWhoIs.parse("""
        {
          "Node": null,
          "UserProfile": null
        }
        """).ownerUserID)
    }

    func testWhoIsMalformedJSONThrows() {
        XCTAssertThrowsError(try TailscaleWhoIs.parse("{"))
    }

    // MARK: - Locating the CLI

    func testLocatePrefersPathOverAppBundle() {
        let found = TailscaleCLI.locate(
            environment: ["PATH": "/custom/bin"],
            home: "/Users/test"
        ) { path in
            path == "/custom/bin/tailscale" || path == TailscaleCLI.appBundlePath
        }

        XCTAssertEqual(found, "/custom/bin/tailscale")
    }

    func testLocateFallsBackToAppBundle() {
        let found = TailscaleCLI.locate(
            environment: ["PATH": "/nothing/here"],
            home: "/Users/test"
        ) { path in
            path == TailscaleCLI.appBundlePath
        }

        XCTAssertEqual(found, TailscaleCLI.appBundlePath)
    }

    func testLocateReturnsNilWhenNeitherExists() {
        let found = TailscaleCLI.locate(
            environment: ["PATH": "/nothing/here"],
            home: "/Users/test"
        ) { _ in false }

        XCTAssertNil(found)
    }

    /// The fallback list includes `~/.local/bin`; the injected `home` is what
    /// expands it, so the test never depends on the runner's real home directory.
    func testLocateExpandsTildeInFallbackDirectory() {
        let expected = "/Users/test/.local/bin/tailscale"
        let found = TailscaleCLI.locate(
            environment: ["PATH": ""],
            home: "/Users/test"
        ) { path in
            path == expected
        }

        XCTAssertEqual(found, expected)
    }

    // MARK: - Arguments

    func testArgumentBuilders() {
        XCTAssertEqual(TailscaleCLI.statusArguments, ["status", "--json"])
        XCTAssertEqual(TailscaleCLI.whoIsArguments(ipAddress: "100.64.0.9"),
                       ["whois", "--json", "100.64.0.9"])
        XCTAssertEqual(TailscaleCLI.advertiseExitNodeArguments(true),
                       ["set", "--advertise-exit-node=true"])
        XCTAssertEqual(TailscaleCLI.advertiseExitNodeArguments(false),
                       ["set", "--advertise-exit-node=false"])
        XCTAssertEqual(TailscaleCLI.environment, ["TAILSCALE_BE_CLI": "1"])
        XCTAssertEqual(TailscaleCLI.appBundlePath,
                       "/Applications/Tailscale.app/Contents/MacOS/Tailscale")
    }

    // MARK: - Same-user gate

    func testGateAdmitsSameOwner() {
        let gate = TailnetPeerGate(selfUserID: { 42 }, whoIs: { _ in 42 })
        XCTAssertTrue(gate.isSameUser("100.64.0.1"))
    }

    func testGateRejectsDifferentOwner() {
        let gate = TailnetPeerGate(selfUserID: { 42 }, whoIs: { _ in 7 })
        XCTAssertFalse(gate.isSameUser("100.64.0.1"))
    }

    func testGateRejectsUnknownOwner() {
        let gate = TailnetPeerGate(selfUserID: { 42 }, whoIs: { _ in nil })
        XCTAssertFalse(gate.isSameUser("100.64.0.1"))
    }

    /// A tagged Mac reports no `Self.UserID`, so nothing matches it — not even
    /// a peer whose `whois` names a user.
    func testGateRejectsEveryPeerWhenSelfUserIsUnknown() {
        let gate = TailnetPeerGate(selfUserID: { nil }, whoIs: { _ in 42 })
        XCTAssertFalse(gate.isSameUser("100.64.0.1"))
    }

    func testGateCachesWhoIsWithinLifetime() {
        let calls = LockedCounter()
        let gate = TailnetPeerGate(
            selfUserID: { 42 },
            whoIs: { _ in calls.increment(); return 42 }
        )

        XCTAssertTrue(gate.isSameUser("100.64.0.1"))
        XCTAssertTrue(gate.isSameUser("100.64.0.1"))
        XCTAssertEqual(calls.count, 1, "a fresh cached owner must not ask whois again")
    }

    func testGateRefreshesWhoIsAfterLifetime() {
        let clock = LockedClock(Date(timeIntervalSince1970: 1_000))
        let calls = LockedCounter()
        let gate = TailnetPeerGate(
            selfUserID: { 42 },
            whoIs: { _ in calls.increment(); return 42 },
            now: { clock.current },
            cacheLifetime: 60
        )

        XCTAssertTrue(gate.isSameUser("100.64.0.1"))
        XCTAssertTrue(gate.isSameUser("100.64.0.1"))
        XCTAssertEqual(calls.count, 1)

        clock.advance(61)
        XCTAssertTrue(gate.isSameUser("100.64.0.1"))
        XCTAssertEqual(calls.count, 2, "an expired entry must be looked up again")
    }

    func testGateHonoursChangedSelfUserWithoutFlushingCache() {
        let selfID = LockedID(42)
        let calls = LockedCounter()
        let gate = TailnetPeerGate(
            selfUserID: { selfID.current },
            whoIs: { _ in calls.increment(); return 42 }
        )

        XCTAssertTrue(gate.isSameUser("100.64.0.1"))
        selfID.set(43)
        XCTAssertFalse(gate.isSameUser("100.64.0.1"),
                       "the decision must compare against the current self user")
        XCTAssertEqual(calls.count, 1, "a changed self user must not force a whois lookup")
    }

    func testGateRejectsEmptyAddressWithoutWhoIs() {
        let calls = LockedCounter()
        let gate = TailnetPeerGate(
            selfUserID: { 42 },
            whoIs: { _ in calls.increment(); return 42 }
        )

        XCTAssertFalse(gate.isSameUser(""))
        XCTAssertFalse(gate.isSameUser("   \n\t"))
        XCTAssertEqual(calls.count, 0)
    }

    /// A peer that is not a tailnet node must not spawn one `whois` per request.
    func testGateCachesUnknownOwnerWithinNegativeLifetime() {
        let calls = LockedCounter()
        let gate = TailnetPeerGate(
            selfUserID: { 42 },
            whoIs: { _ in calls.increment(); return nil }
        )

        XCTAssertFalse(gate.isSameUser("100.64.0.1"))
        XCTAssertFalse(gate.isSameUser("100.64.0.1"))
        XCTAssertEqual(calls.count, 1, "a failed lookup must be remembered briefly")
    }

    func testGateRetriesUnknownOwnerAfterNegativeLifetime() {
        let clock = LockedClock(Date(timeIntervalSince1970: 2_000))
        let calls = LockedCounter()
        let gate = TailnetPeerGate(
            selfUserID: { 42 },
            whoIs: { _ in calls.increment(); return nil },
            now: { clock.current },
            cacheLifetime: 300,
            negativeCacheLifetime: 30
        )

        XCTAssertFalse(gate.isSameUser("100.64.0.1"))
        clock.advance(29)
        XCTAssertFalse(gate.isSameUser("100.64.0.1"))
        XCTAssertEqual(calls.count, 1)

        clock.advance(2)
        XCTAssertFalse(gate.isSameUser("100.64.0.1"))
        XCTAssertEqual(calls.count, 2, "an expired negative entry must be retried")
    }

    // MARK: - Gate concurrency

    /// A cached answer takes only the cache lock: an unknown peer's slow
    /// `whois` must not delay the owner's already-cached phone.
    func testGateCachedAnswerIsNotBlockedByAnotherAddressLookup() {
        let lookupStarted = DispatchSemaphore(value: 0)
        let releaseLookup = DispatchSemaphore(value: 0)
        let gate = TailnetPeerGate(
            selfUserID: { 42 },
            whoIs: { address in
                guard address == "100.64.0.2" else { return 42 }
                lookupStarted.signal()
                _ = releaseLookup.wait(timeout: .now() + 5)
                return 7
            }
        )
        XCTAssertTrue(gate.isSameUser("100.64.0.1"), "prime the cache")

        let slowLookup = DispatchQueue(label: "gate.slow-lookup", attributes: .concurrent)
        slowLookup.async { _ = gate.isSameUser("100.64.0.2") }
        XCTAssertEqual(lookupStarted.wait(timeout: .now() + 5), .success,
                       "the unknown peer's lookup never started")

        let cachedAnswer = DispatchSemaphore(value: 0)
        slowLookup.async {
            _ = gate.isSameUser("100.64.0.1")
            cachedAnswer.signal()
        }
        let answered = cachedAnswer.wait(timeout: .now() + 2)
        releaseLookup.signal()

        XCTAssertEqual(answered, .success,
                       "a cached same-user answer must not wait for another address's whois")
    }

    /// Two concurrent misses for one address may spawn only one `whois`: the
    /// second waits for the lookup lock, then finds the answer in the cache.
    func testGateCoalescesConcurrentMissesForOneAddress() {
        let calls = LockedCounter()
        let lookupStarted = DispatchSemaphore(value: 0)
        let releaseLookup = DispatchSemaphore(value: 0)
        let gate = TailnetPeerGate(
            selfUserID: { 42 },
            whoIs: { _ in
                calls.increment()
                lookupStarted.signal()
                _ = releaseLookup.wait(timeout: .now() + 5)
                return 42
            }
        )

        let queue = DispatchQueue(label: "gate.coalesce", attributes: .concurrent)
        let firstDone = DispatchSemaphore(value: 0)
        let secondDone = DispatchSemaphore(value: 0)
        queue.async {
            XCTAssertTrue(gate.isSameUser("100.64.0.1"))
            firstDone.signal()
        }
        XCTAssertEqual(lookupStarted.wait(timeout: .now() + 5), .success,
                       "the first lookup never started")
        queue.async {
            XCTAssertTrue(gate.isSameUser("100.64.0.1"))
            secondDone.signal()
        }

        releaseLookup.signal()
        XCTAssertEqual(firstDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(secondDone.wait(timeout: .now() + 5), .success)
        XCTAssertEqual(calls.count, 1, "concurrent misses for one address must share one whois")
    }

    // MARK: - Runner guard

    /// The test process is running under XCTest, so the real runner must refuse
    /// before spawning anything. This is the backstop for a future test that
    /// forgets to inject a fake.
    func testRunnerIsDisabledUnderXCTest() {
        XCTAssertThrowsError(
            try SystemTailscaleCommandRunner().run(
                executable: URL(fileURLWithPath: "/usr/bin/true"),
                arguments: [],
                timeout: 1
            )
        ) { error in
            XCTAssertEqual(error as? TailscaleCommandError, .disabledUnderTesting)
        }
    }

    /// The unguarded primitive is testable with a harmless shell command; the
    /// public `run` above still refuses to touch anything under XCTest.
    func testRunnerDrainsOutputLargerThanAPipeBuffer() throws {
        let result = try SystemTailscaleCommandRunner.execute(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "printf '%070000d' 0"],
            timeout: 5
        )

        XCTAssertFalse(result.timedOut)
        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertEqual(result.stdout.utf8.count, 70_000,
                       "a child that writes more than a pipe buffer must still finish")
    }

    /// A descendant that keeps the child's output descriptors open must not
    /// extend the wait past the child's exit.
    func testRunnerDeadlineSurvivesDescendantsHoldingOutput() throws {
        let start = Date()
        let result = try SystemTailscaleCommandRunner.execute(
            executable: URL(fileURLWithPath: "/bin/sh"),
            arguments: ["-c", "sleep 4 & echo done"],
            timeout: 5
        )
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertEqual(result.terminationStatus, 0)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "done")
        XCTAssertLessThan(elapsed, 2.5, "an inherited output descriptor must not defeat the wait")
    }

    // MARK: - Fixtures and test doubles

    private static func statusJSON(userID: String) -> String {
        """
        {
          "BackendState": "Running",
          "Self": {
            "UserID": \(userID),
            "TailscaleIPs": ["100.64.0.7"]
          }
        }
        """
    }

    private static let fullStatusJSON = """
    {
      "BackendState": "Running",
      "AuthURL": "",
      "Self": {
        "ID": "n123",
        "UserID": 12345,
        "DNSName": "macbook.tailnet.ts.net.",
        "HostName": "macbook",
        "OS": "macOS",
        "TailscaleIPs": ["fd7a:115c:a1e0::1", "100.101.102.103"],
        "Online": true,
        "ExitNode": false,
        "ExitNodeOption": true,
        "Tags": []
      },
      "User": {
        "12345": {
          "ID": 12345,
          "LoginName": "ada@example.com",
          "DisplayName": "Ada"
        }
      },
      "Peer": {}
    }
    """
}

/// A counter and a clock shared with `@Sendable` closures. Locked rather than a
/// bare captured `var` so the test compiles cleanly under strict concurrency.
private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() {
        lock.lock()
        value += 1
        lock.unlock()
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class LockedID: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Int64?

    init(_ value: Int64?) {
        self.value = value
    }

    var current: Int64? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func set(_ newValue: Int64?) {
        lock.lock()
        value = newValue
        lock.unlock()
    }
}

private final class LockedClock: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date

    init(_ value: Date) {
        self.value = value
    }

    var current: Date {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance(_ seconds: TimeInterval) {
        lock.lock()
        value = value.addingTimeInterval(seconds)
        lock.unlock()
    }
}
