// NotchClipSelfCheck: детерминированный гейт логики NotchClipCore.
// Проверяет HistoryStore (insert/дедуп/блобы/prune/персистентность/clearAll),
// thumbnail-пайплайн и детерминизм отпечатка ClipboardMonitor.fingerprint.
// Top-level await (SE-0343) работает в main.swift. Выход: 0 = PASS, 1 = FAIL.

import AppKit
import NotchClipCore

// MARK: - Счётчик проверок (потокобезопасен: колбэки стора приходят вне main)

final class Checker: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var failures: Int {
        lock.lock(); defer { lock.unlock() }
        return count
    }

    func check(_ name: String, _ ok: Bool) {
        if ok {
            print("PASS: \(name)")
        } else {
            lock.lock(); count += 1; lock.unlock()
            print("FAIL: \(name)")
        }
    }
}

// MARK: - Приёмник снапшотов onChange (значения — value-типы, храним под замком)

final class SnapshotBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [ClipItem] = []

    var items: [ClipItem] {
        lock.lock(); defer { lock.unlock() }
        return stored
    }

    func set(_ items: [ClipItem]) {
        lock.lock(); stored = items; lock.unlock()
    }
}

// Утилита: захваченный элемент с управляемым временем (детерминизм порядка prune).
func makeCaptured(_ content: CapturedContent, hash: String, at date: Date) -> CapturedItem {
    CapturedItem(
        content: content,
        sourceAppBundleID: "com.notchclip.selfcheck",
        sourceAppName: "SelfCheck",
        copiedAt: date,
        dedupHash: hash
    )
}

let fm = FileManager.default
let checker = Checker()
let defaults = UserDefaults.standard

// Фиксируем лимиты на время гейта (и запоминаем прежние значения для отката).
let prevMaxCount = defaults.object(forKey: Settings.maxCountKey)
let prevMaxAgeDays = defaults.object(forKey: Settings.maxAgeDaysKey)
defaults.set(500, forKey: Settings.maxCountKey)   // пока без прунинга
defaults.set(0, forKey: Settings.maxAgeDaysKey)   // возраст отключён

// Изолированный корень во временном каталоге.
let root = fm.temporaryDirectory
    .appendingPathComponent("NotchClipSelfCheck-\(UUID().uuidString)", isDirectory: true)
print("selfcheck root: \(root.path)")

let box = SnapshotBox()
let store = HistoryStore(rootURL: root)
await store.bootstrap { box.set($0) }
checker.check("bootstrap: пустая история", box.items.isEmpty)
checker.check("bootstrap: каталог blobs/ создан",
              fm.fileExists(atPath: root.appendingPathComponent("blobs").path))

let t0 = Date()

// MARK: 1. Вставка текста

await store.insert(makeCaptured(.text("Привет, NotchClip"), hash: "hash-a", at: t0.addingTimeInterval(-400)))
checker.check("insert text: count == 1", box.items.count == 1)
checker.check("insert text: inlineText сохранён", box.items.first?.inlineText == "Привет, NotchClip")
checker.check("insert text: kind == .text", box.items.first?.kind == .text)

// MARK: 2. Дедуп по dedupHash

await store.insert(makeCaptured(.text("Привет, NotchClip"), hash: "hash-a", at: t0.addingTimeInterval(-350)))
checker.check("dedup: count всё ещё 1", box.items.count == 1)
checker.check("dedup: copyCount == 2", box.items.first?.copyCount == 2)

await store.insert(makeCaptured(.text("Второй текст"), hash: "hash-b", at: t0.addingTimeInterval(-300)))
checker.check("insert второго текста: count == 2", box.items.count == 2)
checker.check("порядок: новый элемент первый", box.items.first?.dedupHash == "hash-b")

await store.insert(makeCaptured(.text("Привет, NotchClip"), hash: "hash-a", at: t0.addingTimeInterval(-250)))
checker.check("dedup: элемент поднят наверх", box.items.first?.dedupHash == "hash-a")
checker.check("dedup: copyCount == 3", box.items.first?.copyCount == 3)
checker.check("dedup: дубликат не создан", box.items.count == 2)

// MARK: 3. Большой текст -> textBlob на диске

