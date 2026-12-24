import AppKit
import Carbon
import Foundation
import os

// «Клавиатура и мышь» (как linux/mostik-edges): устройство стоит у края экрана Mac. Курсор, ушедший за этот край,
// переходит на устройство: Mac прячет и замораживает свой курсор и шлёт устройству движения, нажатия, прокрутку
// и клавиши текстовыми пакетами. На устройстве их выполняет служба специальных возможностей «Мостик · управление»
// (без отладки). Назад — движением обратно за край или клавишей Esc. Файл, перетащенный на полосу у края, уходит на устройство.
//
// Пакеты: «действие токен значения…». Mac → устройство: ping токен L|R|T|B, enter, leave, bye, move x y, down x y,
// up x y, back x y, scroll x y сдвиг, key код_Linux символ ctrl. Устройство → Mac: ready токен ширина высота, off токен причина.
// Соседний компьютер (ready … pc) получает настоящие кнопки, колесо и клавиши: см. EdgeHost.swift — там же приём на Mac.

/// Журнал переходов (без нажатий клавиш): log show --info --predicate 'subsystem == "dev.mostik.mac"'.
private let edgeLog = Logger(subsystem: "dev.mostik.mac", category: "edge")

/// Свои события (второй экран) помечены, чтобы переход через край их не ловил.
let injectedMark: Int64 = 0x4D4F5354

enum EdgeSide: String, CaseIterable, Identifiable {
    case left, right, top, bottom
    var id: String { rawValue }
    var letter: String { ["left": "L", "right": "R", "top": "T", "bottom": "B"][rawValue]! }
    var title: String { ["left": "Слева", "right": "Справа", "top": "Сверху", "bottom": "Снизу"][rawValue]! }
    var vertical: Bool { self == .left || self == .right }
    /// Где второй экран относительно основного.
    var ofMain: String { ["left": "слева от основного", "right": "справа от основного", "top": "над основным", "bottom": "под основным"][rawValue]! }
    var arrow: String { ["left": "← ", "right": "→ ", "top": "↑ ", "bottom": "↓ "][rawValue]! }
}

/// Отрезок края экрана, за который можно уйти: линия `axis`, от `a` до `b` (координаты CG, y вниз).
struct EdgeSegment: Equatable {
    let side: EdgeSide
    let axis: CGFloat
    let a: CGFloat
    let b: CGFloat
}

/// Края мониторов без соседей; углы (32 пт) не трогаем — там активные углы и Dock. Как segments() в Linux.
func edgeSegments(_ zones: [CGRect], _ side: EdgeSide) -> [EdgeSegment] {
    var out: [EdgeSegment] = []
    for z in zones {
        let axis: CGFloat
        switch side {
        case .left: axis = z.minX
        case .right: axis = z.maxX
        case .top: axis = z.minY
        case .bottom: axis = z.maxY
        }
        var parts = side.vertical ? [(z.minY, z.maxY)] : [(z.minX, z.maxX)]
        for o in zones {
            let near: CGFloat
            switch side {
            case .left: near = o.maxX
            case .right: near = o.minX
            case .top: near = o.maxY
            case .bottom: near = o.minY
            }
            guard near == axis else { continue }
            let (a, b) = side.vertical ? (o.minY, o.maxY) : (o.minX, o.maxX)
            parts = parts.flatMap { i, j in [(i, min(j, a)), (max(i, b), j)].filter { $0.1 > $0.0 } }
        }
        for (a, b) in parts where b - a > 96 {
            out.append(EdgeSegment(side: side, axis: axis, a: a + 32, b: b - 33))
        }
    }
    return out
}

/// Экраны Mac (координаты CG, y вниз), основной — первый.
func displayBounds(except skip: CGDirectDisplayID = kCGNullDirectDisplay) -> [CGRect] {
    var count: UInt32 = 0
    var ids = [CGDirectDisplayID](repeating: 0, count: 16)
    guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).filter { $0 != skip && CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.map(CGDisplayBounds)
}

/// Одно устройство у одного края: токен сеанса, размер его экрана, положение курсора на нём.
final class EdgePeer {
    let id: String
    let name: String
    let side: EdgeSide
    let token: String
    var w = 0, h = 0
    var x = 0.0, y = 0.0
    var ack: TimeInterval = 0
    var nextPing: TimeInterval = 0
    /// С какого времени ждём готовности.
    let since = CACurrentMediaTime()
    var nextMove: TimeInterval = 0
    var dirty = false
    /// Нажатые кнопки (биты: 0 — левая, 1 — правая…).
    var buttons = 0
    /// Там компьютер, а не Android: шлём клавиши и кнопки как есть.
    var pc = false
    /// Зажатые на компьютере клавиши (коды Linux).
    private(set) var keys: Set<Int> = []
    private var wheelRest = (x: 0.0, y: 0.0)
    private let send: (String, String) -> Void

