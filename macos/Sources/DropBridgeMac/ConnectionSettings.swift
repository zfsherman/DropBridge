import BridgeCore
import SwiftUI

struct ForgetCopy: Equatable {
    let title: String
    let impact: String
    let revocation = "如需撤销调试授权，请在手机的「开发者选项」中操作。"

    init(target: BridgeCore.Binding?, active: BridgeCore.Binding?, fallback: BridgeCore.Binding?,
         displayName: (BridgeCore.Binding) -> String = { $0.label }) {
        guard let target else {
            title = "忘记设备记录？"
            impact = "将清除此设备的连接记录和同步偏好，返回首次绑定页。"
            return
        }
        title = "忘记 \(displayName(target))？"
        if let active, active.deviceID != target.deviceID {
            let activeName = displayName(active)
            if active.autoSync {
                impact = "将移除此设备的绑定记录，不会中断当前 \(activeName) 的同步。"
            } else {
                impact = "将移除此设备的绑定记录，\(activeName) 的同步仍会保持关闭。"
            }
        } else if let fallback {
            impact = "将清除此设备的连接记录并切换到 \(displayName(fallback))，保持其原有同步开关状态。"
        } else {
            impact = "将清除此设备的连接记录和同步偏好，返回首次绑定页。"
        }
    }
}

extension ConnectionView {
    var settings: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !coordinator.bindings.isEmpty {
                Text("已绑定设备")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(Color.detail)
                    .padding(.top, 4)
                    .padding(.bottom, 4)
                ForEach(coordinator.bindings) { device in
                    boundDeviceRow(device)
                    PanelRule()
                }
                Button { model.beginAddingDevice() } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                            .accessibilityHidden(true)
                        Text("绑定新设备…")
                            .font(.system(size: 13, weight: .medium))
                    }
                    .foregroundStyle(Color.action)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .contentShape(Rectangle())
                }
                PanelRule()
            }
            if let device = coordinator.binding {
                statusRow("当前状态", value: model.statusTitle)
                PanelRule()
                detailRow("同步方向", value: "Mac → " + device.label)
                connectionModeControl
                preference
            }
            PanelRule()
            settingsLink("同步与隐私", symbol: "checkmark.shield", page: .privacy)
            PanelRule()
            settingsLink("adb 路径", symbol: "terminal", page: .adb)
            PanelRule()
            Button("退出 DropBridge") { NSApp.terminate(nil) }.frame(minHeight: 40)
        }
        .padding(.horizontal, 18).padding(.bottom, 12)
    }

    private func boundDeviceRow(_ device: BridgeCore.Binding) -> some View {
        let isActive = device.deviceID == coordinator.activeDeviceID && !coordinator.addingDevice
        let hint = MenuModel.identifierHint(device.deviceID)
        let status = model.deviceRowStatus(for: device)
        let subtitle = [status, hint].compactMap { $0 }.joined(separator: " · ")
        return HStack(spacing: 8) {
            Button {
                model.switchDevice(to: device.deviceID)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Color.action)
                        .opacity(isActive ? 1 : 0)
                        .frame(width: 14)
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(device.label)
                            .font(.system(size: 13.5, weight: .semibold))
                            .foregroundStyle(Color.ink)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .help(device.label)
                        Text(subtitle)
                            .font(.system(size: 11.5))
                            .monospacedDigit()
                            .foregroundStyle(Color.detail)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer(minLength: 4)
                }
                .frame(maxWidth: .infinity, minHeight: 53, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isActive ? "\(device.label)，当前设备，\(subtitle)" : "切换到 \(device.label)，\(subtitle)")
            .accessibilityAddTraits(isActive ? .isSelected : [])

            forgetButton(for: device, hint: hint)
        }
    }

    func forgetButtonLabel() -> some View {
        Text("忘记…")
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.detail)
            .frame(minWidth: 44, minHeight: 32, alignment: .trailing)
            .contentShape(Rectangle())
    }

    private func forgetButton(for device: BridgeCore.Binding, hint: String?) -> some View {
        Button {
            model.openForget(deviceID: device.deviceID)
        } label: {
            forgetButtonLabel()
        }
        .buttonStyle(.plain)
        .accessibilityLabel("忘记 \(device.label)" + (hint.map { "，\($0)" } ?? ""))
    }

    private func statusRow(_ label: String, value: String) -> some View {
        let dotColor: Color = switch coordinator.state {
        case .ready: .connectionDot
        case .disabled: .secondaryIcon
        case .connecting: .action
        default: .caution
        }
        return HStack(spacing: 8) {
            Text(label).fixedSize()
            Spacer()
            HStack(spacing: 5) {
                Circle().fill(dotColor).frame(width: 6.5, height: 6.5).accessibilityHidden(true)
                Text(value).foregroundStyle(Color.detail).multilineTextAlignment(.trailing)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .accessibilityElement(children: .combine)
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).fixedSize()
            Spacer()
            Text(value).foregroundStyle(Color.detail).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
        .frame(minHeight: 40)
        .accessibilityElement(children: .combine)
    }

    private func settingsLink(_ title: String, symbol: String, page: MenuModel.Page) -> some View {
        Button { model.open(page) } label: {
            HStack(spacing: 10) {
                Image(systemName: symbol).accessibilityHidden(true)
                Text(title).foregroundStyle(Color.ink)
                Spacer()
                Image(systemName: "chevron.right").accessibilityHidden(true)
            }
            .frame(minHeight: 33)
        }
    }

    var privacy: some View {
        PanelBody {
            PanelSymbol("checkmark.shield")
            Heading("文本只会自动同步到已选手机")
            Explanation("开启后，Mac 新复制的文本会覆盖手机剪贴板。连接中断时不缓存，重新连接后不补发。")
            Explanation("不保留正文或历史。跳过带有敏感标记的内容，但未标记的密码和验证码仍可能发送。复制前建议先关闭同步。")
            Explanation("关闭后停止读取新内容，不清空手机剪贴板。已经发出的最后一条仍可能写入。")
            Explanation("调试授权范围超出剪贴板。在手机的「开发者选项」中，可撤销 USB 调试授权，或在「无线调试」中忘记这台 Mac。")
        }
    }
}

