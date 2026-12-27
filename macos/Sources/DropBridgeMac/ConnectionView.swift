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
    @State private var height: CGFloat = 296
    @State private var visible = false

    var coordinator: Coordinator { model.coordinator }
    var name: String {
        if coordinator.addingDevice { return coordinator.proposed?.label ?? "Android 手机" }
        return coordinator.binding?.label ?? coordinator.proposed?.label ?? "Android 手机"
    }

    var body: some View {
        ScrollView {
            panelContent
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
            withAnimation(reduceMotion ? nil : .timingCurve(0.23, 1, 0.32, 1, duration: 0.16)) {
                visible = true
            }
        }
        .onDisappear { visible = false }
        .onChange(of: coordinator.state) { _, newState in
            switch newState {
            case .ready, .locked, .disabled, .interrupted:
                model.refreshUSBIfOpen()
            default:
                break
            }
        }
        .onExitCommand(perform: backTitle == nil ? close : nil)
    }

    var panelContent: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            content
        }
        .frame(width: 324, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            if model.page == .home && model.showsDevicePanel {
                DevicePanelBackground()
            }
        }
    }

    @ViewBuilder private var content: some View {
        switch model.page {
        case .home:
            if model.showsDevicePanel {
                DevicePanel(model: model)
            } else {
                connectionFlow
                PanelRule()
                QuickShareLink(model: model).padding(.horizontal, 18)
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
            guard coordinator.binding == nil || coordinator.addingDevice else { return nil }
            switch coordinator.state {
            case .unbound: return coordinator.addingDevice ? "绑定新设备" : nil
            case .searching:
                if coordinator.channel == .usb { return "USB 调试" }
                return coordinator.candidates.isEmpty ? "无线调试" : "选择设备"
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

    @ViewBuilder private var header: some View {
        if let backTitle {
            HStack(spacing: 9) {
                Button(action: model.back) {
                    Image(systemName: "chevron.left").font(.system(size: 15, weight: .medium)).frame(width: 18)
                }
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("返回")
                .help("返回")
                Text(backTitle).accessibilityAddTraits(.isHeader)
            }
            .font(.system(size: 16, weight: .semibold))
            .padding(.leading, 11)
            .frame(height: 50)
        } else {
            HStack(spacing: 7) {
                Image(nsImage: icon).resizable().interpolation(.high)
                    .frame(width: 20, height: 20).accessibilityHidden(true)
                Text("DropBridge").font(.system(size: 14, weight: .semibold)).accessibilityAddTraits(.isHeader)
                Spacer()
                Button { model.open(.settings) } label: {
                    Image(systemName: "gearshape").font(.system(size: 16, weight: .medium))
                        .foregroundStyle(Color.detail).frame(width: 30, height: 30)
                }
                .buttonStyle(PanelActionStyle())
                .keyboardShortcut(",", modifiers: .command)
                .accessibilityLabel("连接设置")
                .help("连接设置")
            }
            .padding(.leading, 17).padding(.trailing, 11)
            .padding(.top, 8).frame(height: 44)
        }
    }

    @ViewBuilder private var connectionFlow: some View {
        switch coordinator.state {
        case .unbound: firstConnection
        case .searching where coordinator.channel == .usb:
            if let problem = coordinator.usbProblem { recovery(problem) }
            else { usbSearch }
        case .searching where (coordinator.binding == nil || coordinator.addingDevice) && !coordinator.candidates.isEmpty: candidates
        case .searching, .connecting: progress
        case .confirming: consent
        case .blocked(let problem): recovery(problem)
        case .asleep: Heading("等待 Mac 唤醒").padding(18)
        case .disabled, .ready, .locked, .interrupted: EmptyView()
        }
    }

    var preference: some View {
        let enabled = coordinator.binding?.autoSync == true
        let target = name.count > 14 ? "这台手机" : " " + name + " "
        let description = enabled ? "下次启动，连上\(target)就会继续。" : "下次启动时也会保持关闭。"
        return VStack(alignment: .leading, spacing: 0) {
            PanelRule()
            HStack {
                Text("剪贴板同步").font(.system(size: 15, weight: .semibold)).accessibilityHidden(true)
                Spacer()
                Toggle("剪贴板同步", isOn: SwiftUI.Binding(get: { coordinator.binding?.autoSync == true },
                                                          set: model.setAutoSync))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(.blue)
                    .accessibilityHint(description)
            }
            .frame(minHeight: 26)
            .padding(.top, 14)
            Explanation(description).padding(.top, 5).padding(.bottom, 14)
        }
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
