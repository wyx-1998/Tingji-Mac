import Cocoa

// 生成 1024x1024 原生圆角渐变声波图标
let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))

image.lockFocus()
guard let ctx = NSGraphicsContext.current?.cgContext else {
    fatalError("No graphics context")
}

// 背景圆角矩形（macOS 图标留白规范）
let inset: CGFloat = 92
let bgRect = CGRect(x: inset, y: inset, width: size - inset * 2, height: size - inset * 2)
let radius: CGFloat = 190
let path = CGPath(roundedRect: bgRect, cornerWidth: radius, cornerHeight: radius, transform: nil)

ctx.saveGState()
ctx.addPath(path)
ctx.clip()

// 深海蓝到科技靛蓝渐变
let colorSpace = CGColorSpaceCreateDeviceRGB()
let colors = [
    CGColor(red: 0.10, green: 0.44, blue: 0.96, alpha: 1.0),
    CGColor(red: 0.24, green: 0.28, blue: 0.88, alpha: 1.0)
] as CFArray
if let gradient = CGGradient(colorsSpace: colorSpace, colors: colors, locations: [0.0, 1.0]) {
    ctx.drawLinearGradient(
        gradient,
        start: CGPoint(x: bgRect.minX, y: bgRect.maxY),
        end: CGPoint(x: bgRect.maxX, y: bgRect.minY),
        options: []
    )
}

// 顶部柔和光晕
let glowColors = [
    CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.22),
    CGColor(red: 1.0, green: 1.0, blue: 1.0, alpha: 0.0)
] as CFArray
if let glow = CGGradient(colorsSpace: colorSpace, colors: glowColors, locations: [0.0, 1.0]) {
    ctx.drawRadialGradient(
        glow,
        startCenter: CGPoint(x: size * 0.35, y: size * 0.78),
        startRadius: 20,
        endCenter: CGPoint(x: size * 0.35, y: size * 0.78),
        endRadius: 520,
        options: []
    )
}
ctx.restoreGState()

// 居中绘制 5 根圆角白色音频波形柱
let barHeights: [CGFloat] = [180, 340, 480, 310, 160]
let barWidth: CGFloat = 62
let gap: CGFloat = 46
let totalWidth = CGFloat(barHeights.count) * barWidth + CGFloat(barHeights.count - 1) * gap
let startX = (size - totalWidth) / 2.0
let centerY = size / 2.0

ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.96))
for (i, h) in barHeights.enumerated() {
    let x = startX + CGFloat(i) * (barWidth + gap)
    let y = centerY - h / 2.0
    let barRect = CGRect(x: x, y: y, width: barWidth, height: h)
    let barPath = CGPath(roundedRect: barRect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil)
    ctx.addPath(barPath)
    ctx.fillPath()
}

image.unlockFocus()

guard let tiffData = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiffData),
      let pngData = bitmap.representation(using: .png, properties: [:]) else {
    fatalError("Failed to encode PNG")
}

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon_1024.png"
try pngData.write(to: URL(fileURLWithPath: outPath))
