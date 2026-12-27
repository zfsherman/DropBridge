import Foundation

@MainActor public protocol BindingStore: AnyObject {
    func loadAll() throws -> BindingSet
    func saveAll(_ set: BindingSet) throws
    func removeAll() throws
}

public extension BindingStore {
    func load() throws -> Binding? { try loadAll().active }
    func save(_ binding: Binding) throws {
        try saveAll(BindingSet(activeDeviceID: binding.deviceID, devices: [binding]))
    }
    func remove() throws { try removeAll() }
}

@MainActor public final class FileBindingStore: BindingStore {
    private let directory: URL
    private var file: URL { directory.appendingPathComponent("device.json") }
    // A separate opt-in must match this particular file generation. If the
    // directory is read-only a failed pause/forget can still revoke consent.
    private struct LegacyRecord: Codable {
        var value: Binding
        let permit: UUID
    }
    private struct MultiRecord: Codable {
        let version: Int
        var activeDeviceID: String?
        var devices: [Binding]
        let permit: UUID
    }
    private let defaults: UserDefaults
    private var key: String { "autoSyncConsent-" + directory.path }

    private let fm = FileManager.default

    public init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("DropBridgeMac"),
                defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.directory = directory
    }

    public func loadAll() throws -> BindingSet {
        guard fm.fileExists(atPath: file.path) else { return BindingSet() }
        let data = try Data(contentsOf: file)
        let decoder = JSONDecoder()
        if let multi = try? decoder.decode(MultiRecord.self, from: data), multi.version == 2 {
            try Self.validate(devices: multi.devices, activeDeviceID: multi.activeDeviceID)
            var devices = multi.devices.map(Self.normalize)
            if defaults.string(forKey: key) != multi.permit.uuidString {
                for idx in devices.indices { devices[idx].autoSync = false }
            }
            return BindingSet(activeDeviceID: multi.activeDeviceID, devices: devices)
        }
        let legacy = try decoder.decode(LegacyRecord.self, from: data)
        var value = Self.normalize(legacy.value)
        guard !value.deviceID.isEmpty, !value.label.isEmpty else { throw Problem.storage }
        if defaults.string(forKey: key) != legacy.permit.uuidString { value.autoSync = false }
        return BindingSet(activeDeviceID: value.deviceID, devices: [value])
    }

    public func saveAll(_ set: BindingSet) throws {
        let normalized = set.devices.map(Self.normalize)
        try Self.validate(devices: normalized, activeDeviceID: set.activeDeviceID)
        defaults.removeObject(forKey: key)
        if normalized.isEmpty {
            if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
            return
        }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let record = MultiRecord(version: 2, activeDeviceID: set.activeDeviceID,
                                 devices: normalized, permit: UUID())
        let data = try JSONEncoder().encode(record)
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        if normalized.contains(where: \.autoSync) {
            defaults.set(record.permit.uuidString, forKey: key)
        }
    }

    public func removeAll() throws {
        defaults.removeObject(forKey: key)
        if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
    }

    private static func normalize(_ binding: Binding) -> Binding {
        var copy = binding
        if !copy.supportsWireless { copy.mode = .usb }
        return copy
    }

    private static func validate(devices: [Binding], activeDeviceID: String?) throws {
        if devices.isEmpty {
            guard activeDeviceID == nil else { throw Problem.storage }
            return
        }
        var seen = Set<String>()
        for device in devices {
            guard !device.deviceID.isEmpty, !device.label.isEmpty,
                  seen.insert(device.deviceID).inserted else { throw Problem.storage }
        }
        guard let activeDeviceID, seen.contains(activeDeviceID) else { throw Problem.storage }
    }
}
