import SwiftUI

/// A single illustration for the bound-device summary. The setup screens use
/// its two devices separately to make the direction of transfer explicit.
struct PanelDevices: View {
    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            Laptop().padding(.trailing, 10).padding(.bottom, 4)
            Phone(height: 57)
                .shadow(color: .black.opacity(0.32), radius: 2.5, x: -1, y: 1)
        }
        .compositingGroup()
        .shadow(color: .black.opacity(0.105), radius: 3.5, y: 4)
        .accessibilityHidden(true)
    }

    struct Laptop: View {
        var body: some View {
            VStack(spacing: 0) {
                ZStack(alignment: .top) {
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(gradient([0xdde3ec, 0x798491, 0xd6dae3, 0x515865]))
                    RoundedRectangle(cornerRadius: 4.4, style: .continuous)
                        .fill(Color(rgb: 0x090d1a)).padding(0.75)
                    Wallpaper(portrait: false)
                        .clipShape(RoundedRectangle(cornerRadius: 2, style: .continuous))
                        .padding(2.95).padding(.bottom, 1)
                    RoundedRectangle(cornerRadius: 0.95)
                        .fill(Color(rgb: 0x090d1a)).frame(width: 12, height: 4.55)
                }
                .frame(width: 108, height: 70)

                ZStack(alignment: .top) {
                    RoundedRectangle(cornerRadius: 2.5, style: .continuous)
                        .fill(gradient([0xf6f9ff, 0xa8b5c7, 0x6c7588, 0x424959], .top, .bottom))
                        .frame(height: 4.4)
                    Rectangle()
                        .fill(gradient([0xbcc7d7, 0xe6eaf2, 0x929aa5, 0xc3c9d6, 0xf3f6fb, 0x848896],
                                       .leading, .trailing))
                        .frame(height: 1.6)
                    RoundedRectangle(cornerRadius: 1.4)
                        .fill(gradient([0x727b87, 0xe0e3ea], .top, .bottom))
                        .frame(width: 21, height: 1.75)
                }
                .frame(width: 127).offset(y: -1)
            }
        }
    }

    struct Phone: View {
        let height: CGFloat

        var body: some View {
            let width = height * 0.48
            let radius = height * 0.087
            ZStack {
                RoundedRectangle(cornerRadius: 0.8)
                    .fill(Color(rgb: 0x6d788b)).frame(width: 2, height: height * 0.14)
                    .offset(x: width / 2 - 0.5, y: -height * 0.023)
                RoundedRectangle(cornerRadius: 0.8)
                    .fill(Color(rgb: 0x6d788b)).frame(width: 2, height: height * 0.075)
                    .offset(x: width / 2 - 0.5, y: -height * 0.161)
                RoundedRectangle(cornerRadius: radius * 1.14, style: .continuous)
                    .fill(gradient([0xebeef3, 0x6d7887, 0x303b51, 0x9cabbf]))
                RoundedRectangle(cornerRadius: radius * 1.02, style: .continuous)
                    .fill(Color(rgb: 0x080b13)).padding(0.65)
                Wallpaper(portrait: true)
                    .clipShape(RoundedRectangle(cornerRadius: radius * 0.76, style: .continuous))
                    .padding(height * 0.036)
                Circle().fill(Color(rgb: 0x050b1c)).frame(width: height * 0.042)
                    .offset(y: -height * 0.427)
            }
            .frame(width: width, height: height)
        }
    }

    private static func gradient(_ colors: [Int], _ start: UnitPoint = .topLeading,
                                 _ end: UnitPoint = .bottomTrailing) -> LinearGradient {
        LinearGradient(colors: colors.map { Color(rgb: $0) }, startPoint: start, endPoint: end)
    }

    private struct Wallpaper: View {
        let portrait: Bool

        var body: some View {
            ZStack {
                gradient([0x091558, 0x1f57fb, 0x99ecff], .topLeading, .bottom)
                Wave(portrait: portrait, from: (-0.2, 0.42), to: (1.15, 0.05),
                     control1: (0.46, 0.89), control2: (0.4, -0.5))
                    .fill(gradient([0x83f8ff, 0x5fe6fa, 0x346af6, 0x221ea4], .topTrailing, .bottomLeading))
                Wave(portrait: portrait, from: (-0.1, 0.84), to: (1.1, 0.26),
                     control1: (0.28, 0.65), control2: (0.65, -0.42))
                    .fill(gradient([0x101247, 0x1a1fb6, 0x4151ff, 0x9acaff, 0x5af7ea], .bottomLeading, .topTrailing))
                Wave(portrait: portrait, from: (-0.2, 0.29), to: (1.1, 0.14),
                     control1: (0.29, 1.33), control2: (0.72, 0.61))
                    .fill(gradient([0x3315b9, 0x7763ff, 0x84cfff, 0x086beb], .leading, .trailing))
                Wave(portrait: portrait, from: (-0.2, 0.54), to: (1.1, 0.26),
                     control1: (0.54, 1.64), control2: (0.94, 0.05))
                    .fill(gradient([0x111068, 0x372be0, 0x128bff, 0x83faf9], .leading, .topTrailing))
                Wave(portrait: portrait, from: (-0.15, 0.95), to: (1.1, 0.92),
                     control1: (0.36, 0.75), control2: (0.54, 0.07))
                    .fill(gradient([0x1870ef, 0x62e0fe, 0x9186ff], .top, .bottomTrailing))
                Wave(portrait: portrait, from: (-0.2, 0.98), to: (1.1, 0.76),
                     control1: (0.46, 1.28), control2: (0.55, 0.1))
                    .fill(gradient([0x512edf, 0x3434ee, 0x111a81], .leading, .trailing))
            }
            .clipped()
        }
    }

    private struct Wave: Shape {
        typealias Point = (x: CGFloat, y: CGFloat)
        let portrait: Bool
        let from, to, control1, control2: Point

        func path(in rect: CGRect) -> Path {
            // Rotate and crop the same curves for the phone, keeping the edges
            // vector-sharp even at the smallest device size.
            func point(_ p: Point) -> CGPoint {
                let x = portrait ? 1.52 * p.y - 0.24 : p.x
                let y = portrait ? 1.12 - 1.33 * p.x : p.y
                return CGPoint(x: rect.minX + x * rect.width, y: rect.minY + y * rect.height)
            }
            var path = Path()
            path.move(to: point(from))
            path.addCurve(to: point(to), control1: point(control1), control2: point(control2))
            path.addLine(to: point((1.16, 1.3)))
            path.addLine(to: point((-0.2, 1.3)))
            path.closeSubpath()
            return path
        }
    }
}