    init(id: String, name: String, side: EdgeSide, send: @escaping (String, String) -> Void) {
        self.id = id
        self.name = name
        self.side = side
        self.send = send
        var raw = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, raw.count, &raw)
        token = raw.map { String(format: "%02x", $0) }.joined()
    }

    func packet(_ action: String, _ values: Any...) {
        send(id, ([action, token] + values.map { "\($0)" }).joined(separator: " "))
    }

    func flush() {
        guard dirty else { return }
        packet("move", Int(x), Int(y))
        dirty = false
    }

    func button(left: Bool, down: Bool) {
        flush()
        if left {
            buttons = down ? 1 : 0
            packet(down ? "down" : "up", Int(x), Int(y))
        } else if down {
            packet("back", Int(x), Int(y))
        }
    }

    /// Кнопка мыши для компьютера: 0 — левая, 1 — правая, 2 — средняя, 3 и 4 — боковые.
    func pcButton(_ b: Int, down: Bool) {
        guard (0...7).contains(b) else { return }
        dirty = false
        buttons = down ? buttons | (1 << b) : buttons & ~(1 << b)
        packet("button", 272 + b, down ? 1 : 0, Int(x), Int(y))
    }

    func pcKey(_ code: Int, down: Bool) {
        guard down != keys.contains(code) else { return }
        if down { keys.insert(code) } else { keys.remove(code) }
        packet(down ? "kd" : "ku", code)
    }

    /// 120 — один щелчок колеса; вниз и вправо — плюс.
    func pcWheel(_ dx: Double, _ dy: Double) {
        flush()
        wheelRest.x += dx
        wheelRest.y += dy
        let ix = Int(max(-6000, min(6000, wheelRest.x))), iy = Int(max(-6000, min(6000, wheelRest.y)))
        guard ix != 0 || iy != 0 else { return }
        wheelRest = (wheelRest.x.truncatingRemainder(dividingBy: 1), wheelRest.y.truncatingRemainder(dividingBy: 1))
        packet("wheel", ix, iy)
    }

    /// 2 — умеем говорить с компьютером; дальше — что сейчас зажато (потерянное отпускание там исправится).
    func ping() {
        let held = keys.sorted() + (0...7).filter { buttons & (1 << $0) != 0 }.map { 272 + $0 }
        packet("ping", side.letter, 2, held.isEmpty ? "-" : held.map(String.init).joined(separator: ","))
    }

    func scroll(_ amount: Int) {
        flush()
        packet("scroll", Int(x), Int(y), max(-450, min(450, amount)))
    }

    func enter(_ s: EdgeSegment, _ pos: CGPoint) {
        packet("enter")
        let k = (side.vertical ? pos.y - s.a : pos.x - s.a) / max(s.b - s.a, 1)
        let f = Double(max(0, min(1, k)))
        switch side {
        case .right: x = 4; y = f * Double(h - 1)
        case .left: x = Double(w - 5); y = f * Double(h - 1)
        case .bottom: y = 4; x = f * Double(w - 1)
        case .top: y = Double(h - 5); x = f * Double(w - 1)
        }
        _ = motion(0, 0)
    }

    /// false — курсор ушёл обратно за край (без нажатой кнопки): вернуть его Mac.
    /// mayLeave: false — сразу после перехода назад не отпускаем, а держим у края.
    func motion(_ dx: Double, _ dy: Double, mayLeave: Bool = true) -> Bool {
        let nx = x + dx, ny = y + dy
        let back: Bool
        switch side {
        case .right: back = nx < 0
        case .left: back = nx >= Double(w)
        case .top: back = ny >= Double(h)
        case .bottom: back = ny < 0
        }
        if back && !mayLeave { return true }
        if buttons == 0 && back { return false }
        x = max(0, min(Double(w - 1), nx))
        y = max(0, min(Double(h - 1), ny))
        dirty = true
        let now = CACurrentMediaTime()
        if now >= nextMove {
            flush()
            nextMove = now + 0.012
        }
        return true
    }

    /// Куда вернуть курсор Mac: напротив того места, где он ушёл с устройства.
    func returnPoint(_ s: EdgeSegment) -> CGPoint {
        let f = side.vertical ? y / Double(max(h - 1, 1)) : x / Double(max(w - 1, 1))
        let along = s.a + (s.b - s.a) * CGFloat(f)
        switch side {
        case .right: return CGPoint(x: s.axis - 16, y: along)
        case .left: return CGPoint(x: s.axis + 16, y: along)
        case .bottom: return CGPoint(x: along, y: s.axis - 16)
        case .top: return CGPoint(x: along, y: s.axis + 16)
        }
    }

    func leave() {
        dirty = false
        buttons = 0
        keys.removeAll()
        packet("leave")
    }

    func close() { packet("bye") }
}

