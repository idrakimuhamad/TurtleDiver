import XCTest
import TurtleDiverSystem
@testable import TurtleDiverAppGlue

/// The automation policy and the paired-agent authority, driven entirely by
/// synthetic doubles.
///
/// Nothing here touches the real app: no `VPNManager.shared`, no
/// `RemoteAccessController.shared`, no Keychain, no tailnet, no launchd, no
/// settings, no socket, no real timers and no windows.
@MainActor
final class AppAutomationTests: XCTestCase {

    // MARK: Doubles

    private final class FakeSession: AgentTrustSession {
        let fingerprint: UUID
        private(set) var invalidated = false
        var live = true

        init(fingerprint: UUID = UUID()) {
            self.fingerprint = fingerprint
        }

        func isLive() -> Bool { live }

        func invalidate() {
            invalidated = true
            live = false
        }
    }

    @MainActor
    private final class FakeCancellation: AgentTrustCancellation {
        private let action: () -> Void

        init(_ action: @escaping () -> Void) {
            self.action = action
        }

        func cancel() { action() }
    }

    /// Records the timers the authority asks for and fires them on command, so
    /// expiry can be checked without waiting.
    @MainActor
    private final class FakeScheduler: AgentTrustScheduler {
        private final class Entry {
            let delay: TimeInterval
            var action: (@MainActor () -> Void)?

            init(delay: TimeInterval, action: @escaping @MainActor () -> Void) {
                self.delay = delay
                self.action = action
            }
        }

        private var entries: [Entry] = []

        var liveDelays: [TimeInterval] {
            entries.filter { $0.action != nil }.map(\.delay)
        }

        var liveCount: Int {
            entries.filter { $0.action != nil }.count
        }

        func schedule(after seconds: TimeInterval,
                      _ action: @escaping @MainActor () -> Void) -> AgentTrustCancellation {
            let entry = Entry(delay: seconds, action: action)
            entries.append(entry)
            return FakeCancellation { entry.action = nil }
        }

        func fireNext() {
            guard let entry = entries.first(where: { $0.action != nil }),
                  let action = entry.action else { return }
            entry.action = nil
            action()
        }
    }

    @MainActor
    private final class ClockBox {
        var instant = ContinuousClock().now
        var config = AgentTrustConfiguration(host: "config-v1")
        var date = Date(timeIntervalSince1970: 1_700_000_000)
        var zone = TimeZone(identifier: "UTC")!
    }

    /// A fresh authority with an injectable clock, configuration snapshot and
    /// scheduler, plus helpers for the pairing ceremony.
    @MainActor
    private final class TrustHarness {
        let box: ClockBox
        let scheduler: FakeScheduler
        let trust: AgentTrust

        init(mode: AgentTrust.Mode = .disabled) {
            let box = ClockBox()
            let scheduler = FakeScheduler()
            self.box = box
            self.scheduler = scheduler
            self.trust = AgentTrust(
                clock: { box.instant },
                config: { box.config },
                scheduler: scheduler,
                date: { box.date },
                zone: { box.zone }
            )
            if mode != .disabled { trust.setMode(mode) }
        }

        func advance(_ interval: Duration) {
            box.instant = box.instant.advanced(by: interval)
        }

        /// Trusted mode, a fresh window, one admitted session, approved for
        /// `scopes` and `duration`.
        func pair(scopes: Set<AppOperation>? = nil,
                  duration: AgentTrust.GrantDuration = .defaultChoice) -> FakeSession {
            let scopes = scopes ?? AgentTrust.pairableScopes
            trust.setMode(.trusted)
            trust.beginPairing()
            let session = FakeSession()
            XCTAssertTrue(trust.admit(session))
            trust.approve(fingerprint: session.fingerprint,
                          scopes: scopes,
                          duration: duration)
            return session
        }
    }

    // MARK: Policy doubles

    private final class Spies {
        var grants: Set<AppOperation> = []
        var revoked: Set<AppOperation> = []
        var confirmations: [AppOperation] = []
        var approval = true
        var duringConfirmation: (() -> Void)?
        var ready = true
        var socketLive = true
        var vpn: VPNStatus = .disconnected
        var vpnReply: AppReply.VPN?
        var phase: RemoteAccessPhase = .off
        var remoteOn = false
        var vpnReads = 0
        var remoteReads = 0
        var enabledReads = 0
        var connects = 0
        var disconnects = 0
        var remoteSwitches: [Bool] = []
        var connectEffect: (() -> Void)?
        var disconnectEffect: (() -> Void)?
        var remoteSwitchEffect: (() -> Void)?

        var reads: Int { vpnReads + remoteReads + enabledReads }
        var managerCalls: Int { connects + disconnects + remoteSwitches.count }
    }

    private func granting(_ operations: AppOperation...) -> Spies {
        let spies = Spies()
        spies.grants = Set(operations)
        return spies
    }

