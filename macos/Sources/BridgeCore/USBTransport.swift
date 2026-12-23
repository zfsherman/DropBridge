import Darwin
import Foundation
import IOKit
import IOKit.usb

/// libusb can omit the "usb:" field in devices -l. Match the serial against
/// macOS's actual ADB interfaces, never against a model or a name pattern alone.
enum USBRegistry {
    static func attached() throws -> [String] {
        var iterator: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(kIOUSBHostInterfaceClassName),
                                           &iterator) == KERN_SUCCESS else { throw Problem.permission }
        defer { IOObjectRelease(iterator) }
        var serials: [String] = []
        while true {
            let interface = IOIteratorNext(iterator)
            guard interface != 0 else { break }
            defer { IOObjectRelease(interface) }
            func field(_ name: String) -> Int? {
                IORegistryEntryCreateCFProperty(interface, name as CFString, nil, 0)?.takeRetainedValue() as? Int
            }
            guard field(kUSBHostMatchingPropertyInterfaceClass) == 0xff,
                  field(kUSBHostMatchingPropertyInterfaceSubClass) == 0x42,
                  field(kUSBHostMatchingPropertyInterfaceProtocol) == 1 else { continue }
            var device: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(interface, kIOServicePlane, &device) == KERN_SUCCESS else { continue }
            defer { IOObjectRelease(device) }
            let keys = [kUSBHostDevicePropertySerialNumberString, "USB Serial Number"]
            let values = Set(keys.compactMap {
                IORegistryEntryCreateCFProperty(device, $0 as CFString, nil, 0)?.takeRetainedValue() as? String
            })
            if values.count == 1, let serial = values.first, Advertisement.validSerial(serial) {
                serials.append(serial)
            }
        }
        return serials
    }
}

struct USBEnvironment: Sendable {
    var attached: @Sendable () throws -> [String] = USBRegistry.attached
    var query: @Sendable (String, Int32, ContinuousClock.Instant) throws -> String? = {
        try AdbHost.query($0, wake: $1, until: $2)
    }

    struct Entry: Equatable {
        let device: USBDevice
        let transport: String
    }

    static func entries(_ list: String, attached: [String]) -> [Entry] {
        let rows = list.split(whereSeparator: \.isNewline).map { $0.split(whereSeparator: \.isWhitespace) }
        let serials = rows.compactMap(\.first)
        let ids = rows.flatMap { $0.filter { $0.hasPrefix("transport_id:") } }
        return rows.compactMap { row -> Entry? in
            guard row.count >= 3 else { return nil }
            let serial = String(row[0])
            guard Advertisement.validSerial(serial), attached.filter({ $0 == serial }).count == 1,
                  serials.filter({ $0 == serial }).count == 1 else { return nil }
            let tokens = row.filter { $0.hasPrefix("transport_id:") }
            guard tokens.count == 1, let token = tokens.first, ids.filter({ $0 == token }).count == 1,
                  let number = UInt64(token.dropFirst("transport_id:".count)), number > 0,
                  token == "transport_id:" + String(number) else { return nil }
            let state: USBDevice.State
            switch row[1] {
            case "device": state = .authorized
            case "unauthorized", "authorizing": state = .unauthorized
            case "offline": state = .offline
            default: return nil
            }
            let model = row.first { $0.hasPrefix("model:") }?.dropFirst("model:".count)
            let label = model.map { $0.replacingOccurrences(of: "_", with: " ") } ?? "Android"
            return Entry(device: USBDevice(serial: serial, label: label, state: state), transport: String(number))
        }
    }

    func discover(executable: () throws -> URL, wake: Int32, until deadline: ContinuousClock.Instant) throws -> [USBDevice] {
        let serials = try attached()
        guard !serials.isEmpty else { return [] }
        let adb = try executable()
        // The default server belongs to the user. Only an actual connection
        // refusal warrants starting it. Never stop, reset, pair or disconnect it.
        var list = try query("host:devices-l", wake, deadline)
        if list == nil {
            try AdbServer(shared: adb, wake: wake).run(["start-server"], until: deadline)
            list = try query("host:devices-l", wake, deadline)
        }
        guard let list else { throw Problem.network }
        return Self.entries(list, attached: serials).map(\.device)
    }

    func entry(_ serial: String, wake: Int32, until deadline: ContinuousClock.Instant) throws -> Entry {
        let serials = try attached()
        guard serials.contains(serial), let list = try query("host:devices-l", wake, deadline) else {
            throw Problem.notFound
        }
        guard let entry = Self.entries(list, attached: serials).first(where: { $0.device.serial == serial })
        else { throw Problem.identity }
        switch entry.device.state {
        case .authorized: return entry
        case .unauthorized: throw Problem.authorization
        case .offline: throw Problem.network
        }
    }
}

/// A shared ADB server can be restarted by other tools and reuse a numeric
/// transport ID. Recheck the mapping before every command, including cleanup.
struct USBTransport {
    let environment: USBEnvironment
    let entry: USBEnvironment.Entry
    let version: UInt16

    init(environment: USBEnvironment, serial: String, executable: URL, wake: Int32,
         until deadline: ContinuousClock.Instant) throws {
        self.environment = environment
        entry = try environment.entry(serial, wake: wake, until: deadline)
        let client = try AdbServer(shared: executable, wake: wake).run(["version"], until: deadline)
        let prefix = "Android Debug Bridge version 1.0."
        guard let line = client.split(whereSeparator: \.isNewline).first, line.hasPrefix(prefix),
              let version = UInt16(line.dropFirst(prefix.count)), version != 0 else { throw Problem.incompatible }
        self.version = version
    }

    func validate(wake: Int32, until deadline: ContinuousClock.Instant) throws {
        // Even with -H, an adb client may kill a server with a mismatched version.
        guard let host = try environment.query("host:version", wake, deadline) else { throw Problem.network }
        guard host.count == 4, UInt16(host, radix: 16) == version else { throw Problem.incompatible }
        guard try environment.entry(entry.device.serial, wake: wake, until: deadline) == entry
        else { throw Problem.identity }
    }
}