/// Почему устройство у края не готово — словами для человека.
enum EdgeIssue {
    static func text(_ why: String, pc: Bool) -> String {
        switch why {
        case "toggle": return "на устройстве выключена «Общая мышь и клавиатура» для этого Mac (карточка Mac)"
        case "service": return "на устройстве выключена служба «Мостик · управление» (специальные возможности Android)"
        case "locked": return pc ? "экран того компьютера заблокирован" : "экран устройства погашен или заблокирован"
        case "denied": return pc ? "тот компьютер не разрешил управлять собой с этого Mac" : "устройство не считает этот Mac подключённым — подключите его заново"
        case "access": return "на том Mac «Мостику» не дан «Универсальный доступ»"
        case "busy": return pc ? "тот компьютер занят: им управляет другой или его мышь на другом устройстве" : "устройством управляет другой компьютер"
        case "blocked": return "управление на том компьютере прервали значком GNOME или GNOME его не дал — он пустит снова через полминуты"
        case "error": return "тот компьютер не смог узнать расположение своих мониторов"
        case "old": return "там считают, что на этом Mac старый «Мостик»: обновите его"
        case "silent": return pc ? "компьютер не отвечает: проверьте, что там новая сборка «Мостика» и открыт рабочий стол GNOME или Mac"
            : "устройство не отвечает: откройте на нём «Мостик» или обновите его"
        default: return pc ? "компьютер отказал: разрешите на нём управление с этого Mac и разблокируйте экран"
            : "устройство отказало: включите «Общая мышь и клавиатура», службу «Мостик · управление» и разблокируйте экран"
        }
    }
}

/// Все устройства у краёв. Только главный поток: перехват событий висит на главном цикле.
final class Edges {
    /// Отправить пакет устройству.
    private let send: (String, String) -> Void
    private let notify: (String, String) -> Void
    private let sendFiles: (String, [String]) -> Void
    /// Готовые устройства и то, на котором сейчас курсор.
    private let changed: (Set<String>, String?) -> Void
    /// Есть ли перехват событий (false — macOS не дала «Универсальный доступ»).
    var access: (Bool) -> Void = { _ in }
    /// Устройства, которые не готовы, и почему: причина отказа (toggle, service, locked, denied, access, busy, blocked, error, old;
    /// refused — старая сборка без причины) или silent — не отвечает.
    var issues: ([String: String]) -> Void = { _ in }
    private var refusals: [String: (why: String, at: TimeInterval)] = [:]
    private var publishedIssues: [String: String] = [:]

    private var devices: [String: Device] = [:]
    private var sides: [String: String] = [:]
    private var enabled = true
    private var locked = false
    private var targets: [EdgeSide: String] = [:]
    /// Адреса устройств при подключении: сменился адрес — сеанс начинается заново (как в Linux).
    private var addrs: [String: String] = [:]
    private var ready: [EdgeSide: EdgePeer] = [:]
    private var pending: [EdgeSide: EdgePeer] = [:]
    private var segments: [EdgeSegment] = []
    private var active: EdgePeer?
    private var activeSegment: EdgeSegment?
    /// Когда курсор ушёл на устройство. Отвод курсора Mac от края macOS прибавляет к следующему движению мыши
    /// (как будто её повели назад): первые мгновения такое движение не возвращает курсор.
    private var enteredAt: TimeInterval = 0
    private static let enterGrace: TimeInterval = 0.35
    private var logged = 0
    /// Устройства, ответившие «нельзя» (для журнала — по одному разу).
    private var refused: Set<String> = []
    private var pauseUntil: TimeInterval = 0
    private var timer: Timer?
    private var tap: CFMachPort?
    private var tapSource: CFRunLoopSource?
    private var tapRetry: TimeInterval = 0
    private var warned = false
    private var cursorHidden = false
    /// Клавиши, нажатие которых ушло на устройство: их отпускание Mac тоже не увидит.
    private var swallowed: Set<Int64> = []
    private var deadState: UInt32 = 0
    /// Точек экрана на точку курсора Mac там, откуда ушли (Retina — 2).
    private var scale = 2.0
    private var scrollAcc = 0.0
    private var scrollAt: TimeInterval = 0
    private var flushQueued = false
    private var strips: [EdgeStrip] = []
    private var dragCount = 0
    private var dragging = false
    private var publishedReady: Set<String> = []
    private var publishedActive: String?

