import Darwin
import Foundation

struct QuickCommand: Encodable, Equatable, Sendable {
    let op: String
    var id: String?
    var peer: String?
    var files: [String]?
}

struct QuickEvent: Decodable, Sendable {
    let type: String
    var peers: [QuickPeer]?
    var id: String?
    var direction: String?
    var name: String?
    var pin: String?
    var files: [String]?
    var total: UInt64?
    var done: UInt64?
    var kind: String?
    var text: String?
    var message: String?
}

@MainActor protocol QuickShareTransport: AnyObject {
    func start(directory: URL, receive: @escaping @MainActor @Sendable (QuickEvent?) -> Void) throws
    func send(_ command: QuickCommand)
    func stop()
}

/// One instance per visibility session. Never block AppKit on a pipe or an exiting child.
@MainActor final class QuickShareProcess: QuickShareTransport {
    private let process = Process()
    private let input = Pipe()
    private let writer = DispatchQueue(label: "DropBridge.QuickShare.commands")
    private let executable: URL

    init(executable: URL = Bundle.main.bundleURL.appending(path: "Contents/Helpers/DropBridgeQuickShare")) {
        self.executable = executable
    }

    func start(directory: URL, receive: @escaping @MainActor @Sendable (QuickEvent?) -> Void) throws {
        let output = Pipe()
        process.executableURL = executable
        process.arguments = [directory.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.environment = ["HOME": URL.homeDirectory.path, "PATH": "/usr/bin:/bin"]
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try process.run()
        let file = output.fileHandleForReading
        DispatchQueue.global(qos: .utility).async {
            defer {
                try? file.close()
                DispatchQueue.main.async { receive(nil) }
            }
            let decoder = JSONDecoder()
            var line = Data()
            var buffer = [UInt8](repeating: 0, count: 32 * 1024)
            while true {
                let n = read(file.fileDescriptor, &buffer, buffer.count)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return }
                var start = 0
                for i in 0..<n where buffer[i] == 10 {
                    line.append(contentsOf: buffer[start..<i])
                    guard let event = try? decoder.decode(QuickEvent.self, from: line) else { return }
                    DispatchQueue.main.async { receive(event) }
                    start = i + 1
                    line.removeAll(keepingCapacity: true)
                }
                line.append(contentsOf: buffer[start..<n])
                // A 1 MiB shared text may expand up to sixfold when JSON-escaped.
                guard line.count < 7 * 1024 * 1024 else { return }
            }
        }
    }

    func send(_ command: QuickCommand) {
        let file = input.fileHandleForWriting
        writer.async {
            do {
                var line = try JSONEncoder().encode(command)
                line.append(10)
                try file.write(contentsOf: line)
            } catch {
                try? file.close()
            }
        }
    }

    func stop() {
        guard process.isRunning else { return }
        send(QuickCommand(op: "quit"))
        let file = input.fileHandleForWriting
        writer.async { try? file.close() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [process] in
            if process.isRunning { process.terminate() }
        }
    }
}
