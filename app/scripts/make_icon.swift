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

// MARK: Geometry, in a 1024 pt canvas with y pointing down.

/// Apple's macOS grid: an 824 pt body centered in 1024, with room for the shadow.
let body = CGRect(x: 100, y: 100, width: 824, height: 824)
let face = CGRect(x: 291, y: 291, width: 442, height: 442)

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

// MARK: Drawing

func render(pixels: Int) -> CGImage {
    let scale = CGFloat(pixels) / 1024
    let ctx = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setShouldAntialias(true)
    ctx.translateBy(x: 0, y: CGFloat(pixels))
    ctx.scaleBy(x: scale, y: -scale)

    let tile = squircle(body)
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -10 * scale), blur: 24 * scale, color: color(0x000000, 0.26))
    ctx.addPath(tile)
    ctx.setFillColor(color(0x121214))
    ctx.fillPath()
    ctx.restoreGState()

    // A subtle inner edge separates the tile from dark wallpapers.
    ctx.saveGState()
    ctx.addPath(tile)
    ctx.clip()
    ctx.addPath(tile)
    ctx.setStrokeColor(color(0xF8FAFC, 0.14))
    ctx.setLineWidth(max(8, 1 / scale))
    ctx.strokePath()
    ctx.restoreGState()

    ctx.setFillColor(color(0xF4F4F5))
    ctx.fillEllipse(in: face)

    let eyeWidth = max(face.width * 0.085, 1 / scale)
    let eyeHeight = max(face.height * 0.22, 2.5 / scale)
    let eyeGap = max(face.width * 0.10, 1 / scale)
    let naturalOffset = (eyeWidth + eyeGap) / 2
    // Center the small eyes on pixel columns instead of straddling two.
    let eyeOffset = pixels <= 32 ? ((naturalOffset * scale - 0.5).rounded() + 0.5) / scale : naturalOffset
    let radius = eyeWidth / 2
    ctx.setFillColor(color(0x0A0A0A))
    for side: CGFloat in [-1, 1] {
        let rect = CGRect(x: face.midX + side * eyeOffset - eyeWidth / 2,
                          y: face.midY - eyeHeight / 2, width: eyeWidth, height: eyeHeight)
        ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    }
    ctx.fillPath()
    return ctx.makeImage()!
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
