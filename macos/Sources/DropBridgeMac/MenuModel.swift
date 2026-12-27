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
    private(set) var forgetTargetID: String?
    private(set) var panelOpen = false

    init(coordinator: Coordinator, defaults: UserDefaults = .standard) {
        self.coordinator = coordinator
        self.defaults = defaults
    }

    func panelDidOpen() {
        panelOpen = true
        coordinator.refreshUSBDevices()
    }

    func panelDidClose() {
        panelOpen = false
        clearSensitiveInput()
    }

    func refreshUSBIfOpen() {
        guard panelOpen, !coordinator.addingDevice, coordinator.binding != nil else { return }
        coordinator.refreshUSBDevices()
    }

    var forgetTarget: BridgeCore.Binding? {
        guard let id = forgetTargetID ?? coordinator.activeDeviceID else { return nil }
        return coordinator.bindings.first { $0.deviceID == id }
    }

    func open(_ page: Page) {
        validationError = nil
        if page == .adb { adbPath = defaults.string(forKey: "adbPath") ?? "" }
        if page == .forget && forgetTargetID == nil { forgetTargetID = coordinator.activeDeviceID }
        path.append(page)
    }

    func openForget(deviceID: String? = nil) {
        forgetTargetID = deviceID ?? coordinator.activeDeviceID
        open(.forget)
    }

    func back() {
        code = ""
        validationError = nil
        if page == .forget { forgetTargetID = nil }
        if !path.isEmpty {
            path.removeLast()
        } else if coordinator.binding == nil || coordinator.addingDevice {
            pairing = false
            let wasAdding = coordinator.addingDevice
            coordinator.cancel()
            if wasAdding { refreshUSBIfOpen() }
        }
    }

    func cancelConnection() {
        pairing = false
        let wasAdding = coordinator.addingDevice
        coordinator.cancel()
        if wasAdding { refreshUSBIfOpen() }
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
        forgetTargetID = nil
    }

    func search() {
        home()
        coordinator.search()
    }

    var showWirelessOptions: Bool {
        if coordinator.addingDevice { return coordinator.channel != .usb }
        guard coordinator.binding?.supportsWireless != false else { return false }
        return coordinator.channel != .usb && coordinator.connectionMode != .usb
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

    func switchDevice(to deviceID: String) {
        guard deviceID != coordinator.activeDeviceID || coordinator.addingDevice else { return }
        code = ""
        validationError = nil
        pairing = false
        forgetTargetID = nil
        let resetToHome = coordinator.addingDevice
        coordinator.switchDevice(to: deviceID)
        if resetToHome || coordinator.binding == nil { home() }
        refreshUSBIfOpen()
    }

    func beginAddingDevice(via channel: SyncChannel? = nil) {
        home()
        coordinator.beginAddingDevice(via: channel)
    }

    func beginBindingUSB(_ device: USBDevice) {
        guard device.state == .authorized,
              !coordinator.bindings.contains(where: { $0.deviceID == device.serial }),
              coordinator.usbDevices.contains(device) else { return }
        home()
        coordinator.beginBindingUSB(device)
    }

    func retryConnection() {
        home()
        if coordinator.binding != nil { coordinator.retry() }
        else if coordinator.channel == .usb { coordinator.searchUSB() }
        else { coordinator.search() }
    }

    func setConnectionMode(_ mode: ConnectionMode) {
        guard coordinator.binding != nil, coordinator.connectionMode != mode,
              coordinator.binding?.supportsWireless != false || mode == .usb else { return }
        pairing = false
        coordinator.setConnectionMode(mode)
        if coordinator.binding == nil { home() }
        else if mode == .wifi { refreshUSBIfOpen() }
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
        if !autoSync { refreshUSBIfOpen() }
    }

    func setAutoSync(_ enabled: Bool) {
        pairing = false
        coordinator.setAutoSync(enabled)
        if coordinator.binding == nil { home() }
        else if !enabled { refreshUSBIfOpen() }
    }

    func forget() {
        guard page == .forget else { return }
        let targetID = forgetTargetID ?? coordinator.activeDeviceID
        forgetTargetID = nil
        code = ""
        validationError = nil
        connectionAddress = ""
        pairingAddress = ""
        guard let targetID else {
            home()
            coordinator.forget()
            return
        }
        let forgettingActive = targetID == coordinator.activeDeviceID
        coordinator.forget(deviceID: targetID)
        if forgettingActive || coordinator.binding == nil {
            home()
        } else if !path.isEmpty {
            path.removeLast()
        }
        refreshUSBIfOpen()
    }

    func hasDuplicateLabel(_ device: BridgeCore.Binding) -> Bool {
        coordinator.bindings.filter { $0.label == device.label }.count > 1
    }

    func displayName(for device: BridgeCore.Binding) -> String {
        if hasDuplicateLabel(device), let hint = Self.identifierHint(device.deviceID) {
            return "\(device.label) · \(hint)"
        }
        return device.label
    }

    func displayName(forUSB device: USBDevice) -> String {
        if let bound = coordinator.bindings.first(where: { $0.deviceID == device.serial }) {
            return displayName(for: bound)
        }
        let sameLabel = coordinator.usbDevices.filter { $0.label == device.label }.count > 1
            || coordinator.bindings.contains { $0.label == device.label }
        if sameLabel, let hint = Self.identifierHint(device.serial) {
            return "\(device.label) · \(hint)"
        }
        return device.label
    }

    func deviceRowStatus(for device: BridgeCore.Binding) -> String {
        if device.deviceID == coordinator.activeDeviceID && !coordinator.addingDevice {
            return deviceStatus
        }
        if let usb = coordinator.usbDevices.first(where: { $0.serial == device.deviceID }) {
            return switch usb.state {
            case .authorized: "USB 已接入"
            case .unauthorized: "USB 待授权"
            case .offline: "USB 离线"
            }
        }
        return device.autoSync ? "未连接" : "同步已关闭"
    }

    func deviceMenuAnnotation(for device: BridgeCore.Binding) -> String? {
        if device.deviceID == coordinator.activeDeviceID && !coordinator.addingDevice {
            let detail = switch coordinator.state {
            case .ready, .locked, .connecting, .searching, .interrupted:
                coordinator.channel?.title ?? "已连接"
            case .disabled:
                "同步已关闭"
            default:
                statusTitle
            }
            return "当前 · \(detail)"
        }
        if let usb = coordinator.usbDevices.first(where: { $0.serial == device.deviceID }) {
            return switch usb.state {
            case .authorized: "USB 已接入"
            case .unauthorized: "USB 待授权"
            case .offline: "USB 离线"
            }
        }
        return device.autoSync ? nil : "同步已关闭"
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
