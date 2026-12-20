import AppKit
import SkydriftClient

/// The menu-bar face is a template image that macOS tints. Use shapes, not
/// color, to distinguish resting, active, awaiting approval and stopped.
enum StatusIcon {
    static let size = CGSize(width: 22, height: 18)

    static func image(_ icon: PillState.Icon) -> NSImage {
        let image = NSImage(size: size, flipped: true) { _ in
            let centerX: CGFloat = icon == .confirming ? 8.5 : size.width / 2
            let centerY = size.height / 2
            let diameter: CGFloat = 14
            let face = NSBezierPath(ovalIn: NSRect(x: centerX - diameter / 2, y: centerY - diameter / 2,
                                                    width: diameter, height: diameter))
            let isOutline = icon == .off || icon == .stopped
            NSColor.black.setFill()
            NSColor.black.setStroke()
            if isOutline {
                face.lineWidth = 1.4
                face.stroke()
            } else {
                face.windingRule = .evenOdd
            }

            // Slightly larger than the in-app mark to survive at menu-bar size.
            let waiting = icon == .confirming
            let stopped = icon == .stopped
            let eyeWidth: CGFloat = stopped ? 2.6 : 1.5
            let eyeHeight: CGFloat = stopped ? 1.35 : 3.5
            for offset: CGFloat in [-1.65, 1.65] {
                let rect = NSRect(x: centerX + offset - eyeWidth / 2,
                                  y: centerY - eyeHeight / 2 - (waiting ? 0.65 : 0),
                                  width: eyeWidth, height: eyeHeight)
                let eye = NSBezierPath(roundedRect: rect, xRadius: min(eyeWidth, eyeHeight) / 2,
                                       yRadius: min(eyeWidth, eyeHeight) / 2)
                if isOutline { eye.fill() } else { face.append(eye) }
            }
            if !isOutline { face.fill() }
            if waiting {
                NSBezierPath(ovalIn: NSRect(x: 17, y: centerY - 1.5, width: 3, height: 3)).fill()
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}
