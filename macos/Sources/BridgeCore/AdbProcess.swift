import Darwin
import Foundation

extension ContinuousClock.Instant {
    func remainingMilliseconds() throws -> Int32 {
        let remaining = ContinuousClock.now.duration(to: self)
        guard remaining > .zero else { throw Problem.timeout }
        let left = remaining.components
        let ms = left.seconds * 1000 + (left.attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
        return Int32(clamping: ms)
    }
}

/// A single owner on a utility queue. Neither a stalled pipe nor inherited child
/// descriptors may turn cancellation into a blocking read, write or waitUntilExit.
final class AdbProcess {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let exited = DispatchSemaphore(value: 0)
    private let wake: Int32?
    private let supervisor: Int32
    private var reaped = false

    private static var baseEnvironment: [String: String] {
        ProcessInfo.processInfo.environment.filter {
            ["HOME", "USER", "LOGNAME", "PATH", "TMPDIR"].contains($0.key)
        }
    }

    static var environment: [String: String] {
        var env = baseEnvironment
        // Never inherit server sockets, target selectors, tracing, or auto-connect settings.
        env["ADB_MDNS_AUTO_CONNECT"] = "0"
        env["ADB_LOCAL_TRANSPORT_MAX_PORT"] = "1"
        return env
    }

    init(server: AdbServer, arguments: [String], until deadline: ContinuousClock.Instant,
         cleanup: Bool = false, agent: Bool = false) throws {
        wake = cleanup ? nil : server.wake
        supervisor = server.supervisor?.statusFD ?? -1
        if let wake {
            var fd = pollfd(fd: wake, events: Int16(POLLIN), revents: 0)
            guard poll(&fd, 1, 0) == 0 else { throw CancellationError() }
        }
        if supervisor >= 0 {
            var monitor = pollfd(fd: supervisor, events: Int16(POLLIN), revents: 0)
            guard poll(&monitor, 1, 0) == 0 else { throw Problem.network }
        } else if let usb = server.usb {
            try usb.validate(wake: wake ?? -1, until: deadline)
        } else {
            guard arguments == ["version"] || arguments == ["start-server"] else { throw Problem.network }
        }
        process.executableURL = server.executable
        // ADB treats numeric -H as a remote server. Without it a missing server
        // can cause the CLI itself to spawn a new unmonitored daemon.
        let start = server.port == 5037 && arguments == ["start-server"]
        let host = start ? [] : ["-H", "127.0.0.1"]
        process.arguments = ["-P", String(server.port)] + host + arguments
        // A shared server must retain normal emulator and mDNS discovery.
        process.environment = start ? Self.baseEnvironment : Self.environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = agent ? FileHandle.nullDevice : output
        process.terminationHandler = { [exited] _ in exited.signal() }
        let writer = input.fileHandleForWriting.fileDescriptor
        let reader = output.fileHandleForReading.fileDescriptor
        guard fcntl(writer, F_SETNOSIGPIPE, 1) == 0,
              fcntl(writer, F_SETFL, O_NONBLOCK) == 0,
              fcntl(reader, F_SETFL, O_NONBLOCK) == 0 else { throw Problem.network }
        do { try process.run() } catch { throw Problem.missingADB }
    }

    func exchange(_ bytes: Data?, until deadline: ContinuousClock.Instant) throws -> (Int32, String) {
        defer { stop() }
        if let bytes { try send(bytes, until: deadline) }
        try? input.fileHandleForWriting.close()
        var result = Data()
        while true {
            guard let data = try read(until: deadline) else { throw CancellationError() }
            if data.isEmpty { break }
            guard result.count + data.count <= 512 * 1024 else { throw Problem.incompatible }
            result.append(data)
        }
        // A process can close its output before exiting. Keep cancellation bounded
        // even after EOF, when there is no longer any pipe activity to poll.
        let grace = min(500, Int(try deadline.remainingMilliseconds()))
        guard exited.wait(timeout: .now() + .milliseconds(grace)) == .success
        else { throw Problem.timeout }
        reaped = true
        return (process.terminationStatus, String(decoding: result, as: UTF8.self))
    }

    private func wait(_ fd: Int32, _ events: Int32, _ deadline: ContinuousClock.Instant) throws -> Bool {
        var fds = [pollfd(fd: fd, events: Int16(events), revents: 0),
                   pollfd(fd: supervisor, events: Int16(POLLIN), revents: 0),
                   pollfd(fd: wake ?? -1, events: Int16(POLLIN), revents: 0)]
        while true {
            let result = poll(&fds, wake == nil ? 2 : 3, try deadline.remainingMilliseconds())
            if result == -1 && errno == EINTR { continue }
            guard result != 0 else { throw Problem.timeout }
            guard result > 0 else { throw Problem.network }
            guard fds[1].revents == 0 else { throw Problem.network }
            if let wake, fds[2].revents != 0 {
                var byte: UInt8 = 0
                _ = Darwin.read(wake, &byte, 1)
                return false
            }
            return true
        }
    }