    private func automation(_ spies: Spies, trust: AgentTrust) -> AppAutomation {
        AppAutomation(bindings: AppAutomation.Bindings(
            trust: trust,
            grants: { spies.grants.contains($0) && !spies.revoked.contains($0) },
            confirm: { operation in
                spies.confirmations.append(operation)
                spies.duringConfirmation?()
                return spies.approval
            },
            isReady: { spies.ready },
            vpn: {
                spies.vpnReads += 1
                return spies.vpnReply ?? AppAutomation.vpnState(spies.vpn)
            },
            remote: {
                spies.remoteReads += 1
                return AppAutomation.remoteState(spies.phase)
            },
            remoteEnabled: {
                spies.enabledReads += 1
                return spies.remoteOn
            },
            connect: {
                spies.connects += 1
                spies.connectEffect?()
            },
            disconnect: {
                spies.disconnects += 1
                spies.disconnectEffect?()
            },
            setRemoteEnabled: { on in
                spies.remoteSwitches.append(on)
                spies.remoteOn = on
                spies.remoteSwitchEffect?()
            }
        ))
    }

    /// A one-shot dispatcher in Ask mode.
    private func askAutomation(_ spies: Spies) -> AppAutomation {
        let trust = AgentTrust(
            clock: { ContinuousClock().now },
            config: { AgentTrustConfiguration() },
            scheduler: FakeScheduler()
        )
        trust.setMode(.ask)
        return automation(spies, trust: trust)
    }

    private func reply(_ dispatcher: AppAutomation,
                       _ operation: AppOperation,
                       _ spies: Spies) -> AppReply {
        dispatcher.handle(operation, session: nil, live: { spies.socketLive })
    }

    private func reply(_ dispatcher: AppAutomation,
                       _ operation: AppOperation,
                       session: FakeSession,
                       _ spies: Spies) -> AppReply {
        dispatcher.handle(operation, session: session, live: { spies.socketLive })
    }

    private func assertNoState(_ reply: AppReply,
                               file: StaticString = #filePath,
                               line: UInt = #line) {
        XCTAssertNil(reply.vpn, file: file, line: line)
        XCTAssertNil(reply.remote, file: file, line: line)
        XCTAssertNil(reply.enabled, file: file, line: line)
    }

