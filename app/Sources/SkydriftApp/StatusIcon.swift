import AppKit
import SkydriftClient

/// The OpenSkyDiver mark as a template image that macOS tints.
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
                let canopy = NSBezierPath()
                canopy.lineWidth = 1.2
                canopy.move(to: CGPoint(x: 4, y: 7))
                canopy.curve(to: CGPoint(x: 18, y: 7),
                             controlPoint1: CGPoint(x: 5, y: 0.5), controlPoint2: CGPoint(x: 17, y: 0.5))
                canopy.close()
                if icon == .on { canopy.fill() } else { canopy.stroke() }

                NSBezierPath(ovalIn: CGRect(x: 9.5, y: 8, width: 3, height: 3)).fill()
                path.move(to: CGPoint(x: 5.5, y: 7))
                path.line(to: CGPoint(x: 8, y: 11.5))
                path.line(to: CGPoint(x: 11, y: 13))
                path.line(to: CGPoint(x: 14, y: 11.5))
                path.line(to: CGPoint(x: 16.5, y: 7))
                path.move(to: CGPoint(x: 9, y: 16))
                path.line(to: CGPoint(x: 11, y: 13))
                path.line(to: CGPoint(x: 13.5, y: 16))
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
