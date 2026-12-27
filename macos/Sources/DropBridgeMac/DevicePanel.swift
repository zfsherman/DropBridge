import BridgeCore
import SwiftUI

extension MenuModel {
    /// Keep the same controls in place through reconnection. Onboarding, adding a
    /// new device, and problems that require a decision use dedicated pages.
    var showsDevicePanel: Bool {
        guard coordinator.binding != nil, !coordinator.addingDevice else { return false }
        switch coordinator.state {
        case .ready, .disabled, .locked, .connecting, .interrupted: return true
        case .searching: return coordinator.channel != .usb || coordinator.usbProblem == nil
        default: return false
        }
    }

    var deviceStatus: String {
        switch coordinator.state {
        case .disabled: "同步已关闭"
        case .searching where coordinator.channel == .usb && coordinator.connectionMode == .automatic:
            "正在检测连接…"
        default: statusTitle
        }
    }

    var clipboardStatus: String {
        if coordinator.delivery == .unknown { return "写入未确认，请检查手机" }
        switch coordinator.state {
        case .disabled: return "已停止读取剪贴板"
        case .locked: return "解锁手机后请重新复制"
        case .interrupted: return "正在自动重连"
        case .searching, .connecting: return "连接后请重新复制"
        case .ready: return activity.detail
        default: return "同步已暂停"
        }
    }

    var activity: Activity {
        Activity(coordinator.delivery, name: coordinator.binding?.label ?? "手机",
                 enabled: coordinator.binding?.autoSync == true)
    }

    var deviceNotice: String? {
        deviceBanner?.message
    }
}

struct DevicePanelBackground: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        ZStack {
            Color.surface
            if !reduceTransparency && contrast != .increased {
                RadialGradient(colors: [Color(rgb: 0x557ee8).opacity(scheme == .dark ? 0.39 : 0.18),
                                        Color(rgb: 0x6978eb).opacity(0)],
                               center: UnitPoint(x: 0.79, y: 0.25), startRadius: 1, endRadius: 167)
                RadialGradient(colors: [Color(rgb: 0x1fbfd5).opacity(scheme == .dark ? 0.16 : 0.13), .clear],
                               center: UnitPoint(x: 1, y: 0.57), startRadius: 0, endRadius: 129)
            }
        }
    }
}