let bigText = String(repeating: "ы", count: 40_000)   // 80 000 байт UTF-8 > лимита 64 КБ
await store.insert(makeCaptured(.text(bigText), hash: "hash-big", at: t0.addingTimeInterval(-500)))
let bigItem = box.items.first
checker.check("большой текст: ушёл в textBlob", bigItem?.textBlob != nil && bigItem?.inlineText == nil)
let bigBlobURL = bigItem?.textBlob.map { root.appendingPathComponent($0) }
checker.check("большой текст: файл блоба существует",
              bigBlobURL.map { fm.fileExists(atPath: $0.path) } == true)

// MARK: 4. Картинка -> нормализация в PNG-блоб + thumbnail

var pngData = Data()
if let rep = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: 8, pixelsHigh: 8,
    bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
    colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
) {
    if let p = rep.bitmapData {
        memset(p, 200, rep.bytesPerRow * rep.pixelsHigh)   // детерминированная заливка
    }
    pngData = rep.representation(using: .png, properties: [:]) ?? Data()
}
checker.check("генерация тестового PNG", !pngData.isEmpty)

await store.insert(makeCaptured(.image(pngData), hash: "hash-img", at: t0.addingTimeInterval(-200)))
let imgItem = box.items.first
checker.check("insert image: kind == .image", imgItem?.kind == .image)
checker.check("insert image: превью на русском", imgItem?.preview.hasPrefix("Изображение") == true)

if let imgItem, let rel = imgItem.imageBlob {
    checker.check("insert image: imageBlob существует на диске",
                  fm.fileExists(atPath: root.appendingPathComponent(rel).path))

    let cg = await store.thumbnail(for: imgItem, maxPointSize: 64, scale: 2.0)
    checker.check("thumbnail(): вернул CGImage", cg != nil)
    if let cg {
        checker.check("thumbnail(): размер в пределах пикселей", max(cg.width, cg.height) <= 128)
        ThumbnailCache.shared.set(cg, for: imgItem.id)
        checker.check("ThumbnailCache: set/get работает",
                      ThumbnailCache.shared.image(for: imgItem.id) != nil)
    }

    // content(for:) восстанавливает пейлоад из блоба
    let restored = await store.content(for: imgItem.id)
    if case .image(let data)? = restored {
        checker.check("content(for:): PNG-байты восстановлены", !data.isEmpty)
    } else {
        checker.check("content(for:): вернул .image", false)
    }
} else {
    checker.check("insert image: imageBlob задан", false)
}

// MARK: 5. Файлы (пути, без копирования содержимого)

let sampleFile = root.appendingPathComponent("sample.txt")
try? Data("тест".utf8).write(to: sampleFile)
await store.insert(makeCaptured(.fileURLs([sampleFile]), hash: "hash-files", at: t0.addingTimeInterval(-100)))
let fileItem = box.items.first
checker.check("insert fileURLs: kind == .fileURLs", fileItem?.kind == .fileURLs)
checker.check("insert fileURLs: путь сохранён", fileItem?.filePaths == [sampleFile.path])
checker.check("insert fileURLs: превью = имя файла", fileItem?.preview == "sample.txt")
checker.check("итого 5 элементов", box.items.count == 5)

// MARK: 6. Прунинг: maxCount=3 -> вытеснение старейших + удаление их блобов

defaults.set(3, forKey: Settings.maxCountKey)
await store.applyLimitsNow()
checker.check("prune: count <= 3", box.items.count <= 3)
checker.check("prune: свежие выжили (files/img/a)",
              Set(box.items.map(\.dedupHash)) == Set(["hash-files", "hash-img", "hash-a"]))
checker.check("prune: блоб вытесненного текста удалён",
              bigBlobURL.map { !fm.fileExists(atPath: $0.path) } == true)

// MARK: 7. Персистентность: flushNow -> новый стор с тем же корнем

await store.flushNow()
checker.check("flushNow: history.json записан",
              fm.fileExists(atPath: root.appendingPathComponent("history.json").path))

let box2 = SnapshotBox()
let store2 = HistoryStore(rootURL: root)
await store2.bootstrap { box2.set($0) }
// Даты сравниваем через id/поля: ISO8601 отбрасывает доли секунды, == по Date нестабилен.
checker.check("persistence: те же id в том же порядке",
              box2.items.map(\.id) == box.items.map(\.id))
checker.check("persistence: copyCount сохранён",
              box2.items.map(\.copyCount) == box.items.map(\.copyCount))
