import Foundation
import Testing
@testable import BridgeCore

struct WireTests {
    private let id = UUID()

    @Test func preservesOriginalUTF8AndUsesStandardBase64() throws {
        let value = " \n\t链🙂👩🏽‍💻e\u{301}\r\n+/  "
        let frame = TextFrame(session: id, seq: 32, text: value)
        let bytes = try WireCodec.encode(frame)
        let payload = Data(value.utf8).base64EncodedString()
        #expect(bytes == Data("SET \(id.uuidString) 32 \(payload)\n".utf8))
        #expect(!String(decoding: bytes, as: UTF8.self).contains(value))
    }

    @Test func limitsEncodedAndUnencodedSizes() throws {
        let value = String(repeating: "🚀", count: 16_384)
        let bytes = try WireCodec.encode(TextFrame(session: id, seq: .max, text: value))
        #expect(bytes.count <= 90 * 1024)
        for text in ["", value + "x"] {
            #expect(throws: Problem.write) { try WireCodec.encode(TextFrame(session: id, seq: 1, text: text)) }
        }
        #expect(throws: Problem.write) { try WireCodec.encode(TextFrame(session: id, seq: 0, text: "a")) }
    }

    @Test func framingAcrossReads() throws {
        var parser = WireCodec()
        #expect(try parser.receive(Data("REA".utf8)).isEmpty)
        #expect(try parser.receive(Data("DY 1\nSTATE UNLOCKED\nSTA".utf8)) == [.ready, .state(locked: false)])
        #expect(try parser.receive(Data("TE LOCKED\nACK ".utf8)) == [.state(locked: true)])
        let ack = "\(id.uuidString) 123 "
        #expect(try parser.receive(Data((ack + "OK\nACK " + ack + "LOCKED\nACK " + ack + "ERROR\n").utf8))
            == [.ack(id, 123, .ok), .ack(id, 123, .locked), .ack(id, 123, .error)])
    }

    @Test func invalidFramesAreNeverAcknowledgements() throws {
        let uuid = "AB34FFFF-BBBB-4A55-8888-111111111111"
        for value in ["", "READY 2", "STATE OPEN", "STATE LOCKED\r", "ERROR INCOMPATIBLE", "ACK",
                      "ACK \(uuid.lowercased()) 1 OK", "ACK xyz 2 OK", "ACK \(uuid) 1 OK extra",
                      "ACK \(uuid) 01 OK", "ACK \(uuid) +1 OK", "ACK \(uuid) 0 OK", "ACK \(uuid) 1 ok",
                      "ACK \(uuid)  1 OK", "ACK \(uuid) 18446744073709551616 OK", "中文"] {
            var parser = WireCodec()
            #expect(throws: Problem.incompatible) { try parser.receive(Data((value + "\n").utf8)) }
        }
        var parser = WireCodec()
        #expect(throws: Problem.incompatible) { try parser.receive(Data(repeating: 65, count: 90 * 1024)) }
    }
}
