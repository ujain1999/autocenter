#!/usr/bin/env swift

import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 2 else {
    fputs("Usage: generate_icon.swift <output-icns-path>\n", stderr)
    exit(1)
}

let outputICNSPath = CommandLine.arguments[1]
let tempDir = FileManager.default.temporaryDirectory
    .appendingPathComponent("AutoCenterIcon-\(UUID().uuidString)")
let iconsetDir = tempDir.appendingPathComponent("AppIcon.iconset")

try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: tempDir) }

func drawIcon(pixelSize: Int) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixelSize,
        pixelsHigh: pixelSize,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        return nil
    }

    rep.size = NSSize(width: pixelSize, height: pixelSize)
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }

    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    let s = CGFloat(pixelSize)
    let pad = s * 0.098 // Standard macOS icon inset
    let cardRect = CGRect(x: pad, y: pad, width: s - 2 * pad, height: s - 2 * pad)
    let cornerRadius = cardRect.width * 0.225

    // Background squircle with soft drop shadow
    cg.saveGState()
    let bgPath = CGPath(roundedRect: cardRect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.015), blur: s * 0.035, color: NSColor.black.withAlphaComponent(0.32).cgColor)
    cg.addPath(bgPath)
    cg.setFillColor(NSColor(calibratedRed: 0.09, green: 0.12, blue: 0.20, alpha: 1.0).cgColor)
    cg.fillPath()
    cg.restoreGState()

    // Gradient fill inside squircle
    cg.saveGState()
    cg.addPath(bgPath)
    cg.clip()

    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let gradColors = [
        NSColor(calibratedRed: 0.18, green: 0.34, blue: 0.68, alpha: 1.0).cgColor,
        NSColor(calibratedRed: 0.09, green: 0.14, blue: 0.27, alpha: 1.0).cgColor,
    ] as CFArray
    if let gradient = CGGradient(colorsSpace: colorSpace, colors: gradColors, locations: [0.0, 1.0]) {
        cg.drawLinearGradient(
            gradient,
            start: CGPoint(x: s * 0.5, y: cardRect.maxY),
            end: CGPoint(x: s * 0.5, y: cardRect.minY),
            options: []
        )
    }

    // Subtle radial center glow
    let glowColors = [
        NSColor(calibratedRed: 0.45, green: 0.72, blue: 1.0, alpha: 0.26).cgColor,
        NSColor(calibratedRed: 0.45, green: 0.72, blue: 1.0, alpha: 0.0).cgColor,
    ] as CFArray
    if let radial = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
        let center = CGPoint(x: s * 0.5, y: s * 0.5)
        cg.drawRadialGradient(radial, startCenter: center, startRadius: 0, endCenter: center, endRadius: cardRect.width * 0.55, options: [])
    }

    // Subtle inner specular border
    cg.addPath(bgPath)
    cg.setStrokeColor(NSColor.white.withAlphaComponent(0.18).cgColor)
    cg.setLineWidth(max(1.0, s * 0.012))
    cg.strokePath()

    // Outer display frame
    let screenW = cardRect.width * 0.72
    let screenH = cardRect.height * 0.58
    let screenRect = CGRect(
        x: (s - screenW) / 2.0,
        y: (s - screenH) / 2.0,
        width: screenW,
        height: screenH
    )
    let screenPath = CGPath(
        roundedRect: screenRect,
        cornerWidth: s * 0.045,
        cornerHeight: s * 0.045,
        transform: nil
    )
    cg.addPath(screenPath)
    cg.setFillColor(NSColor.white.withAlphaComponent(0.08).cgColor)
    cg.fillPath()
    cg.addPath(screenPath)
    cg.setStrokeColor(NSColor.white.withAlphaComponent(0.45).cgColor)
    cg.setLineWidth(max(1.2, s * 0.018))
    cg.strokePath()

    // Four inward centering guide ticks
    cg.setStrokeColor(NSColor(calibratedRed: 0.58, green: 0.84, blue: 1.0, alpha: 0.90).cgColor)
    cg.setLineWidth(max(1.2, s * 0.018))
    cg.setLineCap(.round)

    let tickLen = s * 0.055
    let tickInset = s * 0.032
    // Left tick
    cg.move(to: CGPoint(x: screenRect.minX + tickInset, y: s * 0.5))
    cg.addLine(to: CGPoint(x: screenRect.minX + tickInset + tickLen, y: s * 0.5))
    // Right tick
    cg.move(to: CGPoint(x: screenRect.maxX - tickInset, y: s * 0.5))
    cg.addLine(to: CGPoint(x: screenRect.maxX - tickInset - tickLen, y: s * 0.5))
    // Top tick
    cg.move(to: CGPoint(x: s * 0.5, y: screenRect.maxY - tickInset))
    cg.addLine(to: CGPoint(x: s * 0.5, y: screenRect.maxY - tickInset - tickLen * 0.7))
    // Bottom tick
    cg.move(to: CGPoint(x: s * 0.5, y: screenRect.minY + tickInset))
    cg.addLine(to: CGPoint(x: s * 0.5, y: screenRect.minY + tickInset + tickLen * 0.7))
    cg.strokePath()

    // Centered crisp macOS window card
    let winW = screenW * 0.54
    let winH = screenH * 0.56
    let winRect = CGRect(
        x: (s - winW) / 2.0,
        y: (s - winH) / 2.0,
        width: winW,
        height: winH
    )
    let winRadius = s * 0.034
    let winPath = CGPath(roundedRect: winRect, cornerWidth: winRadius, cornerHeight: winRadius, transform: nil)

    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.014), blur: s * 0.035, color: NSColor.black.withAlphaComponent(0.38).cgColor)
    cg.addPath(winPath)
    cg.setFillColor(NSColor(calibratedWhite: 0.98, alpha: 1.0).cgColor)
    cg.fillPath()
    cg.restoreGState()

    // Window titlebar & traffic light dots (drawn when large enough to be crisp)
    if pixelSize >= 32 {
        cg.saveGState()
        cg.addPath(winPath)
        cg.clip()

        let titleH = winH * 0.24
        let titleRect = CGRect(x: winRect.minX, y: winRect.maxY - titleH, width: winRect.width, height: titleH)
        cg.setFillColor(NSColor(calibratedRed: 0.90, green: 0.93, blue: 0.97, alpha: 1.0).cgColor)
        cg.fill(titleRect)

        let dotRadius = max(1.0, winH * 0.052)
        let dotY = winRect.maxY - titleH * 0.5
        let startX = winRect.minX + winW * 0.11
        let spacing = dotRadius * 3.1
        let dotColors = [
            NSColor(calibratedRed: 1.0, green: 0.37, blue: 0.34, alpha: 1.0),
            NSColor(calibratedRed: 1.0, green: 0.74, blue: 0.18, alpha: 1.0),
            NSColor(calibratedRed: 0.16, green: 0.79, blue: 0.26, alpha: 1.0),
        ]
        for (idx, color) in dotColors.enumerated() {
            let cx = startX + CGFloat(idx) * spacing
            let dotRect = CGRect(x: cx - dotRadius, y: dotY - dotRadius, width: dotRadius * 2, height: dotRadius * 2)
            cg.setFillColor(color.cgColor)
            cg.fillEllipse(in: dotRect)
        }
        cg.restoreGState()
    }

    cg.restoreGState()

    return rep.representation(using: .png, properties: [:])
}

let sizes: [(String, Int)] = [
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

for (name, px) in sizes {
    guard let data = drawIcon(pixelSize: px) else {
        fputs("Failed to render \(name)\n", stderr)
        exit(1)
    }
    try data.write(to: iconsetDir.appendingPathComponent(name))
}

let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconsetDir.path, "-o", outputICNSPath]
try process.run()
process.waitUntilExit()

if process.terminationStatus != 0 {
    fputs("iconutil failed with status \(process.terminationStatus)\n", stderr)
    exit(process.terminationStatus)
}
