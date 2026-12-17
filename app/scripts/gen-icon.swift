#!/usr/bin/env swift
// Generates the Living Cartography / Meridian Orb AppIcon.iconset PNGs using CoreGraphics.
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

guard CommandLine.arguments.count >= 2 else {
    fputs("usage: gen-icon.swift <output-iconset-dir>\n", stderr)
    exit(1)
}

let outDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

let specs: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024),
]

func color(_ hex: UInt32, alpha: CGFloat = 1.0) -> CGColor {
    let r = CGFloat((hex >> 16) & 0xFF) / 255.0
    let g = CGFloat((hex >> 8) & 0xFF) / 255.0
    let b = CGFloat(hex & 0xFF) / 255.0
    return CGColor(colorSpace: CGColorSpaceCreateDeviceRGB(), components: [r, g, b, alpha])!
}

func renderIcon(px: Int) -> CGImage? {
    let s = CGFloat(px)
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: px * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else { return nil }

    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // 1. Atmospheric Porcelain rounded squircle tile with Stratosphere Horizon sheen
    let inset = s * 0.075
    let tileRect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = tileRect.width * 0.225
    let tilePath = CGPath(roundedRect: tileRect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.clip()

    if let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [color(0xDCEEFF), color(0xE8F6F1), color(0xFAF8F4), color(0xF7EFE2)] as CFArray,
        locations: [0.0, 0.35, 0.72, 1.0]
    ) {
        ctx.drawLinearGradient(
            bgGrad,
            start: CGPoint(x: tileRect.minX, y: tileRect.maxY),
            end: CGPoint(x: tileRect.maxX, y: tileRect.minY),
            options: []
        )
    }

    // Subtle cartographic graticule rings
    ctx.setStrokeColor(color(0x141A22, alpha: 0.06))
    ctx.setLineWidth(max(1.0, s * 0.004))
    let center = CGPoint(x: s * 0.5, y: s * 0.5)
    for factor in [0.34, 0.44] as [CGFloat] {
        let r = s * factor
        ctx.strokeEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
    }
    ctx.restoreGState()

    // Crisp tile hairline stroke
    ctx.saveGState()
    ctx.addPath(tilePath)
    ctx.setStrokeColor(color(0x141A22, alpha: 0.12))
    ctx.setLineWidth(max(1.0, s * 0.008))
    ctx.strokePath()
    ctx.restoreGState()

    let orbR = s * 0.265

    // 2. Back half of tilted Solar Gold orbital meridian ring
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: 0.36)
    ctx.scaleBy(x: 1.0, y: 0.36)
    ctx.setStrokeColor(color(0xD49623, alpha: 0.65))
    ctx.setLineWidth(max(1.4, s * 0.030) / 0.68)
    ctx.addArc(center: .zero, radius: orbR * 1.44, startAngle: 0, endAngle: .pi, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()

    // 3. Meridian Orb atmospheric glass sphere (Emerald -> Sapphire -> Deep Ocean)
    ctx.saveGState()
    let orbRect = CGRect(x: center.x - orbR, y: center.y - orbR, width: orbR * 2, height: orbR * 2)
    ctx.addEllipse(in: orbRect)
    ctx.clip()

    if let sphereGrad = CGGradient(
        colorsSpace: cs,
        colors: [color(0x45DFB1), color(0x0D9F78), color(0x2563EB), color(0x0B2440)] as CFArray,
        locations: [0.0, 0.36, 0.72, 1.0]
    ) {
        ctx.drawRadialGradient(
            sphereGrad,
            startCenter: CGPoint(x: center.x - orbR * 0.34, y: center.y + orbR * 0.36),
            startRadius: orbR * 0.05,
            endCenter: center,
            endRadius: orbR * 1.15,
            options: [.drawsAfterEndLocation]
        )
    }

    // Internal meridian curves
    ctx.setStrokeColor(color(0xFFFFFF, alpha: 0.20))
    ctx.setLineWidth(max(0.8, s * 0.008))
    ctx.strokeEllipse(in: CGRect(x: center.x - orbR * 0.45, y: center.y - orbR * 0.96, width: orbR * 0.90, height: orbR * 1.92))
    ctx.strokeEllipse(in: CGRect(x: center.x - orbR * 0.96, y: center.y - orbR * 0.36, width: orbR * 1.92, height: orbR * 0.72))

    // Upper-left porcelain specular highlight
    ctx.saveGState()
    ctx.translateBy(x: center.x - orbR * 0.26, y: center.y + orbR * 0.36)
    ctx.rotate(by: 0.50)
    let hlRect = CGRect(x: -orbR * 0.42, y: -orbR * 0.21, width: orbR * 0.84, height: orbR * 0.42)
    ctx.addEllipse(in: hlRect)
    ctx.clip()
    if let hlGrad = CGGradient(
        colorsSpace: cs,
        colors: [color(0xFFFFFF, alpha: 0.78), color(0xFFFFFF, alpha: 0.04)] as CFArray,
        locations: [0.0, 1.0]
    ) {
        ctx.drawLinearGradient(
            hlGrad,
            start: CGPoint(x: 0, y: hlRect.maxY),
            end: CGPoint(x: 0, y: hlRect.minY),
            options: []
        )
    }
    ctx.restoreGState()
    ctx.restoreGState()

    // 4. Front half of tilted Solar Gold orbital meridian ring + satellite bead
    ctx.saveGState()
    ctx.translateBy(x: center.x, y: center.y)
    ctx.rotate(by: 0.36)
    ctx.scaleBy(x: 1.0, y: 0.36)
    ctx.setStrokeColor(color(0xF5BC4A, alpha: 0.98))
    ctx.setLineWidth(max(1.6, s * 0.032) / 0.68)
    ctx.setLineCap(.round)
    ctx.addArc(center: .zero, radius: orbR * 1.44, startAngle: .pi, endAngle: .pi * 2.0, clockwise: false)
    ctx.strokePath()
    ctx.restoreGState()

    // Golden orbital bead
    let beadAngle: CGFloat = -0.52
    let rx = cos(beadAngle) * orbR * 1.44
    let ry = sin(beadAngle) * orbR * 1.44 * 0.36
    let rot: CGFloat = 0.36
    let bx = center.x + rx * cos(rot) - ry * sin(rot)
    let by = center.y + rx * sin(rot) + ry * cos(rot)
    let br = max(1.8, s * 0.038)
    ctx.setFillColor(color(0xFFF3C7))
    ctx.fillEllipse(in: CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2))
    ctx.setStrokeColor(color(0xD49623))
    ctx.setLineWidth(max(0.8, s * 0.009))
    ctx.strokeEllipse(in: CGRect(x: bx - br, y: by - br, width: br * 2, height: br * 2))

    return ctx.makeImage()
}

for (filename, size) in specs {
    guard let img = renderIcon(px: size) else {
        fputs("error: failed to render \(filename)\n", stderr)
        exit(1)
    }
    let url = outDir.appendingPathComponent(filename)
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
        fputs("error: failed to open \(url.path)\n", stderr)
        exit(1)
    }
    CGImageDestinationAddImage(dest, img, nil)
    guard CGImageDestinationFinalize(dest) else {
        fputs("error: failed to write \(url.path)\n", stderr)
        exit(1)
    }
}