checker.check("persistence: kind сохранён",
              box2.items.map(\.kind) == box.items.map(\.kind))
checker.check("persistence: dedupHash сохранён",
              box2.items.map(\.dedupHash) == box.items.map(\.dedupHash))

// MARK: 8. clearAll: индекс пуст, blobs/ пуст

await store2.clearAll()
let blobsLeft = (try? fm.contentsOfDirectory(atPath: root.appendingPathComponent("blobs").path)) ?? []
checker.check("clearAll: история пуста", box2.items.isEmpty)
checker.check("clearAll: каталог blobs/ пуст", blobsLeft.isEmpty)

// MARK: 9. Детерминизм отпечатка ClipboardMonitor.fingerprint

let fpA1 = ClipboardMonitor.fingerprint(of: .text("один и тот же текст"))
let fpA2 = ClipboardMonitor.fingerprint(of: .text("один и тот же текст"))
let fpB = ClipboardMonitor.fingerprint(of: .text("другой текст"))
checker.check("fingerprint: одинаковый вход -> равные хэши", fpA1 == fpA2)
checker.check("fingerprint: разный вход -> разные хэши", fpA1 != fpB)
let fpImg1 = ClipboardMonitor.fingerprint(of: .image(pngData))
let fpImg2 = ClipboardMonitor.fingerprint(of: .image(pngData))
checker.check("fingerprint: image детерминирован", fpImg1 == fpImg2)
checker.check("fingerprint: image != text", fpImg1 != fpA1)

// MARK: 10. Геометрия раскладки окон (WindowLayout) — чистые вычисления, без AX и AppKit
//
// Эталонная рабочая область — реальный visibleFrame встроенного экрана этой машины
// в AX-координатах: (0, 34, 1710, 1019). 34 = высота menu bar, 1019 = 1107 - 34 - 54 (Dock).

let workArea = CGRect(x: 0, y: 34, width: 1710, height: 1019)
let ctxPlain = LayoutContext(workArea: workArea)

func rectsEqual(_ a: CGRect?, _ b: CGRect, _ tol: CGFloat = 0.51) -> Bool {
    guard let a else { return false }
    return abs(a.minX - b.minX) <= tol && abs(a.minY - b.minY) <= tol
        && abs(a.width - b.width) <= tol && abs(a.height - b.height) <= tol
}

// 10.1 Половины покрывают рабочую область и не пересекаются.
let leftH = WindowDirection.leftHalf.frame(in: ctxPlain)
let rightH = WindowDirection.rightHalf.frame(in: ctxPlain)
checker.check("layout: левая половина", rectsEqual(leftH, CGRect(x: 0, y: 34, width: 855, height: 1019)))
checker.check("layout: правая половина", rectsEqual(rightH, CGRect(x: 855, y: 34, width: 855, height: 1019)))
checker.check("layout: половины не пересекаются",
              leftH!.intersection(rightH!).isEmpty || leftH!.intersection(rightH!).width == 0)
checker.check("layout: половины покрывают ширину", leftH!.width + rightH!.width == workArea.width)

let topH = WindowDirection.topHalf.frame(in: ctxPlain)
let bottomH = WindowDirection.bottomHalf.frame(in: ctxPlain)
checker.check("layout: верхняя половина начинается с верха рабочей области", topH!.minY == workArea.minY)
checker.check("layout: нижняя половина заканчивается на низу", abs(bottomH!.maxY - workArea.maxY) <= 0.51)

// 10.2 Четверти: четыре штуки покрывают площадь целиком.
let quarters: [CGRect] = [.topLeftQuarter, .topRightQuarter, .bottomLeftQuarter, .bottomRightQuarter]
    .compactMap { (d: WindowDirection) in d.frame(in: ctxPlain) }
checker.check("layout: четвертей ровно 4", quarters.count == 4)
let quartersArea = quarters.reduce(CGFloat(0)) { $0 + $1.width * $1.height }
checker.check("layout: четверти покрывают площадь",
              abs(quartersArea - workArea.width * workArea.height) < 2000)

// 10.3 Трети: три трети складываются в ширину, две трети = 2/3 ширины.
let t1 = WindowDirection.leftThird.frame(in: ctxPlain)!
let t2 = WindowDirection.centerThirdHorizontal.frame(in: ctxPlain)!
let t3 = WindowDirection.rightThird.frame(in: ctxPlain)!
checker.check("layout: трети складываются в ширину",
              abs((t1.width + t2.width + t3.width) - workArea.width) <= 2)
