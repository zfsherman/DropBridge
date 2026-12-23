import SwiftUI

extension ConnectionView {
    var settings: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let device = coordinator.binding {
                HStack(spacing: 8) {
                    Image(systemName: "iphone").accessibilityHidden(true)
                    Text(device.label).font(.system(size: 14, weight: .semibold))
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    if let hint = MenuModel.identifierHint(device.deviceID) {
                        Text(hint).font(.system(size: 12)).foregroundStyle(Color.detail).fixedSize()
                    }
                }
                .padding(.vertical, 12)
                PanelRule()
                detailRow("连接方式", value: coordinator.state.statusTitle)
                PanelRule()
                detailRow("同步方向", value: "Mac → " + device.label)
                preference
            }
            PanelRule()
            settingsLink("同步与隐私", symbol: "checkmark.shield", page: .privacy)
            PanelRule()
            settingsLink("adb 路径", symbol: "terminal", page: .adb)
            PanelRule()
            if coordinator.binding != nil {
                Button { model.open(.forget) } label: {
                    Text("忘记这台设备…").foregroundStyle(Color.failure)
                }
                .frame(minHeight: 43)
                PanelRule()
            }
            Button("退出 DropBridge") { NSApp.terminate(nil) }.frame(minHeight: 43)
        }
        .padding(.horizontal, 18).padding(.bottom, 12)
    }

    private func detailRow(_ label: String, value: String) -> some View {
        HStack(spacing: 8) {
            Text(label).fixedSize()
            Spacer()
            Text(value).foregroundStyle(Color.detail).multilineTextAlignment(.trailing)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, 6)
        .frame(minHeight: 43)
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
            Heading("只发给你选中的手机")
            Explanation("开启后，Mac 新复制的文本会覆盖手机剪贴板。连接中断时不缓存，重新连接后不补发。")
            Explanation("不保留正文或历史。跳过带有敏感标记的内容，但未标记的密码和验证码仍可能发送。复制前建议先关闭同步。")
            Explanation("关闭后停止读取新内容，不清空手机剪贴板。已经发出的最后一条仍可能写入。")
            Explanation("调试授权范围超出剪贴板。要撤销授权，请在手机的「无线调试」中忘记这台 Mac。")
        }
    }
}

struct ForgetConfirmation: View {
    let model: MenuModel
    @FocusState private var cancelFocused: Bool

    var body: some View {
        PanelBody {
            Heading("忘记" + (model.coordinator.binding.map { " " + $0.label } ?? "设备记录") + "？")
            Explanation("将清除这台手机的连接记录和同步偏好。下次需要重新选择。手机上的无线调试授权需在系统设置中单独撤销。")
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
        Button("选择可执行文件…", action: chooseFile).buttonStyle(PanelButton(.secondary))
    }

    private var submitTitle: String {
        switch model.page {
        case .adb: model.coordinator.state == .blocked(.missingADB) ? "保存并重试" : "保存"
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

    private func chooseFile() {
        guard let window = NSApp.keyWindow else { return }
        let panel = NSOpenPanel()
        panel.title = "选择 Android SDK 中的 adb"
        panel.prompt = "选择"
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.beginSheetModal(for: window) { result in
            guard result == .OK, let url = panel.url else { return }
            model.adbPath = url.path
        }
    }
}
