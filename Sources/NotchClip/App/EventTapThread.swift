import Foundation

// Выделенный поток с собственным runloop для CGEventTap.
//
// ПОЧЕМУ ЭТО НЕ ОПЦИЯ, А ОБЯЗАННОСТЬ.
// Если source тапа добавить в главный runloop, то любой лаг SwiftUI (перерисовка панели,
// декодирование миниатюры, обращение к диску) задерживает обработку события. CoreGraphics
// в этот момент считает тап «повисшим» и выключает его событием .tapDisabledByTimeout.
// Практическое следствие ровно одно и очень болезненное: пропущенный key-up триггера —
// а значит радиальное меню, которое осталось висеть на экране, и клавиатура, которая
// продолжает считать модификатор нажатым.
//
// Поэтому тап живёт на собственном потоке с QoS .userInteractive: он не делит очередь
// ни с UI, ни с чем-либо ещё, и решение «глотать событие или пропустить» принимается
// за микросекунды независимо от состояния приложения.
//
// KEEPALIVE-SOURCE. CFRunLoopRun() завершается немедленно, если в runloop нет ни одного
// источника, таймера или наблюдателя. Между stop() и start() тапа такой момент реально
// наступает, поэтому в runloop сразу кладётся пустой source «version 0», который никогда
// не срабатывает и существует только чтобы runloop не умер.
//
// ЛЕНИВАЯ ПУБЛИКАЦИЯ RUNLOOP. CFRunLoopGetCurrent() внутри потока можно вызвать только
// после его фактического старта, а вызывающему runloop нужен сразу. Синхронизация —
// DispatchGroup (вызывающий ждёт публикации) + NSLock (собственно защита поля).
final class EventTapThread: Thread, @unchecked Sendable {

    /// Поток один на всё приложение: два event tap'а прекрасно живут в одном runloop,
    /// а второй поток .userInteractive — лишний бюджет планировщика.
    static let shared = EventTapThread()

    private let ready = DispatchGroup()
    private let lock = NSLock()
    private var storedRunLoop: CFRunLoop?
    private var didStart = false

    private override init() {
        super.init()
        name = "com.notchclip.eventtap"
        qualityOfService = .userInteractive
    }

    // MARK: - Доступ к runloop

    /// Runloop потока. Первое обращение поднимает поток и блокирует вызывающего до
    /// публикации runloop — обычно доли миллисекунды. До первого обращения поток
    /// не существует: выключенное радиальное меню не стоит ни одного треда.
    var runLoop: CFRunLoop {
        lock.lock()
        if !didStart {
            didStart = true
            ready.enter()          // enter обязан произойти ПОД локом, иначе второй
            lock.unlock()          // вызывающий проскочит wait() до входа в группу
            start()
        } else {
            lock.unlock()
        }
        ready.wait()
        lock.lock()
        defer { lock.unlock() }
        // Фолбэк на главный runloop недостижим (wait() возвращается только после
        // публикации), но он дешевле, чем force unwrap в потоке с тапом.
        return storedRunLoop ?? CFRunLoopGetMain()
    }

    // MARK: - Планирование работы на потоке тапа

    /// Выполнить блок на потоке тапа. Нужен для всего, что трогает состояние тапа
    /// снаружи: старт, остановка, перезапуск после .tapDisabledByTimeout, перечитывание
    /// настроек. Сам колбэк тапа уже исполняется здесь же, поэтому состояние монитора
    /// оказывается однопоточным без единого лока.
    ///
    /// CFRunLoopWakeUp обязателен: без него блок пролежит в очереди до следующего
    /// события, а если тап выключен, события как раз и не приходят — дедлок.
    func perform(_ block: @escaping () -> Void) {
        let loop = runLoop
        CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue, block)
        CFRunLoopWakeUp(loop)
    }

    /// Добавить source тапа в runloop потока.
    func add(source: CFRunLoopSource) {
        CFRunLoopAddSource(runLoop, source, .commonModes)
    }

    /// Убрать source тапа из runloop потока.
    func remove(source: CFRunLoopSource) {
        CFRunLoopRemoveSource(runLoop, source, .commonModes)
    }

    // MARK: - Тело потока

    override func main() {
        let current = CFRunLoopGetCurrent()

        lock.lock()
        storedRunLoop = current
        lock.unlock()
        ready.leave()

        // Пустой source нулевой версии: сигнал ему никто никогда не шлёт, он нужен
        // ровно для того, чтобы у runloop всегда был хотя бы один источник.
        var context = CFRunLoopSourceContext()
        guard let keepAlive = CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &context) else {
            NSLog("EventTapThread: не удалось создать keepAlive-source — поток не поднят")
            return
        }
        CFRunLoopAddSource(current, keepAlive, .commonModes)

        // CFRunLoopRun() всё же может вернуться (например, если источник удалят
        // из другого потока), поэтому крутим его в цикле до явной отмены потока.
        while !isCancelled {
            CFRunLoopRun()
        }

        CFRunLoopRemoveSource(current, keepAlive, .commonModes)
    }
}
