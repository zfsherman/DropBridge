import BridgeCore
import SwiftUI

extension ConnectionView {
    var firstConnection: some View {
        PanelBody {
            DeviceRoute(name: name, mode: .offline).padding(.bottom, 8)
            Heading("连接 Android 手机以同步文本")
            Explanation("让 Mac 和手机连到同一个可信 Wi-Fi。")
            PanelRule()
            HStack(alignment: .top, spacing: 9) {
                Image(systemName: "iphone").font(.system(size: 16)).accessibilityHidden(true)
                Explanation("在手机的「设置 → 系统 → 开发者选项」里打开「无线调试」。")
            }
            Explanation("调试授权范围超出剪贴板。请只在自己的电脑和可信网络上使用。")
            Button("查找手机", action: model.search).buttonStyle(PanelButton(.primary))
                .keyboardShortcut(.defaultAction).padding(.top, 5)
            addressOptions
        }
    }

    private var addressOptions: some View {
        HStack(spacing: 6) {
            Button("输入地址") { model.open(.manual) }
            Button("使用配对码") { model.open(.pair) }
        }
        .buttonStyle(PanelButton(.link))
    }

    var candidates: some View {
        let list = coordinator.candidates
        return PanelBody {
            DeviceRoute(name: list.count == 1 ? list[0].label : "Android", mode: .connected).padding(.bottom, 8)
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
        let known = coordinator.binding != nil
        let title = if known {
            "正在连接 " + name + "…"
        } else if coordinator.state == .searching {
            "正在查找附近的手机…"
        } else {
            model.pairing ? "正在配对…" : "正在验证手机…"
        }
        return PanelBody {
            DeviceRoute(name: name, mode: .busy).padding(.bottom, 8)
            Heading(title)
            Explanation("请保持手机解锁，并打开无线调试。")
            Button(known ? "停止重连并关闭同步" : "取消", action: coordinator.cancel)
                .buttonStyle(PanelButton(.secondary)).padding(.top, 5)
            if coordinator.state == .searching { addressOptions }
        }
    }

    var consent: some View {
        PanelBody {
            PanelSymbol("checkmark.shield")
            Heading("允许发到 " + name + " 吗？")
            if let hint = MenuModel.identifierHint(coordinator.proposed?.deviceID) {
                Explanation("已验证设备，标识" + hint + "。请核对接收手机。")
            }
            Explanation("每次复制纯文本都会覆盖手机剪贴板。下次启动连上这台手机会自动继续。")
            Explanation("会跳过已标记的敏感内容，但未标记的验证码和密码仍可能发送。")
            Button("开启自动同步") { model.confirm(autoSync: true) }
                .buttonStyle(PanelButton(.primary)).padding(.top, 5)
            Button("仅记住设备，暂不开启") { model.confirm(autoSync: false) }
                .buttonStyle(PanelButton(.secondary))
        }
    }

    var interrupted: some View {
        PanelBody {
            DeviceRoute(name: name, mode: .offline).padding(.bottom, 8)
            Heading("与 " + name + " 的连接中断")
            if coordinator.delivery == .unknown {
                Text("未能确认写入，请在连接恢复后重新复制。").foregroundStyle(Color.caution)
            }
            Explanation("已停止读取剪贴板。连接恢复后，从下一次复制开始同步。")
            Button("立即重连", action: model.search).buttonStyle(PanelButton(.primary)).padding(.top, 5)
            Button("关闭自动同步") { model.setAutoSync(false) }.buttonStyle(PanelButton(.secondary))
            Button("手动输入地址") { model.open(.manual) }.buttonStyle(PanelButton(.link))
            Label("稍后将自动重试", systemImage: "arrow.triangle.2.circlepath")
                .font(.system(size: 12)).foregroundStyle(Color.detail)
        }
    }

    func recovery(_ problem: Problem) -> some View {
        let message = Recovery(problem, clipboardDenied: model.clipboardDenied)
        return PanelBody {
            if problem == .notFound {
                DeviceRoute(name: name, mode: .offline).padding(.bottom, 8)
            } else {
                PanelSymbol(message.symbol)
            }
            Heading(message.title)
            Explanation(message.explanation)
            if coordinator.delivery == .unknown {
                Text("最近一次写入未能确认，请在恢复后重新复制。").foregroundStyle(Color.caution)
            }
            VStack(spacing: 7) {
                recoveryActions(problem)
                if coordinator.binding != nil {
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
            Button("重新查找", action: model.search).buttonStyle(PanelButton(.link))
        case .storage:
            Button("重新读取", action: coordinator.launch)
            Button("清除设备记录…") { model.open(.forget) }.buttonStyle(PanelButton(.secondary))
        case .authorization, .pairing:
            Button("使用新的配对码") { model.open(.pair) }
            Button("重新查找", action: model.search).buttonStyle(PanelButton(.link))
            Button("输入连接地址") { model.open(.manual) }.buttonStyle(PanelButton(.link))
        case .permission:
            Button("授权后重试", action: model.search)
        case .missingAgent, .incompatible:
            Button("重试", action: model.search)
        default:
            Button("重新查找", action: model.search)
            addressOptions
        }
    }
}
