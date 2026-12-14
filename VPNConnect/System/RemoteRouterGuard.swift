import Foundation

#if canImport(Darwin)
import Darwin
#endif

/// The native half of the managed remote-router lifecycle.
///
/// The app never owns `tailscaled` directly. It bootstraps a **one-shot**
/// LaunchAgent whose `ProgramArguments` are the app binary plus the argument
/// vector built by ``arguments(owner:daemon:daemonArguments:)``; the app binary
/// enters guard mode at the very top of `main.swift`, before `NSApplication`
/// exists.
///
/// The job must be bootstrapped with `AbandonProcessGroup` left false and
/// without `KeepAlive`: the guard is the supervisor, and launchd is the backstop
/// that reaps whatever is left in the job's process group if the guard itself
/// disappears. This code cannot prove that the job was configured that way; it
/// proves the part it can, that it is the leader of its own process group, and
/// refuses to spawn or signal anything otherwise.
///
/// In guard mode the process:
///
/// 1. refuses to run unless `getpid() == getpgrp()`;
/// 2. verifies the owner app's PID **and** Darwin birth identity (start seconds
///    and microseconds from `PROC_PIDTBSDINFO`), so a reused PID is not the
///    owner;
/// 3. attaches `EVFILT_PROC`/`NOTE_EXIT` to the owner and verifies that
///    identity again, so an exit in the check-to-spawn window is already
///    queued; no daemon is started unless the watch is armed;
/// 4. spawns the foreground daemon with `posix_spawn`, inheriting this process
///    group and no unrelated descriptors;
/// 5. waits for the owner to exit, the child to exit, or a termination signal.
///
/// On owner exit or cancellation it sends `SIGKILL` to its own process group.
/// It never stores a PID or a job label for later use, and it never signals a
/// PID outside the group it created. A process-group leader cannot leave its
/// group, so `kill(0, …)` after the leader check names exactly the guard and
/// the daemon it spawned. The daemon must be a foreground process: this code
/// does not use `POSIX_SPAWN_SETPGROUP` or `setsid`, but no supervisor can stop
/// the child from doing that to itself.
///
/// All state is in memory for the life of one guard process: the verified owner
/// identity, the daemon's PID, and a kqueue descriptor.
public enum RemoteRouterGuard {
    /// The first argument after the executable that selects guard mode.
    public static let marker = "--remote-router-guard"

    private static let ownerPIDOption = "--owner-pid="
    private static let ownerStartSecondsOption = "--owner-start-sec="
    private static let ownerStartMicrosecondsOption = "--owner-start-usec="
    private static let daemonSeparator = "--"

    /// The daemon's environment is deliberately tiny, matching the LaunchAgent
    /// that runs it directly today: `PATH` is the only variable it needs, and
    /// nothing from the app's environment should travel into a second process.
    private static let daemonEnvironment = ["PATH=/usr/bin:/bin:/usr/sbin:/sbin"]

    // MARK: - The owner token

    /// The identity of the app process the guard is watching.
    ///
    /// A PID alone is not an identity: Darwin reuses PIDs, and a signal sent to
    /// a reused PID is a signal sent to a stranger. The pair of start seconds
    /// and microseconds from `proc_pidinfo(PROC_PIDTBSDINFO)` is the process's
    /// birth time at microsecond resolution, and it is carried in argv so the
    /// guard can verify the owner both before and after arming its watch.
    public struct Owner: Equatable, Sendable {
        public let pid: Int32
        public let startSeconds: UInt64
        public let startMicroseconds: UInt64

        public init(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) {
            self.pid = pid
            self.startSeconds = startSeconds
            self.startMicroseconds = startMicroseconds
        }

        /// The identity of this process. Called by the app before it bootstraps
        /// the guard.
        public static func current() throws -> Owner {
            let pid = getpid()
            guard let owner = identity(of: pid) else {
                throw RemoteRouterGuardError.ownerUnavailable(pid: pid)
            }
            return owner
        }

