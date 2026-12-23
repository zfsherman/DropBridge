import Darwin
import Foundation
import Testing
@testable import BridgeCore

/// A private mock listener, never the user's ADB service.
private final class TestAdbHost {
    let listener: Int32
    let port: UInt16

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Problem.network }
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(address.sin_len)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, length) == 0 && getsockname(fd, $0, &length) == 0
            }
        }
        let selected = UInt16(bigEndian: address.sin_port)
        guard bound, selected != 5037, selected > 1024 else {
            Darwin.close(fd)
            throw Problem.network
        }
        listener = fd
        port = selected
    }

    deinit { Darwin.close(listener) }

    func respond(_ reply: String) throws {
        guard Darwin.listen(listener, 1) == 0 else { throw Problem.network }
        let fd = listener
        DispatchQueue.global().async {
            var pending = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&pending, 1, 2000) > 0 else { return }
            let peer = Darwin.accept(fd, nil, nil)
            guard peer >= 0 else { return }
            defer { Darwin.close(peer) }
            _ = fcntl(peer, F_SETNOSIGPIPE, 1)
            let expected = "000ehost:devices-l"
            var data = [UInt8](repeating: 0, count: expected.utf8.count)
            pending = pollfd(fd: peer, events: Int16(POLLIN), revents: 0)
            guard poll(&pending, 1, 2000) > 0, recv(peer, &data, data.count, MSG_WAITALL) == data.count,
                  String(decoding: data, as: UTF8.self) == expected else { return }
            for var byte in reply.utf8 {
                guard Darwin.write(peer, &byte, 1) == 1 else { return }
            }
        }
    }
}

struct AdbHostTests {
    @Test func readOnlyQueriesHandleFramingAndRefusedConnections() throws {
        let unused = try AdbServer.loopbackPort()
        #expect(try AdbHost.query("host:devices-l", port: unused, wake: -1, until: .now + .seconds(2)) == nil)
        let host = try TestAdbHost()
        try host.respond("OKAY0004test")
        #expect(try AdbHost.query("host:devices-l", port: host.port, wake: -1, until: .now + .seconds(2)) == "test")
        let bad = try TestAdbHost()
        try bad.respond("FAIL0004nope")
        #expect(throws: Problem.incompatible) {
            try AdbHost.query("host:devices-l", port: bad.port, wake: -1, until: .now + .seconds(2))
        }
        let partial = try TestAdbHost()
        try partial.respond("OKAY0004te")
        #expect(throws: Problem.network) {
            try AdbHost.query("host:devices-l", port: partial.port, wake: -1, until: .now + .seconds(2))
        }
    }

    @Test func stalledHostIsBoundedAndInterruptible() throws {
        let host = try TestAdbHost()
        try #require(Darwin.listen(host.listener, 2) == 0)
        #expect(throws: Problem.timeout) {
            try AdbHost.query("host:version", port: host.port, wake: -1, until: .now + .milliseconds(100))
        }
        let wake = Pipe()
        try wake.fileHandleForWriting.close()
        #expect(throws: CancellationError.self) {
            try AdbHost.query("host:version", port: host.port, wake: wake.fileHandleForReading.fileDescriptor,
                              until: .now + .seconds(2))
        }
    }
}
