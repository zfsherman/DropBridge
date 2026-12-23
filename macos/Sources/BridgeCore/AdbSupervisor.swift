import Darwin
import Foundation

/// The app owns the only write end of a lifetime pipe. An independent copy of
/// the executable owns the foreground server, even if the app is killed.
public final class AdbSupervisor {
    typealias Launch = @Sendable (URL, UInt16, Pipe, Pipe, DispatchSemaphore) throws -> Void
    private static let flag = "--dropbridge-adb-supervisor"
    private static let terminationSignals = [SIGTERM, SIGINT, SIGHUP]
    private static let ready = Array("OK\n".utf8)
    private let lifetime = Pipe()
    private let status = Pipe()
    private let exited = DispatchSemaphore(value: 0)
    var statusFD: Int32 { status.fileHandleForReading.fileDescriptor }

    /// Call before initializing AppKit. Invalid supervisor invocations must never
    /// fall through to the normal app entry point.
    public static func runIfNeeded() -> Bool {
        let args = CommandLine.arguments
        guard args.dropFirst().first == flag else { return false }
        guard args.count == 4, args[2].hasPrefix("/"), let port = UInt16(args[3]),
              isPipe(STDIN_FILENO), isPipe(STDOUT_FILENO) else { return true }
        // If the whole app receives a termination signal, the monitor must
        // still unwind and reap its child. Never change signal handling in the UI.
        _ = setsid()
        for sig in terminationSignals { signal(sig, SIG_IGN) }
        try? supervise(executable: URL(fileURLWithPath: args[2]), port: port,
                       control: STDIN_FILENO, status: STDOUT_FILENO, watchSignals: true)
        return true
    }

    private static func isPipe(_ fd: Int32) -> Bool {
        var info = stat()
        return fstat(fd, &info) == 0 && info.st_mode & S_IFMT == S_IFIFO
    }

