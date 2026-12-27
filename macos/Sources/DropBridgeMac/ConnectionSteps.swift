import BridgeCore
import SwiftUI

struct ConsentCopy: Equatable {
    let channelNote: String
    let returnNote: String?

    init(proposed: BridgeCore.Binding?, addingDevice: Bool, original: BridgeCore.Binding?,
         displayName: (BridgeCore.Binding) -> String = { $0.label }) {
        if proposed?.supportsWireless == false {
            channelNote = "此设备为 Android 10，将通过 USB 调试同步。"
        } else {
            channelNote = "默认优先使用 USB，拔线后会尝试通过 Wi-Fi 连接同一台手机。可在连接设置中更改。"
        }
        if addingDevice, let original {
            let originalName = displayName(original)
            returnNote = original.autoSync
                ? "\(originalName) 的同步已暂停，返回后恢复。"
                : "返回后，\(originalName) 的同步仍会保持关闭。"
        } else {
            returnNote = nil
        }
    }
}

extension ConnectionView {
    var firstConnection: some View {
        PanelBody {
            DeviceRoute(name: coordinator.addingDevice ? "新手机" : name, mode: .offline).padding(.bottom, 8)
            Heading(coordinator.addingDevice ? "选择连接方式" : "将 Mac 复制的文本发到手机")
            Explanation("支持运行 Android 10 及以上的真机（Android 10 仅支持 USB，Android 11 及以上同时支持无线调试）。请在手机的「开发者选项」中开启对应的调试方式。")
            Button(action: model.searchUSB) {
                Label(coordinator.addingDevice ? "通过 USB 连接" : "USB 调试 · 使用数据线", systemImage: SyncChannel.usb.symbol)
            }
            .buttonStyle(PanelButton(.primary)).padding(.top, 5)
            .keyboardShortcut(.defaultAction)
            Button(action: model.search) {
                Label(coordinator.addingDevice ? "通过无线调试连接" : "无线调试 · 查找手机", systemImage: SyncChannel.wifi.symbol)
            }
            .buttonStyle(PanelButton(.secondary))
            addressOptions
            if coordinator.addingDevice, let original = coordinator.binding {
                returnHint(original: original)
            } else {
                Explanation("调试权限超出剪贴板范围。请只授权自己的 Mac，无线连接时请使用同一可信 Wi-Fi。")
            }
        }
    }

    private var addressOptions: some View {
        HStack(spacing: 6) {
            Button("输入地址") { model.open(.manual) }
            Button("使用配对码") { model.open(.pair) }
        }
        .buttonStyle(PanelButton(.link))
    }

    private func returnHint(original: BridgeCore.Binding) -> some View {
        let originalName = model.displayName(for: original)
        let note = original.autoSync
            ? "\(originalName) 的同步已暂停，返回后恢复。"
            : "返回后，\(originalName) 的同步仍会保持关闭。"
        return VStack(alignment: .leading, spacing: 8) {
            PanelRule()
            Label(note, systemImage: "arrow.uturn.backward")
                .font(.system(size: 12))
                .foregroundStyle(Color.detail)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.top, 2)
    }

