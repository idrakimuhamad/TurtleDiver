import XCTest
import Foundation
import Darwin
@testable import TurtleDiverSystem

// The guard is a separate process by design. These tests therefore compile the
// same `VPNConnect/System/RemoteRouterGuard.swift` into a scratch harness and
// drive it with harmless stand-in processes. Nothing here launches the app, a
// real LaunchAgent, `tailscaled`, or touches the live settings or network.

private enum GuardHarness {
    struct Built {
        let guardExecutable: URL
        let standinExecutable: URL
    }

    private static let build: Result<Built, Error> = Result { try buildOnce() }

    static func require() throws -> Built {
        try build.get()
    }

    private static func buildOnce() throws -> Built {
        let fileManager = FileManager.default
        let root = fileManager.temporaryDirectory
            .appendingPathComponent("TurtleDiverGuardHarness-\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let home = root.appendingPathComponent("home", isDirectory: true)
        let temporary = root.appendingPathComponent("tmp", isDirectory: true)
        try fileManager.createDirectory(at: home, withIntermediateDirectories: true)
        try fileManager.createDirectory(at: temporary, withIntermediateDirectories: true)

        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = home.path
        environment["CFFIXED_USER_HOME"] = home.path
        environment["TMPDIR"] = temporary.path

        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let guardSource = repository.appendingPathComponent("VPNConnect/System/RemoteRouterGuard.swift")

        let guardDirectory = root.appendingPathComponent("guard", isDirectory: true)
        try fileManager.createDirectory(at: guardDirectory, withIntermediateDirectories: true)
        let guardMain = guardDirectory.appendingPathComponent("main.swift")
        try """
        import Foundation
        let status = RemoteRouterGuard.runIfRequested(arguments: CommandLine.arguments) ?? 0
        exit(status)

        """.write(to: guardMain, atomically: true, encoding: .utf8)

        let standinDirectory = root.appendingPathComponent("standin", isDirectory: true)
        try fileManager.createDirectory(at: standinDirectory, withIntermediateDirectories: true)
        let standinMain = standinDirectory.appendingPathComponent("main.swift")
        try #"""
        import Foundation
        import Darwin

        let arguments = CommandLine.arguments
        guard arguments.count >= 2 else { exit(64) }

        switch arguments[1] {
        case "owner", "canary":
            while true { _ = sleep(60) }
        case "daemon":
            guard arguments.count >= 3 else { exit(64) }
            signal(SIGTERM, SIG_IGN)
            let ready = arguments[2]
            try? "\(getpid())".write(toFile: ready, atomically: true, encoding: .utf8)
            while true { _ = sleep(60) }
        case "daemon-exit":
            guard arguments.count >= 3 else { exit(64) }
            let ready = arguments[2]
            try? "\(getpid())".write(toFile: ready, atomically: true, encoding: .utf8)
            usleep(200_000)
            exit(7)
        case "daemon-kill-owner":
            guard arguments.count >= 4, let owner = Int32(arguments[3]) else { exit(64) }
            let ready = arguments[2]
            _ = kill(owner, SIGKILL)
            try? "\(getpid())".write(toFile: ready, atomically: true, encoding: .utf8)
            while true { _ = sleep(60) }
        default:
            exit(64)
        }

        """#.write(to: standinMain, atomically: true, encoding: .utf8)

        let guardExecutable = root.appendingPathComponent("guard-harness")
        try compile(
            sources: [guardSource.path, guardMain.path],
            output: guardExecutable,
            environment: environment
        )
        let standinExecutable = root.appendingPathComponent("standin-harness")
        try compile(
            sources: [standinMain.path],
            output: standinExecutable,
            environment: environment
        )
        return Built(guardExecutable: guardExecutable, standinExecutable: standinExecutable)
    }

    private static func compile(
        sources: [String],
        output: URL,
        environment: [String: String]
    ) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["swiftc", "-O", "-o", output.path] + sources
        process.environment = environment
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        do {
            try process.run()
        } catch {
            throw HarnessError.launch(error.localizedDescription)
        }
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        let text = String(data: data, encoding: .utf8) ?? ""
        guard process.terminationStatus == 0 else {
            throw HarnessError.compile(
                "swiftc failed with status \(process.terminationStatus):\n\(text)"
            )
        }
    }
}

private enum HarnessError: Error, LocalizedError {
    case launch(String)
    case compile(String)

    var errorDescription: String? {
        switch self {
        case .launch(let detail):
            return "could not run the Swift compiler: \(detail)"
        case .compile(let detail):
            return "could not build the guard harness: \(detail)"
        }
    }
}

private enum GuardTestError: Error, LocalizedError {
    case spawn(Int32)
    case invalidPID(String)

    var errorDescription: String? {
        switch self {
        case .spawn(let code):
            return "posix_spawn failed with error \(code)"
        case .invalidPID(let text):
            return "the daemon wrote an invalid PID: \(text)"
        }
    }
}

private struct GuardScratch {
    let root: URL

    init() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("TurtleDiverGuardTest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: root,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        self.root = root
    }

    var environment: [String: String] {
        var environment = ProcessInfo.processInfo.environment
        environment["HOME"] = root.path
        environment["CFFIXED_USER_HOME"] = root.path
        environment["TMPDIR"] = root.path
        return environment
    }

    func url(_ name: String) -> URL {
        root.appendingPathComponent(name)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

private final class Spawned {
    let pid: Int32
    private var reaped = false

    init(pid: Int32) {
        self.pid = pid
    }

    func wait(timeout: TimeInterval) -> Int32? {
        guard !reaped else { return nil }
        let deadline = Date().addingTimeInterval(timeout)
        var status: Int32 = 0
        repeat {
            let result = waitpid(pid, &status, WNOHANG)
            if result == pid {
                reaped = true
                return status
            }
            if result < 0 {
                if errno == EINTR { continue }
                reaped = true
                return nil
            }
            usleep(20_000)
        } while Date() < deadline
        return nil
    }

    func terminate() {
        guard !reaped else { return }
        _ = kill(pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) < 0 {
            if errno == EINTR { continue }
            break
        }
        reaped = true
    }
}

private func spawn(
    executable: URL,
    arguments: [String],
    environment: [String: String],
    log: URL,
    newProcessGroup: Bool
) throws -> Int32 {
    var fileActions: posix_spawn_file_actions_t?
    let actionsResult = posix_spawn_file_actions_init(&fileActions)
    guard actionsResult == 0 else {
        throw GuardTestError.spawn(actionsResult)
    }
    defer { posix_spawn_file_actions_destroy(&fileActions) }

    let descriptor = open(log.path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
    guard descriptor >= 0 else {
        throw GuardTestError.spawn(errno)
    }
    defer { close(descriptor) }
    let stdoutResult = posix_spawn_file_actions_adddup2(
        &fileActions, descriptor, STDOUT_FILENO
    )
    let stderrResult = posix_spawn_file_actions_adddup2(
        &fileActions, descriptor, STDERR_FILENO
    )
    let closeResult = posix_spawn_file_actions_addclose(&fileActions, descriptor)
    guard stdoutResult == 0, stderrResult == 0, closeResult == 0 else {
        throw GuardTestError.spawn(
            stdoutResult != 0 ? stdoutResult : (stderrResult != 0 ? stderrResult : closeResult)
        )
    }

    var attributes: posix_spawnattr_t?
    let attributesResult = posix_spawnattr_init(&attributes)
    guard attributesResult == 0 else {
        throw GuardTestError.spawn(attributesResult)
    }
    defer { posix_spawnattr_destroy(&attributes) }

    var flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT)
    if newProcessGroup {
        flags |= Int16(POSIX_SPAWN_SETPGROUP)
    }
    let flagsResult = posix_spawnattr_setflags(&attributes, flags)
    guard flagsResult == 0 else {
        throw GuardTestError.spawn(flagsResult)
    }
    if newProcessGroup {
        let groupResult = posix_spawnattr_setpgroup(&attributes, 0)
        guard groupResult == 0 else {
            throw GuardTestError.spawn(groupResult)
        }
    }

    var argv: [UnsafeMutablePointer<CChar>?] = ([executable.path] + arguments).map { strdup($0) }
    argv.append(nil)
    defer { for pointer in argv where pointer != nil { free(pointer) } }

    var envp: [UnsafeMutablePointer<CChar>?] = environment.map { strdup("\($0.key)=\($0.value)") }
    envp.append(nil)
    defer { for pointer in envp where pointer != nil { free(pointer) } }

    var pid: pid_t = 0
    let result = posix_spawn(&pid, executable.path, &fileActions, &attributes, &argv, &envp)
    guard result == 0 else {
        throw GuardTestError.spawn(result)
    }
    return pid
}

private func waitForIdentity(pid: Int32, timeout: TimeInterval) -> RemoteRouterGuard.Owner? {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if let identity = RemoteRouterGuard.Owner.identity(of: pid) {
            return identity
        }
        usleep(10_000)
    } while Date() < deadline
    return RemoteRouterGuard.Owner.identity(of: pid)
}

private func waitForFile(_ url: URL, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if FileManager.default.fileExists(atPath: url.path) { return true }
        usleep(20_000)
    } while Date() < deadline
    return FileManager.default.fileExists(atPath: url.path)
}

private func waitUntilGone(pid: Int32, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    repeat {
        if RemoteRouterGuard.Owner.identity(of: pid) == nil { return true }
        usleep(20_000)
    } while Date() < deadline
    return RemoteRouterGuard.Owner.identity(of: pid) == nil
}

private func readPID(from url: URL) throws -> Int32 {
    let text = try String(contentsOf: url, encoding: .utf8)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let pid = Int32(text), pid > 1 else {
        throw GuardTestError.invalidPID(text)
    }
    return pid
}

private func logText(_ url: URL) -> String {
    (try? String(contentsOf: url, encoding: .utf8)) ?? "<no log>"
}

// `sys/wait.h` defines WIFEXITED and friends as function-like macros, which
// Swift does not import. These decode the same wait status layout.
private func didExit(_ status: Int32) -> Bool {
    status & 0x7f == 0
}

private func exitStatus(_ status: Int32) -> Int32 {
    (status >> 8) & 0xff
}

private func didSignal(_ status: Int32) -> Bool {
    let signal = status & 0x7f
    return signal != 0 && signal != 0x7f
}

private func terminationSignal(_ status: Int32) -> Int32 {
    status & 0x7f
}

final class RemoteRouterGuardTests: XCTestCase {
    private func startStandin(
        _ harness: GuardHarness.Built,
        mode: String,
        scratch: GuardScratch,
        name: String
    ) throws -> Spawned {
        let pid = try spawn(
            executable: harness.standinExecutable,
            arguments: [mode],
            environment: scratch.environment,
            log: scratch.url("\(name).log"),
            newProcessGroup: true
        )
        return Spawned(pid: pid)
    }

    // MARK: - Pure contract

    func testOwnerCurrentMatchesThisProcess() throws {
        let owner = try RemoteRouterGuard.Owner.current()
        XCTAssertEqual(owner.pid, getpid())
        XCTAssertEqual(RemoteRouterGuard.Owner.identity(of: owner.pid), owner)
    }

    func testArgumentsCarryOwnerIdentityAndDaemonTail() throws {
        let owner = RemoteRouterGuard.Owner(
            pid: 4242,
            startSeconds: 1_700_000_000,
            startMicroseconds: 123_456
        )
        let daemon = URL(fileURLWithPath: "/opt/homebrew/bin/tailscaled")
        let daemonArguments = ["--tun=userspace-networking", "--socket=/tmp/x.sock", "--", "tail"]
        let tail = RemoteRouterGuard.arguments(
            owner: owner,
            daemon: daemon,
            daemonArguments: daemonArguments
        )

        XCTAssertEqual(tail, [
            RemoteRouterGuard.marker,
            "--owner-pid=4242",
            "--owner-start-sec=1700000000",
            "--owner-start-usec=123456",
            "--",
            daemon.path,
            "--tun=userspace-networking",
            "--socket=/tmp/x.sock",
            "--",
            "tail",
        ])

        let configuration = try XCTUnwrap(
            RemoteRouterGuard.configuration(
                from: ["/Applications/TurtleDiver.app/Contents/MacOS/VPNConnect"] + tail
            )
        )
        XCTAssertEqual(configuration.owner, owner)
        XCTAssertEqual(configuration.daemon.path, daemon.path)
        XCTAssertEqual(configuration.daemonArguments, daemonArguments)

        XCTAssertNil(RemoteRouterGuard.runIfRequested(arguments: ["/app"]))
        XCTAssertNil(RemoteRouterGuard.runIfRequested(arguments: ["/app", "--other"]))
    }

    func testConfigurationRejectsMalformedArguments() {
        let owner = RemoteRouterGuard.Owner(pid: 42, startSeconds: 100, startMicroseconds: 200)
        let daemon = URL(fileURLWithPath: "/usr/local/bin/tailscaled")
        let binary = "/Applications/TurtleDiver.app/Contents/MacOS/VPNConnect"
        let good = RemoteRouterGuard.arguments(owner: owner, daemon: daemon, daemonArguments: [])
        XCTAssertNoThrow(try RemoteRouterGuard.configuration(from: [binary] + good))
        XCTAssertNil(try RemoteRouterGuard.configuration(from: [binary, "--other"]))

        let cases: [[String]] = [
            [binary, RemoteRouterGuard.marker],
            [binary, RemoteRouterGuard.marker, "--owner-pid=42", "--", daemon.path],
            [
                binary, RemoteRouterGuard.marker, "--owner-pid=0",
                "--owner-start-sec=1", "--owner-start-usec=2", "--", daemon.path,
            ],
            [
                binary, RemoteRouterGuard.marker, "--owner-pid=abc",
                "--owner-start-sec=1", "--owner-start-usec=2", "--", daemon.path,
            ],
            [
                binary, RemoteRouterGuard.marker, "--owner-pid=42", "--owner-pid=43",
                "--owner-start-sec=1", "--owner-start-usec=2", "--", daemon.path,
            ],
            [
                binary, RemoteRouterGuard.marker, "--owner-pid=42",
                "--owner-start-sec=1", "--owner-start-usec=2", "--", "relative",
            ],
            [
                binary, RemoteRouterGuard.marker, "--owner-pid=42",
                "--owner-start-sec=1", "--owner-start-usec=2",
            ],
            [
                binary, RemoteRouterGuard.marker, "--owner-pid=42",
                "--owner-start-sec=1", "--owner-start-usec=1000000", "--", daemon.path,
            ],
            [binary, RemoteRouterGuard.marker, "--bogus", "--", daemon.path],
        ]
        for arguments in cases {
            XCTAssertThrowsError(
                try RemoteRouterGuard.configuration(from: arguments),
                "accepted \(arguments)"
            )
        }
    }

    func testProcessGroupLeaderPredicate() {
        XCTAssertTrue(RemoteRouterGuard.isProcessGroupLeader(pid: 42, group: 42))
        XCTAssertFalse(RemoteRouterGuard.isProcessGroupLeader(pid: 42, group: 43))
    }

    // MARK: - Real signals, stand-in processes

    func testGuardKillsItsOwnGroupWhenOwnerIsKilled() throws {
        let harness = try GuardHarness.require()
        let scratch = try GuardScratch()
        defer { scratch.remove() }

        let owner = try startStandin(harness, mode: "owner", scratch: scratch, name: "owner")
        defer { owner.terminate() }
        let canary = try startStandin(harness, mode: "canary", scratch: scratch, name: "canary")
        defer { canary.terminate() }

        let ownerIdentity = try XCTUnwrap(waitForIdentity(pid: owner.pid, timeout: 2))
        XCTAssertNotNil(waitForIdentity(pid: canary.pid, timeout: 2))

        let ready = scratch.url("daemon.ready")
        let guardLog = scratch.url("guard.log")
        let tail = RemoteRouterGuard.arguments(
            owner: ownerIdentity,
            daemon: harness.standinExecutable,
            daemonArguments: ["daemon", ready.path]
        )
        let guardProcess = Spawned(pid: try spawn(
            executable: harness.guardExecutable,
            arguments: tail,
            environment: scratch.environment,
            log: guardLog,
            newProcessGroup: true
        ))
        defer { guardProcess.terminate() }

        XCTAssertTrue(
            waitForFile(ready, timeout: 5),
            "the daemon never reported readiness; guard log:\n\(logText(guardLog))"
        )
        let daemonPid = try readPID(from: ready)
        XCTAssertEqual(
            getpgid(daemonPid),
            guardProcess.pid,
            "the daemon left the guard's process group"
        )
        XCTAssertNotNil(RemoteRouterGuard.Owner.identity(of: owner.pid))

        XCTAssertEqual(kill(owner.pid, SIGKILL), 0)
        let ownerStatus = try XCTUnwrap(owner.wait(timeout: 2))
        XCTAssertTrue(didSignal(ownerStatus))

        let status = try XCTUnwrap(
            guardProcess.wait(timeout: 5),
            "the guard did not exit; guard log:\n\(logText(guardLog))"
        )
        XCTAssertTrue(
            didSignal(status),
            "the guard exited \(status) instead of killing its group; log:\n\(logText(guardLog))"
        )
        XCTAssertEqual(terminationSignal(status), SIGKILL)
        XCTAssertTrue(
            waitUntilGone(pid: daemonPid, timeout: 5),
            "the daemon survived the owner's death"
        )
        XCTAssertNotNil(
            RemoteRouterGuard.Owner.identity(of: canary.pid),
            "the guard signalled a process outside its own group"
        )
    }

    func testGuardFailsClosedWhenOwnerBirthIdentityIsWrong() throws {
        let harness = try GuardHarness.require()
        let scratch = try GuardScratch()
        defer { scratch.remove() }

        let owner = try startStandin(harness, mode: "owner", scratch: scratch, name: "owner")
        defer { owner.terminate() }
        let canary = try startStandin(harness, mode: "canary", scratch: scratch, name: "canary")
        defer { canary.terminate() }

        let trueOwner = try XCTUnwrap(waitForIdentity(pid: owner.pid, timeout: 2))
        let wrongOwner = RemoteRouterGuard.Owner(
            pid: trueOwner.pid,
            startSeconds: trueOwner.startSeconds + 1,
            startMicroseconds: trueOwner.startMicroseconds
        )
        let ready = scratch.url("daemon.ready")
        let guardLog = scratch.url("guard.log")
        let tail = RemoteRouterGuard.arguments(
            owner: wrongOwner,
            daemon: harness.standinExecutable,
            daemonArguments: ["daemon", ready.path]
        )
        let guardProcess = Spawned(pid: try spawn(
            executable: harness.guardExecutable,
            arguments: tail,
            environment: scratch.environment,
            log: guardLog,
            newProcessGroup: true
        ))
        defer { guardProcess.terminate() }

        let status = try XCTUnwrap(
            guardProcess.wait(timeout: 5),
            "the guard did not reject a reused-looking owner; log:\n\(logText(guardLog))"
        )
        XCTAssertTrue(didExit(status))
        XCTAssertNotEqual(exitStatus(status), 0)
        XCTAssertFalse(
            FileManager.default.fileExists(atPath: ready.path),
            "the guard spawned the daemon despite the wrong owner identity"
        )
        XCTAssertNotNil(RemoteRouterGuard.Owner.identity(of: owner.pid))
        XCTAssertNotNil(RemoteRouterGuard.Owner.identity(of: canary.pid))
        XCTAssertTrue(
            logText(guardLog).contains("different process"),
            "guard log did not explain the mismatch:\n\(logText(guardLog))"
        )
    }

    func testGuardFailsClosedWhenOwnerIsAlreadyGone() throws {
        let harness = try GuardHarness.require()
        let scratch = try GuardScratch()
        defer { scratch.remove() }

        let owner = try startStandin(harness, mode: "owner", scratch: scratch, name: "owner")
        defer { owner.terminate() }
        let canary = try startStandin(harness, mode: "canary", scratch: scratch, name: "canary")
        defer { canary.terminate() }

        let ownerIdentity = try XCTUnwrap(waitForIdentity(pid: owner.pid, timeout: 2))
        XCTAssertEqual(kill(owner.pid, SIGKILL), 0)
        XCTAssertNotNil(owner.wait(timeout: 2))

        let ready = scratch.url("daemon.ready")
        let guardLog = scratch.url("guard.log")
        let tail = RemoteRouterGuard.arguments(
            owner: ownerIdentity,
            daemon: harness.standinExecutable,
            daemonArguments: ["daemon", ready.path]
        )
        let guardProcess = Spawned(pid: try spawn(
            executable: harness.guardExecutable,
            arguments: tail,
            environment: scratch.environment,
            log: guardLog,
            newProcessGroup: true
        ))
        defer { guardProcess.terminate() }

        let status = try XCTUnwrap(
            guardProcess.wait(timeout: 5),
            "the guard did not reject a dead owner; log:\n\(logText(guardLog))"
        )
        XCTAssertTrue(didExit(status))
        XCTAssertNotEqual(exitStatus(status), 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: ready.path))
        XCTAssertNotNil(RemoteRouterGuard.Owner.identity(of: canary.pid))
        XCTAssertTrue(
            logText(guardLog).contains("gone"),
            "guard log did not report the dead owner:\n\(logText(guardLog))"
        )
    }

    func testGuardExitsWithTheDaemonStatus() throws {
        let harness = try GuardHarness.require()
        let scratch = try GuardScratch()
        defer { scratch.remove() }

        let owner = try startStandin(harness, mode: "owner", scratch: scratch, name: "owner")
        defer { owner.terminate() }
        let canary = try startStandin(harness, mode: "canary", scratch: scratch, name: "canary")
        defer { canary.terminate() }

        let ownerIdentity = try XCTUnwrap(waitForIdentity(pid: owner.pid, timeout: 2))
        let ready = scratch.url("daemon.ready")
        let guardLog = scratch.url("guard.log")
        let tail = RemoteRouterGuard.arguments(
            owner: ownerIdentity,
            daemon: harness.standinExecutable,
            daemonArguments: ["daemon-exit", ready.path]
        )
        let guardProcess = Spawned(pid: try spawn(
            executable: harness.guardExecutable,
            arguments: tail,
            environment: scratch.environment,
            log: guardLog,
            newProcessGroup: true
        ))
        defer { guardProcess.terminate() }

        XCTAssertTrue(
            waitForFile(ready, timeout: 5),
            "the daemon never reported readiness; guard log:\n\(logText(guardLog))"
        )
        let status = try XCTUnwrap(
            guardProcess.wait(timeout: 5),
            "the guard did not exit with the daemon; log:\n\(logText(guardLog))"
        )
        XCTAssertTrue(didExit(status), "guard log:\n\(logText(guardLog))")
        XCTAssertEqual(exitStatus(status), 7)
        XCTAssertNotNil(
            RemoteRouterGuard.Owner.identity(of: owner.pid),
            "the guard killed the owner's group when only the daemon exited"
        )
        XCTAssertNotNil(RemoteRouterGuard.Owner.identity(of: canary.pid))
    }

    func testGuardTerminatesItsGroupOnCancellation() throws {
        let harness = try GuardHarness.require()
        let scratch = try GuardScratch()
        defer { scratch.remove() }

        let owner = try startStandin(harness, mode: "owner", scratch: scratch, name: "owner")
        defer { owner.terminate() }
        let canary = try startStandin(harness, mode: "canary", scratch: scratch, name: "canary")
        defer { canary.terminate() }

        let ownerIdentity = try XCTUnwrap(waitForIdentity(pid: owner.pid, timeout: 2))
        let ready = scratch.url("daemon.ready")
        let guardLog = scratch.url("guard.log")
        let tail = RemoteRouterGuard.arguments(
            owner: ownerIdentity,
            daemon: harness.standinExecutable,
            daemonArguments: ["daemon", ready.path]
        )
        let guardProcess = Spawned(pid: try spawn(
            executable: harness.guardExecutable,
            arguments: tail,
            environment: scratch.environment,
            log: guardLog,
            newProcessGroup: true
        ))
        defer { guardProcess.terminate() }

        XCTAssertTrue(
            waitForFile(ready, timeout: 5),
            "the daemon never reported readiness; guard log:\n\(logText(guardLog))"
        )
        let daemonPid = try readPID(from: ready)
        XCTAssertEqual(kill(guardProcess.pid, SIGTERM), 0)

        let status = try XCTUnwrap(
            guardProcess.wait(timeout: 5),
            "the guard did not react to SIGTERM; log:\n\(logText(guardLog))"
        )
        XCTAssertTrue(didSignal(status), "guard log:\n\(logText(guardLog))")
        XCTAssertEqual(terminationSignal(status), SIGKILL)
        XCTAssertTrue(waitUntilGone(pid: daemonPid, timeout: 5))
        XCTAssertNotNil(RemoteRouterGuard.Owner.identity(of: owner.pid))
        XCTAssertNotNil(RemoteRouterGuard.Owner.identity(of: canary.pid))
    }

    func testGuardHandlesOwnerDeathDuringStartup() throws {
        let harness = try GuardHarness.require()
        let scratch = try GuardScratch()
        defer { scratch.remove() }

        let owner = try startStandin(harness, mode: "owner", scratch: scratch, name: "owner")
        defer { owner.terminate() }
        let canary = try startStandin(harness, mode: "canary", scratch: scratch, name: "canary")
        defer { canary.terminate() }

        let ownerIdentity = try XCTUnwrap(waitForIdentity(pid: owner.pid, timeout: 2))
        let ready = scratch.url("daemon.ready")
        let guardLog = scratch.url("guard.log")
        let tail = RemoteRouterGuard.arguments(
            owner: ownerIdentity,
            daemon: harness.standinExecutable,
            daemonArguments: ["daemon-kill-owner", ready.path, String(owner.pid)]
        )
        let guardProcess = Spawned(pid: try spawn(
            executable: harness.guardExecutable,
            arguments: tail,
            environment: scratch.environment,
            log: guardLog,
            newProcessGroup: true
        ))
        defer { guardProcess.terminate() }

        let status = try XCTUnwrap(
            guardProcess.wait(timeout: 5),
            "the guard did not fail closed when the owner died during startup; log:\n\(logText(guardLog))"
        )
        XCTAssertTrue(
            didSignal(status),
            "the guard exited \(status) instead of tearing down its group; log:\n\(logText(guardLog))"
        )
        XCTAssertEqual(terminationSignal(status), SIGKILL)

        let ownerStatus = try XCTUnwrap(owner.wait(timeout: 2))
        XCTAssertTrue(didSignal(ownerStatus))
        XCTAssertNotNil(RemoteRouterGuard.Owner.identity(of: canary.pid))

        if FileManager.default.fileExists(atPath: ready.path),
           let daemonPid = try? readPID(from: ready) {
            XCTAssertTrue(
                waitUntilGone(pid: daemonPid, timeout: 5),
                "the daemon survived the startup race"
            )
        }
    }
}