struct ForgetConfirmation: View {
    let model: MenuModel
    @FocusState private var cancelFocused: Bool

    var body: some View {
        let target = model.forgetTarget
        let fallback = target.flatMap { model.coordinator.nextDeviceAfterForgetting($0.deviceID) }
        let copy = ForgetCopy(target: target, active: model.coordinator.binding, fallback: fallback,
                              displayName: model.displayName(for:))
        return PanelBody {
            Heading(copy.title)
            Explanation(copy.impact)
            Explanation(copy.revocation)
            Button("忘记设备", role: .destructive, action: model.forget)
                .buttonStyle(PanelButton(.destructive)).padding(.top, 5)
            Button("取消", action: model.back)
                .buttonStyle(PanelButton(.secondary))
                .focused($cancelFocused).keyboardShortcut(.defaultAction)
        }
        .defaultFocus($cancelFocused, true)
        .onAppear { cancelFocused = true }
    }
}

struct AddressForm: View {
    @Bindable var model: MenuModel
    let chooseADB: () -> Void
    private enum Field { case address, code, adb }
    @FocusState private var focus: Field?

    var body: some View {
        PanelBody {
            switch model.page {
            case .adb: adb
            case .pair: pair
            default: manual
            }
            if let error = model.validationError {
                Text(error).foregroundStyle(Color.failure).fixedSize(horizontal: false, vertical: true)
            }
            Button(submitTitle, action: submit)
                .buttonStyle(PanelButton(.primary)).keyboardShortcut(.defaultAction).padding(.top, 5)
            if model.page == .manual {
                Button("需要配对？使用配对码") { model.open(.pair) }.buttonStyle(PanelButton(.link))
            }
        }
        .textFieldStyle(.roundedBorder)
        .controlSize(.large)
        .onChange(of: model.page, initial: true) { _, page in focus = page == .adb ? .adb : .address }
    }

    @ViewBuilder private var manual: some View {
        PanelSymbol("wifi")
        Heading("输入连接地址")
        Explanation("查看手机「无线调试」详情页的「IP 地址和端口」。这里使用连接端口，请勿填写配对弹窗里的端口。")
        Text("IP 地址和端口").fontWeight(.semibold)
        TextField("IP 地址和端口", text: $model.connectionAddress, prompt: Text("IPv4:端口"))
            .focused($focus, equals: .address).onSubmit(submit)
    }

    @ViewBuilder private var pair: some View {
        PanelSymbol("lock")
        Heading("使用手机提供的配对码")
        Explanation("打开「无线调试 → 使用配对码配对设备」。输入弹窗里的配对地址和 6 位码。配对后会重新查找手机。")
        Text("配对地址").fontWeight(.semibold)
        TextField("配对地址", text: $model.pairingAddress, prompt: Text("IPv4:配对端口"))
            .focused($focus, equals: .address).onSubmit { focus = .code }
        Text("配对码").fontWeight(.semibold)
        SecureField("配对码", text: $model.code, prompt: Text("6 位数字"))
            .focused($focus, equals: .code).onSubmit(submit)
    }

    @ViewBuilder private var adb: some View {
        PanelSymbol("terminal")
        Heading("使用已安装的 adb")
        Explanation("请选择 Android SDK 中的 platform-tools/adb。留空恢复自动查找。")
        TextField("adb 路径", text: $model.adbPath, prompt: Text("自动查找"))
            .focused($focus, equals: .adb).onSubmit(submit)
        Button("选择可执行文件…", action: chooseADB).buttonStyle(PanelButton(.secondary))
    }

    private var submitTitle: String {
        switch model.page {
        case .adb: model.needsADB ? "保存并重试" : "保存"
        case .pair: "配对"
        default: "连接"
        }
    }

    private func submit() {
        switch model.page {
        case .adb: model.saveADBPath()
        case .pair: model.submitPairing()
        case .manual: model.submitAddress()
        default: break
        }
    }
}