    private func utcDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        var components = DateComponents()
        components.year = year
        components.month = month
        components.day = day
        components.hour = hour
        components.timeZone = calendar.timeZone
        return calendar.date(from: components)!
    }

    // MARK: AgentTrust — mode and window

    func testDefaultModeIsDisabled() {
        XCTAssertEqual(TrustHarness().trust.mode, .disabled)
    }

    func testPairingWindowOpensOnlyInTrustedMode() {
        for mode in [AgentTrust.Mode.disabled, .ask] {
            let harness = TrustHarness(mode: mode)
            harness.trust.beginPairing()
            XCTAssertFalse(harness.trust.pairingOpen, "\(mode.rawValue)")
            XCTAssertNil(harness.trust.pendingFingerprint)

            let session = FakeSession()
            XCTAssertFalse(harness.trust.admit(session), "\(mode.rawValue)")
        }
    }

    func testPairingWindowExpiresAfterTwoMinutes() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()
        XCTAssertTrue(harness.trust.pairingOpen)

        harness.advance(.seconds(121))
        let session = FakeSession()
        XCTAssertFalse(harness.trust.admit(session))
        XCTAssertFalse(harness.trust.pairingOpen)
        XCTAssertNil(harness.trust.pendingFingerprint)
    }

    func testPairingAdmitsOnePendingWithNoReplacementOrExtension() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()

        let first = FakeSession()
        XCTAssertTrue(harness.trust.admit(first))
        XCTAssertEqual(harness.trust.pendingFingerprint, first.fingerprint)

        // A second request is refused while the first is pending.
        XCTAssertFalse(harness.trust.admit(FakeSession()))
        XCTAssertEqual(harness.trust.pendingFingerprint, first.fingerprint)

        // Re-opening does not extend the window or replace the pending.
        harness.advance(.seconds(60))
        harness.trust.beginPairing()
        XCTAssertEqual(harness.trust.pendingFingerprint, first.fingerprint)

        // 121 s after the first open, the window is gone.
        harness.advance(.seconds(61))
        XCTAssertFalse(harness.trust.admit(FakeSession()))
        XCTAssertNil(harness.trust.pendingFingerprint)
    }

    func testApprovalRequiresTheExactPendingFingerprint() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()
        let session = FakeSession()
        XCTAssertTrue(harness.trust.admit(session))

        harness.trust.approve(fingerprint: UUID(), scopes: [.vpnStatus])
        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertTrue(harness.trust.scopes.isEmpty)

        harness.trust.approve(fingerprint: session.fingerprint, scopes: [.vpnStatus])
        XCTAssertEqual(harness.trust.activeFingerprint, session.fingerprint)
        XCTAssertEqual(harness.trust.scopes, [.vpnStatus])
        XCTAssertNil(harness.trust.pendingFingerprint)
    }

    func testApprovalRequiresANonEmptyPairableSubset() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()
        let session = FakeSession()
        XCTAssertTrue(harness.trust.admit(session))

        harness.trust.approve(fingerprint: session.fingerprint, scopes: [])
        XCTAssertNil(harness.trust.activeFingerprint)

        // Widening beyond the pairable operations is refused whole: not even
        // the legal part of the set is granted.
        harness.trust.approve(fingerprint: session.fingerprint,
                              scopes: [.vpnStatus, .remoteEnable])
        XCTAssertNil(harness.trust.activeFingerprint)

        harness.trust.approve(fingerprint: session.fingerprint,
                              scopes: [.vpnStatus, .vpnDisconnect])
        XCTAssertEqual(harness.trust.scopes, [.vpnStatus, .vpnDisconnect])
    }

    func testApprovalRequiresALivePendingSession() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()
        let session = FakeSession()
        XCTAssertTrue(harness.trust.admit(session))

        session.live = false
        harness.trust.approve(fingerprint: session.fingerprint, scopes: [.vpnStatus])
        XCTAssertNil(harness.trust.activeFingerprint)
    }

    func testApprovalRequiresTheWindowStillOpen() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()
        let session = FakeSession()
        XCTAssertTrue(harness.trust.admit(session))

        // A stale pairing: the window closed while the person was deciding.
        harness.advance(.seconds(121))
        harness.trust.approve(fingerprint: session.fingerprint, scopes: [.vpnStatus])
        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertTrue(session.invalidated)
    }

    func testIdleTimerDismissesAStalePairingWindow() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()
        let session = FakeSession()
        XCTAssertTrue(harness.trust.admit(session))

        harness.advance(.seconds(121))
        harness.scheduler.fireNext()

        XCTAssertFalse(harness.trust.pairingOpen)
        XCTAssertNil(harness.trust.pendingFingerprint)
        XCTAssertTrue(session.invalidated)
        XCTAssertEqual(harness.scheduler.liveCount, 0)
    }

    func testIdleTimerClosesAnEmptyPairingWindow() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()
        XCTAssertTrue(harness.trust.pairingOpen)
        XCTAssertGreaterThan(harness.scheduler.liveCount, 0)

        harness.advance(.seconds(121))
        harness.scheduler.fireNext()

        XCTAssertFalse(harness.trust.pairingOpen)
        XCTAssertEqual(harness.scheduler.liveCount, 0)
    }

    // MARK: AgentTrust — grant lifetime

    func testEightHourGrantEndsAtTheExactMonotonicBoundary() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(duration: .eightHours)

        harness.advance(.seconds(8 * 60 * 60 - 1))
        XCTAssertTrue(harness.trust.authorize(session, operation: .vpnConnect))

        harness.advance(.seconds(1))
        XCTAssertFalse(harness.trust.authorize(session, operation: .vpnConnect))
        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertNil(harness.trust.activeDuration)
        XCTAssertNil(harness.trust.activeExpiry)
        XCTAssertTrue(session.invalidated)
    }

    func testDefaultApprovalGrantsThirtyDays() {
        let harness = TrustHarness(mode: .trusted)
        let approval = harness.box.date
        let session = harness.pair()

        XCTAssertEqual(harness.trust.activeDuration, .thirtyDays)
        XCTAssertEqual(harness.trust.activeExpiry,
                       approval.addingTimeInterval(30 * 24 * 60 * 60))

        harness.advance(.seconds(30 * 24 * 60 * 60 - 1))
        XCTAssertTrue(harness.trust.authorize(session, operation: .vpnStatus))
        harness.advance(.seconds(1))
        XCTAssertFalse(harness.trust.authorize(session, operation: .vpnStatus))
    }

    func testGrantDurationChoicesAndLabels() {
        XCTAssertEqual(AgentTrust.GrantDuration.allCases,
                       [.eightHours, .twentyFourHours, .sevenDays,
                        .thirtyDays, .threeMonths, .sixMonths])
        XCTAssertEqual(AgentTrust.GrantDuration.defaultChoice, .thirtyDays)
        XCTAssertEqual(AgentTrust.GrantDuration.allCases.map(\.label),
                       ["8 hours", "24 hours", "7 days", "30 days",
                        "3 months", "6 months"])
    }

    func testFixedChoicesUseExactSeconds() {
        let approval = utcDate(2024, 1, 15)
        let zone = TimeZone(identifier: "Pacific/Kiritimati")!
        let choices: [(AgentTrust.GrantDuration, Int)] = [
            (.eightHours, 8 * 60 * 60),
            (.twentyFourHours, 24 * 60 * 60),
            (.sevenDays, 7 * 24 * 60 * 60),
            (.thirtyDays, 30 * 24 * 60 * 60),
        ]

        for (duration, seconds) in choices {
            guard let grant = AgentTrust.grantInterval(duration, from: approval, zone: zone) else {
                XCTFail("missing interval for \(duration)")
                continue
            }
            XCTAssertEqual(grant.expiry, approval.addingTimeInterval(TimeInterval(seconds)))
            XCTAssertEqual(grant.interval, TimeInterval(seconds), accuracy: 0.001)
        }
    }

    func testMonthIntervalsClampAtMonthEnds() {
        let utc = TimeZone(identifier: "UTC")!

        XCTAssertEqual(AgentTrust.grantInterval(.threeMonths,
                                                from: utcDate(2023, 11, 30),
                                                zone: utc)?.expiry,
                       utcDate(2024, 2, 29))
        XCTAssertEqual(AgentTrust.grantInterval(.threeMonths,
                                                from: utcDate(2024, 11, 30),
                                                zone: utc)?.expiry,
                       utcDate(2025, 2, 28))
        XCTAssertEqual(AgentTrust.grantInterval(.threeMonths,
                                                from: utcDate(2024, 1, 31),
                                                zone: utc)?.expiry,
                       utcDate(2024, 4, 30))
        XCTAssertEqual(AgentTrust.grantInterval(.sixMonths,
                                                from: utcDate(2024, 8, 31),
                                                zone: utc)?.expiry,
                       utcDate(2025, 2, 28))
    }

    func testMonthIntervalUsesTheApprovalZone() {
        let newYork = TimeZone(identifier: "America/New_York")!
        guard let grant = AgentTrust.grantInterval(.threeMonths,
                                                   from: utcDate(2024, 1, 15, 17),
                                                   zone: newYork) else {
            return XCTFail("expected a calendar interval")
        }

        // 12:00 EST to 12:00 EDT: 91 days minus the spring-forward hour.
        XCTAssertEqual(grant.expiry, utcDate(2024, 4, 15, 16))
        XCTAssertEqual(grant.interval, TimeInterval(91 * 24 * 60 * 60 - 3600), accuracy: 0.5)
    }

    func testWallClockAndZoneChangesDoNotMoveTheExpiry() {
        let harness = TrustHarness(mode: .trusted)
        harness.box.date = utcDate(2024, 8, 31)
        let session = harness.pair(duration: .sixMonths)
        let expiry = utcDate(2025, 2, 28)

        harness.box.date = harness.box.date.addingTimeInterval(10 * 365 * 24 * 60 * 60)
        harness.box.zone = TimeZone(identifier: "Pacific/Kiritimati")!

        XCTAssertEqual(harness.trust.activeExpiry, expiry)
        harness.advance(.seconds(expiry.timeIntervalSince(utcDate(2024, 8, 31)) - 1))
        XCTAssertTrue(harness.trust.authorize(session, operation: .vpnStatus))

        harness.advance(.seconds(1))
        XCTAssertFalse(harness.trust.authorize(session, operation: .vpnStatus))
        XCTAssertTrue(session.invalidated)
    }

    func testRevocationClearsDurationAndExpiry() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(duration: .sevenDays)

        XCTAssertEqual(harness.trust.activeDuration, .sevenDays)
        XCTAssertNotNil(harness.trust.activeExpiry)

        harness.trust.revoke()

        XCTAssertNil(harness.trust.activeDuration)
        XCTAssertNil(harness.trust.activeExpiry)
        XCTAssertTrue(session.invalidated)
    }

    func testApprovalIsNotRenewable() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(duration: .eightHours)
        let expiry = harness.trust.activeExpiry

        harness.trust.approve(fingerprint: session.fingerprint,
                              scopes: [.vpnStatus],
                              duration: .sixMonths)

        XCTAssertEqual(harness.trust.activeDuration, .eightHours)
        XCTAssertEqual(harness.trust.activeExpiry, expiry)

        harness.trust.beginPairing()
        XCTAssertFalse(harness.trust.pairingOpen)
    }

    func testIdleTimerEndsAnExpiredGrant() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(duration: .eightHours)
        XCTAssertGreaterThan(harness.scheduler.liveCount, 0)

        harness.advance(.seconds(8 * 60 * 60 + 1))
        harness.scheduler.fireNext()

        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertNil(harness.trust.activeDuration)
        XCTAssertNil(harness.trust.activeExpiry)
        XCTAssertTrue(harness.trust.scopes.isEmpty)
        XCTAssertTrue(session.invalidated)
        XCTAssertEqual(harness.scheduler.liveCount, 0)
    }

    func testModeChangeRevokesAndInvalidates() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair()

        harness.trust.setMode(.ask)

        XCTAssertEqual(harness.trust.mode, .ask)
        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertTrue(harness.trust.scopes.isEmpty)
        XCTAssertTrue(session.invalidated)
        XCTAssertFalse(harness.trust.pairingOpen)
    }

    func testConfigurationChangeRevokes() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair()

        harness.box.config.userID = "config-v2"

        XCTAssertFalse(harness.trust.authorize(session, operation: .vpnStatus))
        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertTrue(session.invalidated)
    }

    func testIdleTimerNoticesAConfigurationChange() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair()

        harness.box.config.userID = "config-v2"
        harness.scheduler.fireNext()

        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertTrue(session.invalidated)
    }

    func testConfigurationSnapshotHasNoSeparatorCollision() {
        let harness = TrustHarness(mode: .trusted)

        // The old joined-string snapshot made these two compare equal: the
        // separator inside `host` stood in for the boundary before `userID`.
        var first = AgentTrustConfiguration()
        first.host = "a\u{1E}b"
        first.userID = "c"
        harness.box.config = first
        let session = harness.pair()

        var second = AgentTrustConfiguration()
        second.host = "a"
        second.userID = "b\u{1E}c"
        harness.box.config = second

        XCTAssertNotEqual(first, second)
        XCTAssertFalse(harness.trust.authorize(session, operation: .vpnStatus))
        XCTAssertTrue(session.invalidated)
    }

    func testBookmarkChangeRevokes() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair()

        harness.box.config.stokenScriptBookmark = Data([0x01])

        XCTAssertFalse(harness.trust.authorize(session, operation: .vpnStatus))
        XCTAssertTrue(session.invalidated)
    }

    func testAnActiveGrantCannotBeReplacedWhileItLives() {
        let harness = TrustHarness(mode: .trusted)
        let granted = harness.pair()

        harness.trust.beginPairing()
        XCTAssertFalse(harness.trust.pairingOpen)
        XCTAssertFalse(harness.trust.admit(FakeSession()))
        XCTAssertTrue(harness.trust.authorize(granted, operation: .vpnStatus))
    }

    // MARK: AgentTrust — identity and revocation

    func testForeignSessionWithTheSameFingerprintIsDenied() {
        let harness = TrustHarness(mode: .trusted)
        let granted = harness.pair()
        let foreign = FakeSession(fingerprint: granted.fingerprint)

        XCTAssertFalse(harness.trust.authorize(foreign, operation: .vpnStatus))
        XCTAssertTrue(harness.trust.authorize(granted, operation: .vpnStatus))
        XCTAssertFalse(foreign.invalidated)
    }

    func testEndedCallbackOnlyClearsItsOwnSession() {
        let harness = TrustHarness(mode: .trusted)
        let first = harness.pair()

        harness.trust.revoke()
        let second = harness.pair()

        // A late callback from the old session must not touch the new grant.
        harness.trust.sessionEnded(first)
        XCTAssertTrue(harness.trust.authorize(second, operation: .vpnStatus))

        harness.trust.sessionEnded(second)
        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertTrue(harness.trust.scopes.isEmpty)
    }

    func testRevokeDismissesPendingAndInvalidates() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()
        let session = FakeSession()
        XCTAssertTrue(harness.trust.admit(session))

        harness.trust.revoke()

        XCTAssertFalse(harness.trust.pairingOpen)
        XCTAssertNil(harness.trust.pendingFingerprint)
        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertTrue(session.invalidated)
        XCTAssertEqual(harness.scheduler.liveCount, 0)
    }

    func testShutdownRevokesAndLeavesNoTimer() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair()

        harness.trust.shutdown()

        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertTrue(session.invalidated)
        XCTAssertEqual(harness.scheduler.liveCount, 0)
    }

    func testGrantCannotBeWidened() {
        let harness = TrustHarness(mode: .trusted)
        harness.trust.beginPairing()
        let session = FakeSession()
        XCTAssertTrue(harness.trust.admit(session))

        harness.trust.approve(fingerprint: session.fingerprint,
                              scopes: [.vpnStatus, .vpnConnect, .vpnDisconnect, .diagnosticsRun])
        XCTAssertNil(harness.trust.activeFingerprint)
        XCTAssertTrue(harness.trust.scopes.isEmpty)
    }

    // MARK: AppAutomation — one-shot (Ask)

    func testEachOperationNeedsItsOwnGrant() {
        let spies = granting(.vpnStatus)
        let dispatcher = askAutomation(spies)

        for operation in AppOperation.allCases where operation != .vpnStatus {
            XCTAssertEqual(reply(dispatcher, operation, spies).outcome,
                           .denied,
                           "\(operation.rawValue) must not borrow another operation's grant")
        }

        XCTAssertTrue(spies.confirmations.isEmpty)
        XCTAssertEqual(spies.reads, 0)
        XCTAssertEqual(spies.managerCalls, 0)
    }

    func testAllSevenDeclinedWithNoStateAccess() {
        for operation in AppOperation.allCases {
            let spies = Spies()
            spies.grants = Set(AppOperation.allCases)
            spies.approval = false
            let dispatcher = askAutomation(spies)

            let answer = reply(dispatcher, operation, spies)

            XCTAssertEqual(answer.outcome, .denied, operation.rawValue)
            assertNoState(answer)
            XCTAssertEqual(spies.confirmations, [operation], operation.rawValue)
            XCTAssertEqual(spies.reads, 0, operation.rawValue)
            XCTAssertEqual(spies.managerCalls, 0, operation.rawValue)
        }
    }

    func testGrantRevokedAfterTheModalIsDenied() {
        let spies = granting(.vpnConnect)
        spies.duringConfirmation = { spies.revoked.insert(.vpnConnect) }
        let dispatcher = askAutomation(spies)

        let answer = reply(dispatcher, .vpnConnect, spies)

        XCTAssertEqual(answer.outcome, .denied)
        assertNoState(answer)
        XCTAssertEqual(spies.reads, 0)
        XCTAssertEqual(spies.connects, 0)
    }

    func testCallerGoneAfterTheModalIsUnavailable() {
        let spies = granting(.vpnConnect)
        spies.duringConfirmation = { spies.socketLive = false }
        let dispatcher = askAutomation(spies)

        let answer = reply(dispatcher, .vpnConnect, spies)

        XCTAssertEqual(answer.outcome, .unavailable)
        assertNoState(answer)
        XCTAssertEqual(spies.reads, 0)
        XCTAssertEqual(spies.connects, 0)
    }

    func testStatusConfirmsThenReportsOnlyVpn() {
        let spies = granting(.vpnStatus)
        spies.vpn = .connected
        let dispatcher = askAutomation(spies)

        let answer = reply(dispatcher, .vpnStatus, spies)

        XCTAssertEqual(answer, AppReply(.status, vpn: .connected))
        XCTAssertNil(answer.remote)
        XCTAssertNil(answer.enabled)
        XCTAssertEqual(spies.confirmations, [.vpnStatus])
    }

    func testConnectIsAcceptedOnlyAfterTheManagerRan() {
        let spies = granting(.vpnConnect)
        spies.connectEffect = { spies.vpn = .connecting }
        let dispatcher = askAutomation(spies)

        let answer = reply(dispatcher, .vpnConnect, spies)

        XCTAssertEqual(answer.outcome, .accepted)
        assertNoState(answer)
        XCTAssertEqual(spies.connects, 1)
    }

    func testAskModeLeavingAndReturningDuringConfirmationIsDenied() {
        let trust = AgentTrust(
            clock: { ContinuousClock().now },
            config: { AgentTrustConfiguration() },
            scheduler: FakeScheduler()
        )
        trust.setMode(.ask)

        let spies = granting(.vpnConnect)
        spies.connectEffect = { spies.vpn = .connecting }
        spies.duringConfirmation = {
            trust.setMode(.trusted)
            trust.setMode(.ask)
        }
        let dispatcher = automation(spies, trust: trust)

        let answer = reply(dispatcher, .vpnConnect, spies)

        XCTAssertEqual(answer.outcome, .denied)
        XCTAssertEqual(spies.connects, 0)
        XCTAssertEqual(spies.reads, 0)
    }

    func testAskModeChangingDuringConfirmationIsDenied() {
        let trust = AgentTrust(
            clock: { ContinuousClock().now },
            config: { AgentTrustConfiguration() },
            scheduler: FakeScheduler()
        )
        trust.setMode(.ask)

        let spies = granting(.vpnConnect)
        spies.connectEffect = { spies.vpn = .connecting }
        spies.duringConfirmation = { trust.setMode(.trusted) }
        let dispatcher = automation(spies, trust: trust)

        let answer = reply(dispatcher, .vpnConnect, spies)

        XCTAssertEqual(answer.outcome, .denied)
        XCTAssertEqual(spies.connects, 0)
        XCTAssertEqual(spies.reads, 0)
    }

    func testConnectedConnectIsUnchangedButStillConfirmed() {
        let spies = granting(.vpnConnect)
        spies.vpn = .connected
        let dispatcher = askAutomation(spies)

        let answer = reply(dispatcher, .vpnConnect, spies)

        XCTAssertEqual(answer.outcome, .unchanged)
        assertNoState(answer)
        XCTAssertEqual(spies.confirmations, [.vpnConnect])
        XCTAssertEqual(spies.connects, 0)
    }

    func testConnectImmediateFailureIsFailed() {
        let spies = granting(.vpnConnect)
        spies.connectEffect = { spies.vpn = .error("rejected") }
        let dispatcher = askAutomation(spies)

        let answer = reply(dispatcher, .vpnConnect, spies)

        XCTAssertEqual(answer.outcome, .failed)
        assertNoState(answer)
        XCTAssertEqual(spies.connects, 1)
    }

    func testDiagnosticsConfirmsThenReportsBothStates() {
        let spies = granting(.diagnosticsRun)
        spies.vpn = .connected
        spies.phase = .ready
        spies.remoteOn = true
        let dispatcher = askAutomation(spies)

        let answer = reply(dispatcher, .diagnosticsRun, spies)

        XCTAssertEqual(answer, AppReply(.status, vpn: .connected, remote: .ready, enabled: true))
        XCTAssertEqual(spies.confirmations, [.diagnosticsRun])
        XCTAssertEqual(spies.managerCalls, 0)
    }

    // MARK: AppAutomation — trusted sessions

    func testPairedStatusSkipsTheAutomationConfirmation() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(scopes: [.vpnStatus])
        let spies = Spies()
        spies.vpn = .connected
        let dispatcher = automation(spies, trust: harness.trust)

        let answer = reply(dispatcher, .vpnStatus, session: session, spies)

        XCTAssertEqual(answer, AppReply(.status, vpn: .connected))
        XCTAssertTrue(spies.confirmations.isEmpty)
        XCTAssertEqual(spies.vpnReads, 1)
    }

    func testPairedConnectDispatchesWithoutConfirmation() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(scopes: [.vpnConnect])
        let spies = Spies()
        spies.connectEffect = { spies.vpn = .connecting }
        let dispatcher = automation(spies, trust: harness.trust)

        let answer = reply(dispatcher, .vpnConnect, session: session, spies)

        XCTAssertEqual(answer.outcome, .accepted)
        assertNoState(answer)
        XCTAssertEqual(spies.connects, 1)
        XCTAssertTrue(spies.confirmations.isEmpty)
    }

    func testPairedConnectedConnectIsUnchanged() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(scopes: [.vpnConnect])
        let spies = Spies()
        spies.vpn = .connected
        let dispatcher = automation(spies, trust: harness.trust)

        let answer = reply(dispatcher, .vpnConnect, session: session, spies)

        XCTAssertEqual(answer.outcome, .unchanged)
        assertNoState(answer)
        XCTAssertEqual(spies.connects, 0)
        XCTAssertTrue(spies.confirmations.isEmpty)
    }

    func testPairedOperationOutsideItsScopesIsDenied() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(scopes: [.vpnStatus])
        let spies = Spies()
        spies.vpn = .disconnected
        let dispatcher = automation(spies, trust: harness.trust)

        let answer = reply(dispatcher, .vpnConnect, session: session, spies)

        XCTAssertEqual(answer.outcome, .denied)
        assertNoState(answer)
        XCTAssertEqual(spies.connects, 0)
        XCTAssertTrue(spies.confirmations.isEmpty)
    }

    func testPairedSessionCanNeverAutomateRemoteOrDiagnostics() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair()
        let spies = Spies()
        let dispatcher = automation(spies, trust: harness.trust)

        for operation in [AppOperation.remoteEnable, .remoteDisable, .remoteStatus, .diagnosticsRun] {
            XCTAssertEqual(reply(dispatcher, operation, session: session, spies).outcome,
                           .denied,
                           operation.rawValue)
        }
        XCTAssertEqual(spies.managerCalls, 0)
        XCTAssertTrue(spies.remoteSwitches.isEmpty)
    }

    func testPairedRequestNeedsAReadyAppAndALiveSocket() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(scopes: [.vpnConnect])
        let spies = Spies()
        spies.connectEffect = { spies.vpn = .connecting }
        let dispatcher = automation(spies, trust: harness.trust)

        spies.ready = false
        XCTAssertEqual(reply(dispatcher, .vpnConnect, session: session, spies).outcome,
                       .unavailable)

        spies.ready = true
        spies.socketLive = false
        XCTAssertEqual(reply(dispatcher, .vpnConnect, session: session, spies).outcome,
                       .unavailable)

        XCTAssertEqual(spies.connects, 0)
        XCTAssertTrue(spies.confirmations.isEmpty)
    }

    func testPairedConfigurationChangeDeniesBeforeDispatch() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(scopes: [.vpnConnect])
        let spies = Spies()
        let dispatcher = automation(spies, trust: harness.trust)

        harness.box.config.userID = "config-v2"

        let answer = reply(dispatcher, .vpnConnect, session: session, spies)

        XCTAssertEqual(answer.outcome, .denied)
        XCTAssertEqual(spies.connects, 0)
        XCTAssertEqual(spies.vpnReads, 0)
        XCTAssertTrue(session.invalidated)
    }

    func testTrustedModeDeniesEveryOneShotWithNoAskFallback() {
        let harness = TrustHarness(mode: .trusted)
        let spies = Spies()
        spies.grants = Set(AppOperation.allCases)
        spies.approval = true
        let dispatcher = automation(spies, trust: harness.trust)

        for operation in AppOperation.allCases {
            XCTAssertEqual(reply(dispatcher, operation, spies).outcome,
                           .denied,
                           operation.rawValue)
        }

        XCTAssertTrue(spies.confirmations.isEmpty)
        XCTAssertEqual(spies.reads, 0)
        XCTAssertEqual(spies.managerCalls, 0)
    }

    func testDisabledModeDeniesOneShotAndPaired() {
        let harness = TrustHarness(mode: .disabled)
        let spies = Spies()
        spies.grants = Set(AppOperation.allCases)
        let dispatcher = automation(spies, trust: harness.trust)

        XCTAssertEqual(reply(dispatcher, .vpnStatus, spies).outcome, .denied)
        XCTAssertEqual(reply(dispatcher, .vpnStatus, session: FakeSession(), spies).outcome,
                       .denied)
        XCTAssertTrue(spies.confirmations.isEmpty)
        XCTAssertEqual(spies.reads, 0)
    }

    func testASessionInAskModeIsDenied() {
        let harness = TrustHarness(mode: .ask)
        let session = FakeSession()
        let spies = Spies()
        let dispatcher = automation(spies, trust: harness.trust)

        XCTAssertEqual(reply(dispatcher, .vpnStatus, session: session, spies).outcome,
                       .denied)
        XCTAssertEqual(spies.reads, 0)
    }

    // MARK: Behavioral regressions

    func testEndedSessionCannotReconnectWithTheSameFingerprintUntilANewPairing() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(scopes: [.vpnStatus])
        XCTAssertTrue(harness.trust.authorize(session, operation: .vpnStatus))

        // The live session ends without a client-side reconnect.
        harness.trust.sessionEnded(session)
        XCTAssertNil(harness.trust.activeFingerprint)

        let reconnect = FakeSession(fingerprint: session.fingerprint)
        XCTAssertFalse(harness.trust.authorize(reconnect, operation: .vpnStatus))
        XCTAssertFalse(harness.trust.admit(reconnect))

        let spies = Spies()
        let dispatcher = automation(spies, trust: harness.trust)
        XCTAssertEqual(reply(dispatcher, .vpnStatus, session: reconnect, spies).outcome,
                       .denied)
        XCTAssertEqual(spies.reads, 0)

        // Only an explicit new pairing admits this fingerprint again.
        harness.trust.beginPairing()
        XCTAssertTrue(harness.trust.admit(reconnect))
        harness.trust.approve(fingerprint: reconnect.fingerprint,
                              scopes: [.vpnStatus],
                              duration: .eightHours)
        XCTAssertTrue(harness.trust.authorize(reconnect, operation: .vpnStatus))
    }

    func testImmediateRevokeDeniesTheNextDispatchWithoutTimerOrCallback() {
        let harness = TrustHarness(mode: .trusted)
        let session = harness.pair(scopes: [.vpnStatus, .vpnConnect, .vpnDisconnect])
        let spies = Spies()
        let dispatcher = automation(spies, trust: harness.trust)

        XCTAssertEqual(reply(dispatcher, .vpnStatus, session: session, spies).outcome, .status)
        let readsBefore = spies.reads

        // No scheduler fire and no ended callback: the revoke alone must act.
        harness.trust.revoke()
        XCTAssertEqual(harness.trust.mode, .trusted)
        XCTAssertNil(harness.trust.activeFingerprint)

        for operation in [AppOperation.vpnStatus, .vpnDisconnect, .vpnConnect] {
            XCTAssertEqual(reply(dispatcher, operation, session: session, spies).outcome,
                           .denied,
                           operation.rawValue)
        }

        XCTAssertEqual(spies.reads, readsBefore)
        XCTAssertEqual(spies.connects, 0)
        XCTAssertEqual(spies.disconnects, 0)
        XCTAssertTrue(spies.confirmations.isEmpty)
    }

    func testRestartStartsWithNoTrustAndRejectsAnOldProofEvenInTrustedMode() {
        let before = TrustHarness(mode: .trusted)
        let session = before.pair(scopes: [.vpnStatus, .vpnConnect])
        XCTAssertTrue(before.trust.authorize(session, operation: .vpnStatus))

        // A fresh process: the default authority remembers nothing.
        let restarted = TrustHarness()
        XCTAssertEqual(restarted.trust.mode, .disabled)
        XCTAssertFalse(restarted.trust.pairingOpen)
        XCTAssertNil(restarted.trust.pendingFingerprint)
        XCTAssertNil(restarted.trust.activeFingerprint)
        XCTAssertTrue(restarted.trust.scopes.isEmpty)

        XCTAssertFalse(restarted.trust.authorize(session, operation: .vpnStatus))

        restarted.trust.setMode(.trusted)
        XCTAssertFalse(restarted.trust.authorize(session, operation: .vpnStatus))
        XCTAssertFalse(restarted.trust.admit(session))

        let spies = Spies()
        let dispatcher = automation(spies, trust: restarted.trust)
        XCTAssertEqual(reply(dispatcher, .vpnStatus, session: session, spies).outcome,
                       .denied)
        XCTAssertEqual(spies.reads, 0)
    }

    func testAnActiveGrantDoesNotAuthorizeOneShotOrForeignDispatch() {
        let harness = TrustHarness(mode: .trusted)
        let granted = harness.pair(scopes: [.vpnStatus, .vpnConnect])
        let spies = Spies()
        spies.grants = Set(AppOperation.allCases)
        spies.approval = true
        let dispatcher = automation(spies, trust: harness.trust)

        XCTAssertEqual(reply(dispatcher, .vpnStatus, session: granted, spies).outcome, .status)
        let readsBefore = spies.reads

        // A one-shot request is not covered by somebody else's grant.
        XCTAssertEqual(reply(dispatcher, .vpnStatus, spies).outcome, .denied)
        XCTAssertTrue(spies.confirmations.isEmpty)

        // A foreign session is denied at dispatch, mid-grant.
        XCTAssertEqual(reply(dispatcher, .vpnConnect, session: FakeSession(), spies).outcome,
                       .denied)

        XCTAssertEqual(spies.reads, readsBefore)
        XCTAssertEqual(spies.connects, 0)
        XCTAssertEqual(spies.managerCalls, 0)
        XCTAssertTrue(spies.confirmations.isEmpty)
    }

    // MARK: Mapping

    func testStateMappingAndControlSplitIsConservative() {
        XCTAssertEqual(AppAutomation.vpnState(.error("anything")), .failed)
        XCTAssertEqual(AppAutomation.vpnState(.connected), .connected)
        XCTAssertEqual(AppAutomation.vpnState(.disconnecting), .disconnecting)

        XCTAssertEqual(AppAutomation.remoteState(.off), .off)
        XCTAssertEqual(AppAutomation.remoteState(.starting), .starting)
        XCTAssertEqual(AppAutomation.remoteState(.syncing), .starting)
        XCTAssertEqual(AppAutomation.remoteState(.ready), .ready)
        XCTAssertEqual(AppAutomation.remoteState(.failed("anything")), .attention)

        XCTAssertTrue(AppOperation.vpnConnect.requiresControl)
        XCTAssertTrue(AppOperation.remoteDisable.requiresControl)
        XCTAssertFalse(AppOperation.vpnStatus.requiresControl)
        XCTAssertFalse(AppOperation.diagnosticsRun.requiresControl)
    }
}
