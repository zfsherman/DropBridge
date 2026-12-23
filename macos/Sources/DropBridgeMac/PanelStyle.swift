import BridgeCore
import SwiftUI

extension Color {
    init(rgb: Int) {
        self.init(red: Double(rgb >> 16) / 255, green: Double((rgb >> 8) & 255) / 255,
                  blue: Double(rgb & 255) / 255)
    }

    private static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat((rgb >> 8) & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }

    static let surface = adaptive(0xf2f3f7, 0x22242a)
    static let ink = adaptive(0x181a20, 0xf8f9fc)
    static let detail = adaptive(0x5c616d, 0xb6bbc5)
    static let rule = adaptive(0xd5d7df, 0x464850)
    static let tone = adaptive(0xe3e6ed, 0x3c3e46)
    static let action = adaptive(0x075bbb, 0x75c1ff)
    static let success = adaptive(0x087456, 0x55d896)
    static let caution = adaptive(0x995009, 0xffcf78)
    static let panelGroup = adaptive(0xffffff, 0x34363e)
    static let connectionDot = adaptive(0x148056, 0x55d896)
    static let secondaryIcon = adaptive(0x676b74, 0x9ea6b1)
    static let failure = adaptive(0xb42334, 0xff99aa)
}

struct PanelRule: View {
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        Rectangle().fill(contrast == .increased ? Color.detail : .rule)
            .frame(height: 1).accessibilityHidden(true)
    }
}

struct PanelButton: ButtonStyle {
    enum Kind { case primary, secondary, destructive, link, plain }

    let kind: Kind

    init(_ kind: Kind) { self.kind = kind }

    func makeBody(configuration: Configuration) -> some View {
        PanelButtonLabel(kind: kind, configuration: configuration)
    }
}

private struct PanelButtonLabel: View {
    let kind: PanelButton.Kind
    let configuration: ButtonStyleConfiguration
    @State private var hovering = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var background: Color {
        switch kind {
        case .primary: Color(rgb: hovering ? 0x075985 : 0x0369a1)
        case .destructive: Color(rgb: hovering ? 0x8b1c29 : 0xab2334)
        case .secondary: hovering ? .rule : .tone
        case .link, .plain: hovering ? .tone : .clear
        }
    }

    private var foreground: Color {
        switch kind {
        case .primary, .destructive: .white
        case .secondary: .ink
        case .link: .action
        case .plain: .detail
        }
    }

    var body: some View {
        let small = kind == .link || kind == .plain
        configuration.label
            .font(.system(size: small ? 13 : 14, weight: small ? .medium : .semibold))
            .foregroundStyle(foreground)
            .multilineTextAlignment(.center)
            .padding(.horizontal, small ? 6 : 10)
            .padding(.vertical, small ? 5 : 8)
            .frame(maxWidth: kind == .plain ? nil : .infinity, minHeight: small ? 32 : 37)
            .background(background, in: RoundedRectangle(cornerRadius: 8))
            .contentShape(Rectangle())
            .opacity(configuration.isPressed ? 0.78 : 1)
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.98 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.12), value: configuration.isPressed)
            .onHover { hovering = $0 }
    }
}

struct DeviceRoute: View {
    enum Mode {
        case candidate, busy, offline

        func symbol(channel: SyncChannel?) -> String {
            switch self {
            case .candidate: channel?.symbol ?? "arrow.right"
            case .busy: channel?.symbol ?? "arrow.triangle.2.circlepath"
            case .offline: channel == .wifi ? "wifi.slash" : channel?.symbol ?? "link"
            }
        }
    }

    let name: String
    let mode: Mode
    var channel: SyncChannel?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            device("这台 Mac", screen: laptop)
            HStack(spacing: 7) {
                wire
                if mode == .busy && !reduceMotion {
                    ProgressView().controlSize(.small).frame(width: 20)
                } else {
                    Image(systemName: mode.symbol(channel: channel))
                        .font(.system(size: 17, weight: .medium)).frame(width: 20)
                }
                wire
            }
            .foregroundStyle(Color.detail)
            .padding(.top, 9)
            .frame(height: 64)
            device(name, screen: phone)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("发送端，这台 Mac。接收端，\(name)")
        .help("这台 Mac → \(name)")
    }

    private var wire: some View {
        GeometryReader { geometry in
            Path { path in
                path.move(to: CGPoint(x: 1, y: 1))
                path.addLine(to: CGPoint(x: geometry.size.width - 1, y: 1))
            }
            .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [1, 3]))
            .opacity(0.8)
        }.frame(height: 2)
    }

    private func device(_ title: String, screen: some View) -> some View {
        VStack(spacing: 8) {
            screen.frame(height: 64, alignment: .bottom)
            Text(title).lineLimit(1).truncationMode(.tail).font(.system(size: 13, weight: .semibold))
        }
        .frame(width: 88)
    }

    private var laptop: some View {
        PanelDevices.Laptop()
            .scaleEffect(0.69, anchor: .bottom)
            .frame(width: 88, height: 52, alignment: .bottom)
    }

    private var phone: some View {
        PanelDevices.Phone(height: 63)
    }
}
