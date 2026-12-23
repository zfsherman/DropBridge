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
        case .mismatch: "已接入的设备与绑定记录不符，不会向它发送文本。请接回原手机，或在连接设置中忘记原设备。"
        case .choose: "请核对设备名称和序列号尾号。选择后还需要确认是否开启同步。"
        case .verifying: "验证通过后，从下一次复制开始同步。"
        }
    }
}

extension MenuModel {
    var usbDiscovery: USBDiscovery {
        USBDiscovery(devices: coordinator.usbDevices, expectedID: coordinator.binding?.deviceID)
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
        case .mismatch: return "接入的 USB 设备与绑定记录不符，已忽略。"
        default: return nil
        }
    }
}

extension ConnectionView {
    var connectionModeControl: some View {
        VStack(alignment: .leading, spacing: 0) {
            PanelRule()
            modePicker.padding(.top, 12)
            Text(coordinator.connectionMode.hint)
                .font(.system(size: 12)).foregroundStyle(Color.detail)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 6).padding(.bottom, 13)
        }
    }

    @ViewBuilder var modePicker: some View {
        Picker("剪贴板连接方式", selection: SwiftUI.Binding(get: { coordinator.connectionMode },
                                                     set: model.setConnectionMode)) {
            ForEach(ConnectionMode.allCases, id: \.self) { mode in
                Text(mode.title).tag(mode)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityHint(coordinator.connectionMode.hint)
        if let notice = model.usbNotice {
            Text(notice).foregroundStyle(Color.caution)
                .fixedSize(horizontal: false, vertical: true).padding(.top, 6)
        }
    }

    var usbSearch: some View {
        let state = model.usbDiscovery
        return PanelBody {
            PanelSymbol(state == .unauthorized ? "lock" : state == .mismatch ? "iphone.slash" : "cable.connector")
            Heading(state.title)
            Explanation(state.detail)
            ForEach(coordinator.usbDevices) { device in
                usbDeviceRow(device)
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
