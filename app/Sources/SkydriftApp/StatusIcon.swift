import AppKit
import SkydriftClient

/// The OpenSkyDrive mark as a template image that macOS tints.
enum StatusIcon {
    static let size = CGSize(width: 22, height: 18)

    static func image(_ icon: PillState.Icon) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            NSColor.black.set()
            let path = NSBezierPath()
            path.lineWidth = 1.65
            path.lineCapStyle = .round
            path.lineJoinStyle = .round

            switch icon {
            case .off, .on:
                path.appendArc(withCenter: CGPoint(x: 10.5, y: 9.5), radius: 5.7,
                               startAngle: 7, endAngle: 272, clockwise: false)
                if icon == .on {
                    path.move(to: CGPoint(x: 10, y: 10))
                    path.line(to: CGPoint(x: 15.6, y: 4.4))
                    path.move(to: CGPoint(x: 13.1, y: 4.4))
                    path.line(to: CGPoint(x: 15.6, y: 4.4))
                    path.line(to: CGPoint(x: 15.6, y: 7.6))
                }
                path.stroke()
            case .confirming:
                for x in [6.0, 10.0, 14.0] {
                    NSBezierPath(ovalIn: CGRect(x: x, y: 8, width: 2, height: 2)).fill()
                }
            case .stopped:
                NSBezierPath(roundedRect: CGRect(x: 7, y: 5, width: 8, height: 8), xRadius: 1.5, yRadius: 1.5).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
