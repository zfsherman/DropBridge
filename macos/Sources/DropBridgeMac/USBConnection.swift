import BridgeCore
import SwiftUI

/// A known phone must match the binding, even when a different phone has
/// already granted USB debugging to this Mac.
enum USBDiscovery {
    case waiting, unauthorized, offline, mismatch, choose, verifying

    init(devices: [USBDevice], expectedID: String?) {
        guard !devices.isEmpty else { self = .waiting; return }
        if let expectedID {
            guard let match = devices.first(where: { $0.serial == expectedID }) else {
                self = .mismatch
                return
            }
            self = switch match.state {
            case .authorized: .verifying
            case .unauthorized: .unauthorized
            case .offline: .offline
            }
        } else if devices.contains(where: { $0.state == .authorized }) {
            self = .choose
        } else {
            self = devices.contains(where: { $0.state == .unauthorized }) ? .unauthorized : .offline
        }
    }

    var title: String {
        switch self {
        case .waiting: "等待 USB 连接"
        case .unauthorized: "等待 USB 调试授权"
        case .offline: "USB 设备离线"
        case .mismatch: "USB 设备不匹配"
        case .choose: "选择 USB 设备"
        case .verifying: "正在验证 USB 设备…"
        }
    }

    var detail: String {
        switch self {
        case .waiting: "用数据线连接 Mac 和手机。在手机的「设置 → 系统 → 开发者选项」中打开「USB 调试」。"
        case .unauthorized: "解锁手机，在「允许 USB 调试？」弹窗中核对这台 Mac 并允许。没有弹窗时，请重新插拔数据线。"
        case .offline: "请解锁手机并重新插拔数据线，确认已开启「USB 调试」。"
        case .mismatch: "已接入的设备与绑定记录不符，不会向它发送文本。请接回原手机，或使用设备菜单绑定新设备。"
        case .choose: "请核对设备名称和序列号尾号。选择后还需要确认是否开启同步。"
        case .verifying: "验证通过后，从下一次复制开始同步。"
        }
    }
}

struct DeviceBanner: Equatable {
    enum Style: Equatable { case caution, neutral }

    enum Action: Equatable {
        case switchDevice(String)
        case bindUSB(USBDevice)
        case addUSB

        var title: String {
            switch self {
            case .switchDevice: "切换"
            case .bindUSB: "绑定…"
            case .addUSB: "去绑定…"
            }
        }

        func accessibilityLabel(deviceName: String?) -> String {
            switch self {
            case .switchDevice: "切换到 " + (deviceName ?? "设备")
            case .bindUSB: "绑定 " + (deviceName ?? "USB 设备")
            case .addUSB: "去绑定新 USB 设备"
            }
        }
    }

    let message: String
    let symbol: String
    let style: Style
    let action: Action?
    let deviceName: String?

    var accessibilityActionLabel: String? {
        action?.accessibilityLabel(deviceName: deviceName)
    }
}

extension MenuModel {
    var unboundUSBDevices: [USBDevice] {
        coordinator.usbDevices.filter { usb in
            !coordinator.bindings.contains { $0.deviceID == usb.serial }
        }
    }

    var usbDiscovery: USBDiscovery {
        if coordinator.addingDevice {
            let candidates = unboundUSBDevices.isEmpty ? coordinator.usbDevices : unboundUSBDevices
            return USBDiscovery(devices: candidates, expectedID: nil)
        }
        return USBDiscovery(devices: coordinator.usbDevices, expectedID: coordinator.binding?.deviceID)
    }

    var usbNotice: String? {
        guard coordinator.binding?.autoSync == true, coordinator.connectionMode == .automatic,
              coordinator.channel == .wifi else { return nil }
        if let problem = coordinator.usbProblem {
            return switch problem {
            case .missingADB: "无法检测 USB 设备，请检查连接设置中的 adb 路径。"
            case .incompatible: "USB 连接不兼容，请检查 adb 和手机系统版本后重新插拔。"
            case .identity: "USB 设备验证失败，请核对手机并重新插拔数据线。"
            case .permission: "无法访问 USB 设备，请在 Mac 上允许配件连接。"
            default: "USB 连接失败，请检查调试授权并重新插拔数据线。"
            }
        }
        switch usbDiscovery {
        case .unauthorized: return "要切换到 USB，请解锁手机并允许这台 Mac 调试。"
        case .offline: return "USB 设备离线，请重新插拔数据线。"
        case .mismatch: return "已接入其他 USB 设备，可在连接设置中切换或绑定。"
        default: return nil
        }
    }