    init(send: @escaping (String, String) -> Void, notify: @escaping (String, String) -> Void,
         sendFiles: @escaping (String, [String]) -> Void, changed: @escaping (Set<String>, String?) -> Void) {
        self.send = send
        self.notify = notify
        self.sendFiles = sendFiles
        self.changed = changed
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.release()
            self?.rebuild()
        }
        // Экран заблокирован — ввод на устройство не идёт (как в Linux); после разблокировки всё возвращается само.
        let center = DistributedNotificationCenter.default()
        center.addObserver(forName: NSNotification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            self?.locked = true
            self?.apply()
        }
        center.addObserver(forName: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.locked = false
            self?.apply()
        }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        locked = session?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }

    /// Новое состояние: устройства на связи, расположение, общий переключатель.
    func update(devices list: [Device], sides: [String: String], enabled: Bool) {
        devices = Dictionary(list.filter { $0.paired && $0.connected }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        self.sides = sides
        self.enabled = enabled
        apply()
    }

    private func apply() {
        var edges: [EdgeSide: String] = [:]
        if enabled && !locked {
            for (key, fp) in sides { if let side = EdgeSide(rawValue: key), devices[fp] != nil { edges[side] = fp } }
        }
        if edges == targets && edges.values.allSatisfy({ addrs[$0] == devices[$0]?.addr }) { return }
        stop()
        targets = edges
        refused.removeAll()
        refusals.removeAll()
        edgeLog.notice("у краёв: \(edges.map { $0.key.rawValue + "=" + (self.devices[$0.value]?.name ?? "?") }.joined(separator: ", "), privacy: .public)")
        addrs = edges.values.reduce(into: [:]) { $0[$1] = devices[$1]?.addr ?? "" }
        for (side, fp) in edges { pending[side] = EdgePeer(id: fp, name: devices[fp]?.name ?? "", side: side, send: send) }
        if !edges.isEmpty {
            // Во всех режимах цикла: и пока открыто меню или окно с вопросом, устройство должно получать ping.
            let t = Timer(timeInterval: 0.15, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        }
        rebuild()
    }

    /// Всё выключить (выход из приложения, блокировка, смена расположения).
    func stop() {
        release()
        timer?.invalidate()
        timer = nil
        for p in Array(ready.values) + Array(pending.values) { p.close() }
        ready.removeAll()
        pending.removeAll()
        targets.removeAll()
        removeTap()
        hideStrips()
        segments.removeAll()
        publish()
    }

    /// Ответ устройства.
    func reply(_ fp: String, _ packet: String) {
        let f = packet.split(separator: " ").map(String.init)
        guard f.count >= 2 else { return }
        for side in targets.keys {
            guard let p = ready[side] ?? pending[side], p.id == fp, p.token == f[1] else { continue }
            if f[0] == "off" {
                let why = f.count > 2 ? f[2] : "refused"
                if refused.insert(fp).inserted || refusals[fp]?.why != why {
                    edgeLog.notice("\(p.name, privacy: .public): отказ, \(EdgeIssue.text(why, pc: self.devices[fp]?.model == "Linux" || self.devices[fp]?.model == "macOS"), privacy: .public)")
                }
                refusals[fp] = (why, CACurrentMediaTime())
                publishIssues()
                if ready[side] != nil { disconnect(side) }
                return
            }
            guard f[0] == "ready", f.count == 4 || (f.count == 5 && f[4] == "pc"), let w = Int(f[2]), let h = Int(f[3]),
                  (100...16000).contains(w), (100...16000).contains(h) else { return }
            p.ack = CACurrentMediaTime()
            p.pc = f.count == 5
            if w != p.w || h != p.h {
                if active === p { release() }
                p.w = w
                p.h = h
            }
            if pending[side] != nil {
                ready[side] = pending.removeValue(forKey: side)
                refused.remove(fp)
                refusals[fp] = nil
                edgeLog.notice("\(p.name, privacy: .public): готов, край \(side.rawValue, privacy: .public)")
                p.nextPing = 0
                rebuild()
            }
            return
        }
    }

    private func disconnect(_ side: EdgeSide) {
        guard let p = ready.removeValue(forKey: side) else { return }
        if active === p { release() }
        p.close()
        pending[side] = EdgePeer(id: p.id, name: p.name, side: side, send: send)
        rebuild()
    }

    private func tick() {
        let now = CACurrentMediaTime()
        for side in Array(targets.keys) {
            if let p = ready[side] {
                if now - p.ack > 1.8 {
                    edgeLog.notice("\(p.name, privacy: .public): перестал отвечать")
                    disconnect(side)
                    continue
                }
                if now >= p.nextPing {
                    p.ping()
                    // Устройство могло начать сеанс заново (служба перезапустилась): напомнить, что курсор на нём.
                    if active === p { p.packet("enter") }
                    p.nextPing = now + 0.55
                }
            } else if let p = pending[side], now >= p.nextPing {
                p.ping()
                p.nextPing = now + 2
            }
        }
        publishIssues()
        if tap == nil && !targets.isEmpty && now >= tapRetry { installTap() }
        if active != nil, now - scrollAt >= 0.16 { flushScroll() }
    }

    /// Края с готовыми устройствами и перехват событий, пока есть кого ждать.
    private func rebuild() {
        let zones = displayBounds()
        segments = ready.keys.flatMap { edgeSegments(zones, $0) }
        if targets.isEmpty { removeTap() } else if tap == nil { installTap() }
        hideStrips()
        publish()
    }

    /// Устройства отвечают на ping раз в 2 с: 6 с тишины — не отвечает.
    private func publishIssues() {
        let now = CACurrentMediaTime()
        var list: [String: String] = [:]
        for p in pending.values {
            if let r = refusals[p.id], now - r.at < 6 { list[p.id] = r.why }
            else if now - p.since > 6 { list[p.id] = "silent" }
            else if let old = publishedIssues[p.id] { list[p.id] = old }
        }
        if list != publishedIssues {
            publishedIssues = list
            issues(list)
        }
    }

    private func publish() {
        publishIssues()
        let r = Set(ready.values.map(\.id))
        let a = active?.id
        guard r != publishedReady || a != publishedActive else { return }
        publishedReady = r
        publishedActive = a
        changed(r, a)
    }

    // MARK: Перехват событий

    private func installTap() {
        tapRetry = CACurrentMediaTime() + 3
        let types: [CGEventType] = [.mouseMoved, .leftMouseDown, .leftMouseUp, .rightMouseDown, .rightMouseUp,
                                    .otherMouseDown, .otherMouseUp, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged,
                                    .scrollWheel, .keyDown, .keyUp, .flagsChanged]
        let mask = types.reduce(CGEventMask(0)) { $0 | (1 << $1.rawValue) }
        let me = Unmanaged.passUnretained(self).toOpaque()
        guard let port = CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
                                           eventsOfInterest: mask, callback: { _, type, event, info in
            guard let info = info else { return Unmanaged.passUnretained(event) }
            let edges = Unmanaged<Edges>.fromOpaque(info).takeUnretainedValue()
            return edges.handle(type, event).map { Unmanaged.passUnretained($0) }
        }, userInfo: me) else {
            access(false)
            if !warned {
                warned = true
                _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                notify("Разрешите «Мостику» Универсальный доступ",
                       "Без него мышь и клавиатура Mac не перейдут на устройство: Системные настройки → Конфиденциальность и безопасность → Универсальный доступ.")
            }
            return
        }
        tap = port
        access(true)
        tapSource = CFMachPortCreateRunLoopSource(nil, port, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), tapSource, .commonModes)
        CGEvent.tapEnable(tap: port, enable: true)
    }

    private func removeTap() {
        if let s = tapSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), s, .commonModes) }
        if let t = tap { CGEvent.tapEnable(tap: t, enable: false); CFMachPortInvalidate(t) }
        tap = nil
        tapSource = nil
    }

    private func handle(_ type: CGEventType, _ e: CGEvent) -> CGEvent? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let t = tap { CGEvent.tapEnable(tap: t, enable: true) }
            return e
        }
        if e.getIntegerValueField(.eventSourceUserData) == injectedMark { return e }
        guard let p = active else { return idle(type, e) }
        switch type {
        case .mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged:
            let dx = e.getDoubleValueField(.mouseEventDeltaX) * scale
            let dy = e.getDoubleValueField(.mouseEventDeltaY) * scale
            let since = CACurrentMediaTime() - enteredAt
            if logged < 4 {
                logged += 1
                edgeLog.notice("движение \(self.logged) через \(since, format: .fixed(precision: 3)) с: dx \(dx, format: .fixed(precision: 1)) dy \(dy, format: .fixed(precision: 1))")
            }
            if !p.motion(dx, dy, mayLeave: since > Edges.enterGrace) {
                edgeLog.notice("курсор ушёл обратно за край через \(since, format: .fixed(precision: 2)) с")
                release()
                return nil
            }
            if p.dirty && !flushQueued {
                flushQueued = true
                DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(13)) { [weak self] in
                    self?.flushQueued = false
                    self?.active?.flush()
                }
            }
        case _ where p.pc: return computer(p, type, e)
        case .leftMouseDown: p.button(left: true, down: true)
        case .leftMouseUp: p.button(left: true, down: false)
        case .rightMouseDown: p.button(left: false, down: true)
        case .scrollWheel:
            if e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 {
                scrollAcc += e.getDoubleValueField(.scrollWheelEventPointDeltaAxis1) * 2.5
            } else {
                scrollAcc += Double(e.getIntegerValueField(.scrollWheelEventDeltaAxis1)) * 190
            }
            if CACurrentMediaTime() - scrollAt >= 0.16 { flushScroll() }
        case .keyDown:
            let code = e.getIntegerValueField(.keyboardEventKeycode)
            swallowed.insert(code)
            if code == 53 {
                release()
                return nil
            }
            if let (keys, ctrl) = translate(e) {
                for (linux, unicode) in keys { p.packet("key", linux, unicode, ctrl ? 1 : 0) }
            }
        case .keyUp:
            let code = e.getIntegerValueField(.keyboardEventKeycode)
            return swallowed.remove(code) != nil ? nil : e
        case .flagsChanged:
            // Модификаторы видят и программы Mac: так их состояние не залипнет после возврата.
            return e
        default:
            break
        }
        return nil
    }

    private func linuxCode(_ e: CGEvent) -> Int? {
        KeyCodes.linux(Int(e.getIntegerValueField(.keyboardEventKeycode)), keyboard: Int(e.getIntegerValueField(.keyboardEventKeyboardType)))
    }
    /// Зажат ли именно этот модификатор; nil — событие (программной клавиатуры) не говорит, левый или правый.
    private func held(_ code: Int, _ mask: CGEventFlags, _ flags: CGEventFlags) -> Bool? {
        guard flags.contains(mask) else { return false }
        let same = KeyCodes.modifiers.filter { $0.value == mask }.reduce(UInt64(0)) { $0 | (KeyCodes.deviceBits[$1.key] ?? 0) }
        return flags.rawValue & same == 0 ? nil : flags.rawValue & (KeyCodes.deviceBits[code] ?? 0) != 0
    }

    /// Кнопки, колесо и клавиши для соседнего компьютера. Вернуть ввод с клавиатуры — ⌃⌥Esc: просто Esc нужен там самому.
    private func computer(_ p: EdgePeer, _ type: CGEventType, _ e: CGEvent) -> CGEvent? {
        switch type {
        case .leftMouseDown, .leftMouseUp: p.pcButton(0, down: type == .leftMouseDown)
        case .rightMouseDown, .rightMouseUp: p.pcButton(1, down: type == .rightMouseDown)
        case .otherMouseDown, .otherMouseUp: p.pcButton(Int(e.getIntegerValueField(.mouseEventButtonNumber)), down: type == .otherMouseDown)
        case .scrollWheel:
            // Тачпад — точки (40 на щелчок колеса), мышь — строки.
            if e.getIntegerValueField(.scrollWheelEventIsContinuous) != 0 {
                p.pcWheel(e.getDoubleValueField(.scrollWheelEventPointDeltaAxis2) * -3, e.getDoubleValueField(.scrollWheelEventPointDeltaAxis1) * -3)
            } else {
                p.pcWheel(e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis2) * -120, e.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1) * -120)
            }
        case .keyDown:
            let code = e.getIntegerValueField(.keyboardEventKeycode)
            swallowed.insert(code)
            if code == 53 && e.flags.contains([.maskControl, .maskAlternate]) {
                release()
                return nil
            }
            // Повтор удерживаемой клавиши тот компьютер делает сам.
            if e.getIntegerValueField(.keyboardEventAutorepeat) == 0, let k = linuxCode(e) { p.pcKey(k, down: true) }
        case .keyUp:
            let code = e.getIntegerValueField(.keyboardEventKeycode)
            if let k = linuxCode(e) { p.pcKey(k, down: false) }
            return swallowed.remove(code) != nil ? nil : e
        case .flagsChanged:
            let code = Int(e.getIntegerValueField(.keyboardEventKeycode))
            if code == 57 {
                p.pcKey(58, down: true)
                p.pcKey(58, down: false)
            } else if let mask = KeyCodes.modifiers[code], let k = KeyCodes.toLinux[code] {
                p.pcKey(k, down: held(code, mask, e.flags) ?? (!p.keys.contains(k) && e.flags.contains(mask)))
            }
            // Mac тоже видит модификаторы: их состояние не залипнет после возврата.
            return e
        default:
            break
        }
        return nil
    }

    /// Курсор на Mac: переход за край и полосы для файлов при перетаскивании.
    private func idle(_ type: CGEventType, _ e: CGEvent) -> CGEvent? {
        switch type {
        case .mouseMoved:
            guard CACurrentMediaTime() >= pauseUntil else { return e }
            let pos = e.location
            let dx = e.getDoubleValueField(.mouseEventDeltaX)
            let dy = e.getDoubleValueField(.mouseEventDeltaY)
            for s in segments {
                let along = s.side.vertical ? pos.y : pos.x
                guard along >= s.a && along <= s.b else { continue }
                let out: Bool
                switch s.side {
                case .right: out = pos.x >= s.axis - 1.5 && dx > 0
                case .left: out = pos.x <= s.axis + 0.5 && dx < 0
                case .bottom: out = pos.y >= s.axis - 1.5 && dy > 0
                case .top: out = pos.y <= s.axis + 0.5 && dy < 0
                }
                if out, let p = ready[s.side] {
                    enter(p, s, pos)
                    // Модификатор зажали ещё до перехода: там он тоже должен быть зажат.
                    if p.pc {
                        for (code, mask) in KeyCodes.modifiers where held(code, mask, e.flags) == true {
                            if let k = KeyCodes.toLinux[code] { p.pcKey(k, down: true) }
                        }
                    }
                    return nil
                }
            }
        case .keyUp:
            // Отпускание клавиши, нажатой на устройстве до возврата: Mac его не ждёт.
            if swallowed.remove(e.getIntegerValueField(.keyboardEventKeycode)) != nil { return nil }
        case .leftMouseDown:
            dragCount = NSPasteboard(name: .drag).changeCount
        case .leftMouseDragged:
            // Началось перетаскивание (буфер перетаскивания сменился): показать полосы у краёв с устройствами.
            if !dragging && NSPasteboard(name: .drag).changeCount != dragCount {
                dragging = true
                showStrips()
            }
        case .leftMouseUp:
            if dragging {
                dragging = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                    if self?.dragging == false { self?.hideStrips() }
                }
            }
        default:
            break
        }
        return e
    }

    private func enter(_ p: EdgePeer, _ s: EdgeSegment, _ pos: CGPoint) {
        active = p
        activeSegment = s
        enteredAt = CACurrentMediaTime()
        logged = 0
        edgeLog.notice("курсор → \(p.name, privacy: .public), край \(s.side.rawValue, privacy: .public), экран \(p.w)×\(p.h)")
        scrollAcc = 0
        scrollAt = CACurrentMediaTime()
        deadState = 0
        var display: CGDirectDisplayID = 0
        var found: UInt32 = 0
        CGGetDisplaysWithPoint(pos, 1, &display, &found)
        let screen = NSScreen.screens.first { ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value == display }
        // Android меряет экран пикселями, компьютер — точками, как и мышь.
        scale = p.pc ? 1 : Double(screen?.backingScaleFactor ?? 2)
        p.enter(s, pos)
        // Курсор Mac стоит на месте и не виден; движения мыши идут устройству. Отводим его от края,
        // чтобы у края не выезжали Dock и строка меню.
        CGAssociateMouseAndMouseCursorPosition(0)
        CGWarpMouseCursorPosition(p.returnPoint(s))
        hideCursor(true)
        publish()
    }

    /// Вернуть ввод Mac.
    func release() {
        guard let p = active else { return }
        active = nil
        p.leave()
        if let s = activeSegment { CGWarpMouseCursorPosition(p.returnPoint(s)) }
        activeSegment = nil
        CGAssociateMouseAndMouseCursorPosition(1)
        hideCursor(false)
        pauseUntil = CACurrentMediaTime() + 0.2
        scrollAcc = 0
        publish()
    }

    private func flushScroll() {
        scrollAt = CACurrentMediaTime()
        guard let p = active, abs(scrollAcc) >= 12 else { return }
        p.scroll(Int(scrollAcc))
        scrollAcc = 0
    }

    private func hideCursor(_ hide: Bool) {
        guard hide != cursorHidden else { return }
        cursorHidden = hide
        if hide {
            allowBackgroundCursor()
            CGDisplayHideCursor(CGMainDisplayID())
        } else {
            CGDisplayShowCursor(CGMainDisplayID())
        }
    }

    // MARK: Клавиши

    /// Клавиша Mac → код Linux (его понимает устройство для правки текста и сочетаний) и символ в текущей раскладке.
    private func translate(_ e: CGEvent) -> ([(Int, Int)], Bool)? {
        let code = Int(e.getIntegerValueField(.keyboardEventKeycode))
        if (54...63).contains(code) { return nil }
        let flags = e.flags
        let command = flags.contains(.maskCommand)
        let ctrl = command || flags.contains(.maskControl)
        // Сочетание не печатает символ: начатый акцент не должен лечь на следующую букву.
        if ctrl { deadState = 0 }
        // ⌘← и ⌘→ на Mac — к началу и концу строки.
        if command && code == 123 { return ([(102, 0)], false) }
        if command && code == 124 { return ([(107, 0)], false) }
        var linux = macToLinux[code] ?? 0
        if linux == 0, let ch = KeyLayout.shared.latin(CGKeyCode(code), command: ctrl) { linux = letterToLinux[ch] ?? 0 }
        let text = ctrl ? [] : characters(code, flags)
        if linux == 0 && text.isEmpty { return nil }
        // Акцент, не сложившийся со следующей клавишей, приходит вместе с ней: оба символа по очереди.
        var keys = [(linux, text.first ?? 0)]
        keys += text.dropFirst().map { (0, $0) }
        return (keys, ctrl)
    }

    /// Символ клавиши в текущей раскладке Mac с Shift, Option и Caps Lock; мёртвые клавиши (акценты) складываются.
    private func characters(_ code: Int, _ flags: CGEventFlags) -> [Int] {
        // Не у всех источников ввода есть таблица клавиш (например, японский ввод): тогда латинская раскладка.
        var raw = TISCopyCurrentKeyboardLayoutInputSource().flatMap { TISGetInputSourceProperty($0.takeRetainedValue(), kTISPropertyUnicodeKeyLayoutData) }
        if raw == nil {
            raw = TISCopyCurrentASCIICapableKeyboardLayoutInputSource().flatMap { TISGetInputSourceProperty($0.takeRetainedValue(), kTISPropertyUnicodeKeyLayoutData) }
        }
        guard let raw = raw else { return [] }
        var mods: UInt32 = 0
        if flags.contains(.maskShift) { mods |= UInt32(shiftKey >> 8) }
        if flags.contains(.maskAlphaShift) { mods |= UInt32(alphaLock >> 8) }
        if flags.contains(.maskAlternate) { mods |= UInt32(optionKey >> 8) }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
        var len = 0
        var chars = [UniChar](repeating: 0, count: 4)
        let status = data.withUnsafeBytes { buf -> OSStatus in
            guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return -1 }
            return UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), mods, UInt32(LMGetKbdType()),
                                  0, &deadState, 4, &len, &chars)
        }
        guard status == noErr, len > 0 else { return [] }
        return String(utf16CodeUnits: chars, count: len).unicodeScalars.map { Int($0.value) }
    }

    // MARK: Полосы для файлов

    private func showStrips() {
        hideStrips()
        let zones = displayBounds()
        for (side, fp) in targets {
            let name = devices[fp]?.name ?? "устройство"
            for s in edgeSegments(zones, side) {
                strips.append(EdgeStrip(segment: s, title: side.arrow + name) { [weak self] paths in
                    guard let self = self, self.targets[side] == fp else { return }
                    self.sendFiles(fp, paths)
                    self.notify(name, paths.count == 1 ? "Файл в очереди" : "В очереди файлов: \(paths.count)")
                })
            }
        }
    }

    private func hideStrips() {
        strips.forEach { $0.close() }
        strips.removeAll()
    }
}

