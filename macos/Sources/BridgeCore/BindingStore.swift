import Foundation

@MainActor public protocol BindingStore: AnyObject {
    func load() throws -> Binding?
    func save(_ binding: Binding) throws
    func remove() throws
}

@MainActor public final class FileBindingStore: BindingStore {
    private let directory: URL
    private var file: URL { directory.appendingPathComponent("device.json") }
    // A separate opt-in must match this particular file generation. If the
    // directory is read-only a failed pause/forget can still revoke consent.
    private struct Record: Codable {
        var value: Binding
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

    public func load() throws -> Binding? {
        guard fm.fileExists(atPath: file.path) else { return nil }
        let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: file))
        var value = record.value
        guard !value.deviceID.isEmpty, !value.label.isEmpty else { throw Problem.storage }
        if defaults.string(forKey: key) != record.permit.uuidString { value.autoSync = false }
        return value
    }

    public func save(_ binding: Binding) throws {
        defaults.removeObject(forKey: key)
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        let record = Record(value: binding, permit: UUID())
        let data = try JSONEncoder().encode(record)
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        if binding.autoSync { defaults.set(record.permit.uuidString, forKey: key) }
    }

    public func remove() throws {
        defaults.removeObject(forKey: key)
        if fm.fileExists(atPath: file.path) { try fm.removeItem(at: file) }
    }
}