    var candidates: some View {
        let list = coordinator.candidates
        return PanelBody {
            DeviceRoute(name: list.count == 1 ? list[0].label : "Android", mode: .candidate, channel: .wifi)
                .padding(.bottom, 8)
            Heading("发现附近的手机")
            Explanation("请核对手机名称、标识尾号和无线调试地址。连接后还需要确认接收设备。")
            ForEach(list) { device in
                Button { model.choose(device.endpoint) } label: {
                    VStack(spacing: 4) {
                        Text("选择 " + device.label).lineLimit(1).help(device.label)
                        let address = "\(device.endpoint.host):\(device.endpoint.port)"
                        let hint = MenuModel.identifierHint(device.hint)
                        Text([hint, address].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 12)).monospacedDigit()
                    }
                }
                .buttonStyle(PanelButton(list.count == 1 ? .primary : .secondary))
            }
            addressOptions
        }
    }

    var progress: some View {
        let usb = coordinator.channel == .usb
        let title = if coordinator.state == .searching {
            model.pairing ? "配对成功，正在查找手机…" : "正在通过 Wi-Fi 查找手机…"
        } else {
            model.pairing ? "正在配对…" : "正在验证手机…"
        }
        return PanelBody {
            DeviceRoute(name: name, mode: .busy, channel: coordinator.channel).padding(.bottom, 8)
            Heading(title)
            Explanation(usb ? "请保持数据线连接，并在手机上允许 USB 调试。" : "请将手机与 Mac 连到同一可信 Wi-Fi，解锁手机并打开「无线调试」。")
            Button("取消", action: model.cancelConnection)
                .buttonStyle(PanelButton(.secondary)).padding(.top, 5)
            if model.showWirelessOptions && coordinator.state == .searching { addressOptions }
        }
    }

    var consent: some View {
        let copy = ConsentCopy(proposed: coordinator.proposed,
                               addingDevice: coordinator.addingDevice,
                               original: coordinator.binding,
                               displayName: model.displayName(for:))
        return PanelBody {
            PanelSymbol("checkmark.shield")
            Heading("允许发到 " + name + " 吗？")
            if let channel = coordinator.channel {
                Label(channel.title + " · 已验证设备", systemImage: channel.symbol)
                    .foregroundStyle(Color.success).fontWeight(.semibold)
            }
            if let hint = MenuModel.identifierHint(coordinator.proposed?.deviceID) {
                Text("请核对接收手机的序列号" + hint + "。")
                    .foregroundStyle(Color.detail).lineSpacing(4)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(minHeight: 21, alignment: .leading)
            }
            Explanation(copy.channelNote)
            Explanation("开启后，Mac 新复制的纯文本会覆盖手机剪贴板。下次启动连上这台手机会自动继续。")
            Explanation("会跳过已标记的敏感内容，但未标记的验证码和密码仍可能发送。")
            if let returnNote = copy.returnNote {
                PanelRule()
                Label(returnNote, systemImage: "arrow.uturn.backward")
                    .font(.system(size: 12))
                    .foregroundStyle(Color.detail)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Button("开启自动同步") { model.confirm(autoSync: true) }
                .buttonStyle(PanelButton(.primary)).padding(.top, 5)
            Button("仅记住设备，暂不开启") { model.confirm(autoSync: false) }
                .buttonStyle(PanelButton(.secondary))
        }
    }

    func recovery(_ problem: Problem) -> some View {
        let message = Recovery(problem, clipboardDenied: model.clipboardDenied, channel: coordinator.channel)
        return PanelBody {
            if problem == .notFound {
                DeviceRoute(name: name, mode: .offline, channel: coordinator.channel).padding(.bottom, 8)
            } else {
                PanelSymbol(message.symbol)
            }
            Heading(message.title)
            Explanation(message.explanation)
            if coordinator.delivery == .unknown {
                Text("最近一次写入未能确认，请在恢复后重新复制。").foregroundStyle(Color.caution)
            }
            if coordinator.binding != nil && !coordinator.addingDevice { modePicker }
            VStack(spacing: 7) {
                recoveryActions(problem)
                if coordinator.addingDevice {
                    Button("取消绑定", action: model.cancelConnection).buttonStyle(PanelButton(.secondary))
                } else if coordinator.binding != nil {
                    Button("关闭自动同步") { model.setAutoSync(false) }.buttonStyle(PanelButton(.secondary))
                }
            }
            .buttonStyle(PanelButton(.primary)).padding(.top, 5)
        }
    }

    @ViewBuilder private func recoveryActions(_ problem: Problem) -> some View {
        switch problem {
        case .missingADB:
            Button("设置 adb 路径") { model.open(.adb) }
            Button("重新查找", action: model.retryConnection).buttonStyle(PanelButton(.link))
        case .storage:
            Button("重新读取", action: coordinator.launch)
            Button("清除设备记录…") { model.open(.forget) }.buttonStyle(PanelButton(.secondary))
        case .authorization, .pairing:
            if model.showWirelessOptions {
                Button("使用新的配对码") { model.open(.pair) }
                Button("重新查找", action: model.retryConnection).buttonStyle(PanelButton(.link))
                Button("输入连接地址") { model.open(.manual) }.buttonStyle(PanelButton(.link))
            } else {
                Button("授权后重试", action: model.retryConnection)
            }
        case .permission:
            Button("授权后重试", action: model.retryConnection)
        case .missingAgent, .incompatible:
            Button("重试", action: model.retryConnection)
        default:
            Button("重新查找", action: model.retryConnection)
            if model.showWirelessOptions { addressOptions }
        }
    }
}