    static func launch(_ adb: URL, _ port: UInt16, _ lifetime: Pipe, _ status: Pipe,
                       _ exited: DispatchSemaphore) throws {
        guard let binary = Bundle.main.executableURL else { throw Problem.incompatible }
        let process = Process()
        process.executableURL = binary
        process.environment = AdbProcess.environment
        process.arguments = [flag, adb.path, String(port)]
        process.standardInput = lifetime
        process.standardOutput = status
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }
        try process.run()
    }

    init(executable: URL, port: UInt16, wake: Int32, until deadline: ContinuousClock.Instant,
         launch: Launch) throws {
        guard port > 1024, port != 5037,
              fcntl(lifetime.fileHandleForWriting.fileDescriptor, F_SETFD, FD_CLOEXEC) == 0
        else { throw Problem.network }
        try Self.checkOpen(wake)
        try launch(executable, port, lifetime, status, exited)
        do {
            try Self.awaitReady(from: statusFD, interruptedBy: wake, until: deadline)
        } catch {
            stop()
            throw error
        }
    }

    func stop() {
        try? lifetime.fileHandleForWriting.close()
        // Never signal the monitor: it may still be reaping its own child.
        _ = exited.wait(timeout: .now() + .milliseconds(1500))
    }

    private static func checkOpen(_ fd: Int32) throws {
        var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&item, 1, 0) == 0 else { throw CancellationError() }
    }

    private static func awaitReady(from fd: Int32, interruptedBy cancel: Int32,
                                   until deadline: ContinuousClock.Instant) throws {
        var fds = [pollfd(fd: fd, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: cancel, events: Int16(POLLIN), revents: 0)]
        for expected in ready {
            var result: Int32
            repeat { result = poll(&fds, 2, try deadline.remainingMilliseconds()) }
            while result == -1 && errno == EINTR
            guard result > 0 else { throw result == 0 ? Problem.timeout : Problem.network }
            guard fds[1].revents == 0 else { throw CancellationError() }
            var byte: UInt8 = 0
            guard Darwin.read(fd, &byte, 1) == 1, byte == expected else { throw Problem.incompatible }
        }
    }

    /// This path runs in the monitor. Only fd 3 reaches the server, never the
    /// app's lifetime pipe or its status pipe. No daemonization or port-based kill.
    static func supervise(executable: URL, port: UInt16, control: Int32, status: Int32,
                          watchSignals: Bool = false) throws {
        guard port > 1024, port != 5037, fcntl(status, F_SETNOSIGPIPE, 1) == 0 else { throw Problem.network }
        try checkOpen(control)
        let queue = kqueue()
        guard queue >= 0 else { throw Problem.network }
        defer { Darwin.close(queue) }
        if watchSignals {
            for sig in terminationSignals {
                var event = kevent64_s(ident: UInt64(sig), filter: Int16(EVFILT_SIGNAL),
                                       flags: UInt16(EV_ADD), fflags: 0, data: 0, udata: 0, ext: (0, 0))
                guard kevent64(queue, &event, 1, nil, 0, 0, nil) == 0 else { throw Problem.network }
            }
        }
        let reply = Pipe()
        let pid = try spawn(executable, port, reply.fileHandleForWriting.fileDescriptor)
        defer { reap(pid) }
        try reply.fileHandleForWriting.close()
        try awaitReady(from: reply.fileHandleForReading.fileDescriptor, interruptedBy: control,
                       until: .now + .seconds(5))

        var changes = [
            kevent64_s(ident: UInt64(control), filter: Int16(EVFILT_READ), flags: UInt16(EV_ADD),
                       fflags: 0, data: 0, udata: 0, ext: (0, 0)),
            childExit(pid)
        ]
        guard kevent64(queue, &changes, 2, nil, 0, 0, nil) == 0,
              Darwin.write(status, ready, ready.count) == ready.count else { throw Problem.network }
        // Both app EOF and an early server exit wake this wait. The status pipe
        // remains open for the whole lease so clients can detect an early exit.
        var event = kevent64_s()
        while kevent64(queue, nil, 0, &event, 1, 0, nil) < 0 && errno == EINTR {}
    }

    private static func spawn(_ executable: URL, _ port: UInt16, _ reply: Int32) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        var attributes: posix_spawnattr_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw Problem.network }
        defer { posix_spawn_file_actions_destroy(&actions) }
        guard posix_spawnattr_init(&attributes) == 0 else { throw Problem.network }
        defer { posix_spawnattr_destroy(&attributes) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in terminationSignals { sigaddset(&defaults, sig) }
        let flags = Int16(POSIX_SPAWN_CLOEXEC_DEFAULT) | Int16(POSIX_SPAWN_SETSIGDEF)
        guard posix_spawnattr_setsigdefault(&attributes, &defaults) == 0,
              posix_spawnattr_setflags(&attributes, flags) == 0,
              posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0) == 0,
              posix_spawn_file_actions_adddup2(&actions, reply, 3) == 0 else { throw Problem.network }

        let args = [executable.path, "-P", String(port), "--one-device", "no-usb-dropbridge-test",
                    "fork-server", "server", "--reply-fd", "3"]
        var argv = args.map { strdup($0) } + [nil]
        var envp = AdbProcess.environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer { for entry in argv + envp { free(entry) } }
        var pid: pid_t = 0
        guard posix_spawn(&pid, executable.path, &actions, &attributes, &argv, &envp) == 0 else {
            throw Problem.missingADB
        }
        return pid
    }

    private static func childExit(_ pid: pid_t) -> kevent64_s {
        kevent64_s(ident: UInt64(pid), filter: Int16(EVFILT_PROC), flags: UInt16(EV_ADD | EV_ONESHOT),
                   fflags: UInt32(NOTE_EXIT), data: 0, udata: 0, ext: (0, 0))
    }

    private static func reap(_ pid: pid_t) {
        func collected(_ options: Int32) -> Bool {
            var status: Int32 = 0
            var result: pid_t
            repeat { result = waitpid(pid, &status, options) }
            while result == -1 && errno == EINTR
            return result != 0
        }
        guard !collected(WNOHANG) else { return }
        let queue = kqueue()
        defer { if queue >= 0 { Darwin.close(queue) } }
        var change = childExit(pid)
        let watched = queue >= 0 && kevent64(queue, &change, 1, nil, 0, 0, nil) == 0
        _ = kill(pid, SIGTERM)
        if watched {
            var event = kevent64_s()
            let deadline = ContinuousClock.now + .milliseconds(400)
            while let ms = try? deadline.remainingMilliseconds() {
                var limit = timespec(tv_sec: 0, tv_nsec: Int(ms) * 1_000_000)
                let count = kevent64(queue, nil, 0, &event, 1, 0, &limit)
                if count < 0 && errno == EINTR { continue }
                if count == 1, event.fflags & UInt32(NOTE_EXIT) != 0 {
                    // NOTE_EXIT can precede waitpid(WNOHANG) reporting a zombie.
                    _ = collected(0)
                    return
                }
                break
            }
        }
        guard !collected(WNOHANG) else { return }
        _ = kill(pid, SIGKILL)
        _ = collected(0)
    }
}