    var deviceBanner: DeviceBanner? {
        guard coordinator.binding != nil, !coordinator.addingDevice else { return nil }

        // Priority 1: active device USB issues or active device state in USB / automatic mode.
        // For `.mismatch` in USB-only searching mode, fall through to Priority 2/3 so the user
        // gets an actionable Switch / Bind banner instead of a dead-end notice.
        if coordinator.state == .searching, coordinator.channel == .usb, coordinator.connectionMode == .usb,
           usbDiscovery != .mismatch {
            return DeviceBanner(message: usbDiscovery.detail, symbol: "exclamationmark.circle",
                                style: .caution, action: nil, deviceName: nil)
        }
        if coordinator.binding?.autoSync == true, coordinator.connectionMode == .automatic,
           coordinator.channel == .wifi {
            if let problem = coordinator.usbProblem {
                let message = switch problem {
                case .missingADB: "无法检测 USB 设备，请检查连接设置中的 adb 路径。"
                case .incompatible: "USB 连接不兼容，请检查 adb 和手机系统版本后重新插拔。"
                case .identity: "USB 设备验证失败，请核对手机并重新插拔数据线。"
                case .permission: "无法访问 USB 设备，请在 Mac 上允许配件连接。"
                default: "USB 连接失败，请检查调试授权并重新插拔数据线。"
                }
                return DeviceBanner(message: message, symbol: "exclamationmark.circle",
                                    style: .caution, action: nil, deviceName: nil)
            }
            if let activeID = coordinator.activeDeviceID,
               let activeUSB = coordinator.usbDevices.first(where: { $0.serial == activeID }) {
                switch activeUSB.state {
                case .unauthorized:
                    return DeviceBanner(message: "要切换到 USB，请解锁手机并允许这台 Mac 调试。",
                                        symbol: "exclamationmark.circle", style: .caution,
                                        action: nil, deviceName: nil)
                case .offline:
                    return DeviceBanner(message: "USB 设备离线，请重新插拔数据线。",
                                        symbol: "exclamationmark.circle", style: .caution,
                                        action: nil, deviceName: nil)
                case .authorized:
                    break
                }
            }
        }

        // Priority order (P2-5):
        // (1) other bound .authorized -> 切换
        // (2) unbound .authorized -> 绑定…
        // (3) unbound .unauthorized -> 去绑定…
        // (4) other bound .unauthorized
        // (5) other bound .offline
        // (6) unbound .offline
        let otherBound = coordinator.usbDevices.compactMap { usb -> (USBDevice, BridgeCore.Binding)? in
            guard usb.serial != coordinator.activeDeviceID,
                  let bound = coordinator.bindings.first(where: { $0.deviceID == usb.serial }) else {
                return nil
            }
            return (usb, bound)
        }
        let unbound = unboundUSBDevices

        if let (_, bound) = otherBound.first(where: { $0.0.state == .authorized }) {
            let name = displayName(for: bound)
            return DeviceBanner(message: "已接入 \(name)", symbol: "cable.connector",
                                style: .neutral, action: .switchDevice(bound.deviceID), deviceName: name)
        }
        if let usb = unbound.first(where: { $0.state == .authorized }) {
            let name = displayName(forUSB: usb)
            return DeviceBanner(message: "发现新 USB 设备 \(name)", symbol: "exclamationmark.circle",
                                style: .caution, action: .bindUSB(usb), deviceName: name)
        }
        if unbound.contains(where: { $0.state == .unauthorized }) {
            return DeviceBanner(message: "发现新 USB 设备，允许调试后可绑定",
                                symbol: "exclamationmark.circle", style: .caution,
                                action: .addUSB, deviceName: nil)
        }
        if let (_, bound) = otherBound.first(where: { $0.0.state == .unauthorized }) {
            let name = displayName(for: bound)
            return DeviceBanner(message: "已接入 \(name)，请在手机上允许 USB 调试",
                                symbol: "exclamationmark.circle", style: .caution,
                                action: nil, deviceName: name)
        }
        if let (_, bound) = otherBound.first(where: { $0.0.state == .offline }) {
            let name = displayName(for: bound)
            return DeviceBanner(message: "\(name) USB 离线，请重新插拔数据线",
                                symbol: "exclamationmark.circle", style: .caution,
                                action: nil, deviceName: name)
        }
        if unbound.contains(where: { $0.state == .offline }) {
            return DeviceBanner(message: "发现离线 USB 设备，请重新插拔数据线",
                                symbol: "exclamationmark.circle", style: .caution,
                                action: nil, deviceName: nil)
        }

        return nil
    }

