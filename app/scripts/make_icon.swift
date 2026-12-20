#!/usr/bin/env swift
// Draws the OpenSkyDrive app icon and the shareable brand image.
// Run from app/ with swift scripts/make_icon.swift.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func gradient(_ stops: [(CGFloat, CGColor)]) -> CGGradient {
    CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: stops.map(\.1) as CFArray,
               locations: stops.map(\.0))!
}

// MARK: Geometry, in a 1024 pt canvas with y pointing down.

/// Apple's macOS grid: an 824 pt body centered in 1024, with room for the shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)

/// A rounded square whose corners are superellipse quadrants, so curvature
/// eases in from the straight sides the way macOS icon corners do.
func squircle(_ r: CGRect, corner k: CGFloat = 300, exponent n: CGFloat = 3.6) -> CGPath {
    let p = CGMutablePath()
    p.move(to: CGPoint(x: r.minX + k, y: r.minY))
    func corner(_ c: CGPoint, _ sx: CGFloat, _ sy: CGFloat, from a: CGFloat, to b: CGFloat) {
        let steps = 96
        for i in 0...steps {
            let t = a + (b - a) * CGFloat(i) / CGFloat(steps)
            let x = pow(max(cos(t), 0), 2 / n), y = pow(max(sin(t), 0), 2 / n)
            p.addLine(to: CGPoint(x: c.x + sx * k * x, y: c.y + sy * k * y))
        }
    }
    corner(CGPoint(x: r.maxX - k, y: r.minY + k), 1, -1, from: .pi / 2, to: 0)
    corner(CGPoint(x: r.maxX - k, y: r.maxY - k), 1, 1, from: 0, to: .pi / 2)
    corner(CGPoint(x: r.minX + k, y: r.maxY - k), -1, 1, from: .pi / 2, to: 0)
    corner(CGPoint(x: r.minX + k, y: r.minY + k), -1, -1, from: 0, to: .pi / 2)
    p.closeSubpath()
    return p
}

// An open annotation ring and a single arrow rising through its opening.
func render(pixels: Int) -> CGImage {
    let scale = CGFloat(pixels) / 1024
    let context = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpace(name: CGColorSpace.sRGB)!,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    context.translateBy(x: 0, y: CGFloat(pixels))
    context.scaleBy(x: scale, y: -scale)

    let shape = squircle(body)
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -8 * scale), blur: 20 * scale,
                      color: color(0x121A28, 0.25))
    context.addPath(shape)
    context.setFillColor(color(0x172233))
    context.fillPath()
    context.restoreGState()

    context.addPath(shape)
    context.clip()
    context.drawLinearGradient(gradient([(0, color(0x243750)), (1, color(0x10141C))]),
                               start: body.origin, end: CGPoint(x: body.maxX, y: body.maxY), options: [])

    context.setLineJoin(.round)
    context.setLineCap(.round)
    context.setStrokeColor(color(0x8CCBF2))
    context.setLineWidth(76)
    context.addArc(center: CGPoint(x: 490, y: 535), radius: 221,
                   startAngle: .pi * 0.04, endAngle: .pi * 1.51, clockwise: false)
    context.strokePath()

    context.setStrokeColor(color(0xF1F3F7))
    context.setLineWidth(70)
    context.move(to: CGPoint(x: 468, y: 558))
    context.addLine(to: CGPoint(x: 684, y: 342))
    context.move(to: CGPoint(x: 588, y: 342))
    context.addLine(to: CGPoint(x: 684, y: 342))
    context.addLine(to: CGPoint(x: 684, y: 465))
    context.strokePath()
    return context.makeImage()!
}

func writePNG(_ image: CGImage, to url: URL) {
    let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
    CGImageDestinationAddImage(dest, image, [kCGImagePropertyDPIWidth: 144, kCGImagePropertyDPIHeight: 144] as CFDictionary)
    guard CGImageDestinationFinalize(dest) else { fatalError("could not write \(url.path)") }
}

// MARK: Build

let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let iconset = FileManager.default.temporaryDirectory.appendingPathComponent("AppIcon-\(getpid()).iconset")
try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

for points in [16, 32, 128, 256, 512] {
    writePNG(render(pixels: points), to: iconset.appendingPathComponent("icon_\(points)x\(points).png"))
    writePNG(render(pixels: points * 2), to: iconset.appendingPathComponent("icon_\(points)x\(points)@2x.png"))
}
let logo = app.deletingLastPathComponent().appendingPathComponent("docs/assets/openskydrive.png")
writePNG(render(pixels: 512), to: logo)

let icns = app.appendingPathComponent("Resources/AppIcon.icns")
let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", "-o", icns.path, iconset.path]
try iconutil.run()
iconutil.waitUntilExit()
try? FileManager.default.removeItem(at: iconset)
guard iconutil.terminationStatus == 0 else { fatalError("iconutil failed (\(iconutil.terminationStatus))") }
print("wrote \(icns.path) and \(logo.path)")
