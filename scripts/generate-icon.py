#!/usr/bin/env python3
"""Render CleanTree's macOS HIG squircle AppIcon.icns (and preview PNG) from master artwork."""

import argparse
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
DEFAULT_OUT = ROOT / "dist" / "AppIcon.icns"
DEFAULT_SOURCE = ROOT / "assets" / "cleantree-icon-1024.png"

SWIFT_RENDERER = r'''
import AppKit
import CoreGraphics
import Foundation

guard CommandLine.arguments.count == 4 else {
    fputs("Usage: icongen <iconset_dir> <source_png_or_empty> <squircle_preview_or_empty>\n", stderr)
    exit(2)
}

let iconsetDir = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let sourcePath = CommandLine.arguments[2]
let previewPath = CommandLine.arguments[3]
try FileManager.default.createDirectory(at: iconsetDir, withIntermediateDirectories: true)

func makeColor(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1.0) -> CGColor {
    CGColor(srgbRed: r / 255.0, green: g / 255.0, blue: b / 255.0, alpha: a)
}

let sourceImage: CGImage? = {
    guard !sourcePath.isEmpty,
          let nsImg = NSImage(contentsOfFile: sourcePath),
          let cgImg = nsImg.cgImage(forProposedRect: nil, context: nil, hints: nil) else {
        return nil
    }
    return cgImg
}()

func drawMasterArtworkIcon(in ctx: CGContext, size: CGFloat, image: CGImage) {
    let s = size / 1024.0
    ctx.saveGState()
    ctx.interpolationQuality = .high
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    // macOS Big Sur+ / Sonoma+ HIG icon geometry: 824x824 squircle inside 1024x1024 canvas
    let pad = 100.0 * s
    let cardLen = 824.0 * s
    let radius = 185.0 * s
    let cardRect = CGRect(x: pad, y: pad, width: cardLen, height: cardLen)

    // Build continuous-corner squircle via NSBezierPath (origin bottom-left in standard CGContext)
    let bezier = NSBezierPath(roundedRect: cardRect, xRadius: radius, yRadius: radius)
    let cardPath = CGMutablePath()
    var pts = [NSPoint](repeating: .zero, count: 3)
    for idx in 0..<bezier.elementCount {
        switch bezier.element(at: idx, associatedPoints: &pts) {
        case .moveTo: cardPath.move(to: pts[0])
        case .lineTo: cardPath.addLine(to: pts[0])
        case .curveTo, .cubicCurveTo: cardPath.addCurve(to: pts[2], control1: pts[0], control2: pts[1])
        case .closePath: cardPath.closeSubpath()
        case .quadraticCurveTo: cardPath.addQuadCurve(to: pts[1], control: pts[0])
        @unknown default: break
        }
    }

    // Subtle macOS Dock drop shadow beneath squircle
    ctx.saveGState()
    ctx.setShadow(
        offset: CGSize(width: 0, height: -14.0 * s),
        blur: 28.0 * s,
        color: CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 0.44)
    )
    ctx.addPath(cardPath)
    ctx.setFillColor(makeColor(10, 26, 20))
    ctx.fillPath()
    ctx.restoreGState()

    // Clip master artwork cleanly into HIG squircle
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()

    // Base fill matching deep pine background, then fit full-bleed artwork cleanly inside cardRect
    ctx.setFillColor(makeColor(14, 34, 26))
    ctx.fill(cardRect)
    let insetScale: CGFloat = 1.04
    let drawLen = cardLen * insetScale
    let drawOffset = (drawLen - cardLen) / 2.0
    let drawRect = CGRect(x: pad - drawOffset, y: pad - drawOffset, width: drawLen, height: drawLen)
    ctx.draw(image, in: drawRect)

    // Subtle top-down glass sheen & inner rim
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!
    let sheen = CGGradient(
        colorsSpace: cs,
        colors: [makeColor(255, 255, 255, 0.14), makeColor(255, 255, 255, 0.0)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(
        sheen,
        start: CGPoint(x: cardRect.midX, y: cardRect.maxY),
        end: CGPoint(x: cardRect.midX, y: cardRect.midY),
        options: []
    )
    ctx.restoreGState()

    // Crisp inner specular rim highlight
    let rimInset = 2.0 * s
    let rimRect = cardRect.insetBy(dx: rimInset, dy: rimInset)
    let rimRadius = max(1, radius - rimInset)
    let rimBezier = NSBezierPath(roundedRect: rimRect, xRadius: rimRadius, yRadius: rimRadius)
    let rimPath = CGMutablePath()
    for idx in 0..<rimBezier.elementCount {
        switch rimBezier.element(at: idx, associatedPoints: &pts) {
        case .moveTo: rimPath.move(to: pts[0])
        case .lineTo: rimPath.addLine(to: pts[0])
        case .curveTo, .cubicCurveTo: rimPath.addCurve(to: pts[2], control1: pts[0], control2: pts[1])
        case .closePath: rimPath.closeSubpath()
        case .quadraticCurveTo: rimPath.addQuadCurve(to: pts[1], control: pts[0])
        @unknown default: break
        }
    }
    ctx.addPath(rimPath)
    ctx.setStrokeColor(makeColor(255, 255, 255, size >= 64 ? 0.18 : 0.22))
    ctx.setLineWidth(max(1.0, 3.0 * s))
    ctx.strokePath()

    ctx.restoreGState()
}

func drawVectorTreeRakeFallback(in ctx: CGContext, size: CGFloat) {
    let scale = size / 1024.0
    ctx.saveGState()
    ctx.translateBy(x: 0, y: size)
    ctx.scaleBy(x: scale, y: -scale)
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)
    let cs = CGColorSpace(name: CGColorSpace.sRGB)!

    let cardRect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let cardPath = CGPath(roundedRect: cardRect, cornerWidth: 185, cornerHeight: 185, transform: nil)
    ctx.saveGState()
    ctx.addPath(cardPath)
    ctx.clip()
    let bgGrad = CGGradient(
        colorsSpace: cs,
        colors: [makeColor(22, 52, 39), makeColor(11, 26, 20)] as CFArray,
        locations: [0.0, 1.0]
    )!
    ctx.drawLinearGradient(bgGrad, start: CGPoint(x: 100, y: 100), end: CGPoint(x: 924, y: 924), options: [])
    ctx.restoreGState()

    // Minimalist vector tree-trunk rake fallback
    ctx.setStrokeColor(makeColor(203, 213, 225))
    ctx.setLineWidth(18)
    ctx.setLineCap(.round)
    for dx in [-140.0, -90.0, -45.0, 0.0, 45.0, 90.0, 140.0] {
        ctx.move(to: CGPoint(x: 512 + dx * 0.25, y: 585))
        ctx.addLine(to: CGPoint(x: 512 + dx, y: 805))
        ctx.strokePath()
    }
    ctx.setFillColor(makeColor(180, 122, 74))
    ctx.fill(CGRect(x: 492, y: 310, width: 40, height: 270))
    ctx.setFillColor(makeColor(52, 211, 153))
    ctx.fillEllipse(in: CGRect(x: 320, y: 170, width: 384, height: 210))
    ctx.restoreGState()
}

func renderBitmap(px: Int) -> Data? {
    guard let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ), let nsCtx = NSGraphicsContext(bitmapImageRep: rep) else {
        return nil
    }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = nsCtx
    let cg = nsCtx.cgContext
    cg.clear(CGRect(x: 0, y: 0, width: px, height: px))
    if let sourceImage {
        drawMasterArtworkIcon(in: cg, size: CGFloat(px), image: sourceImage)
    } else {
        drawVectorTreeRakeFallback(in: cg, size: CGFloat(px))
    }
    nsCtx.flushGraphics()
    NSGraphicsContext.restoreGraphicsState()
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
    ("icon_512x512@2x.png", 1024)
]

for (filename, px) in sizes {
    guard let png = renderBitmap(px: px) else {
        fputs("Failed to render PNG for \(filename)\n", stderr)
        exit(1)
    }
    try png.write(to: iconsetDir.appendingPathComponent(filename))
}

if !previewPath.isEmpty {
    guard let previewPng = renderBitmap(px: 512) else {
        fputs("Failed to render squircle preview PNG\n", stderr)
        exit(1)
    }
    try previewPng.write(to: URL(fileURLWithPath: previewPath))
}
'''


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate CleanTree macOS AppIcon.icns")
    parser.add_argument("--out", type=Path, default=DEFAULT_OUT, help="Output .icns path")
    parser.add_argument(
        "--source",
        type=Path,
        default=DEFAULT_SOURCE,
        help="1024x1024 full-bleed PNG artwork",
    )
    parser.add_argument(
        "--squircle-out",
        type=Path,
        default=None,
        help="Optional output path for a 512x512 transparent squircle preview PNG",
    )
    args = parser.parse_args()

    out_path = args.out.resolve()
    out_path.parent.mkdir(parents=True, exist_ok=True)
    src_arg = str(args.source.resolve()) if args.source.is_file() else ""
    preview_arg = str(args.squircle_out.resolve()) if args.squircle_out else ""

    with tempfile.TemporaryDirectory(prefix="cleantree-icon-") as tmp:
        tmp_dir = Path(tmp)
        swift_file = tmp_dir / "render_icon.swift"
        iconset_dir = tmp_dir / "AppIcon.iconset"
        swift_file.write_text(SWIFT_RENDERER, encoding="utf-8")

        subprocess.run(
            ["/usr/bin/swift", str(swift_file), str(iconset_dir), src_arg, preview_arg],
            check=True,
        )
        subprocess.run(
            ["/usr/bin/iconutil", "-c", "icns", str(iconset_dir), "-o", str(out_path)],
            check=True,
        )

    if not out_path.is_file() or out_path.stat().st_size == 0:
        print(f"error: generated icon missing or empty: {out_path}", file=sys.stderr)
        return 1
    print(f"Generated {out_path} ({out_path.stat().st_size} bytes)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
