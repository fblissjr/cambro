#!/usr/bin/env bash
set -euo pipefail

# Generates a native macOS 27.2+ continuous-squircle AppIcon.icns for Cambro.
# Usage: ./scripts/make_icns.sh <output.icns> [optional-resources-dir]

if [ "$#" -lt 1 ]; then
  echo "Usage: $0 <output.icns> [optional-resources-dir]" >&2
  exit 1
fi

OUT_ICNS="$1"
RESOURCES_DIR="${2:-$(dirname "$OUT_ICNS")}"
mkdir -p "$(dirname "$OUT_ICNS")" "$RESOURCES_DIR"

WORK_DIR="$(mktemp -d /tmp/cambro-icon.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

MASTER_PNG="$WORK_DIR/AppIcon-1024.png"

# Render a crisp 1024x1024 continuous-squircle (n=5.0, 824pt grid) Cambro icon using CoreGraphics.
cat > "$WORK_DIR/render_icon.swift" <<'SWIFT'
import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let args = CommandLine.arguments
guard args.count >= 2 else { exit(2) }
let outURL = URL(fileURLWithPath: args[1])

let size = 1024
let cs = CGColorSpaceCreateDeviceRGB()
let bitmapInfo = CGImageAlphaInfo.premultipliedLast.rawValue
guard let ctx = CGContext(
    data: nil,
    width: size,
    height: size,
    bitsPerComponent: 8,
    bytesPerRow: size * 4,
    space: cs,
    bitmapInfo: bitmapInfo
) else { exit(3) }

ctx.setAllowsAntialiasing(true)
ctx.setShouldAntialias(true)
ctx.interpolationQuality = .high

// Continuous superellipse (squircle) matching macOS Tahoe / Golden Gate 824pt grid on 1024pt canvas.
func makeSquirclePath(center: CGPoint, halfSize: CGFloat, exponent: CGFloat = 5.0, steps: Int = 360) -> CGPath {
    let path = CGMutablePath()
    for i in 0...steps {
        let theta = (CGFloat(i) / CGFloat(steps)) * 2.0 * .pi
        let c = cos(theta)
        let s = sin(theta)
        let x = center.x + (c >= 0 ? 1 : -1) * pow(abs(c), 2.0 / exponent) * halfSize
        let y = center.y + (s >= 0 ? 1 : -1) * pow(abs(s), 2.0 / exponent) * halfSize
        if i == 0 {
            path.move(to: CGPoint(x: x, y: y))
        } else {
            path.addLine(to: CGPoint(x: x, y: y))
        }
    }
    path.closeSubpath()
    return path
}

let center = CGPoint(x: 512, y: 512)
let squircle = makeSquirclePath(center: center, halfSize: 412, exponent: 5.0)

// Soft drop shadow beneath the squircle
ctx.saveGState()
ctx.setShadow(offset: CGSize(width: 0, height: -18), blur: 34, color: CGColor(red: 0, green: 0, blue: 0, alpha: 0.36))
ctx.addPath(squircle)
ctx.setFillColor(CGColor(red: 0.08, green: 0.09, blue: 0.13, alpha: 1.0))
ctx.fillPath()
ctx.restoreGState()

// Clip to squircle for obsidian-slate studio gradient
ctx.saveGState()
ctx.addPath(squircle)
ctx.clip()

let bgColors = [
    CGColor(red: 0.15, green: 0.17, blue: 0.24, alpha: 1.0),
    CGColor(red: 0.07, green: 0.08, blue: 0.12, alpha: 1.0),
] as CFArray
if let bgGrad = CGGradient(colorsSpace: cs, colors: bgColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(
        bgGrad,
        start: CGPoint(x: 512, y: 924),
        end: CGPoint(x: 512, y: 100),
        options: []
    )
}

// Subtle top specular Liquid Glass sheen
let sheenColors = [
    CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.14),
    CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0),
] as CFArray
if let sheenGrad = CGGradient(colorsSpace: cs, colors: sheenColors, locations: [0.0, 1.0]) {
    ctx.drawRadialGradient(
        sheenGrad,
        startCenter: CGPoint(x: 512, y: 860),
        startRadius: 20,
        endCenter: CGPoint(x: 512, y: 760),
        endRadius: 460,
        options: []
    )
}