/// Полоса у края экрана, на которую бросают файлы для устройства. Видна только во время перетаскивания.
final class EdgeStrip: NSWindow {
    private let drop: ([String]) -> Void

    init(segment s: EdgeSegment, title: String, drop: @escaping ([String]) -> Void) {
        self.drop = drop
        let width: CGFloat = 62
        var r: CGRect
        switch s.side {
        case .right: r = CGRect(x: s.axis - width, y: s.a, width: width, height: s.b - s.a)
        case .left: r = CGRect(x: s.axis, y: s.a, width: width, height: s.b - s.a)
        case .bottom: r = CGRect(x: s.a, y: s.axis - width, width: s.b - s.a, height: width)
        case .top: r = CGRect(x: s.a, y: s.axis, width: s.b - s.a, height: width)
        }
        // Координаты CG (y вниз от верха основного экрана) → AppKit (y вверх от низа).
        let top = NSScreen.screens.first?.frame.maxY ?? 0
        r.origin.y = top - r.maxY
        super.init(contentRect: r, styleMask: .borderless, backing: .buffered, defer: false)
        isReleasedWhenClosed = false
        level = .statusBar
        isOpaque = false
        backgroundColor = .clear
        collectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        let view = StripView(title: title, vertical: s.side.vertical) { [weak self] in self?.drop($0) }
        view.frame = CGRect(origin: .zero, size: r.size)
        contentView = view
        orderFrontRegardless()
    }
}

