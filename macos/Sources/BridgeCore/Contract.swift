import Foundation

public enum ConnectionMode: String, CaseIterable, Codable, Sendable {
    case automatic, usb, wifi
}

public enum SyncChannel: Sendable, Equatable {
    case usb, wifi
}

public struct USBDevice: Identifiable, Equatable, Sendable {
    public enum State: Sendable, Equatable { case authorized, unauthorized, offline }

    public let serial: String
    public let label: String
    public let state: State
    public var id: String { serial }

    public init(serial: String, label: String, state: State) {
        self.serial = serial
        self.label = label
        self.state = state
    }
}

public struct Binding: Codable, Equatable, Sendable, Identifiable {
    public let deviceID: String
    public let label: String
    public var autoSync: Bool
    public var mode: ConnectionMode
    public var supportsWireless: Bool

    public var id: String { deviceID }
    public var effectiveMode: ConnectionMode { supportsWireless ? mode : .usb }

    public init(deviceID: String, label: String, autoSync: Bool,
                mode: ConnectionMode = .automatic, supportsWireless: Bool = true) {
        self.deviceID = deviceID
        self.label = label
        self.autoSync = autoSync
        self.supportsWireless = supportsWireless
        self.mode = supportsWireless ? mode : .usb
    }

    public init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        deviceID = try fields.decode(String.self, forKey: .deviceID)
        label = try fields.decode(String.self, forKey: .label)
        autoSync = try fields.decode(Bool.self, forKey: .autoSync)
        supportsWireless = try fields.decodeIfPresent(Bool.self, forKey: .supportsWireless) ?? true
        let decodedMode = try fields.decodeIfPresent(ConnectionMode.self, forKey: .mode)
            ?? (supportsWireless ? .automatic : .usb)
        mode = supportsWireless ? decodedMode : .usb
    }
}

public struct BindingSet: Codable, Equatable, Sendable {
    public var activeDeviceID: String?
    public var devices: [Binding]

    public var active: Binding? {
        guard let activeDeviceID else { return nil }
        return devices.first { $0.deviceID == activeDeviceID }
    }

    public init(activeDeviceID: String? = nil, devices: [Binding] = []) {
        self.devices = devices
        if let activeDeviceID, devices.contains(where: { $0.deviceID == activeDeviceID }) {
            self.activeDeviceID = activeDeviceID
        } else {
            self.activeDeviceID = devices.first?.deviceID
        }
    }
}

public enum Problem: Error, Equatable, Sendable {
    case missingADB, missingAgent, incompatible, permission, authorization
    case identity, network, invalidAddress, pairing, timeout, write, storage, notFound
}

public enum LinkState: Equatable, Sendable {
    case unbound, disabled, searching, connecting, confirming, ready, locked, interrupted, asleep
    case blocked(Problem)
}

public enum SkipReason: Equatable, Sendable {
    case sensitive, notText, empty, tooLarge
}

public enum Delivery: Equatable, Sendable {
    case waiting, sending, sent(Date), skipped(SkipReason), unknown
}

public struct Endpoint: Hashable, Sendable {
    public let host: String
    public let port: UInt16
    public init(host: String, port: UInt16) {
        self.host = host
        self.port = port
    }

    // The transport must also verify the current local subnet before invoking adb.
    public init?(_ address: String) {
        let fields = address.split(separator: ":", omittingEmptySubsequences: false)
        guard fields.count == 2, let port = UInt16(fields[1]), port > 0,
              String(port) == fields[1] else { return nil }
        let parts = fields[0].split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4, parts.allSatisfy({ n in
            UInt8(n).map { String($0) == n } == true
        }), let first = UInt8(parts[0]), first != 0, first != 127, first < 224 else { return nil }
        self.init(host: String(fields[0]), port: port)
    }
}

public struct Candidate: Identifiable, Equatable, Sendable {
    public let endpoint: Endpoint
    public let label: String
    /// Serial advertised via DNS-SD. A routing hint only, never authentication.
    public let hint: String?
    public var id: Endpoint { endpoint }

    public init(endpoint: Endpoint, label: String, hint: String?) {
        self.endpoint = endpoint
        self.label = label
        self.hint = hint
    }
}

public struct PairRequest: Sendable {
    public let endpoint: Endpoint
    public let code: String
    public init(endpoint: Endpoint, code: String) {
        self.endpoint = endpoint
        self.code = code
    }
}

public enum PhoneEvent: Sendable { case locked(Bool), disconnected(Problem) }

public struct Session: Sendable {
    public let id: UUID
    public let deviceID: String
    public let label: String
    public let supportsWireless: Bool
    public let locked: Bool
    public let events: AsyncStream<PhoneEvent>
    public init(id: UUID, deviceID: String, label: String, locked: Bool,
                events: AsyncStream<PhoneEvent>, supportsWireless: Bool = true) {
        self.id = id
        self.deviceID = deviceID
        self.label = label
        self.supportsWireless = supportsWireless
        self.locked = locked
        self.events = events
    }
}

public struct TextFrame: Sendable {
    public let session: UUID
    public let seq: UInt64
    public let text: String
    public init(session: UUID, seq: UInt64, text: String) {
        self.session = session
        self.seq = seq
        self.text = text
    }
}

public struct Ack: Sendable {
    public let session: UUID
    public let seq: UInt64
    public init(session: UUID, seq: UInt64) {
        self.session = session
        self.seq = seq
    }
}

public enum Sample: Equatable, Sendable {
    case unchanged, changedDuringRead
    case text(count: Int, value: String)
    case skipped(count: Int, reason: SkipReason)
    case denied
}

@MainActor public protocol TextSource: AnyObject {
    func baseline() -> Int
    func snapshot(ifChangedSince count: Int) -> Sample
}

public protocol PhoneLink: Sendable {
    func discover() async -> AsyncStream<[Candidate]>
    func discoveryProblem() async -> Problem?
    func pair(_ request: PairRequest) async throws
    func connect(_ endpoint: Endpoint, expectedID: String?) async throws -> Session
    func usbDevices() async throws -> [USBDevice]
    func connectUSB(_ device: USBDevice, expectedID: String?) async throws -> Session
    /// Return only a validated OK acknowledgement. Enforce a 3-second limit.
    func write(_ frame: TextFrame, in session: Session) async throws -> Ack
    func close(_ session: Session) async
    func shutdown() async
}

@MainActor public protocol SyncControl {
    func launch()
    func setAutoSync(_ enabled: Bool)
    func retry()
    func forget()
    func quit() async
}


public extension PhoneLink {
    func discoveryProblem() async -> Problem? { nil }
    func usbDevices() async throws -> [USBDevice] { [] }
    func connectUSB(_ device: USBDevice, expectedID: String?) async throws -> Session {
        throw Problem.notFound
    }
}
