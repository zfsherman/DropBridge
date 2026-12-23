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

    static let surface = adaptive(0xf4f8fc, 0x19273c)
    static let ink = adaptive(0x0f172a, 0xf8fafc)
    static let detail = adaptive(0x48596c, 0xc4d4e3)
    static let rule = adaptive(0xc9d3e0, 0x45596f)
    static let tone = adaptive(0xe3ecf6, 0x30445e)
    static let action = adaptive(0x0369a1, 0x72d2ff)
    static let success = adaptive(0x087456, 0x60e6b9)
    static let caution = adaptive(0x995009, 0xffcf78)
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
        case connected, busy, offline, paused, locked

        var symbol: String {
            switch self {
            case .connected: "wifi"
            case .busy: "arrow.triangle.2.circlepath"
            case .offline: "wifi.slash"
            case .paused: "pause"
            case .locked: "lock"
            }
        }
    }

    let name: String
    let mode: Mode
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            device("这台 Mac", screen: laptop)
            HStack(spacing: 7) {
                wire
                if mode == .busy && !reduceMotion {
                    ProgressView().controlSize(.small).frame(width: 20)
                } else {
                    Image(systemName: mode.symbol).font(.system(size: 17, weight: .medium)).frame(width: 20)
                }
                wire.overlay(alignment: .trailing) {
                    if mode == .connected {
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold))
                    }
                }
            }
            .foregroundStyle(mode == .connected ? Color.action : .detail)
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
            .stroke(style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: mode == .connected ? [] : [1, 3]))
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
        VStack(spacing: 0) {
            EllipticalGradient(stops: [
                .init(color: Color(rgb: 0x88f9fb), location: 0), .init(color: Color(rgb: 0x128cd2), location: 0.44),
                .init(color: Color(rgb: 0x09276c), location: 0.49), .init(color: Color(rgb: 0x1988e1), location: 0.62),
                .init(color: Color(rgb: 0x69e0f9), location: 0.66), .init(color: Color(rgb: 0x4364d0), location: 0.71),
                .init(color: Color(rgb: 0x18286b), location: 1)
            ], center: .topLeading, endRadiusFraction: 1)
            .frame(width: 67, height: 43)
            .scaleEffect(x: 1.4, y: 1.6, anchor: .topLeading)
            .clipShape(RoundedRectangle(cornerRadius: 2))
            .overlay(alignment: .top) {
                Capsule().fill(Color(rgb: 0x10161e)).frame(width: 13, height: 4).offset(y: -2)
            }
            .padding(3)
            .background(Color(rgb: 0x10161e), in: RoundedRectangle(cornerRadius: 5))
            .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color(rgb: 0x8a97a1)))
            UnevenRoundedRectangle(bottomLeadingRadius: 5, bottomTrailingRadius: 5)
                .fill(LinearGradient(colors: [Color(rgb: 0xdbe2e9), Color(rgb: 0x8997a7)],
                                     startPoint: .top, endPoint: .bottom))
                .frame(width: 89, height: 5)
        }
    }

    private var phone: some View {
        EllipticalGradient(stops: [
            .init(color: Color(rgb: 0xdaf6c5), location: 0), .init(color: Color(rgb: 0x6dcab6), location: 0.48),
            .init(color: Color(rgb: 0x127379), location: 0.49), .init(color: Color(rgb: 0x0f454b), location: 0.69),
            .init(color: Color(rgb: 0x33a7a6), location: 0.70), .init(color: Color(rgb: 0x92e2c8), location: 1)
        ], center: UnitPoint(x: 0.13, y: 0.1), endRadiusFraction: 1)
        .frame(width: 28, height: 59)
        .scaleEffect(x: 1.3, y: 1, anchor: .leading)
        .clipShape(RoundedRectangle(cornerRadius: 5))
        .overlay(alignment: .top) {
            Circle().fill(Color(rgb: 0x0c1319)).frame(width: 3, height: 3).padding(.top, 2)
        }
        .padding(2)
        .background(Color(rgb: 0x10161e), in: RoundedRectangle(cornerRadius: 7))
        .overlay(RoundedRectangle(cornerRadius: 7).stroke(Color(rgb: 0x8290a3)))
    }
}
