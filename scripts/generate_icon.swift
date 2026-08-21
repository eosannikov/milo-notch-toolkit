// Генератор иконки M.I.L.O. Toolkit: чёрный сквиркл, кольцо вертикальных
// капсул-полос с градиентом оранжевый -> фиолетовый (по макету @eosannikov).
// Запуск: swift scripts/generate_icon.swift <out.png>   (headless, без run loop)
import AppKit

let outPath = CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon1024.png"

let S: CGFloat = 1024
// Рисуем прямо в bitmap-контекст: lockFocus + tiffRepresentation в headless-CLI ненадёжны.
guard let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil,
    pixelsWide: Int(S), pixelsHigh: Int(S),
    bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false,
    colorSpaceName: .calibratedRGB,
    bytesPerRow: 0, bitsPerPixel: 0
), let gctx = NSGraphicsContext(bitmapImageRep: bitmap) else {
    FileHandle.standardError.write(Data("нет графического контекста\n".utf8))
    exit(1)
}
NSGraphicsContext.current = gctx
let ctx = gctx.cgContext

// MARK: Фон — чёрный сквиркл на прозрачном
NSColor.clear.setFill()
NSRect(x: 0, y: 0, width: S, height: S).fill()
let squircle = NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: S, height: S),
                            xRadius: 230, yRadius: 230)
NSColor.black.setFill()
squircle.fill()

// MARK: Кольцо полос
// Полосы — вертикальные капсулы; их концы лежат на внешней окружности R,
// вырез в центре — внутренняя окружность r. Столбцы чуть «шатаются» по
// вертикали через один — как в макете.
let cx0 = S / 2, cy0 = S / 2
let R: CGFloat = 400          // внешний радиус кольца
let r: CGFloat = 152          // радиус центрального выреза
let barW: CGFloat = 42
let pitch: CGFloat = 54
let columns = 15
let startX = cx0 - pitch * CGFloat(columns - 1) / 2

// Цвета краёв градиента (по макету): оранжевый слева, фиолетовый справа.
let left: (CGFloat, CGFloat, CGFloat) = (232 / 255, 138 / 255, 80 / 255)
let right: (CGFloat, CGFloat, CGFloat) = (122 / 255, 98 / 255, 238 / 255)

func columnColor(_ t: CGFloat) -> NSColor {
    NSColor(calibratedRed: left.0 + (right.0 - left.0) * t,
            green: left.1 + (right.1 - left.1) * t,
            blue: left.2 + (right.2 - left.2) * t,
            alpha: 1)
}

func drawBar(x: CGFloat, yBottom: CGFloat, yTop: CGFloat, color: NSColor) {
    let height = yTop - yBottom
    guard height >= barW else { return }   // слишком короткие капсулы выглядят точками
    let rect = NSRect(x: x - barW / 2, y: yBottom, width: barW, height: height)
    let capsule = NSBezierPath(roundedRect: rect, xRadius: barW / 2, yRadius: barW / 2)
    ctx.saveGState()
    capsule.addClip()
    // Лёгкий вертикальный градиент внутри полосы — как в макете.
    let lighter = color.blended(withFraction: 0.10, of: .white) ?? color
    let darker = color.blended(withFraction: 0.10, of: .black) ?? color
    NSGradient(starting: darker, ending: lighter)?
        .draw(in: rect, angle: 90)
    ctx.restoreGState()
}

for i in 0..<columns {
    let cx = startX + pitch * CGFloat(i)
    let dx = cx - cx0
    guard abs(dx) < R - 4 else { continue }
    let t = CGFloat(i) / CGFloat(columns - 1)
    let color = columnColor(t)
    // Лёгкий вертикальный сдвиг столбцов через один (ритм макета).
    let jitter: CGFloat = i.isMultiple(of: 2) ? -14 : 14
    let cy = cy0 + jitter

    let halfOuter = (R * R - dx * dx).squareRoot()
    if abs(dx) >= r {
        // Край кольца: одна сплошная полоса.
        drawBar(x: cx, yBottom: cy - halfOuter, yTop: cy + halfOuter, color: color)
    } else {
        // Середина: две полосы с вырезом по внутренней окружности.
        let halfInner = (r * r - dx * dx).squareRoot()
        drawBar(x: cx, yBottom: cy + halfInner, yTop: cy + halfOuter, color: color)
        drawBar(x: cx, yBottom: cy - halfOuter, yTop: cy - halfInner, color: color)
    }
}

// MARK: Сохранение PNG
gctx.flushGraphics()
NSGraphicsContext.current = nil
guard let png = bitmap.representation(using: .png, properties: [:]) else {
    FileHandle.standardError.write(Data("не удалось получить PNG\n".utf8))
    exit(1)
}
do {
    try png.write(to: URL(fileURLWithPath: outPath))
    print("иконка записана: \(outPath)")
} catch {
    FileHandle.standardError.write(Data("ошибка записи: \(error)\n".utf8))
    exit(1)
}
