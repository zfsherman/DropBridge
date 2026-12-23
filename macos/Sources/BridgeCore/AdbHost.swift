import Darwin
import Foundation

/// Two read-only ADB smart socket queries. Polling discovery never starts a CLI
/// process against a running server, even if its version differs from our client.
enum AdbHost {
    static func query(_ service: String, port: UInt16 = 5037, wake: Int32,
                      until deadline: ContinuousClock.Instant) throws -> String? {
        guard service == "host:version" || service == "host:devices-l" else { throw Problem.network }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Problem.network }
        defer { Darwin.close(fd) }
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0,
              fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw Problem.network }

        let limit = min(deadline, .now + .seconds(1))
        func wait(_ events: Int32) throws {
            var fds = [pollfd(fd: fd, events: Int16(events), revents: 0),
                       pollfd(fd: wake, events: Int16(POLLIN), revents: 0)]
            var result: Int32
            repeat { result = poll(&fds, wake < 0 ? 1 : 2, try limit.remainingMilliseconds()) }
            while result == -1 && errno == EINTR
            guard result > 0 else { throw result == 0 ? Problem.timeout : Problem.network }
            guard fds[1].revents == 0 else { throw CancellationError() }
        }

        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        let length = socklen_t(address.sin_len)
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, length) }
        }
        if result < 0 {
            if errno == ECONNREFUSED { return nil }
            guard errno == EINPROGRESS else { throw Problem.network }
            try wait(POLLOUT)
            var error: Int32 = 0
            var size = socklen_t(MemoryLayout.size(ofValue: error))
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0 else { throw Problem.network }
            if error == ECONNREFUSED { return nil }
            guard error == 0 else { throw Problem.network }
        }

        let frame = String(format: "%04x", service.utf8.count) + service
        try Data(frame.utf8).withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(POLLOUT)
                let n = Darwin.write(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { throw Problem.network }
                offset += n
            }
        }
        func read(_ count: Int) throws -> String {
            var data = Data(count: count)
            try data.withUnsafeMutableBytes { bytes in
                var offset = 0
                while offset < count {
                    try wait(POLLIN)
                    let n = Darwin.read(fd, bytes.baseAddress!.advanced(by: offset), count - offset)
                    if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                    guard n > 0 else { throw Problem.network }
                    offset += n
                }
            }
            guard let text = String(data: data, encoding: .utf8) else { throw Problem.incompatible }
            return text
        }
        guard try read(4) == "OKAY", let size = try UInt16(read(4), radix: 16) else { throw Problem.incompatible }
        return try read(Int(size))
    }
}
