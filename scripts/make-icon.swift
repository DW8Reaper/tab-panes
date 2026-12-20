#!/usr/bin/env swift
//
// Renders Resources/AppIcon.icns.
//
//   swift scripts/make-icon.swift [output-directory]
//
// The artwork is drawn, not scaled: every size in the iconset is rendered at its
// native pixel dimensions from the same proportional description, so a 16pt icon
// is a crisp small drawing rather than a mushy downsample of a 1024pt one. Detail
// that cannot survive at small sizes (the split between two tabs) is dropped
// rather than rendered as grey fuzz — see `isDetailed`.
//
// The app is an LSUIElement agent with no Dock icon, so this shows up in Finder,
// in the About box, and — the one that matters — in System Settings › Privacy &
// Security › Accessibility, where the user has to recognise it to grant
// permission.

import AppKit
import Foundation

/// Everything is described on a 1024-point grid and multiplied by `scale`.
///
/// Coordinates are given **y-down from the top-left**, matching how the layout is
/// described everywhere else in this project; `point`/`rect` flip them into the
/// y-up context AppKit draws in.
struct IconRenderer {
    let scale: CGFloat
    /// Below 128 pt the two-tab split and the gap under the tab bar collapse into
    /// grey mush. Small sizes get the same composition with that detail merged.
    let isDetailed: Bool
    /// At 16 and 32 pt there are simply not enough pixels to spend on a shadow
    /// margin, so the body grows into it — which is what Apple's own small icons
    /// do. Above that the standard Big Sur grid applies: an 824-wide rounded
    /// square centred in 1024, the rest left for the shadow.
    let isCompact: Bool

    private var bodySide: CGFloat { isCompact ? 940 : 824 }
    private var bodyOrigin: CGFloat { (1024 - bodySide) / 2 }
    private var bodyRadius: CGFloat { bodySide * 0.2245 }

    // The column layout, in fractions of the body so it grows with it: the same
    // shape the app puts on screen — a tab bar strip per column, a gap, then the
    // windows.
    private var contentX: CGFloat { bodyOrigin + bodySide * 0.170 }
    private var contentY: CGFloat { bodyOrigin + bodySide * 0.192 }
    private var contentWidth: CGFloat { bodySide * 0.660 }
    private var contentHeight: CGFloat { bodySide * 0.616 }
    private var columnGap: CGFloat { bodySide * 0.034 }
    private var headerHeight: CGFloat { bodySide * 0.080 }
    private var headerToBody: CGFloat { bodySide * 0.024 }

    private var columnWidth: CGFloat { (contentWidth - columnGap * 2) / 3 }