// Viewfinder frame brackets (subtle precision corner marks)
ctx.setStrokeColor(CGColor(red: 0.72, green: 0.80, blue: 0.94, alpha: 0.35))
ctx.setLineWidth(14)
ctx.setLineCap(.round)
let inset: CGFloat = 220
let leg: CGFloat = 68
let corners: [(CGPoint, CGPoint, CGPoint)] = [
    (CGPoint(x: inset, y: 1024 - inset - leg), CGPoint(x: inset, y: 1024 - inset), CGPoint(x: inset + leg, y: 1024 - inset)),
    (CGPoint(x: 1024 - inset - leg, y: 1024 - inset), CGPoint(x: 1024 - inset, y: 1024 - inset), CGPoint(x: 1024 - inset, y: 1024 - inset - leg)),
    (CGPoint(x: inset, y: inset + leg), CGPoint(x: inset, y: inset), CGPoint(x: inset + leg, y: inset)),
    (CGPoint(x: 1024 - inset - leg, y: inset), CGPoint(x: 1024 - inset, y: inset), CGPoint(x: 1024 - inset, y: inset + leg)),
]
for (p1, p2, p3) in corners {
    ctx.move(to: p1)
    ctx.addLine(to: p2)
    ctx.addLine(to: p3)
}
ctx.strokePath()

// Outer glass aperture ring
ctx.setStrokeColor(CGColor(red: 0.92, green: 0.95, blue: 1.0, alpha: 0.22))
ctx.setLineWidth(18)
ctx.addEllipse(in: CGRect(x: 512 - 210, y: 512 - 210, width: 420, height: 420))
ctx.strokePath()

// Luminous crimson-coral recording core
let coreGlowColors = [
    CGColor(red: 1.0, green: 0.26, blue: 0.30, alpha: 0.50),
    CGColor(red: 1.0, green: 0.16, blue: 0.22, alpha: 0.0),
] as CFArray
if let glowGrad = CGGradient(colorsSpace: cs, colors: coreGlowColors, locations: [0.0, 1.0]) {
    ctx.drawRadialGradient(
        glowGrad,
        startCenter: center,
        startRadius: 90,
        endCenter: center,
        endRadius: 235,
        options: []
    )
}

let coreColors = [
    CGColor(red: 1.0, green: 0.36, blue: 0.34, alpha: 1.0),
    CGColor(red: 0.86, green: 0.11, blue: 0.19, alpha: 1.0),
] as CFArray
ctx.saveGState()
ctx.addEllipse(in: CGRect(x: 512 - 128, y: 512 - 128, width: 256, height: 256))
ctx.clip()
if let coreGrad = CGGradient(colorsSpace: cs, colors: coreColors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(
        coreGrad,
        start: CGPoint(x: 512, y: 640),
        end: CGPoint(x: 512, y: 384),
        options: []
    )
}
ctx.restoreGState()

// Crisp specular lens catchlight
ctx.setFillColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.28))
ctx.addEllipse(in: CGRect(x: 452, y: 552, width: 72, height: 44))
ctx.fillPath()

ctx.restoreGState()

// Hairline rim highlight on squircle border
ctx.addPath(squircle)
ctx.setStrokeColor(CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.18))
ctx.setLineWidth(4)
ctx.strokePath()

guard let cgImage = ctx.makeImage(),
      let dest = CGImageDestinationCreateWithURL(outURL as CFURL, UTType.png.identifier as CFString, 1, nil) else {
    exit(4)
}
CGImageDestinationAddImage(dest, cgImage, nil)
guard CGImageDestinationFinalize(dest) else { exit(5) }
SWIFT

CLANG_MODULE_CACHE_PATH="$WORK_DIR/clang-modcache" \
  xcrun swiftc -disable-sandbox \
  -module-cache-path "$WORK_DIR/swift-modcache" \
  "$WORK_DIR/render_icon.swift" \
  -o "$WORK_DIR/render_icon"
"$WORK_DIR/render_icon" "$MASTER_PNG"