struct DevicePanel: View {
    let model: MenuModel
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    private var coordinator: Coordinator { model.coordinator }
    private var enabled: Bool { coordinator.binding?.autoSync == true }
    private var name: String { coordinator.binding?.label ?? "手机" }
    private var duplicateHint: String? {
        guard let binding = coordinator.binding, model.hasDuplicateLabel(binding) else { return nil }
        return MenuModel.identifierHint(binding.deviceID)
    }
    private var switcherFullTitle: String {
        if let duplicateHint { return "\(name) · \(duplicateHint)" }
        return name
    }
    private var switcherAccessibilityLabel: String {
        let hint = coordinator.binding.flatMap { MenuModel.identifierHint($0.deviceID) }
        return "切换设备，当前 \(name)" + (hint.map { "，\($0)" } ?? "")
    }
    private var groupOpacity: Double {
        if contrast == .increased || reduceTransparency { return 1 }
        return scheme == .dark ? 0.86 : 0.92
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 5) {
                    deviceSwitcher
                    connection
                    connectionMenu.padding(.top, 6)
                }
                Spacer(minLength: 6)
                PanelDevices()
                    .saturation(enabled ? 1 : 0.1).opacity(enabled ? 1 : 0.66)
                    .accessibilityHidden(true)
                    .help("这台 Mac → " + name)
            }
            .padding(.leading, 21).padding(.trailing, 20)
            .frame(minHeight: 118)
            if let banner = model.deviceBanner {
                bannerRow(banner)
                    .padding(.horizontal, 14).padding(.bottom, 9)
            }
            VStack(spacing: 0) {
                clipboardRow
                Rectangle()
                    .fill(Color.ink.opacity(contrast == .increased ? 0.4 : scheme == .dark ? 0.12 : 0.108))
                    .frame(height: 0.5).padding(.leading, 42).accessibilityHidden(true)
                QuickShareLink(model: model)
            }
            .padding(.horizontal, 14)
            .background(Color.panelGroup.opacity(groupOpacity), in: RoundedRectangle(cornerRadius: 15))
            .padding([.horizontal, .bottom], 11)
        }
    }

    private var deviceSwitcher: some View {
        VStack(alignment: .leading, spacing: 1) {
            Menu {
                ForEach(coordinator.bindings) { device in
                    let isActive = device.deviceID == coordinator.activeDeviceID && !coordinator.addingDevice
                    let title = model.displayName(for: device)
                    let annotation = model.deviceMenuAnnotation(for: device)
                    Toggle(isOn: SwiftUI.Binding(
                        get: { isActive },
                        set: { _ in model.switchDevice(to: device.deviceID) }
                    )) {
                        if let annotation {
                            Text(title)
                            Text(annotation)
                        } else {
                            Text(title)
                        }
                    }
                }
                Divider()
                Button("绑定新设备…", systemImage: "plus") {
                    model.beginAddingDevice()
                }
            } label: {
                HStack(spacing: 6) {
                    Text(name)
                        .font(.system(size: 22, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Color.detail)
                        .layoutPriority(1)
                }
                .foregroundStyle(Color.ink)
                .frame(maxWidth: 140, alignment: .leading)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .accessibilityLabel(switcherAccessibilityLabel)
            .accessibilityAddTraits(.isHeader)
            .help(switcherFullTitle)
            if let duplicateHint {
                Text("· " + duplicateHint)
                    .font(.system(size: 11.5, weight: .medium))
                    .monospacedDigit()
                    .foregroundStyle(Color.detail)
                    .lineLimit(1)
            }
        }
    }

    private func bannerRow(_ banner: DeviceBanner) -> some View {
        HStack(spacing: 7) {
            Image(systemName: banner.symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(banner.style == .caution ? Color.caution : Color.connectionDot)
                .accessibilityHidden(true)
            Text(banner.message)
                .font(.system(size: 12))
                .foregroundStyle(banner.style == .caution ? Color.caution : Color.detail)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 4)
            if let action = banner.action {
                Button(action.title) {
                    model.performBannerAction(action)
                }
                .buttonStyle(BannerActionStyle())
                .accessibilityLabel(banner.accessibilityActionLabel ?? action.title)
                .fixedSize()
            }
        }
        .padding(.horizontal, 6)
    }

    private var connection: some View {
        HStack(spacing: 6) {
            if coordinator.state == .locked {
                Image(systemName: "lock.fill").font(.system(size: 10)).foregroundStyle(Color.caution)
                    .accessibilityHidden(true)
            } else {
                Circle().fill(statusColor).frame(width: 6.5, height: 6.5).accessibilityHidden(true)
            }
            Text(model.deviceStatus)
                .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.detail)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var statusColor: Color {
        switch coordinator.state {
        case .ready: .connectionDot
        case .disabled: .secondaryIcon
        case .connecting: .action
        default: .caution
        }
    }

    private var connectionMenu: some View {
        let lockedToUSB = coordinator.binding?.supportsWireless == false
        return Menu {
            if lockedToUSB {
                ForEach(ConnectionMode.allCases, id: \.self) { mode in
                    Toggle(mode.title, isOn: SwiftUI.Binding(
                        get: { mode == .usb },
                        set: { _ in }
                    ))
                    .disabled(mode != .usb)
                }
                Divider()
                Text("Android 10 仅支持 USB 调试。")
            } else {
                Picker("连接方式", selection: SwiftUI.Binding(get: { coordinator.connectionMode },
                                                             set: model.setConnectionMode)) {
                    ForEach(ConnectionMode.allCases, id: \.self) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.inline)
                .labelsHidden()
                Divider()
                Text(coordinator.connectionMode.hint)
                if model.showWirelessOptions && (coordinator.state == .searching || coordinator.state == .interrupted) {
                    Divider()
                    Button("输入连接地址…") { model.open(.manual) }
                    Button("使用配对码…") { model.open(.pair) }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(coordinator.connectionMode.title).font(.system(size: 12, weight: .medium))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .bold))
                    .foregroundStyle(Color.detail)
            }
            .foregroundStyle(Color.ink)
            .padding(.horizontal, 10).frame(height: 25)
            .background(Color.ink.opacity(scheme == .dark ? 0.097 : 0.06), in: Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("连接方式")
        .accessibilityValue(coordinator.connectionMode.title)
        .help(model.connectionModeHint)
    }

    private var clipboardRow: some View {
        HStack(spacing: 11) {
            FeatureIcon.clipboard
            VStack(alignment: .leading, spacing: 3.5) {
                Text("剪贴板同步").font(.system(size: 13.5, weight: .medium))
                HStack(spacing: 4) {
                    if coordinator.state == .ready, case .sent = coordinator.delivery {
                        Image(systemName: "checkmark.circle.fill").font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Color.connectionDot).accessibilityHidden(true)
                    }
                    Text(model.clipboardStatus)
                        .font(.system(size: 12)).monospacedDigit()
                        .foregroundStyle(coordinator.delivery == .unknown ? Color.caution : .detail)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .accessibilityHidden(true)
            Spacer(minLength: 0)
            if coordinator.state == .interrupted {
                Button("重试", action: model.retryConnection)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Color.action)
                    .buttonStyle(.plain).help("立即重连")
            }
            Toggle("剪贴板同步", isOn: SwiftUI.Binding(get: { enabled }, set: model.setAutoSync))
                .labelsHidden().toggleStyle(.switch).controlSize(.small).tint(.blue)
                .accessibilityLabel("剪贴板同步，\(name)，\(model.clipboardStatus)")
                .accessibilityHint("从这台 Mac 向 \(name) 同步新复制的纯文本。")
                .help(coordinator.state == .ready ? model.activity.title : model.clipboardStatus)
        }
        .frame(minHeight: 61)
    }
}

private struct BannerActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        BannerActionLabel(configuration: configuration)
    }

    private struct BannerActionLabel: View {
        let configuration: ButtonStyleConfiguration
        @Environment(\.colorScheme) private var scheme
        @State private var hovering = false

        var body: some View {
            let opacity = scheme == .dark ? (hovering ? 0.24 : 0.16) : (hovering ? 0.18 : 0.11)
            configuration.label
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Color.action)
                .padding(.horizontal, 9)
                .padding(.vertical, 3.5)
                .frame(minHeight: 24)
                .background(Color.action.opacity(opacity), in: RoundedRectangle(cornerRadius: 7))
                .opacity(configuration.isPressed ? 0.76 : 1)
                .contentShape(RoundedRectangle(cornerRadius: 7))
                .onHover { hovering = $0 }
        }
    }
}

enum FeatureIcon: View {
    case clipboard, share

    var body: some View {
        let colors = self == .clipboard ? [0x479bff, 0x0c67ea] : [0x35c8bd, 0x009b94]
        Image(systemName: self == .clipboard ? "clipboard" : "square.and.arrow.up")
            .font(.system(size: 16, weight: .medium))
            .foregroundStyle(.white)
            .offset(y: self == .clipboard ? 0 : -0.7)
            .frame(width: 31, height: 31)
            .background(LinearGradient(colors: colors.map { Color(rgb: $0) }, startPoint: .top, endPoint: .bottom),
                        in: RoundedRectangle(cornerRadius: 8))
            .accessibilityHidden(true)
    }
}

struct PanelActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        ActionLabel(configuration: configuration)
    }

    private struct ActionLabel: View {
        let configuration: ButtonStyleConfiguration
        @State private var hovering = false

        var body: some View {
            configuration.label
                .contentShape(Rectangle())
                .background(Color.ink.opacity(configuration.isPressed ? 0.12 : hovering ? 0.065 : 0),
                            in: RoundedRectangle(cornerRadius: 9))
                .onHover { hovering = $0 }
        }
    }
}
