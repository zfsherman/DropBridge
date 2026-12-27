import CryptoKit
import Darwin
import Foundation

struct AgentResource {
    let jar: URL
    let digest: String

    init(in folder: URL) throws {
        jar = folder.appendingPathComponent("ClipboardAgent.jar")
        guard let bytes = try? Data(contentsOf: jar), !bytes.isEmpty,
              let manifest = try? Data(contentsOf: jar.appendingPathExtension("sha256")) else {
            throw Problem.missingAgent
        }
        digest = Self.hash(bytes)
        guard manifest == Data(digest.utf8) || manifest == Data((digest + "\n").utf8) else {
            throw Problem.incompatible
        }
    }

    static func hash(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// A private, per-phone journal. It can only name a UUID below our fixed prefix.
/// Hold a nonblocking lock so another running copy cannot delete a live agent.
final class AgentRegistration {
    private let fd: Int32
    private let file: URL
    private(set) var recorded: UUID?

    init(directory: URL, serial: String) throws {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch { throw Problem.storage }
        file = directory.appendingPathComponent(AgentResource.hash(Data(serial.utf8)))
        let handle = open(file.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC | O_EXLOCK | O_NONBLOCK, 0o600)
        guard handle >= 0 else { throw Problem.storage }
        fd = handle
        var bytes = [UInt8](repeating: 0, count: 37)
        let size = Darwin.read(handle, &bytes, bytes.count)
        if size != 0 {
            guard size == 36, let id = UUID(uuidString: String(decoding: bytes.prefix(36), as: UTF8.self)) else {
                throw Problem.storage
            }
            recorded = id
        }
    }

    deinit {
        if recorded == nil { _ = unlink(file.path) }
        Darwin.close(fd)
    }

    func record(_ id: UUID?) throws {
        if let id {
            let bytes = Array(id.uuidString.utf8)
            guard Darwin.pwrite(fd, bytes, bytes.count, 0) == bytes.count else { throw Problem.storage }
        } else {
            guard ftruncate(fd, 0) == 0 else { throw Problem.storage }
        }
        guard fsync(fd) == 0 else { throw Problem.storage }
        recorded = id
    }
}

struct AdbTarget {
    let server: AdbServer
    let transport: String
    let serial: String
    let model: String
    let supportsWireless: Bool

    var selector: [String] { ["-t", transport] }
    var shell: [String] { selector + ["shell", "-T"] }

    init(server: AdbServer, endpoint: Endpoint, expected: String?, hint: String?,
         until deadline: ContinuousClock.Instant) throws {
        let connected = try server.run(["connect", endpoint.address], until: deadline)
        guard connected == "connected to " + endpoint.address
                || connected == "already connected to " + endpoint.address else { throw Problem.network }
        let devices = try server.run(["devices", "-l"], until: deadline)
        let id = try AdbServer.transport(for: endpoint, in: devices)
        let dump = try server.run(["-t", id, "shell", "-T", "dumpsys", "adb"], until: deadline)
        try AdbServer.verifyTLS(dump, port: endpoint.port)
        try self.init(server: server, id: id, expected: expected, hint: hint, until: deadline)
        guard supportsWireless else { throw Problem.incompatible }
    }

    init(usb: USBTransport, executable: URL, wake: Int32, expected: String?,
         until deadline: ContinuousClock.Instant) throws {
        let server = AdbServer(shared: executable, wake: wake, usb: usb)
        try self.init(server: server, id: usb.entry.transport, expected: expected,
                      hint: usb.entry.device.serial, until: deadline)
    }

    private init(server: AdbServer, id: String, expected: String?, hint: String?,
                 until deadline: ContinuousClock.Instant) throws {
        self.server = server
        transport = id
        let prefix = ["-t", id, "shell", "-T"]
        func prop(_ name: String) throws -> String {
            try server.run(prefix + ["getprop", name], until: deadline)
        }
        let device = try prop("ro.serialno")
        guard Advertisement.validSerial(device), expected == nil || expected == device,
              hint == nil || hint == device,
              ["", "0"].contains(try prop("ro.kernel.qemu")),
              ["", "0"].contains(try prop("ro.boot.qemu")) else { throw Problem.identity }
        serial = device
        let productModel = Self.sanitizeLabel(try prop("ro.product.model"))
        let productDevice = Self.sanitizeLabel(try prop("ro.product.device"))
        guard try !prop("ro.product.manufacturer").isEmpty,
              let sdk = Int(try prop("ro.build.version.sdk")), sdk >= 29 else { throw Problem.incompatible }
        model = [productModel, productDevice].first { !$0.isEmpty } ?? "Android"
        supportsWireless = sdk >= 30
    }

    static func sanitizeLabel(_ value: String) -> String {
        let excluded = CharacterSet.controlCharacters.union(.newlines)
        let scalars = value.unicodeScalars.filter {
            !excluded.contains($0) && $0.properties.generalCategory != .format
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespaces)
        return String(cleaned.prefix(64))
    }

    private func path(_ id: UUID) -> String { "/data/local/tmp/dropbridge-" + id.uuidString }

    func cleanup(_ registration: AgentRegistration, until deadline: ContinuousClock.Instant) throws {
        guard let id = registration.recorded else { return }
        // Never interpolate a path supplied by a phone or a journal. Delete only our own file.
        let folder = path(id)
        try server.run(shell + ["rm", "-f", folder + "/ClipboardAgent.jar"], until: deadline, cleanup: true)
        do {
            try server.run(shell + ["rmdir", folder], until: deadline, cleanup: true)
        } catch {
            // A crash may have occurred before mkdir or after a successful rmdir.
            try server.run(shell + ["test", "!", "-e", folder], until: deadline, cleanup: true)
        }
        try registration.record(nil)
    }

    func launch(_ resource: AgentResource, registration: AgentRegistration,
                until deadline: ContinuousClock.Instant) throws -> AdbProcess {
        try cleanup(registration, until: min(deadline, .now + .seconds(2)))
        let id = UUID()
        let folder = path(id)
        let remote = folder + "/ClipboardAgent.jar"
        try registration.record(id)
        try server.run(shell + ["mkdir", "-m", "700", folder], until: deadline)
        try server.run(selector + ["push", resource.jar.path, remote], until: deadline, failure: .write)
        try server.run(shell + ["chmod", "0444", remote], until: deadline)
        guard try server.run(shell + ["stat", "-c", "%a", remote], until: deadline) == "444",
              try server.run(shell + ["sha256sum", remote], until: deadline) == resource.digest + "  " + remote
        else { throw Problem.incompatible }
        return try AdbProcess(server: server,
                              arguments: shell + ["CLASSPATH=" + remote, "app_process", "/system/bin", "ClipboardAgent"],
                              until: deadline, agent: true)
    }
}