    /// nil means the owner signalled a new request. An empty read means EOF.
    func read(until deadline: ContinuousClock.Instant) throws -> Data? {
        let fd = output.fileHandleForReading.fileDescriptor
        var buffer = [UInt8](repeating: 0, count: 8192)
        while try wait(fd, POLLIN, deadline) {
            let size = Darwin.read(fd, &buffer, buffer.count)
            if size < 0 && (errno == EINTR || errno == EAGAIN) { continue }
            guard size >= 0 else { throw Problem.network }
            return Data(buffer.prefix(size))
        }
        return nil
    }

    func send(_ bytes: Data, until deadline: ContinuousClock.Instant) throws {
        let fd = input.fileHandleForWriting.fileDescriptor
        try bytes.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                guard try wait(fd, POLLOUT, deadline) else { throw CancellationError() }
                let size = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if size < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard size > 0 else { throw Problem.network }
                offset += size
            }
        }
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        guard !reaped else { return }
        if exited.wait(timeout: .now() + .milliseconds(120)) != .success {
            if process.isRunning { process.terminate() }
            if exited.wait(timeout: .now() + .milliseconds(120)) != .success && process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL)
                _ = exited.wait(timeout: .now() + .milliseconds(120))
            }
        }
        reaped = true
    }
}

struct AdbServer {
    let executable: URL
    let port: UInt16
    let wake: Int32
    let supervisor: AdbSupervisor?
    let usb: USBTransport?

    init(shared executable: URL, wake: Int32, usb: USBTransport? = nil) {
        self.executable = executable
        self.wake = wake
        self.usb = usb
        port = 5037
        supervisor = nil
    }

    init(executable: URL, wake: Int32, launch: AdbSupervisor.Launch) throws {
        self.executable = executable
        self.wake = wake
        usb = nil
        port = try Self.loopbackPort()
        supervisor = try AdbSupervisor(executable: executable, port: port, wake: wake,
                                       until: .now + .seconds(5), launch: launch)
    }

    static func locate() throws -> URL {
        let env = ProcessInfo.processInfo.environment
        let configured = UserDefaults.standard.string(forKey: "adbPath") ?? ""
        let roots = [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"], NSHomeDirectory() + "/Library/Android/sdk"]
        let candidates = configured.isEmpty
            ? roots.compactMap { $0.map { $0 + "/platform-tools/adb" } }
                + ["/opt/homebrew/bin/adb", "/usr/local/bin/adb"]
            : [configured]
        guard let path = candidates.first(where: {
            var directory: ObjCBool = false
            return $0.hasPrefix("/") && FileManager.default.fileExists(atPath: $0, isDirectory: &directory)
                && !directory.boolValue && FileManager.default.isExecutableFile(atPath: $0)
        }) else { throw Problem.missingADB }
        return URL(fileURLWithPath: path)
    }

    static func loopbackPort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Problem.network }
        defer { Darwin.close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        var size = socklen_t(addr.sin_len)
        return try withUnsafeMutablePointer(to: &addr) { pointer in
            try pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                guard Darwin.bind(fd, $0, size) == 0, getsockname(fd, $0, &size) == 0 else { throw Problem.network }
                let port = UInt16(bigEndian: UnsafeRawPointer($0).load(as: sockaddr_in.self).sin_port)
                guard port > 1024, port != 5037 else { throw Problem.network }
                return port
            }
        }
    }

    @discardableResult
    func run(_ arguments: [String], input: Data? = nil, until deadline: ContinuousClock.Instant,
             cleanup: Bool = false, failure: Problem = .network) throws -> String {
        _ = try deadline.remainingMilliseconds()
        let process = try AdbProcess(server: self, arguments: arguments, until: deadline, cleanup: cleanup)
        let (status, output) = try process.exchange(input, until: deadline)
        let message = output.lowercased()
        if status != 0 || arguments.first == "connect" || arguments.first == "pair" {
            if message.contains("operation not permitted") || message.contains("permission denied") {
                throw Problem.permission
            }
            if message.contains("failed to authenticate") || message.contains("unauthorized") {
                throw Problem.authorization
            }
        }
        guard status == 0 else { throw failure }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func transport(for endpoint: Endpoint, in list: String) throws -> String {
        let rows = list.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }
            .filter { $0.first == Substring(endpoint.address) }
        guard rows.count == 1, let fields = rows.first, fields.count >= 3 else { throw Problem.network }
        guard fields[1] != "unauthorized" else { throw Problem.authorization }
        guard fields[1] == "device", !fields.contains(where: { $0.hasPrefix("usb:") }) else {
            throw Problem.network
        }
        let ids = fields.filter { $0.hasPrefix("transport_id:") }
        guard ids.count == 1, let id = ids.first?.dropFirst("transport_id:".count),
              let number = UInt64(id), number > 0, String(number) == id else { throw Problem.identity }
        return String(id)
    }

    static func verifyTLS(_ output: String, port: UInt16) throws {
        let ports = output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
            let fields = line.split(maxSplits: 1, whereSeparator: { $0 == ":" || $0 == "=" })
            guard fields.count == 2, fields[0].trimmingCharacters(in: .whitespaces) == "tls_port" else {
                return nil
            }
            return fields[1].trimmingCharacters(in: .whitespaces)
        }
        guard ports == [String(port)] else { throw Problem.identity }
    }
}
