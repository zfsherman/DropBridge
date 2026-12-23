import AppKit

enum MenuBarIcon {
    /// The inner strokes of the app icon, spaced for a 20-point menu bar image.
    static func makeImage() -> NSImage {
        let image = NSImage(size: NSSize(width: 20, height: 20), flipped: true) { _ in
            NSColor.black.setStroke()
            let mark = NSBezierPath()
            mark.lineWidth = 1.1
            mark.lineCapStyle = .round
            mark.lineJoinStyle = .round

            // The outer drop flows into the download arrow.
            let center = NSPoint(x: 10, y: 12.8)
            mark.move(to: NSMakePoint(12.9, 8.7))
            mark.curve(to: NSMakePoint(14.9, 12.8),
                       controlPoint1: NSMakePoint(14.1, 10.3), controlPoint2: NSMakePoint(14.9, 11.4))
            mark.appendArc(withCenter: center, radius: 4.9, startAngle: 0, endAngle: 180)
            mark.curve(to: NSMakePoint(10, 3.2),
                       controlPoint1: NSMakePoint(5.1, 9.9), controlPoint2: NSMakePoint(8.8, 7.5))
            mark.curve(to: NSMakePoint(11.7, 7.5),
                       controlPoint1: NSMakePoint(10.6, 5.2), controlPoint2: NSMakePoint(11.7, 6.4))
            mark.curve(to: NSMakePoint(10, 11.5),
                       controlPoint1: NSMakePoint(11.7, 9.1), controlPoint2: NSMakePoint(10, 9.1))
            mark.line(to: NSMakePoint(10, 13.6))
            mark.move(to: NSMakePoint(8.6, 12.3))
            mark.line(to: NSMakePoint(10, 13.7))
            mark.line(to: NSMakePoint(11.4, 12.3))

            mark.move(to: NSMakePoint(10, 7.2))
            mark.curve(to: NSMakePoint(6.9, 12.8),
                       controlPoint1: NSMakePoint(9.2, 8.9), controlPoint2: NSMakePoint(6.9, 10.8))
            mark.appendArc(withCenter: center, radius: 3.1, startAngle: 180, endAngle: 0, clockwise: true)
            mark.curve(to: NSMakePoint(12.4, 10.8),
                       controlPoint1: NSMakePoint(13.1, 12), controlPoint2: NSMakePoint(12.8, 11.4))
            mark.stroke()

            let signalCenter = NSPoint(x: 10, y: 11.35)
            for (radius, angle) in [(9.4, 72.0), (7.55, 67.0), (5.7, 54.0)] {
                for (start, end) in [(-angle, -16.0), (196.0, 180 + angle)] {
                    let wave = NSBezierPath()
                    wave.lineWidth = mark.lineWidth
                    wave.lineCapStyle = .round
                    wave.appendArc(withCenter: signalCenter, radius: radius, startAngle: start, endAngle: end)
                    wave.stroke()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