checker.check("layout: центральная треть примыкает к левой", abs(t1.maxX - t2.minX) <= 1)
checker.check("layout: правая треть примыкает к центральной", abs(t2.maxX - t3.minX) <= 1)
checker.check("layout: правая треть упирается в правый край", abs(t3.maxX - workArea.maxX) <= 1)
let tt = WindowDirection.leftTwoThirds.frame(in: ctxPlain)!
checker.check("layout: левые две трети = 2/3 ширины", abs(tt.width - workArea.width * 2 / 3) <= 1)

// 10.4 Развернуть = вся рабочая область; почти развернуть — строго внутри.
checker.check("layout: развернуть = рабочая область",
              rectsEqual(WindowDirection.maximize.frame(in: ctxPlain), workArea))
let almost = WindowDirection.almostMaximize.frame(in: ctxPlain)!
checker.check("layout: почти развернуть внутри рабочей области", workArea.contains(almost))
checker.check("layout: почти развернуть = 90% размера",
              abs(almost.width - workArea.width * 0.9) <= 1)

// 10.5 Раскладки, сохраняющие размер окна.
let ctxWithWindow = LayoutContext(
    workArea: workArea,
    currentFrame: CGRect(x: 300, y: 200, width: 600, height: 400)
)
let centered = WindowDirection.center.frame(in: ctxWithWindow)!
checker.check("layout: центр сохраняет размер", centered.size == CGSize(width: 600, height: 400))
checker.check("layout: центр по горизонтали", abs(centered.midX - workArea.midX) <= 1)
checker.check("layout: центр по вертикали", abs(centered.midY - workArea.midY) <= 1)

let macCentered = WindowDirection.macOSCenter.frame(in: ctxWithWindow)!
checker.check("layout: macOS-центр сохраняет размер", macCentered.size == centered.size)
checker.check("layout: macOS-центр по горизонтали как обычный", abs(macCentered.midX - centered.midX) <= 1)
checker.check("layout: macOS-центр ВЫШЕ обычного центра", macCentered.minY < centered.minY)

let maxHeight = WindowDirection.maximizeHeight.frame(in: ctxWithWindow)!
checker.check("layout: во всю высоту сохраняет ширину и X",
              maxHeight.width == 600 && maxHeight.minX == 300)
checker.check("layout: во всю высоту занимает всю высоту", maxHeight.height == workArea.height)

// 10.6 Увеличить/уменьшить.
let larger = WindowDirection.larger.frame(in: ctxWithWindow)!
checker.check("layout: увеличить растёт на шаг", larger.width == 620 && larger.height == 420)
let smaller = WindowDirection.smaller.frame(in: ctxWithWindow)!
checker.check("layout: уменьшить сжимается на шаг", smaller.width == 580 && smaller.height == 380)
// Окно во всю рабочую область увеличить нельзя за её пределы.
let ctxMax = LayoutContext(workArea: workArea, currentFrame: workArea)
let grownClamped = WindowDirection.larger.frame(in: ctxMax)!
checker.check("layout: увеличить не выходит за рабочую область", workArea.contains(grownClamped))

// 10.7 Отступы: внешние + зазор между окнами.
let padding = WindowPadding(enabled: true, top: 10, bottom: 10, left: 10, right: 10, window: 20)
let ctxPad = LayoutContext(workArea: workArea, padding: padding)
let leftPadded = WindowDirection.leftHalf.frame(in: ctxPad)!
let rightPadded = WindowDirection.rightHalf.frame(in: ctxPad)!
// Левая сторона касается края -> только внешний отступ.
checker.check("layout/отступы: левый край = внешний отступ", leftPadded.minX == workArea.minX + 10)
// Правая сторона левой половины НЕ касается края -> минус половина зазора.
checker.check("layout/отступы: между окнами ровно `window`",
              abs(rightPadded.minX - leftPadded.maxX - padding.window) <= 1)
checker.check("layout/отступы: правый край = внешний отступ",
              abs(rightPadded.maxX - (workArea.maxX - 10)) <= 1)
