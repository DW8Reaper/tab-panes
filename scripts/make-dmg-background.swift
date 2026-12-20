#!/usr/bin/env swift
//
// Renders the background of the installer disk image's Finder window.
//
//   swift scripts/make-dmg-background.swift <output-directory>
//
// Writes background.png (1x) and background@2x.png (2x); make-dmg.sh joins them
// with `tiffutil -cathidpicheck` into one TIFF, which is the form Finder picks the
// right resolution from. Drawn rather than stored for the same reason as the icon:
// both sizes come from one description, so neither is a resample of the other.
//
// The geometry here is shared with make-dmg.sh — the window size and the two icon
// centres. Finder draws the icons and their labels itself; this only draws what
// goes between and beneath them.

import AppKit
import Foundation

/// The window's content size in points. make-dmg.sh sizes the window from these.
let width: CGFloat = 640
let height: CGFloat = 400
/// Icon centres, y-down as Finder positions them. Keep in step with make-dmg.sh.
let appCentre = CGPoint(x: 160, y: 180)
let applicationsCentre = CGPoint(x: 480, y: 180)
/// Finder's icon size in the window, also set by make-dmg.sh.
let iconSize: CGFloat = 128

func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x, y: height - y) }

func draw() {
    // Near-white, so a few points of mismatch between the window and the image
    // (Finder's title bar height is not ours to fix) read as nothing.
    NSColor(srgbRed: 0.965, green: 0.965, blue: 0.972, alpha: 1).setFill()
    CGRect(x: 0, y: 0, width: width, height: height).fill()

    drawArrow()
    drawCaption()
}

/// A plain, slightly rounded arrow between the two icons — the one instruction the
/// window exists to give.
func drawArrow() {
    let gap: CGFloat = 26
    let startX = appCentre.x + iconSize / 2 + gap
    let endX = applicationsCentre.x - iconSize / 2 - gap
    let y = appCentre.y
    let shaft: CGFloat = 7
    let headLength: CGFloat = 26
    let headHalfWidth: CGFloat = 20

    let path = NSBezierPath()
    path.move(to: point(startX, y - shaft / 2))
    path.line(to: point(endX - headLength, y - shaft / 2))
    path.line(to: point(endX - headLength, y - headHalfWidth))
    path.line(to: point(endX, y))
    path.line(to: point(endX - headLength, y + headHalfWidth))
    path.line(to: point(endX - headLength, y + shaft / 2))
    path.line(to: point(startX, y + shaft / 2))
    path.close()
    path.lineJoinStyle = .round

    // The icon's own blues (make-icon.swift's gradient), so the arrow belongs to it.
    NSColor(srgbRed: 0.294, green: 0.365, blue: 0.820, alpha: 1).setFill()
    path.fill()
}

func drawCaption() {
    let paragraph = NSMutableParagraphStyle()
    paragraph.alignment = .center

    let title: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 15, weight: .semibold),
        .foregroundColor: NSColor(srgbRed: 0.16, green: 0.16, blue: 0.18, alpha: 1),
        .paragraphStyle: paragraph,
    ]
    let detail: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .regular),
        .foregroundColor: NSColor(srgbRed: 0.42, green: 0.42, blue: 0.45, alpha: 1),
        .paragraphStyle: paragraph,
    ]

    // Below the icon labels, which Finder draws about 20 pt under each icon.
    let titleTop: CGFloat = 290
    NSAttributedString(string: "Drag TabPanes into Applications", attributes: title)
        .draw(in: CGRect(x: 0, y: height - titleTop - 20, width: width, height: 20))
    NSAttributedString(
        string: "Then open it from Applications and allow Accessibility when asked.",
        attributes: detail
    )
    .draw(in: CGRect(x: 0, y: height - titleTop - 46, width: width, height: 18))
}

func render(scale: CGFloat) -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: Int(width * scale),
        pixelsHigh: Int(height * scale),
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("could not allocate the background bitmap")
    }
    // Points, not pixels: this is what gives the 2x PNG its 144 dpi, which
    // `tiffutil -cathidpicheck` requires before it will pair the two.
    rep.size = CGSize(width: width, height: height)

    NSGraphicsContext.saveGraphicsState()
    guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("could not create a drawing context")
    }
    NSGraphicsContext.current = context
    context.shouldAntialias = true
    draw()
    context.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let arguments = CommandLine.arguments
guard arguments.count == 2 else {
    FileHandle.standardError.write("usage: make-dmg-background.swift <output-directory>\n".data(using: .utf8)!)
    exit(1)
}
let directory = URL(fileURLWithPath: arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

for (scale, name) in [(CGFloat(1), "background.png"), (CGFloat(2), "background@2x.png")] {
    guard let data = render(scale: scale).representation(using: .png, properties: [:]) else {
        fatalError("could not encode \(name)")
    }
    try data.write(to: directory.appendingPathComponent(name))
}