private final class StripView: NSView {
    private let label: NSTextField
    private let onDrop: ([String]) -> Void
    private var hot = false { didSet { needsDisplay = true } }

    init(title: String, vertical: Bool, drop: @escaping ([String]) -> Void) {
        onDrop = drop
        label = NSTextField(labelWithString: title)
        super.init(frame: .zero)
        label.font = .boldSystemFont(ofSize: 14)
        label.textColor = .white
        label.alignment = .center
        if vertical { label.frameCenterRotation = 90 }
        addSubview(label)
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        label.sizeToFit()
        label.setFrameOrigin(CGPoint(x: (bounds.width - label.frame.width) / 2, y: (bounds.height - label.frame.height) / 2))
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor(red: 0, green: hot ? 0.66 : 0.46, blue: hot ? 0.59 : 0.42, alpha: 0.95).setFill()
        bounds.fill()
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { hot = true; return .copy }
    override func draggingExited(_ sender: NSDraggingInfo?) { hot = false }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        hot = false
        let urls = sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        var isDir: ObjCBool = false
        let paths = urls.map(\.path).filter { FileManager.default.fileExists(atPath: $0, isDirectory: &isDir) && !isDir.boolValue }
        guard !paths.isEmpty else { return false }
        onDrop(paths)
        return true
    }
}