checker.check("layout/отступы: верх = внешний отступ", leftPadded.minY == workArea.minY + 10)
// Развернуть касается всех четырёх краёв -> внутренний зазор не применяется вовсе.
let maxPadded = WindowDirection.maximize.frame(in: ctxPad)!
checker.check("layout/отступы: развернуть получает только внешние отступы",
              rectsEqual(maxPadded, workArea.insetBy(dx: 10, dy: 10)))

// 10.8 Циклы.
checker.check("layout/циклы: левый цикл из 3 шагов", WindowDirection.leftCycle.cycleMembers.count == 3)
checker.check("layout/циклы: левый цикл начинается с половины",
              WindowDirection.leftCycle.cycleMembers.first == .leftHalf)
checker.check("layout/циклы: цикл сам по себе не вычисляется",
              WindowDirection.leftCycle.frame(in: ctxPlain) == nil)
checker.check("layout/циклы: обычная раскладка не цикл", !WindowDirection.leftHalf.isCycle)

// 10.9 Раскладки, требующие движка.
checker.check("layout: смена экрана не вычислима здесь", !WindowDirection.nextScreen.isComputable)
checker.check("layout: undo не вычислим здесь", !WindowDirection.undo.isComputable)
checker.check("layout: половина вычислима", WindowDirection.leftHalf.isComputable)

// 10.10 Все статические раскладки лежат внутри рабочей области.
for direction in WindowDirection.allCases where direction.unitRect != nil {
    guard let frame = direction.frame(in: ctxPlain) else { continue }
    checker.check("layout: \(direction.rawValue) внутри рабочей области",
                  workArea.insetBy(dx: -1, dy: -1).contains(frame))
}

// MARK: 11. Конвертация координат AppKit <-> Accessibility
//
// Эталон — реальная конфигурация машины разработки:
//   [0] встроенный  frame(NS) = (0, 0, 1710, 1107)      visible = (0, 54, 1710, 1019)
//   [1] внешний LG  frame(NS) = (-2560, -333, 2560, 1440)  — ОТРИЦАТЕЛЬНЫЕ координаты
// Опорная высота: screens[0].frame.maxY = 1107.

let zeroMaxY: CGFloat = 1107

// 11.1 Внешний монитор с отрицательными координатами.
// Проверено вживую: CGDisplayBounds внешнего = (-2560, 0, 2560, 1440).
let externalNS = CGRect(x: -2560, y: -333, width: 2560, height: 1440)
let externalAX = AXCoordinates.flip(externalNS, zeroScreenMaxY: zeroMaxY)
checker.check("координаты: внешний экран -> AX origin.y == 0", externalAX.origin.y == 0)
checker.check("координаты: внешний экран сохраняет X и размер",
              externalAX.origin.x == -2560 && externalAX.size == externalNS.size)

// 11.2 Встроенный экран: visibleFrame -> AX даёт высоту menu bar.
let builtinVisibleNS = CGRect(x: 0, y: 54, width: 1710, height: 1019)
let builtinVisibleAX = AXCoordinates.flip(builtinVisibleNS, zeroScreenMaxY: zeroMaxY)
checker.check("координаты: visibleFrame -> AX даёт menu bar 34pt", builtinVisibleAX.origin.y == 34)
checker.check("координаты: рабочая область совпадает с эталоном раскладки",
              rectsEqual(builtinVisibleAX, workArea))

// 11.3 Флип самообратен — и для прямоугольника, и для точки.
checker.check("координаты: двойной флип прямоугольника возвращает исходный",
              AXCoordinates.flip(externalAX, zeroScreenMaxY: zeroMaxY) == externalNS)
let point = CGPoint(x: -1200, y: 700)
checker.check("координаты: двойной флип точки возвращает исходную",
              AXCoordinates.flip(AXCoordinates.flip(point, zeroScreenMaxY: zeroMaxY),
                                 zeroScreenMaxY: zeroMaxY) == point)

// 11.4 Ловушка minY вместо maxY: для прямоугольника ненулевой высоты они РАЗНЫЕ.
let wrongFlipY = zeroMaxY - externalNS.minY
checker.check("координаты: maxY и minY дают разный результат (защита от классической ошибки)",
              wrongFlipY != externalAX.origin.y)

// 11.5 Выбор экрана по площади пересечения.
let screensAX = [CGRect(x: 0, y: 0, width: 1710, height: 1107),
                 CGRect(x: -2560, y: 0, width: 2560, height: 1440)]
