import Foundation

@MainActor public protocol BindingStore: AnyObject {
    func load() throws -> Binding?
    func save(_ binding: Binding) throws
    func remove() throws
}

@MainActor public final class FileBindingStore: BindingStore {
    private let directory: URL
    private var file: URL { directory.appendingPathComponent("device.json") }
    private var disabled: URL { directory.appendingPathComponent("sync-disabled") }
    private let fm = FileManager.default

    public init(directory: URL = URL.applicationSupportDirectory.appendingPathComponent("DropBridgeMac")) {
        self.directory = directory
    }

    public func load() throws -> Binding? {
        guard fm.fileExists(atPath: file.path) else { return nil }
        var value = try JSONDecoder().decode(Binding.self, from: Data(contentsOf: file))
        guard !value.deviceID.isEmpty, !value.label.isEmpty else { throw Problem.storage }
        if fm.fileExists(atPath: disabled.path) { value.autoSync = false }
        return value
    }

    public func save(_ binding: Binding) throws {
        try fm.createDirectory(at: directory, withIntermediateDirectories: true,
                               attributes: [.posixPermissions: 0o700])
        if !binding.autoSync { try Data().write(to: disabled, options: .atomic) }
        let data = try JSONEncoder().encode(binding)
        try data.write(to: file, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        if binding.autoSync && fm.fileExists(atPath: disabled.path) { try fm.removeItem(at: disabled) }
    }

    public func remove() throws {
        for item in [file, disabled] where fm.fileExists(atPath: item.path) { try fm.removeItem(at: item) }
    }
}