        /// The identity of any live process, or nil when it is gone or a zombie.
        /// Internal so the guard's own checks and its tests use one reading of
        /// the birth fields.
        static func identity(of pid: Int32) -> Owner? {
            guard pid > 1, let info = RemoteRouterGuard.processInfo(pid: pid) else {
                return nil
            }
            return Owner(
                pid: pid,
                startSeconds: info.pbi_start_tvsec,
                startMicroseconds: info.pbi_start_tvusec
            )
        }
    }

    // MARK: - Arguments

    /// The argv tail a one-shot LaunchAgent runs after the app binary.
    ///
    /// Everything before the `--` belongs to the guard; everything after it is
    /// the daemon's own argv, beginning with its executable. The daemon's
    /// arguments can therefore contain `--`, `=`, or anything else without
    /// changing how the guard is parsed.
    public static func arguments(
        owner: Owner,
        daemon: URL,
        daemonArguments: [String]
    ) -> [String] {
        [
            marker,
            ownerPIDOption + String(owner.pid),
            ownerStartSecondsOption + String(owner.startSeconds),
            ownerStartMicrosecondsOption + String(owner.startMicroseconds),
            daemonSeparator,
            daemon.path,
        ] + daemonArguments
    }

    struct Configuration: Equatable {
        let owner: Owner
        let daemon: URL
        let daemonArguments: [String]
    }

    /// Nil when the first argument does not select guard mode. A marker that is
    /// present but malformed throws; the caller must not fall through to the app.
    static func configuration(from arguments: [String]) throws -> Configuration? {
        guard arguments.count > 1, arguments[1] == marker else { return nil }
        let tail = Array(arguments.dropFirst(2))

        var index = 0
        var pid: Int32?
        var seconds: UInt64?
        var microseconds: UInt64?
        while index < tail.count, tail[index] != daemonSeparator {
            let argument = tail[index]
            if let value = optionValue(argument, prefix: ownerPIDOption) {
                guard pid == nil, let parsed = parseInt32(value), parsed > 1 else {
                    throw RemoteRouterGuardError.invalidArguments("owner pid")
                }
                pid = parsed
            } else if let value = optionValue(argument, prefix: ownerStartSecondsOption) {
                guard seconds == nil, let parsed = parseUInt64(value) else {
                    throw RemoteRouterGuardError.invalidArguments("owner start seconds")
                }
                seconds = parsed
            } else if let value = optionValue(argument, prefix: ownerStartMicrosecondsOption) {
                guard microseconds == nil,
                      let parsed = parseUInt64(value),
                      parsed < 1_000_000 else {
                    throw RemoteRouterGuardError.invalidArguments("owner start microseconds")
                }
                microseconds = parsed
            } else {
                throw RemoteRouterGuardError.invalidArguments("unexpected guard argument \(argument)")
            }
            index += 1
        }

        guard index < tail.count, tail[index] == daemonSeparator else {
            throw RemoteRouterGuardError.invalidArguments("missing daemon separator")
        }
        index += 1
        guard index < tail.count else {
            throw RemoteRouterGuardError.invalidArguments("missing daemon path")
        }
        let daemonPath = tail[index]
        index += 1
        guard daemonPath.hasPrefix("/"), !daemonPath.contains("\0") else {
            throw RemoteRouterGuardError.invalidArguments("daemon path must be absolute")
        }
        guard let pid, let seconds, let microseconds else {
            throw RemoteRouterGuardError.invalidArguments("missing owner identity")
        }

        return Configuration(
            owner: Owner(pid: pid, startSeconds: seconds, startMicroseconds: microseconds),
            daemon: URL(fileURLWithPath: daemonPath),
            daemonArguments: Array(tail[index...])
        )
    }

    // MARK: - Entry point

    /// Returns nil when this is an ordinary app launch, or the exit status when
    /// this process was started as a guard. Guard mode never returns to
    /// `NSApplication`.
    ///
    /// This is called from the first statement of `main.swift`, before the
    /// application object or delegate exists.
    public static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Int32? {
        guard arguments.count > 1, arguments[1] == marker else { return nil }
        do {
            guard let configuration = try configuration(from: arguments) else {
                throw RemoteRouterGuardError.invalidArguments("missing configuration")
            }
            return try supervise(configuration)
        } catch let error as RemoteRouterGuardError {
            write(error.localizedDescription)
            return error.exitCode
        } catch {
            write("unexpected failure: \(error.localizedDescription)")
            return 70
        }
    }

