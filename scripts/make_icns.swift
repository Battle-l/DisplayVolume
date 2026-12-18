#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count >= 3 else {
    fputs("Usage: make_icns.swift <input.jpg|png> <output.icns> [preview.png]\n", stderr)
    exit(1)
}

let inputPath = CommandLine.arguments[1]
let outputPath = CommandLine.arguments[2]
let previewPath = CommandLine.arguments.count >= 4 ? CommandLine.arguments[3] : nil

guard let srcImage = NSImage(contentsOfFile: inputPath),
      let srcCG = srcImage.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
    fputs("Failed to load input image: \(inputPath)\n", stderr)
    exit(1)
}

/// Render a 1024x1024 macOS HIG squircle icon with exact 100px padding,
/// rounded-square mask, subtle drop shadow, and subtle rim highlight.
func renderMacOSMasterIcon(from source: CGImage) -> CGImage {
    let canvasSize = 1024
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue

    guard let ctx = CGContext(
        data: nil,
        width: canvasSize,
        height: canvasSize,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fatalError("Failed to create CGContext")
    }

    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // Apple macOS HIG icon grid: 824x824 squircle centered in 1024x1024
    let inset: CGFloat = 100.0
    let iconRect = CGRect(x: inset, y: inset, width: 824.0, height: 824.0)
    let cornerRadius: CGFloat = 185.4
    let squirclePath = CGPath(
        roundedRect: iconRect,
        cornerWidth: cornerRadius,
        cornerHeight: cornerRadius,
        transform: nil
    )

    // 1. Subtle elevation shadow
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14),
        blur: 28,
        color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.34)
    )
    ctx.setFillColor(CGColor(red: 0.05, green: 0.08, blue: 0.18, alpha: 1.0))
    ctx.addPath(squirclePath)
    ctx.fillPath()
    ctx.restoreGState()

    // 2. Clipped artwork scaled cleanly into the 824x824 squircle
    ctx.saveGState()
    ctx.addPath(squirclePath)
    ctx.clip()

    let bleed: CGFloat = 8.0
    let drawRect = iconRect.insetBy(dx: -bleed, dy: -bleed)
    ctx.draw(source, in: drawRect)

    // Subtle glass inner border highlight
    let innerBorderPath = CGPath(
        roundedRect: iconRect.insetBy(dx: 1.5, dy: 1.5),
        cornerWidth: cornerRadius - 1.5,
        cornerHeight: cornerRadius - 1.5,
        transform: nil
    )
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.22))
    ctx.setLineWidth(3.0)
    ctx.addPath(innerBorderPath)
    ctx.strokePath()
    ctx.restoreGState()

    return ctx.makeImage()!
}

func renderPNGData(_ image: CGImage, size: Int) -> Data {
    let colorSpace = CGColorSpaceCreateDeviceRGB()
    let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
    guard let ctx = CGContext(
        data: nil,
        width: size,
        height: size,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: bitmapInfo
    ) else {
        fatalError("Failed to create resize context")
    }
    ctx.interpolationQuality = .high
    ctx.draw(image, in: CGRect(x: 0, y: 0, width: size, height: size))

    guard let resized = ctx.makeImage() else { fatalError("Failed to make resized image") }
    let rep = NSBitmapImageRep(cgImage: resized)
    rep.size = NSSize(width: size, height: size)
    guard let data = rep.representation(using: .png, properties: [:]) else {
        fatalError("Failed to encode PNG")
    }
    return data
}

func appendUInt32BE(_ data: inout Data, _ value: UInt32) {
    var be = value.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

let master = renderMacOSMasterIcon(from: srcCG)

// Standard Apple ICNS PNG chunks covering 1x and 2x Retina resolutions
let icnsChunks: [(String, Int)] = [
    ("icp4", 16),    // 16x16
    ("ic11", 32),    // 16x16@2x
    ("icp5", 32),    // 32x32
    ("ic12", 64),    // 32x32@2x
    ("icp6", 64),    // 64x64
    ("ic07", 128),   // 128x128
    ("ic13", 256),   // 128x128@2x
    ("ic08", 256),   // 256x256
    ("ic14", 512),   // 256x256@2x
    ("ic09", 512),   // 512x512
    ("ic10", 1024)   // 512x512@2x
]

var pngCache: [Int: Data] = [:]
var body = Data()

for (tag, px) in icnsChunks {
    let png = pngCache[px] ?? {
        let d = renderPNGData(master, size: px)
        pngCache[px] = d
        return d
    }()
    body.append(contentsOf: tag.utf8)
    appendUInt32BE(&body, UInt32(8 + png.count))
    body.append(png)
}

var icnsData = Data()
icnsData.append(contentsOf: "icns".utf8)
appendUInt32BE(&icnsData, UInt32(8 + body.count))
icnsData.append(body)

let outURL = URL(fileURLWithPath: outputPath)
try FileManager.default.createDirectory(at: outURL.deletingLastPathComponent(), withIntermediateDirectories: true)
try icnsData.write(to: outURL)

if let previewPath = previewPath {
    let previewData = pngCache[512] ?? renderPNGData(master, size: 512)
    try previewData.write(to: URL(fileURLWithPath: previewPath))
}

print("✅ Generated \(outputPath) (\(icnsData.count) bytes)")
