import AppKit

/// Builds the Sunset artwork: a full-bleed 1024px logo and a 1024px macOS
/// app-icon master clipped to Apple's squircle grid.

private enum Mode: String {
    case logo
    case icon
}

private func superellipsePath(rect: NSRect, exponent: CGFloat) -> NSBezierPath {
    let path = NSBezierPath()
    let steps = 720
    let centerX = rect.midX
    let centerY = rect.midY
    let radiusX = rect.width / 2
    let radiusY = rect.height / 2
    let power = 2.0 / exponent

    func signedPower(_ value: CGFloat) -> CGFloat {
        let sign: CGFloat = value < 0 ? -1 : 1
        return sign * pow(abs(value), power)
    }

    for index in 0...steps {
        let angle = CGFloat(index) * 2 * CGFloat.pi / CGFloat(steps)
        let point = NSPoint(
            x: centerX + radiusX * signedPower(cos(angle)),
            y: centerY + radiusY * signedPower(sin(angle))
        )
        if index == 0 {
            path.move(to: point)
        } else {
            path.line(to: point)
        }
    }
    path.close()
    return path
}

let arguments = CommandLine.arguments
guard arguments.count == 4, let mode = Mode(rawValue: arguments[1]) else {
    fputs("usage: ComposeIcon <logo|icon> <source.png> <output.png>\n", stderr)
    exit(64)
}

let sourceURL = URL(fileURLWithPath: arguments[2])
let outputURL = URL(fileURLWithPath: arguments[3])

guard let source = NSImage(contentsOf: sourceURL) else {
    fputs("cannot read \(sourceURL.path)\n", stderr)
    exit(66)
}

let canvas: CGFloat = 1024
guard let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(canvas),
    pixelsHigh: Int(canvas),
    bitsPerSample: 8,
    samplesPerPixel: 4,
    hasAlpha: true,
    isPlanar: false,
    colorSpaceName: .deviceRGB,
    bytesPerRow: 0,
    bitsPerPixel: 0
), let context = NSGraphicsContext(bitmapImageRep: bitmap) else {
    fputs("cannot create bitmap context\n", stderr)
    exit(70)
}

NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context

NSColor.clear.setFill()
NSRect(x: 0, y: 0, width: canvas, height: canvas).fill()

let sourceRect = NSRect(origin: .zero, size: source.size)

switch mode {
case .logo:
    source.draw(
        in: NSRect(x: 0, y: 0, width: canvas, height: canvas),
        from: sourceRect,
        operation: .sourceOver,
        fraction: 1
    )

case .icon:
    // Apple's macOS icon grid: an 824x824 squircle centered in a 1024 canvas.
    let iconRect = NSRect(x: 100, y: 100, width: 824, height: 824)
    let squircle = superellipsePath(rect: iconRect, exponent: 4.2)

    NSGraphicsContext.saveGraphicsState()
    squircle.addClip()
    source.draw(
        in: iconRect,
        from: sourceRect,
        operation: .sourceOver,
        fraction: 1
    )

    // A faint inner highlight defines the edge. macOS adds the presentation
    // shadow when it draws the app.
    NSColor.white.withAlphaComponent(0.18).setStroke()
    squircle.lineWidth = 3
    squircle.stroke()
    NSGraphicsContext.restoreGraphicsState()
}

NSGraphicsContext.restoreGraphicsState()

guard let png = bitmap.representation(using: .png, properties: [:]) else {
    fputs("cannot encode PNG\n", stderr)
    exit(70)
}

do {
    try png.write(to: outputURL)
} catch {
    fputs("cannot write \(outputURL.path): \(error)\n", stderr)
    exit(74)
}