    // MARK: - Supervision

    private static func supervise(_ configuration: Configuration) throws -> Int32 {
        let pid = getpid()
        let group = getpgrp()
        guard pid == group else {
            // Nothing has been spawned and nothing may be signalled: a process
            // that is not its group's leader cannot use kill(0, …) safely.
            throw RemoteRouterGuardError.notProcessGroupLeader(pid: pid, group: group)
        }

        try requireLiveOwner(configuration.owner)

        // Installed before arming or spawning; the child resets these
        // dispositions in posix_spawn's attribute set, so a signal sent to the
        // daemon cannot run the guard's handler in the daemon.
        installTerminationHandlers()

        // Arm the owner's exit watch before any daemon exists. A registration
        // failure therefore leaves nothing to clean up: no daemon is started
        // without a working owner watch.
        let queue = try armOwner(configuration.owner)
        defer { close(queue) }

        // The owner can exit between the first check and the spawn below. This
        // second check catches anything that happened before arming; an exit
        // after it is already queued in the kqueue, and the loop kills the group
        // as soon as it sees the event.
        try requireLiveOwner(configuration.owner)

        let child = try spawn(configuration)

        do {
            try addExitWatch(queue: queue, pid: child)
        } catch let error as RemoteRouterGuardError {
            // A daemon that exits in the spawn-to-watch window is not a setup
            // failure: reap it and report its status. ESRCH is the only way the
            // kernel says it is already gone.
            if case .watchFailed(let code) = error, code == ESRCH {
                return try reap(child)
            }
            terminateOwnGroup()
        } catch {
            terminateOwnGroup()
        }

        do {
            return try waitForExit(queue: queue, owner: configuration.owner, child: child)
        } catch {
            terminateOwnGroup()
        }
    }

    /// Before any spawn and after arming the owner's exit watch. `identity(of:)`
    /// rejects a zombie, so an owner that exited but has not been reaped yet is
    /// still "gone".
    private static func requireLiveOwner(_ owner: Owner) throws {
        guard let current = Owner.identity(of: owner.pid) else {
            throw RemoteRouterGuardError.ownerUnavailable(pid: owner.pid)
        }
        guard current == owner else {
            throw RemoteRouterGuardError.ownerIdentityMismatch(pid: owner.pid)
        }
    }

    // MARK: - Spawning the daemon

