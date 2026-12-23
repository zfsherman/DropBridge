import BridgeCore
import SwiftUI

struct ConnectionView: View {
    @Bindable var model: MenuModel
    let icon: NSImage
    let chooseADB: () -> Void
    let close: () -> Void
    let resize: (CGSize) -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var height: CGFloat = 402
    @State private var visible = false

    var coordinator: Coordinator { model.coordinator }
    var name: String { coordinator.binding?.label ?? coordinator.proposed?.label ?? "Android" }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                header
                content
            }
            .frame(width: 324, alignment: .leading)
            .fixedSize(horizontal: false, vertical: true)
            .onGeometryChange(for: CGFloat.self) { $0.size.height.rounded(.up) } action: { contentHeight in
                let available = (NSScreen.main?.visibleFrame.height ?? 800) - 48
                height = min(contentHeight, available)
                resize(CGSize(width: 324, height: height))
            }
        }
        .scrollBounceBehavior(.basedOnSize)
        .frame(width: 324, height: height)
        .foregroundStyle(Color.ink)
        .font(.system(size: 13))
        .tint(Color.action)
        .buttonStyle(PanelButton(.plain))
        .background(Color.surface.opacity(reduceTransparency || contrast == .increased ? 1 : 0.96))
        .opacity(visible ? 1 : 0.1)
        .offset(y: visible || reduceMotion ? 0 : -4)
        .onAppear {
            withAnimation(reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.18)) {
                visible = true
            }
        }
        .onDisappear { visible = false }
        .onExitCommand(perform: backTitle == nil ? close : nil)
    }

    @ViewBuilder private var content: some View {
        switch model.page {
        case .home:
            home
            PanelRule()
            QuickShareLink(model: model)
            switch coordinator.state {
            case .disabled, .ready, .locked:
                PanelRule()
                footer
            default: EmptyView()
            }
        case .quickShare: QuickSharePage(model: model.quickShare, icon: icon)
        case .settings: settings
        case .privacy: privacy
        case .manual, .pair, .adb: AddressForm(model: model, chooseADB: chooseADB)
        case .forget: ForgetConfirmation(model: model)
        }
    }

    private var backTitle: String? {
        switch model.page {
        case .home:
            guard coordinator.binding == nil else { return nil }
            switch coordinator.state {
            case .searching: return coordinator.candidates.isEmpty ? "查找手机" : "选择设备"
            case .connecting: return model.pairing ? "首次配对" : "连接手机"
            case .confirming: return "确认接收设备"
            case .blocked(.storage): return nil
            case .blocked: return "连接手机"
            default: return nil
            }
        case .quickShare: return "快速分享"
        case .settings: return "连接设置"
        case .privacy: return "同步与隐私"
        case .manual: return "手动连接"
        case .pair: return "使用配对码"
        case .adb: return "adb 路径"
        case .forget: return "设备管理"
        }
    }

    private var header: some View {
        HStack(spacing: 9) {
            if let backTitle {
                Button(action: model.back) {
                    Image(systemName: "chevron.left").font(.system(size: 15, weight: .medium)).frame(width: 18)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("返回")
                .help("返回")
                Text(backTitle).accessibilityAddTraits(.isHeader)
            } else {
                Image(nsImage: icon).resizable().frame(width: 26, height: 26).accessibilityHidden(true)
                Text("DropBridge").accessibilityAddTraits(.isHeader)
                Spacer()
                Button { model.open(.settings) } label: {
                    Image(systemName: "gearshape").font(.system(size: 17)).frame(width: 19)
                }
                .keyboardShortcut(",", modifiers: .command)
                .accessibilityLabel("连接设置")
                .help("连接设置")
            }
        }
        .font(.system(size: 16, weight: .semibold))
        .padding(.leading, backTitle == nil ? 17 : 11)
        .padding(.trailing, 13)
        .padding(.top, 3)
        .frame(height: 54)
    }

    @ViewBuilder private var home: some View {
        switch coordinator.state {
        case .unbound: firstConnection
        case .searching where coordinator.binding == nil && !coordinator.candidates.isEmpty: candidates
        case .searching, .connecting: progress
        case .confirming: consent
        case .interrupted: interrupted
        case .blocked(let problem): recovery(problem)
        case .asleep: Heading("等待 Mac 唤醒").padding(18)
        case .disabled, .ready, .locked: dashboard
        }
    }

    @ViewBuilder private var dashboard: some View {
        let state = coordinator.state
        let active = coordinator.binding?.autoSync == true
        let color: Color = state == .ready ? .success : state == .locked ? .caution : .detail
        VStack(spacing: 0) {
            DeviceRoute(name: name, mode: active ? (state == .locked ? .locked : .connected) : .paused)
                .padding(.top, 13).padding(.bottom, 14)
            HStack(spacing: 6) {
                Circle().fill(color).frame(width: 7, height: 7).accessibilityHidden(true)
                Text(state.statusTitle).fontWeight(.semibold)
            }
            .foregroundStyle(color)
            .padding(.bottom, 18)
            preference
            PanelRule()
            if state == .locked {
                activityRow("请解锁 " + name, detail: "已停止读取剪贴板。解锁后请重新复制。", symbol: "lock", color: .caution)
            } else {
                let result = Activity(coordinator.delivery, name: name, enabled: active)
                activityRow(result.title, detail: result.detail, symbol: result.symbol, color: result.color)
            }
        }
        .padding(.horizontal, 18)
    }

    private func activityRow(_ title: String, detail: String, symbol: String, color: Color) -> some View {
        HStack(spacing: 10) {
            Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(color).frame(width: 18)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                Text(title).fontWeight(.semibold).lineLimit(1).help(title)
                Text(detail).font(.system(size: 12)).foregroundStyle(Color.detail).monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, minHeight: 68, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    var preference: some View {
        let enabled = coordinator.binding?.autoSync == true
        let target = name.count > 14 ? "这台手机" : " " + name + " "
        let description = enabled ? "下次启动，连上\(target)就会继续。" : "下次启动时也会保持关闭。"
        return VStack(alignment: .leading, spacing: 0) {
            PanelRule()
            HStack {
                Text("自动同步文本").font(.system(size: 15, weight: .semibold)).accessibilityHidden(true)
                Spacer()
                Toggle("自动同步文本", isOn: SwiftUI.Binding(get: { coordinator.binding?.autoSync == true },
                                                          set: model.setAutoSync))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(Color(rgb: 0x0369a1))
                    .accessibilityHint(description)
            }
            .frame(minHeight: 26)
            .padding(.top, 14)
            Explanation(description).padding(.top, 5).padding(.bottom, 14)
        }
    }

    private var footer: some View {
        HStack {
            Button { model.open(.privacy) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.shield").accessibilityHidden(true)
                    Text("同步与隐私")
                }
            }
            Spacer()
            Button("退出 DropBridge") { NSApp.terminate(nil) }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
    }
}

struct PanelBody<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 18)
    }
}

struct Heading: View {
    let title: String
    init(_ title: String) { self.title = title }

    var body: some View {
        Text(title).font(.system(size: 18, weight: .semibold))
            .fixedSize(horizontal: false, vertical: true).accessibilityAddTraits(.isHeader)
    }
}

struct Explanation: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text).foregroundStyle(Color.detail).lineSpacing(4)
            .fixedSize(horizontal: false, vertical: true)
            .frame(minHeight: 21, alignment: .leading)
    }
}

struct PanelSymbol: View {
    let symbol: String
    init(_ symbol: String) { self.symbol = symbol }

    var body: some View {
        Image(systemName: symbol).font(.system(size: 31, weight: .regular)).foregroundStyle(Color.action)
            .frame(height: 50).accessibilityHidden(true)
    }
}