    private func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
        CGPoint(x: x * scale, y: (1024 - y) * scale)
    }

    private func rect(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat) -> CGRect {
        CGRect(x: x * scale, y: (1024 - y - height) * scale, width: width * scale, height: height * scale)
    }

    private func rounded(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat) -> NSBezierPath {
        NSBezierPath(roundedRect: rect(x, y, width, height), xRadius: radius * scale, yRadius: radius * scale)
    }

    private func columnX(_ index: Int) -> CGFloat {
        contentX + (columnWidth + columnGap) * CGFloat(index)
    }

    // MARK: - Palette

    private let gradientTop = NSColor(srgbRed: 0.431, green: 0.545, blue: 1.000, alpha: 1)
    private let gradientBottom = NSColor(srgbRed: 0.157, green: 0.184, blue: 0.643, alpha: 1)
    private let cursorFill = NSColor(srgbRed: 0.075, green: 0.102, blue: 0.271, alpha: 1)

    // MARK: - Drawing

    func draw() {
        let body = NSBezierPath(
            roundedRect: rect(bodyOrigin, bodyOrigin, bodySide, bodySide),
            xRadius: bodyRadius * scale,
            yRadius: bodyRadius * scale
        )
        drawBodyShadow(body)
        drawBodyFill(body)
        drawColumns()
        drawCursor()
        drawBodyRim(body)
    }

    private func drawBodyShadow(_ body: NSBezierPath) {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(isCompact ? 0.22 : 0.30)
        shadow.shadowBlurRadius = (isCompact ? 12 : 30) * scale
        shadow.shadowOffset = CGSize(width: 0, height: (isCompact ? -5 : -12) * scale)
        shadow.set()
        NSColor.black.setFill()
        body.fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawBodyFill(_ body: NSBezierPath) {
        NSGradient(starting: gradientTop, ending: gradientBottom)?.draw(in: body, angle: -90)

        // A soft light across the top half, which is what stops a flat gradient
        // reading as a printed sticker.
        NSGraphicsContext.saveGraphicsState()
        body.setClip()
        let sheen = NSGradient(
            starting: NSColor.white.withAlphaComponent(0.20),
            ending: NSColor.white.withAlphaComponent(0)
        )
        sheen?.draw(in: rect(bodyOrigin, bodyOrigin, bodySide, bodySide * 0.55), angle: -90)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// A hairline inside the edge, so the icon keeps a defined silhouette against
    /// a dark Finder background.
    private func drawBodyRim(_ body: NSBezierPath) {
        NSGraphicsContext.saveGraphicsState()
        body.setClip()
        NSColor.white.withAlphaComponent(0.28).setStroke()
        body.lineWidth = max(1, 5 * scale)
        body.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Three columns, each a tab bar strip above its windows — the app's own
    /// layout, and the same idea as the status-bar `rectangle.split.3x1` glyph.
    private func drawColumns() {
        // Compact sizes lose the gap between a tab bar and its windows — at 16 pt
        // it is a sub-pixel line that renders as haze between two grey smudges.
        // The column becomes one shape with a brighter cap, which is the same
        // reading with half the edges.
        let gap = isDetailed ? headerToBody : 0
        let windowsTop = contentY + headerHeight + gap
        let windowsHeight = contentHeight - headerHeight - gap
        let bodyRadius = bodySide * 0.032
        let tabRadius = bodySide * 0.027

        for index in 0..<3 {
            let x = columnX(index)
            // The middle column reads as the focused one: brighter windows and two
            // tabs rather than one, so the icon says "tabs" and not just "columns".
            let isFocused = index == 1
            // Near-white, not a translucent wash. The gap between a tab bar and
            // its windows is what separates them, so both can be bright — and at
            // this size only a strong value difference against the blue reads as
            // "a window" rather than "a smudge".
            NSColor.white.withAlphaComponent(isFocused ? 0.95 : 0.76).setFill()
            rounded(x, windowsTop, columnWidth, windowsHeight, bodyRadius).fill()

            if isFocused, isDetailed {
                let tabGap = bodySide * 0.015
                let tabWidth = (columnWidth - tabGap) / 2
                NSColor.white.setFill()
                rounded(x, contentY, tabWidth, headerHeight, tabRadius).fill()
                // The second tab is dimmed: one active tab per column is the whole
                // model, and showing it here is the difference between "columns"
                // and "tabbed columns".
                NSColor.white.withAlphaComponent(0.58).setFill()
                rounded(x + tabWidth + tabGap, contentY, tabWidth, headerHeight, tabRadius).fill()
            } else {
                NSColor.white.withAlphaComponent(isFocused ? 1.0 : 0.88).setFill()
                rounded(x, contentY, columnWidth, headerHeight, tabRadius).fill()
            }
        }
    }

    /// The pointer, because half of what this app does is driven by the mouse —
    /// dragging windows into columns and dragging the dividers between them. (The
    /// other half is the keyboard, which an icon cannot show without turning into
    /// a diagram.)
    ///
    /// Dark fill with a white outline rather than the reverse: it has to stay
    /// legible both over a white column and over the blue background, and only
    /// this way round works on both.
    private func drawCursor() {
        // The classic arrow, in units of its own height, from the tip.
        let outline: [(CGFloat, CGFloat)] = [
            (0.000, 0.000),
            (0.000, 1.400),
            (0.345, 1.060),
            (0.555, 1.560),
            (0.775, 1.465),
            (0.565, 0.985),
            (0.990, 0.955),
        ]
        let tipX = bodyOrigin + bodySide * 0.621
        let tipY = bodyOrigin + bodySide * 0.393
        // Bigger when there is less to work with: at 32 pt a proportionally
        // "correct" pointer is four pixels of nothing.
        let size = bodySide * (isDetailed ? 0.259 : 0.290)

        let path = NSBezierPath()
        for (index, unit) in outline.enumerated() {
            let position = point(tipX + unit.0 * size, tipY + unit.1 * size)
            if index == 0 { path.move(to: position) } else { path.line(to: position) }
        }
        path.close()
        path.lineJoinStyle = .round

        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.shadowBlurRadius = 22 * scale
        shadow.shadowOffset = CGSize(width: 0, height: -8 * scale)
        shadow.set()
        // Stroke first and wide, so the white halo sits *outside* the dark body
        // instead of eating into it.
        NSColor.white.setStroke()
        // A wider halo at small sizes, so the pointer keeps a silhouette instead
        // of blending into whichever column it happens to be over.
        path.lineWidth = bodySide * (isDetailed ? 0.032 : 0.048) * scale
        path.stroke()
        NSGraphicsContext.restoreGraphicsState()

        cursorFill.setFill()
        path.fill()
    }
}

// MARK: - Output

func render(pixels: Int) -> NSBitmapImageRep {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("could not allocate a \(pixels)×\(pixels) bitmap")
    }
    rep.size = CGSize(width: pixels, height: pixels)

    NSGraphicsContext.saveGraphicsState()
    guard let context = NSGraphicsContext(bitmapImageRep: rep) else {
        fatalError("could not create a drawing context")
    }
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    context.shouldAntialias = true

    IconRenderer(
        scale: CGFloat(pixels) / 1024,
        isDetailed: pixels >= 128,
        isCompact: pixels <= 32
    ).draw()

    context.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
    return rep
}

let outputDirectory = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "Resources/AppIcon.iconset"
try? FileManager.default.removeItem(atPath: outputDirectory)
try FileManager.default.createDirectory(atPath: outputDirectory, withIntermediateDirectories: true)

// The names `iconutil` expects. Each logical size needs its @2x companion, which
// is simply the next power of two rendered natively.
let variants: [(name: String, pixels: Int)] = [
    ("icon_16x16", 16),
    ("icon_16x16@2x", 32),
    ("icon_32x32", 32),
    ("icon_32x32@2x", 64),
    ("icon_128x128", 128),
    ("icon_128x128@2x", 256),
    ("icon_256x256", 256),
    ("icon_256x256@2x", 512),
    ("icon_512x512", 512),
    ("icon_512x512@2x", 1024),
]

for variant in variants {
    guard let data = render(pixels: variant.pixels).representation(using: .png, properties: [:]) else {
        fatalError("could not encode \(variant.name)")
    }
    try data.write(to: URL(fileURLWithPath: "\(outputDirectory)/\(variant.name).png"))
    print("  \(variant.name).png  \(variant.pixels)×\(variant.pixels)")
}