    private static func spawn(_ configuration: Configuration) throws -> Int32 {
        let daemonPath = configuration.daemon.path
        guard daemonPath.hasPrefix("/") else {
            throw RemoteRouterGuardError.invalidArguments("daemon path must be absolute")
        }

        var fileActions: posix_spawn_file_actions_t?
        let actionsResult = posix_spawn_file_actions_init(&fileActions)
        guard actionsResult == 0 else {
            throw RemoteRouterGuardError.spawnFailed(actionsResult)
        }
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        // `POSIX_SPAWN_CLOEXEC_DEFAULT` closes every descriptor not named here;
        // the three standard descriptors are the daemon's only inheritance.
        let devNull = strdup("/dev/null")
        defer { free(devNull) }
        guard let devNull else {
            throw RemoteRouterGuardError.spawnFailed(ENOMEM)
        }
        let stdinResult = posix_spawn_file_actions_addopen(
            &fileActions, STDIN_FILENO, devNull, O_RDONLY, 0
        )
        let stdoutResult = posix_spawn_file_actions_addopen(
            &fileActions, STDOUT_FILENO, devNull, O_WRONLY, 0
        )
        let stderrResult = posix_spawn_file_actions_addopen(
            &fileActions, STDERR_FILENO, devNull, O_WRONLY, 0
        )
        guard stdinResult == 0, stdoutResult == 0, stderrResult == 0 else {
            throw RemoteRouterGuardError.spawnFailed(
                stdinResult != 0 ? stdinResult : (stdoutResult != 0 ? stdoutResult : stderrResult)
            )
        }

        var attributes: posix_spawnattr_t?
        let attributesResult = posix_spawnattr_init(&attributes)
        guard attributesResult == 0 else {
            throw RemoteRouterGuardError.spawnFailed(attributesResult)
        }
        defer { posix_spawnattr_destroy(&attributes) }

        // No POSIX_SPAWN_SETPGROUP and no setsid: the child stays in this
        // process group, which is what makes the guard's group kill reach it.
        // The signal defaults undo the handlers installed above.
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF)
        let flagsResult = posix_spawnattr_setflags(&attributes, flags)
        guard flagsResult == 0 else {
            throw RemoteRouterGuardError.spawnFailed(flagsResult)
        }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for signalNumber in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] {
            sigaddset(&defaults, signalNumber)
        }
        let defaultsResult = posix_spawnattr_setsigdefault(&attributes, &defaults)
        guard defaultsResult == 0 else {
            throw RemoteRouterGuardError.spawnFailed(defaultsResult)
        }

        var argv = try cStringArray([daemonPath] + configuration.daemonArguments)
        defer { for pointer in argv where pointer != nil { free(pointer) } }

        var environment = try cStringArray(daemonEnvironment)
        defer { for pointer in environment where pointer != nil { free(pointer) } }

        var child: pid_t = 0
        let result = posix_spawn(
            &child,
            daemonPath,
            &fileActions,
            &attributes,
            &argv,
            &environment
        )
        guard result == 0 else {
            throw RemoteRouterGuardError.spawnFailed(result)
        }
        guard child > 1 else {
            throw RemoteRouterGuardError.spawnFailed(EINVAL)
        }
        return child
    }

    // MARK: - Watching

    /// Copies every string before `posix_spawn`. A nil anywhere but the
    /// terminator would silently truncate argv at that entry — dropping, for
    /// example, the daemon's `--config` — so an allocation failure is a setup
    /// failure, not a shorter command.
    private static func cStringArray(_ values: [String]) throws -> [UnsafeMutablePointer<CChar>?] {
        var result: [UnsafeMutablePointer<CChar>?] = []
        result.reserveCapacity(values.count + 1)
        for value in values {
            guard let copy = strdup(value) else {
                for pointer in result { free(pointer) }
                throw RemoteRouterGuardError.spawnFailed(ENOMEM)
            }
            result.append(copy)
        }
        result.append(nil)
        return result
    }

    private static func armOwner(_ owner: Owner) throws -> Int32 {
        let queue = kqueue()
        guard queue >= 0 else {
            throw RemoteRouterGuardError.watchFailed(errno)
        }
        do {
            try addExitWatch(queue: queue, pid: owner.pid)
        } catch {
            close(queue)
            throw error
        }
        return queue
    }

    private static func addExitWatch(queue: Int32, pid: Int32) throws {
        var change = kevent(
            ident: UInt(pid),
            filter: Int16(EVFILT_PROC),
            flags: UInt16(EV_ADD | EV_ENABLE),
            fflags: UInt32(NOTE_EXIT),
            data: 0,
            udata: nil
        )
        let result = kevent(queue, &change, 1, nil, 0, nil)
        guard result == 0 else {
            throw RemoteRouterGuardError.watchFailed(errno)
        }
    }

    private static func waitForExit(queue: Int32, owner: Owner, child: Int32) throws -> Int32 {
        var event = kevent()
        while true {
            let count = kevent(queue, nil, 0, &event, 1, nil)
            if count < 0 {
                if errno == EINTR { continue }
                terminateOwnGroup()
            }
            guard count > 0 else { continue }
            guard event.filter == Int16(EVFILT_PROC) else { continue }
            if (event.flags & UInt16(EV_ERROR)) != 0 {
                terminateOwnGroup()
            }
            guard (event.fflags & UInt32(NOTE_EXIT)) != 0 else { continue }

            if event.ident == UInt(owner.pid) {
                // The app is gone: no daemon may outlive it.
                terminateOwnGroup()
            }
            if event.ident == UInt(child) {
                return try reap(child)
            }
            terminateOwnGroup()
        }
    }

    private static func reap(_ child: Int32) throws -> Int32 {
        var status: Int32 = 0
        while true {
            let result = waitpid(child, &status, 0)
            if result == child {
                let signal = status & 0x7f
                if signal == 0 { return (status >> 8) & 0xff }
                if signal != 0x7f { return 128 + signal }
                throw RemoteRouterGuardError.childStatusUnavailable(ECHILD)
            }
            if result < 0, errno == EINTR { continue }
            throw RemoteRouterGuardError.childStatusUnavailable(errno)
        }
    }

    // MARK: - Termination

    private static func installTerminationHandlers() {
        for signalNumber in [SIGTERM, SIGINT, SIGHUP, SIGQUIT] {
            _ = signal(signalNumber, terminationHandler)
        }
    }

    /// Async-signal-safe: kill and _exit only. The leader check happened before
    /// this handler was installed, and a group leader cannot change groups.
    private static let terminationHandler: @convention(c) (Int32) -> Void = { _ in
        _ = kill(0, SIGKILL)
        _exit(70)
    }

    private static func terminateOwnGroup() -> Never {
        // kill(0, …) addresses this process's group. After the leader check this
        // is the guard and the daemon it spawned, never the app's group.
        _ = kill(0, SIGKILL)
        _exit(70)
    }

    // MARK: - Reading a process identity

    private static func processInfo(pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        let read = proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size)
        guard read == size else { return nil }
        guard info.pbi_pid == UInt32(bitPattern: pid) else { return nil }
        // A zombie still answers proc_pidinfo with its original birth time, but
        // it has already exited. It must not be mistaken for a live owner.
        guard info.pbi_status != UInt32(SZOMB) else { return nil }
        return info
    }

    // MARK: - Argument helpers

    static func isProcessGroupLeader(pid: Int32 = getpid(), group: Int32 = getpgrp()) -> Bool {
        pid == group
    }

    private static func optionValue(_ argument: String, prefix: String) -> String? {
        guard argument.hasPrefix(prefix) else { return nil }
        return String(argument.dropFirst(prefix.count))
    }

    private static func parseInt32(_ text: String) -> Int32? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return Int32(text)
    }

    private static func parseUInt64(_ text: String) -> UInt64? {
        guard !text.isEmpty, text.allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        return UInt64(text)
    }

    private static func write(_ message: String) {
        let bytes = Array("turtlediver guard: \(message)\n".utf8)
        bytes.withUnsafeBytes { buffer in
            guard let base = buffer.baseAddress else { return }
            _ = Darwin.write(STDERR_FILENO, base, bytes.count)
        }
    }
}