    func performBannerAction(_ action: DeviceBanner.Action) {
        switch action {
        case .switchDevice(let id): switchDevice(to: id)
        case .bindUSB(let device): beginBindingUSB(device)
        case .addUSB: beginAddingDevice(via: .usb)
        }
    }
}

struct LockedUSBModePicker: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 2) {
            ForEach(ConnectionMode.allCases, id: \.self) { mode in
                let selected = mode == .usb
                Text(mode.title)
                    .font(.system(size: 12, weight: selected ? .semibold : .regular))
                    .foregroundStyle(selected ? Color.ink : Color.detail.opacity(0.68))
                    .frame(maxWidth: .infinity, minHeight: 24)
                    .background {
                        if selected {
                            RoundedRectangle(cornerRadius: 5.5)
                                .fill(scheme == .dark ? Color(rgb: 0x5c5f69) : .white)
                                .shadow(color: .black.opacity(scheme == .dark ? 0.25 : 0.12), radius: 1, y: 0.5)
                        }
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(mode.title)
                    .accessibilityAddTraits(selected ? [.isButton, .isSelected] : [.isButton])
                    .disabled(!selected)
            }
        }
        .padding(2)
        .background(Color.tone, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .contain)
        .accessibilityLabel("剪贴板连接方式")
        .accessibilityValue("仅 USB")
        .accessibilityHint("Android 10 仅支持 USB 调试。")
    }
}

extension ConnectionView {
    var connectionModeControl: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelRule()
            Text("剪贴板连接方式")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.detail)
                .padding(.top, 12)
            modePicker.padding(.top, 6)
            Text(model.connectionModeHint)
                .font(.system(size: 12)).foregroundStyle(Color.detail)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6).padding(.bottom, 13)
        }
    }

    @ViewBuilder var modePicker: some View {
        if !coordinator.addingDevice && coordinator.binding?.supportsWireless == false {
            LockedUSBModePicker()
        } else {
            Picker("剪贴板连接方式", selection: SwiftUI.Binding(get: { coordinator.connectionMode },
                                                         set: model.setConnectionMode)) {
                ForEach(ConnectionMode.allCases, id: \.self) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityHint(model.connectionModeHint)
        }
        if let notice = model.usbNotice {
            Text(notice).foregroundStyle(Color.caution)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 6)
        }
    }

    var usbSearch: some View {
        let state = model.usbDiscovery
        let unbound = coordinator.addingDevice ? model.unboundUSBDevices : []
        let primaryDevices = (coordinator.addingDevice && !unbound.isEmpty) ? unbound : coordinator.usbDevices
        let boundDevices = (coordinator.addingDevice && !unbound.isEmpty)
            ? coordinator.usbDevices.filter { usb in coordinator.bindings.contains { $0.deviceID == usb.serial } }
            : []
        return PanelBody {
            PanelSymbol(state == .unauthorized ? "lock" : state == .mismatch ? "iphone.slash" : "cable.connector")
            Heading(state.title)
            Explanation(state.detail)
            ForEach(primaryDevices) { device in
                usbDeviceRow(device)
            }
            if !boundDevices.isEmpty {
                PanelRule()
                ForEach(boundDevices) { device in
                    HStack {
                        Text(model.displayName(forUSB: device))
                            .lineLimit(1)
                            .foregroundStyle(Color.detail)
                            .help(device.label)
                        Spacer()
                        Text("已绑定")
                            .font(.system(size: 12))
                            .foregroundStyle(Color.detail)
                            .fixedSize()
                    }
                    .accessibilityElement(children: .combine)
                    .padding(.vertical, 3)
                }
            }
            if state != .choose {
                Label("正在自动检测", systemImage: "arrow.triangle.2.circlepath")
                    .font(.system(size: 12)).foregroundStyle(Color.detail)
            }
            Button("改用无线调试", action: model.search).buttonStyle(PanelButton(.link))
        }
    }

    @ViewBuilder private func usbDeviceRow(_ device: USBDevice) -> some View {
        let hint = MenuModel.identifierHint(device.serial)
        if device.state == .authorized {
            Button { model.chooseUSB(device) } label: {
                HStack {
                    Text("选择 " + device.label).lineLimit(1).help(device.label)
                    if let hint { Text(hint).monospacedDigit().fixedSize() }
                }
            }
            .buttonStyle(PanelButton(.primary))
        } else {
            HStack {
                Text(device.label).lineLimit(1).help(device.label)
                if let hint { Text(hint).monospacedDigit().fixedSize() }
                Spacer()
                Text(device.state == .unauthorized ? "待授权" : "离线").foregroundStyle(Color.caution).fixedSize()
            }
            .accessibilityElement(children: .combine)
            .padding(.vertical, 5)
        }
    }
}