checker.check("экран: окно целиком на встроенном",
              AXCoordinates.bestScreenIndex(for: CGRect(x: 100, y: 100, width: 400, height: 300),
                                            screenFrames: screensAX) == 0)
checker.check("экран: окно целиком на внешнем",
              AXCoordinates.bestScreenIndex(for: CGRect(x: -2000, y: 100, width: 400, height: 300),
                                            screenFrames: screensAX) == 1)
// Окно на стыке: 300pt слева от нуля (внешний) против 100pt справа (встроенный).
checker.check("экран: окно на стыке уходит туда, где его больше",
              AXCoordinates.bestScreenIndex(for: CGRect(x: -300, y: 100, width: 400, height: 300),
                                            screenFrames: screensAX) == 1)
checker.check("экран: пустой список экранов -> nil",
              AXCoordinates.bestScreenIndex(for: .zero, screenFrames: []) == nil)

// MARK: 12. Якорение окон, не принявших запрошенный размер
//
// Сценарий: просим левую половину (855 шириной), терминал отдаёт 823 (шаг символа).
// Наивная реализация оставила бы дыру справа; правильная прижимает к ЛЕВОМУ краю,
// которого касалась целевая зона.

let targetLeft = CGRect(x: 0, y: 34, width: 855, height: 1019)
let anchoredLeft = WindowAnchoring.anchored(actualSize: CGSize(width: 823, height: 1019),
                                            target: targetLeft, workArea: workArea)
checker.check("якорение: левая половина прижата к левому краю", anchoredLeft.minX == workArea.minX)

let targetRight = CGRect(x: 855, y: 34, width: 855, height: 1019)
let anchoredRight = WindowAnchoring.anchored(actualSize: CGSize(width: 823, height: 1019),
                                             target: targetRight, workArea: workArea)
checker.check("якорение: правая половина прижата к правому краю",
              abs(anchoredRight.maxX - workArea.maxX) <= 1)

// Центральная треть не касается ни левого, ни правого края -> центрируем по оси.
let targetCenter = CGRect(x: 570, y: 34, width: 570, height: 1019)
let anchoredCenter = WindowAnchoring.anchored(actualSize: CGSize(width: 500, height: 1019),
                                              target: targetCenter, workArea: workArea)
checker.check("якорение: центральная зона центрирует окно",
              abs(anchoredCenter.midX - targetCenter.midX) <= 1)

// Окно шире рабочей области обрезается по ней, а не вылезает за край.
let anchoredHuge = WindowAnchoring.anchored(actualSize: CGSize(width: 4000, height: 1019),
                                            target: targetLeft, workArea: workArea)
checker.check("якорение: слишком широкое окно не вылезает за рабочую область",
              anchoredHuge.minX >= workArea.minX && anchoredHuge.maxX <= workArea.maxX + 1)

// MARK: 13. Перенос окна между экранами (пропорции)
//
// Эталон — реальные рабочие области этой машины в AX-координатах:
// встроенный (0, 34, 1710, 1019) и внешний LG (-2560, 0, 2560, 1440).

let externalArea = CGRect(x: -2560, y: 0, width: 2560, height: 1440)

// Левая половина встроенного -> должна стать левой половиной внешнего.
let halfBuiltin = CGRect(x: 0, y: 34, width: 855, height: 1019)
let movedToExternal = WindowScreenTransfer.proportionalFrame(halfBuiltin,
                                                             from: workArea, to: externalArea)
checker.check("перенос: левая половина остаётся левой половиной",
              abs(movedToExternal.width - externalArea.width / 2) <= 1)
checker.check("перенос: прижато к левому краю внешнего экрана",
              abs(movedToExternal.minX - externalArea.minX) <= 1)
checker.check("перенос: занимает всю высоту рабочей области",
              abs(movedToExternal.height - externalArea.height) <= 1)

// Обратный перенос возвращает исходный прямоугольник (с точностью округления).
let backToBuiltin = WindowScreenTransfer.proportionalFrame(movedToExternal,
                                                           from: externalArea, to: workArea)
checker.check("перенос: туда-обратно возвращает исходную раскладку",
              backToBuiltin.approximatelyEqual(to: halfBuiltin, tolerance: 2))