/// Everything guard mode can refuse to do. The messages are for the guard's
/// stderr; they name a PID or a path and never any daemon output.
public enum RemoteRouterGuardError: Error, Equatable, LocalizedError, Sendable {
    case invalidArguments(String)
    case notProcessGroupLeader(pid: Int32, group: Int32)
    case ownerUnavailable(pid: Int32)
    case ownerIdentityMismatch(pid: Int32)
    case spawnFailed(Int32)
    case watchFailed(Int32)
    case childStatusUnavailable(Int32)

    public var errorDescription: String? {
        switch self {
        case .invalidArguments(let detail):
            return "invalid guard arguments: \(detail)"
        case .notProcessGroupLeader(let pid, let group):
            return "guard pid \(pid) is not its process-group leader (pgid \(group)); refusing to spawn or signal"
        case .ownerUnavailable(let pid):
            return "owner process \(pid) is gone"
        case .ownerIdentityMismatch(let pid):
            return "owner process \(pid) is a different process now"
        case .spawnFailed(let code):
            return "could not start the router daemon (error \(code))"
        case .watchFailed(let code):
            return "could not watch the owner process (error \(code))"
        case .childStatusUnavailable(let code):
            return "could not read the router daemon's exit status (error \(code))"
        }
    }

    var exitCode: Int32 {
        if case .invalidArguments = self { return 64 }
        return 70
    }
}
