import BridgeCore
import Foundation
import Observation

/// The coordinator owns consent and connectivity. Keep navigation and unsaved
/// input independent of discovery, heartbeats and delivery updates.
@MainActor @Observable final class MenuModel {
    enum Page {
        case home, quickShare, manual, pair, settings, privacy, adb, forget
    }

    let coordinator: Coordinator
    let quickShare = QuickShareModel()
    private let defaults: UserDefaults
    private var path: [Page] = []
    var page: Page { path.last ?? .home }

    var connectionAddress = ""
    var pairingAddress = ""
    var code = ""
    var adbPath = ""
    private(set) var validationError: String?
    private(set) var pairing = false

    init(coordinator: Coordinator, defaults: UserDefaults = .standard) {
        self.coordinator = coordinator
        self.defaults = defaults
    }

    func open(_ page: Page) {
        validationError = nil
        if page == .adb { adbPath = defaults.string(forKey: "adbPath") ?? "" }
        path.append(page)
    }

    func back() {
        code = ""
        validationError = nil
        if !path.isEmpty {
            path.removeLast()
        } else if coordinator.binding == nil {
            coordinator.cancel()
        }
    }

    func clearSensitiveInput() {
        code = ""
        if page == .forget { back() }
    }

    private func home() {
        path.removeAll()
        validationError = nil
        code = ""
        pairing = false
    }

    func search() {
        home()
        coordinator.search()
    }

    var showWirelessOptions: Bool {
        coordinator.channel != .usb && coordinator.connectionMode != .usb
    }

    func searchUSB() {
        home()
        coordinator.searchUSB()
    }

    func chooseUSB(_ device: USBDevice) {
        guard device.state == .authorized, coordinator.usbDevices.contains(device) else { return }
        home()
        coordinator.chooseUSB(device)
    }

    func retryConnection() {
        home()
        if coordinator.binding != nil { coordinator.retry() }
        else if coordinator.channel == .usb { coordinator.searchUSB() }
        else { coordinator.search() }
    }

    func setConnectionMode(_ mode: ConnectionMode) {
        guard coordinator.binding != nil, coordinator.connectionMode != mode else { return }
        pairing = false
        coordinator.setConnectionMode(mode)
        if coordinator.binding == nil { home() }
    }

    func choose(_ endpoint: Endpoint) {
        home()
        connectionAddress = "\(endpoint.host):\(endpoint.port)"
        coordinator.choose(endpoint)
    }

    func submitAddress() {
        guard let value = Endpoint(connectionAddress.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            validationError = "请输入手机的 IPv4 地址和端口，端口范围为 1–65535。"
            return
        }
        choose(value)
    }

    func submitPairing() {
        guard let address = Endpoint(pairingAddress.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            validationError = "请输入配对弹窗里的 IPv4 地址和端口。"
            return
        }
        guard code.utf8.count == 6, code.utf8.allSatisfy({ (48...57).contains($0) }) else {
            validationError = "配对码应为 6 位数字。"
            return
        }
        let request = PairRequest(endpoint: address, code: code)
        home()
        pairing = true
        coordinator.pair(request)
    }

    func confirm(autoSync: Bool) {
        home()
        connectionAddress = ""
        pairingAddress = ""
        coordinator.confirm(autoSync: autoSync)
    }

    func setAutoSync(_ enabled: Bool) {
        pairing = false
        coordinator.setAutoSync(enabled)
        if coordinator.binding == nil { home() }
    }

    func forget() {
        guard page == .forget else { return }
        home()
        connectionAddress = ""
        pairingAddress = ""
        coordinator.forget()
    }

    func finishADBSelection(_ file: URL?) {
        guard page == .adb, let file else { return }
        adbPath = file.path
        validationError = nil
    }

    var needsADB: Bool {
        coordinator.state == .blocked(.missingADB) ||
            (coordinator.state == .searching && coordinator.channel == .usb && coordinator.usbProblem == .missingADB)
    }

    func saveADBPath() {
        let path = (adbPath.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        if path.isEmpty {
            defaults.removeObject(forKey: "adbPath")
        } else {
            let manager = FileManager.default
            var directory: ObjCBool = false
            guard path.hasPrefix("/"), manager.fileExists(atPath: path, isDirectory: &directory),
                  !directory.boolValue, manager.isExecutableFile(atPath: path) else {
                validationError = "找不到可执行文件，请选择已安装的 adb。"
                return
            }
            defaults.set(path, forKey: "adbPath")
        }
        if needsADB { retryConnection() }
        else { back() }
    }

    static func identifierHint(_ id: String?) -> String? {
        guard let id, id.count > 4 else { return nil }
        return "尾号 " + id.suffix(4)
    }

    var clipboardDenied: Bool {
        coordinator.state == .blocked(.permission) && coordinator.clipboardDenied
    }
}