/// Курсор прячется, даже когда «Мостик» не активное приложение (как у Barrier/Synergy).
private func allowBackgroundCursor() {
    typealias Conn = @convention(c) () -> Int32
    typealias SetProp = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
    guard let h = dlopen(nil, RTLD_NOW),
          let c = dlsym(h, "_CGSDefaultConnection"), let s = dlsym(h, "CGSSetConnectionProperty") else { return }
    let conn = unsafeBitCast(c, to: Conn.self)()
    _ = unsafeBitCast(s, to: SetProp.self)(conn, conn, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
}

/// Служебные клавиши Mac (kVK_*) → коды Linux (evdev), которые понимает устройство.
private let macToLinux: [Int: Int] = [
    51: 14, 117: 111, 123: 105, 124: 106, 126: 103, 125: 108, 115: 102, 119: 107,
    36: 28, 76: 96, 48: 15, 53: 1, 116: 104, 121: 109,
]

/// Латинская буква на клавише → код Linux: для сочетаний (⌘A, ⌘C, ⌘V, ⌘X) на любой латинской раскладке.
private let letterToLinux: [Character: Int] = [
    "a": 30, "b": 48, "c": 46, "d": 32, "e": 18, "f": 33, "g": 34, "h": 35, "i": 23, "j": 36, "k": 37, "l": 38, "m": 50,
    "n": 49, "o": 24, "p": 25, "q": 16, "r": 19, "s": 31, "t": 20, "u": 22, "v": 47, "w": 17, "x": 45, "y": 21, "z": 44,
]
