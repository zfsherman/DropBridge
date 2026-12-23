import Foundation

/// The agent sends ASCII lines only. Never include the offending bytes in an error.
struct WireCodec {
    enum Message: Equatable {
        case ready
        case state(locked: Bool)
        case ack(UUID, UInt64, Status)
    }

    enum Status: String {
        case ok = "OK", locked = "LOCKED", error = "ERROR"
    }

    private static let maxLine = 90 * 1024
    private var line = Data()

    static func encode(_ frame: TextFrame) throws -> Data {
        guard frame.seq > 0, (1...65536).contains(frame.text.utf8.count) else { throw Problem.write }
        let payload = Data(frame.text.utf8).base64EncodedString()
        let bytes = Data("SET \(frame.session.uuidString) \(frame.seq) \(payload)\n".utf8)
        guard bytes.count <= maxLine else { throw Problem.write }
        return bytes
    }

    mutating func receive(_ bytes: Data) throws -> [Message] {
        var messages: [Message] = []
        for byte in bytes {
            if byte == 10 {
                messages.append(try Self.parse(String(decoding: line, as: UTF8.self)))
                line.removeAll(keepingCapacity: true)
            } else {
                guard (32...126).contains(byte), line.count < Self.maxLine - 1 else {
                    throw Problem.incompatible
                }
                line.append(byte)
            }
        }
        return messages
    }

    private static func parse(_ line: String) throws -> Message {
        switch line {
        case "READY 1": return .ready
        case "STATE LOCKED": return .state(locked: true)
        case "STATE UNLOCKED": return .state(locked: false)
        case "ERROR INCOMPATIBLE": throw Problem.incompatible
        default:
            let parts = line.split(separator: " ", omittingEmptySubsequences: false)
            guard parts.count == 4, parts[0] == "ACK",
                  let session = UUID(uuidString: String(parts[1])), session.uuidString == parts[1],
                  let seq = UInt64(parts[2]), seq > 0, String(seq) == parts[2],
                  let status = Status(rawValue: String(parts[3])) else { throw Problem.incompatible }
            return .ack(session, seq, status)
        }
    }
}