// Окно с большого монитора не должно вылезать за маленький.
let bigWindow = CGRect(x: -2400, y: 100, width: 2400, height: 1300)
let shrunk = WindowScreenTransfer.proportionalFrame(bigWindow, from: externalArea, to: workArea)
checker.check("перенос: окно с большого монитора влезает в маленький",
              workArea.insetBy(dx: -1, dy: -1).contains(shrunk))

// Вырожденная рабочая область не должна ронять расчёт.
checker.check("перенос: нулевая рабочая область возвращает исходный фрейм",
              WindowScreenTransfer.proportionalFrame(halfBuiltin, from: .zero, to: externalArea)
                == halfBuiltin)

// MARK: 14. Регрессии, найденные на ревью
//
// 14.1 «Во всю высоту» и «во всю ширину» наследуют одну координату у самого окна.
// Если применять к ним внутренний зазор по ОБЕИМ осям, результат каждого нажатия
// становится входом следующего: окно ползёт и сужается на каждом повторе.
// Раскладка обязана быть идемпотентной.

let gapPadding = WindowPadding(enabled: true, top: 8, bottom: 8, left: 8, right: 8, window: 8)
var drifting = CGRect(x: 300, y: 200, width: 600, height: 400)
var firstResult: CGRect?
for step in 0..<5 {
    let ctx = LayoutContext(workArea: workArea, currentFrame: drifting,
                            padding: gapPadding, sizeIncrement: 20)
    guard let next = WindowDirection.maximizeHeight.frame(in: ctx) else {
        checker.check("регрессия: «во всю высоту» вернула nil", false)
        break
    }
    if step == 0 { firstResult = next }
    drifting = next
}
checker.check("регрессия: «во всю высоту» идемпотентна (не дрейфует по X)",
              firstResult.map { drifting.approximatelyEqual(to: $0, tolerance: 0.5) } ?? false)

var driftingW = CGRect(x: 300, y: 200, width: 600, height: 400)
var firstResultW: CGRect?
for step in 0..<5 {
    let ctx = LayoutContext(workArea: workArea, currentFrame: driftingW,
                            padding: gapPadding, sizeIncrement: 20)
    guard let next = WindowDirection.maximizeWidth.frame(in: ctx) else { break }
    if step == 0 { firstResultW = next }
    driftingW = next
}
checker.check("регрессия: «во всю ширину» идемпотентна (не дрейфует по Y)",
              firstResultW.map { driftingW.approximatelyEqual(to: $0, tolerance: 0.5) } ?? false)

// Зазор по «своей» оси при этом обязан применяться: сверху и снизу окно
// не касается краёв только внешним отступом.
let heightWithGap = WindowDirection.maximizeHeight.frame(in:
    LayoutContext(workArea: workArea,
                  currentFrame: CGRect(x: 300, y: 200, width: 600, height: 400),
                  padding: gapPadding))!
checker.check("регрессия: «во всю высоту» сохраняет ширину окна", heightWithGap.width == 600)
checker.check("регрессия: «во всю высоту» сохраняет X окна", heightWithGap.minX == 300)

// 14.2 Все статические раскладки идемпотентны при включённых отступах.
for direction in WindowDirection.allCases where direction.unitRect != nil {
    let base = LayoutContext(workArea: workArea,
                             currentFrame: CGRect(x: 300, y: 200, width: 600, height: 400),
                             padding: gapPadding)
    guard let once = direction.frame(in: base) else { continue }
    var ctx = base
    ctx.currentFrame = once
    guard let twice = direction.frame(in: ctx) else { continue }
    checker.check("регрессия: \(direction.rawValue) идемпотентна",
                  once.approximatelyEqual(to: twice, tolerance: 0.5))
}

// MARK: - Откат UserDefaults (ровно те ключи, что трогали) и уборка

if let prevMaxCount {
    defaults.set(prevMaxCount, forKey: Settings.maxCountKey)
} else {
    defaults.removeObject(forKey: Settings.maxCountKey)
}
if let prevMaxAgeDays {
    defaults.set(prevMaxAgeDays, forKey: Settings.maxAgeDaysKey)
} else {
    defaults.removeObject(forKey: Settings.maxAgeDaysKey)
}
try? fm.removeItem(at: root)

// MARK: - Итог

if checker.failures > 0 {
    print("SELFCHECK: FAILED — провалено проверок: \(checker.failures)")
    exit(1)
}
print("SELFCHECK: PASSED — все проверки пройдены")
exit(0)
