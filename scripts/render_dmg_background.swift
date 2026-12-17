#!/usr/bin/env swift
import AppKit
import CoreGraphics
import Foundation

/// Renders a Retina HiDPI (640x440 pt @ 1x & 2x) drag-to-Applications installer background for Imagine Recall.dmg.
func renderBackground(scale: Int, outURL: URL) throws {
    let wPts: CGFloat = 640
    let hPts: CGFloat = 440
    let wPx = Int(wPts) * scale
    let hPx = Int(hPts) * scale

    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: wPx,
        pixelsHigh: hPx,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else { fatalError("bitmap allocation failed") }
    rep.size = NSSize(width: wPts, height: hPts)

    NSGraphicsContext.saveGraphicsState()
    guard let ctx = NSGraphicsContext(bitmapImageRep: rep) else { fatalError("graphics context failed") }
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    cg.translateBy(x: 0, y: hPts)
    cg.scaleBy(x: 1, y: -1)

    let cs = CGColorSpaceCreateDeviceRGB()
    let bgColors = [
        NSColor(calibratedRed: 0.980, green: 0.988, blue: 0.998, alpha: 1).cgColor,
        NSColor(calibratedRed: 0.935, green: 0.955, blue: 0.982, alpha: 1).cgColor,
    ] as CFArray
    if let grad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0, 1]) {
        cg.drawLinearGradient(grad, start: CGPoint(x: 0, y: 0), end: CGPoint(x: 0, y: hPts), options: [])
    }

    let glowColors = [
        NSColor(calibratedRed: 0.22, green: 0.59, blue: 0.98, alpha: 0.11).cgColor,
        NSColor(calibratedRed: 0.22, green: 0.59, blue: 0.98, alpha: 0.0).cgColor,
    ] as CFArray
    if let glow = CGGradient(colorsSpace: cs, colors: glowColors, locations: [0, 1]) {
        cg.drawRadialGradient(
            glow,
            startCenter: CGPoint(x: wPts / 2, y: 207),
            startRadius: 0,
            endCenter: CGPoint(x: wPts / 2, y: 207),
            endRadius: 220,
            options: [.drawsBeforeStartLocation]
        )
    }

    // Two frosted rounded drop slots centered at (180, 207) and (460, 207)
    let slotW: CGFloat = 172
    let slotH: CGFloat = 176
    let slotY: CGFloat = 119
    for cx in [CGFloat(180), CGFloat(460)] {
        let rect = CGRect(x: cx - slotW / 2, y: slotY, width: slotW, height: slotH)
        let path = CGPath(roundedRect: rect, cornerWidth: 26, cornerHeight: 26, transform: nil)
        cg.saveGState()
        cg.setShadow(offset: CGSize(width: 0, height: -4), blur: 14, color: NSColor(white: 0, alpha: 0.05).cgColor)
        cg.setFillColor(NSColor(white: 1, alpha: 0.76).cgColor)
        cg.addPath(path)
        cg.fillPath()
        cg.restoreGState()

        cg.setStrokeColor(NSColor(calibratedRed: 0.22, green: 0.59, blue: 0.98, alpha: cx > 300 ? 0.36 : 0.16).cgColor)
        cg.setLineWidth(1.35)
        if cx > 300 {
            cg.setLineDash(phase: 0, lengths: [6, 5])
        }
        cg.addPath(path)
        cg.strokePath()
        cg.setLineDash(phase: 0, lengths: [])
    }

    // Clean azure drag arrow pointing from app -> Applications
    let arrowY: CGFloat = 207
    let x1: CGFloat = 288
    let x2: CGFloat = 352
    cg.setStrokeColor(NSColor(calibratedRed: 0.22, green: 0.59, blue: 0.98, alpha: 0.92).cgColor)
    cg.setLineWidth(3.2)
    cg.setLineCap(.round)
    cg.setLineJoin(.round)
    cg.beginPath()
    cg.move(to: CGPoint(x: x1, y: arrowY))
    cg.addLine(to: CGPoint(x: x2, y: arrowY))
    cg.move(to: CGPoint(x: x2 - 11, y: arrowY - 10))
    cg.addLine(to: CGPoint(x: x2, y: arrowY))
    cg.addLine(to: CGPoint(x: x2 - 11, y: arrowY + 10))
    cg.strokePath()

    // Subtle hairline separator above sovereignty footer
    cg.setStrokeColor(NSColor(calibratedRed: 0.08, green: 0.15, blue: 0.25, alpha: 0.08).cgColor)
    cg.setLineWidth(1)
    cg.beginPath()
    cg.move(to: CGPoint(x: 94, y: 318))
    cg.addLine(to: CGPoint(x: wPts - 94, y: 318))
    cg.strokePath()

    func drawCentered(_ text: String, yFromTop: CGFloat, font: NSFont, color: NSColor) {
        let para = NSMutableParagraphStyle()
        para.alignment = .center
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: color,
            .paragraphStyle: para,
        ]
        let attrStr = NSAttributedString(string: text, attributes: attrs)
        let size = attrStr.size()
        cg.saveGState()
        cg.scaleBy(x: 1, y: -1)
        attrStr.draw(in: CGRect(x: 0, y: -(yFromTop + size.height), width: wPts, height: size.height + 4))
        cg.restoreGState()
    }

    drawCentered(
        "Imagine Recall",
        yFromTop: 24,
        font: .systemFont(ofSize: 23, weight: .semibold),
        color: NSColor(calibratedRed: 0.07, green: 0.10, blue: 0.16, alpha: 1)
    )
    drawCentered(
        "100% on-device. Zero servers. Free forever.",
        yFromTop: 55,
        font: .systemFont(ofSize: 13.5, weight: .medium),
        color: NSColor(calibratedRed: 0.19, green: 0.45, blue: 0.78, alpha: 1)
    )
    drawCentered(
        "Drag Imagine Recall into Applications to install",
        yFromTop: 79,
        font: .systemFont(ofSize: 12.5, weight: .regular),
        color: NSColor(calibratedRed: 0.38, green: 0.44, blue: 0.53, alpha: 1)
    )

    drawCentered(
        "Sovereign by design: your voice, transcripts, and notes belong strictly to you.",
        yFromTop: 334,
        font: .systemFont(ofSize: 12.5, weight: .semibold),
        color: NSColor(calibratedRed: 0.12, green: 0.16, blue: 0.23, alpha: 1)
    )
    drawCentered(
        "Plain Markdown in your own iCloud Drive  ·  Works in Airplane Mode  ·  No account",
        yFromTop: 358,
        font: .systemFont(ofSize: 11.5, weight: .regular),
        color: NSColor(calibratedRed: 0.34, green: 0.40, blue: 0.49, alpha: 1)
    )
    drawCentered(
        "Apple Notarized  ·  Open Source (AGPL-3.0)",
        yFromTop: 392,
        font: .systemFont(ofSize: 11, weight: .medium),
        color: NSColor(calibratedRed: 0.46, green: 0.52, blue: 0.60, alpha: 1)
    )

    NSGraphicsContext.restoreGraphicsState()
    guard let png = rep.representation(using: .png, properties: [:]) else { fatalError("png encode failed") }
    try png.write(to: outURL)
}

guard CommandLine.arguments.count >= 2 else {
    fputs("usage: render_dmg_background.swift <output-dir>\n", stderr)
    exit(1)
}
let outDir = URL(fileURLWithPath: CommandLine.arguments[1])
try renderBackground(scale: 1, outURL: outDir.appendingPathComponent("bg@1x.png"))
try renderBackground(scale: 2, outURL: outDir.appendingPathComponent("bg@2x.png"))