# Build standard macOS .iconset via sips
ICONSET="$WORK_DIR/AppIcon.iconset"
mkdir -p "$ICONSET"
for sz in 16 32 128 256 512; do
  sips -z "$sz" "$sz" "$MASTER_PNG" --out "$ICONSET/icon_${sz}x${sz}.png" >/dev/null
  sz2=$((sz * 2))
  sips -z "$sz2" "$sz2" "$MASTER_PNG" --out "$ICONSET/icon_${sz}x${sz}@2x.png" >/dev/null
done

# Prefer actool (.xcassets -> AppIcon.icns + Assets.car), with automatic iconutil fallback.
XCASSETS="$WORK_DIR/Assets.xcassets"
APPICONSET="$XCASSETS/AppIcon.appiconset"
mkdir -p "$APPICONSET"
cp "$ICONSET/icon_16x16.png" "$APPICONSET/icon_16x16.png"
cp "$ICONSET/icon_16x16@2x.png" "$APPICONSET/icon_16x16@2x.png"
cp "$ICONSET/icon_32x32.png" "$APPICONSET/icon_32x32.png"
cp "$ICONSET/icon_32x32@2x.png" "$APPICONSET/icon_32x32@2x.png"
cp "$ICONSET/icon_128x128.png" "$APPICONSET/icon_128x128.png"
cp "$ICONSET/icon_128x128@2x.png" "$APPICONSET/icon_128x128@2x.png"
cp "$ICONSET/icon_256x256.png" "$APPICONSET/icon_256x256.png"
cp "$ICONSET/icon_256x256@2x.png" "$APPICONSET/icon_256x256@2x.png"
cp "$ICONSET/icon_512x512.png" "$APPICONSET/icon_512x512.png"
cp "$ICONSET/icon_512x512@2x.png" "$APPICONSET/icon_512x512@2x.png"

cat > "$XCASSETS/Contents.json" <<'JSON'
{ "info": { "author": "xcode", "version": 1 } }
JSON

cat > "$APPICONSET/Contents.json" <<'JSON'
{
  "images": [
    { "filename": "icon_16x16.png", "idiom": "mac", "scale": "1x", "size": "16x16" },
    { "filename": "icon_16x16@2x.png", "idiom": "mac", "scale": "2x", "size": "16x16" },
    { "filename": "icon_32x32.png", "idiom": "mac", "scale": "1x", "size": "32x32" },
    { "filename": "icon_32x32@2x.png", "idiom": "mac", "scale": "2x", "size": "32x32" },
    { "filename": "icon_128x128.png", "idiom": "mac", "scale": "1x", "size": "128x128" },
    { "filename": "icon_128x128@2x.png", "idiom": "mac", "scale": "2x", "size": "128x128" },
    { "filename": "icon_256x256.png", "idiom": "mac", "scale": "1x", "size": "256x256" },
    { "filename": "icon_256x256@2x.png", "idiom": "mac", "scale": "2x", "size": "256x256" },
    { "filename": "icon_512x512.png", "idiom": "mac", "scale": "1x", "size": "512x512" },
    { "filename": "icon_512x512@2x.png", "idiom": "mac", "scale": "2x", "size": "512x512" }
  ],
  "info": { "author": "xcode", "version": 1 }
}
JSON

ACTOOL_OUT="$WORK_DIR/actool_out"
mkdir -p "$ACTOOL_OUT"
if xcrun actool "$XCASSETS" \
  --compile "$ACTOOL_OUT" \
  --platform macosx \
  --minimum-deployment-target 27.2 \
  --app-icon AppIcon \
  --output-partial-info-plist "$WORK_DIR/partial.plist" >/dev/null 2>&1 \
  && [ -f "$ACTOOL_OUT/AppIcon.icns" ]; then
  cp "$ACTOOL_OUT/AppIcon.icns" "$OUT_ICNS"
  if [ -f "$ACTOOL_OUT/Assets.car" ]; then
    cp "$ACTOOL_OUT/Assets.car" "$RESOURCES_DIR/Assets.car"
  fi
else
  iconutil -c icns "$ICONSET" -o "$OUT_ICNS"
fi
