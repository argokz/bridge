import AppKit
import Carbon
import Foundation
import IOKit.pwr_mgt

// Приём общей мыши и клавиатуры: соседний компьютер (Mac или Linux) управляет этим Mac. Выключено, пока пользователь
// не разрешит это компьютеру в его карточке. Пакеты — как в Edge.swift; для компьютеров к ним добавлены:
// ping токен край 2 зажатые_коды → ready токен ширина высота pc; button код 0|1 x y; wheel dx dy (120 — один щелчок
// колеса, вниз и вправо — плюс); kd код, ku код — клавиша нажата и отпущена (коды Linux evdev, без раскладки).
// Ctrl в пакетах — «главный» модификатор: на Mac это ⌘, Super — Control, Alt — Option.

/// Клавиши Mac (kVK_*) ↔ коды Linux (evdev) по месту на клавиатуре.
enum KeyCodes {
    static let toLinux: [Int: Int] = [
        0: 30, 1: 31, 2: 32, 3: 33, 4: 35, 5: 34, 6: 44, 7: 45, 8: 46, 9: 47, 10: 86, 11: 48, 12: 16, 13: 17, 14: 18, 15: 19,
        16: 21, 17: 20, 18: 2, 19: 3, 20: 4, 21: 5, 22: 7, 23: 6, 24: 13, 25: 10, 26: 8, 27: 12, 28: 9, 29: 11, 30: 27, 31: 24,
        32: 22, 33: 26, 34: 23, 35: 25, 36: 28, 37: 38, 38: 36, 39: 40, 40: 37, 41: 39, 42: 43, 43: 51, 44: 53, 45: 49, 46: 50,
        47: 52, 48: 15, 49: 57, 50: 41, 51: 14, 53: 1,
        65: 83, 67: 55, 69: 78, 71: 69, 75: 98, 76: 96, 78: 74, 81: 117, 82: 82, 83: 79, 84: 80, 85: 81, 86: 75, 87: 76, 88: 77,
        89: 71, 91: 72, 92: 73,
        96: 63, 97: 64, 98: 65, 99: 61, 100: 66, 101: 67, 103: 87, 105: 183, 106: 186, 107: 184, 109: 68, 111: 88, 113: 185,
        114: 110, 115: 102, 116: 104, 117: 111, 118: 62, 119: 107, 120: 60, 121: 109, 122: 59, 123: 105, 124: 106, 125: 108, 126: 103,
        // Модификаторы: ⌘ → Ctrl, Control → Super.
        55: 29, 54: 97, 56: 42, 60: 54, 58: 56, 61: 100, 59: 125, 62: 126, 57: 58,
    ]
    static let toMac: [Int: Int] = Dictionary(toLinux.map { ($1, $0) }, uniquingKeysWith: { a, _ in a })
    /// На европейских (ISO) клавиатурах Mac меняет местами коды клавиш слева от «1» и справа от левого Shift.
    static func physical(_ k: Int, keyboard: Int) -> Int {
        guard k == 10 || k == 50, Int(KBGetLayoutType(Int16(truncatingIfNeeded: keyboard))) == kKeyboardISO else { return k }
        return 60 - k
    }
    static func linux(_ k: Int, keyboard: Int) -> Int? { toLinux[physical(k, keyboard: keyboard)] }
    static func mac(_ code: Int) -> Int? { toMac[code].map { physical($0, keyboard: Int(LMGetKbdType())) } }
    /// Бит «зажата именно эта клавиша» (левая или правая) в флагах события.
    static let deviceBits: [Int: UInt64] = [59: 0x1, 56: 0x2, 60: 0x4, 55: 0x8, 54: 0x10, 58: 0x20, 61: 0x40, 62: 0x2000]
    /// Модификатор Mac → его флаг в событиях.
    static let modifiers: [Int: CGEventFlags] = [
        55: .maskCommand, 54: .maskCommand, 56: .maskShift, 60: .maskShift, 58: .maskAlternate, 61: .maskAlternate,
        59: .maskControl, 62: .maskControl,
    ]
}

/// Приёмник. Только главный поток.
final class EdgeHost {
    private let send: (String, String) -> Void
    /// Почему сейчас нельзя управлять этим Mac с устройства (не разрешено, экран заблокирован, мышь Mac на другом…); nil — можно.
    private let refusal: (String) -> String?
    private func permitted(_ fp: String) -> Bool { refusal(fp) == nil }
    /// Кто управляет (nil — никто).
    private let changed: (String?) -> Void
    /// Подмена для проверки: события вместо системы — сюда.
    var post: (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    var zones: () -> [CGRect] = {
        var count: UInt32 = 0
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).filter { CGDisplayMirrorsDisplay($0) == kCGNullDirectDisplay }.map(CGDisplayBounds)
    }

    private var tokens: [String: (token: String, at: TimeInterval)] = [:]
    private(set) var active: String? { didSet { if active != oldValue { changed(active) } } }
    private var timer: Timer?
    private let source = CGEventSource(stateID: .hidSystemState)
    private var pos = CGPoint.zero
    /// Зажатые клавиши (kVK) и кнопки (0 — левая, 1 — правая, 2… — остальные).
    private var keys: Set<Int> = []
    private var buttons: Set<Int> = []
    private var caps = false
    private var lastClick: (at: TimeInterval, pos: CGPoint, button: Int, count: Int) = (0, .zero, -1, 0)
    private var scrollRest = CGPoint.zero
    /// macOS не повторяет клавишу, нажатую программой: повторяем сами с настройками системы.
    private var repeater: Timer?
    private var repeatKey = -1
    private var activity: IOPMAssertionID = 0
    /// Отправитель шлёт ping раз в 0,55 с; молчит дольше — связь потеряна, ввод отпускаем.
    static let timeout: TimeInterval = 2.1

    init(send: @escaping (String, String) -> Void, refusal: @escaping (String) -> String?, changed: @escaping (String?) -> Void) {
        self.send = send
        self.refusal = refusal
        self.changed = changed
    }

    /// Пакет управляющего компьютера; false — это ответ для Edges, не наш.
    func receive(_ fp: String, _ packet: String) -> Bool {
        let a = packet.split(separator: " ").map(String.init)
        guard a.count >= 2, a[0] != "ready", a[0] != "off" else { return false }
        let nonce = a[1]
        guard nonce.count == 16, nonce.allSatisfy({ "0123456789abcdef".contains($0) }) else { return true }
        let now = CACurrentMediaTime()
        if a[0] == "ping" {
            // Другой компьютер уже управляет, или этому нельзя, или у него старый «Мостик» (без кодов клавиш).
            let why = refusal(fp) ?? (a.count < 4 || a[3] != "2" ? "old" : active != nil && active != fp ? "busy" : nil)
            if let why = why {
                if active == fp { leave() }
                tokens[fp] = nil
                send(fp, "off \(nonce) \(why)")
                return true
            }
            if active == fp && tokens[fp]?.token != nonce { leave() }
            let all = area()
            guard all.width >= 100, all.height >= 100 else { return true }
            tokens[fp] = (nonce, now)
            if active == fp { keep(held: a.count > 4 ? a[4] : "-") }
            send(fp, "ready \(nonce) \(Int(all.width)) \(Int(all.height)) pc")
            return true
        }
        guard let t = tokens[fp], t.token == nonce, now - t.at <= EdgeHost.timeout else { return true }
        func num(_ i: Int) -> Int? { i < a.count ? Int(a[i]) : nil }
        switch a[0] {
        case "enter":
            if active == nil && permitted(fp) { enter(fp) }
        case "leave":
            if active == fp { leave() }
        case "bye":
            if active == fp { leave() }
            tokens[fp] = nil
        default:
            guard active == fp else { return true }
            switch a[0] {
            case "move": if let x = num(2), let y = num(3) { move(x, y) }
            case "button":
                if let code = num(2), (272...279).contains(code), let down = num(3), let x = num(4), let y = num(5) {
                    move(x, y)
                    button(code - 272, down == 1)
                }
            case "wheel": if let dx = num(2), let dy = num(3) { wheel(dx, dy) }
            case "kd": if let k = num(2).flatMap(KeyCodes.mac) { key(k, true) }
            case "ku": if let k = num(2).flatMap(KeyCodes.mac) { key(k, false) }
            default: break
            }
        }
        return true
    }

    /// Разрешение, связь или блокировка изменились.
    func recheck() {
        if let fp = active, !permitted(fp) { stop() }
    }

    /// Перестать принимать: управляющий компьютер узнаёт сразу и возвращает себе курсор.
    func stop() {
        guard let fp = active else { return }
        leave()
        if let t = tokens.removeValue(forKey: fp) { send(fp, "off \(t.token)") }
    }

    private func enter(_ fp: String) {
        active = fp
        pos = CGEvent(source: nil)?.location ?? .zero
        scrollRest = .zero
        // Экран мог погаснуть: ввод с соседнего компьютера — тоже работа за Mac.
        IOPMAssertionDeclareUserActivity("Мостик: общая мышь" as CFString, kIOPMUserActiveLocal, &activity)
        let t = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let self = self, let fp = self.active else { return }
            if let t = self.tokens[fp], CACurrentMediaTime() - t.at <= EdgeHost.timeout { self.recheck() } else { self.stop() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Отпустить всё зажатое: управление вернулось на тот компьютер или связь пропала.
    private func leave() {
        for k in keys { key(k, false) }
        for b in buttons { button(b, false) }
        repeater?.invalidate()
        repeater = nil
        repeatKey = -1
        caps = false
        timer?.invalidate()
        timer = nil
        active = nil
    }

    /// Отпускание могло потеряться в сети: ping перечисляет, что на самом деле зажато.
    private func keep(held: String) {
        let codes = Set(held.split(separator: ",").compactMap { Int($0) })
        let held = Set(codes.compactMap(KeyCodes.mac))
        for k in keys where !held.contains(k) { key(k, false) }
        for b in buttons where !codes.contains(272 + b) { button(b, false) }
    }

    // MARK: События

    private func area() -> CGRect { zones().reduce(CGRect.null) { $0.union($1) } }

    private var flags: CGEventFlags {
        var f = keys.reduce(into: CGEventFlags()) { $0.formUnion(KeyCodes.modifiers[$1] ?? []) }
        if caps { f.insert(.maskAlphaShift) }
        return f
    }

    private func emit(_ e: CGEvent?) {
        guard let e = e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: injectedMark)
        post(e)
    }

    /// Точка в прямоугольнике всех мониторов → ближайшая точка настоящего монитора.
    private func move(_ x: Int, _ y: Int) {
        let all = zones()
        let box = all.reduce(CGRect.null) { $0.union($1) }
        guard !box.isNull else { return }
        let want = CGPoint(x: box.minX + CGFloat(x), y: box.minY + CGFloat(y))
        let near = all.map { CGPoint(x: min(max(want.x, $0.minX), $0.maxX - 1), y: min(max(want.y, $0.minY), $0.maxY - 1)) }
        guard let p = near.min(by: { hypot($0.x - want.x, $0.y - want.y) < hypot($1.x - want.x, $1.y - want.y) }), p != pos else { return }
        let (type, b): (CGEventType, CGMouseButton) =
            buttons.contains(0) ? (.leftMouseDragged, .left) :
            buttons.contains(1) ? (.rightMouseDragged, .right) :
            !buttons.isEmpty ? (.otherMouseDragged, CGMouseButton(rawValue: UInt32(buttons.min()!)) ?? .center) : (.mouseMoved, .left)
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: b)
        e?.setDoubleValueField(.mouseEventDeltaX, value: Double(p.x - pos.x))
        e?.setDoubleValueField(.mouseEventDeltaY, value: Double(p.y - pos.y))
        e?.flags = flags
        pos = p
        emit(e)
    }

    private func button(_ b: Int, _ down: Bool) {
        guard down != buttons.contains(b) else { return }
        let type: CGEventType
        switch b {
        case 0: type = down ? .leftMouseDown : .leftMouseUp
        case 1: type = down ? .rightMouseDown : .rightMouseUp
        default: type = down ? .otherMouseDown : .otherMouseUp
        }
        if down {
            // Двойной щелчок macOS узнаёт по счётчику в событии.
            let now = CACurrentMediaTime()
            let near = abs(pos.x - lastClick.pos.x) < 6 && abs(pos.y - lastClick.pos.y) < 6
            let again = lastClick.button == b && near && now - lastClick.at < NSEvent.doubleClickInterval
            lastClick = (now, pos, b, again ? lastClick.count + 1 : 1)
            buttons.insert(b)
        } else {
            buttons.remove(b)
        }
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: pos, mouseButton: CGMouseButton(rawValue: UInt32(b)) ?? .center)
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(lastClick.button == b ? lastClick.count : 1))
        e?.flags = flags
        emit(e)
    }

    private func wheel(_ dx: Int, _ dy: Int) {
        // Щелчок колеса (120) — 40 точек; у macOS плюс — вверх и влево.
        scrollRest.x -= CGFloat(max(-6000, min(6000, dx))) / 3
        scrollRest.y -= CGFloat(max(-6000, min(6000, dy))) / 3
        let ix = Int32(scrollRest.x.rounded(.towardZero)), iy = Int32(scrollRest.y.rounded(.towardZero))
        guard ix != 0 || iy != 0 else { return }
        scrollRest.x -= CGFloat(ix)
        scrollRest.y -= CGFloat(iy)
        let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0)
        e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e?.location = pos
        e?.flags = flags
        emit(e)
    }

    private func key(_ k: Int, _ down: Bool) {
        if k == 57 {
            // Caps Lock: программа не может переключить его в системе — действует на то, что печатают отсюда.
            if down { caps.toggle() }
            return
        }
        guard down != keys.contains(k) else { return }
        if down { keys.insert(k) } else { keys.remove(k) }
        if KeyCodes.modifiers[k] != nil {
            let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(k), keyDown: down)
            e?.type = .flagsChanged
            e?.flags = flags
            emit(e)
            return
        }
        // Отпустили другую клавишу — повтор последней нажатой продолжается, как на настоящей клавиатуре.
        if down || k == repeatKey {
            repeater?.invalidate()
            repeater = nil
            repeatKey = -1
        }
        press(k, down, again: false)
        guard down else { return }
        let t = Timer(fire: Date().addingTimeInterval(NSEvent.keyRepeatDelay), interval: max(NSEvent.keyRepeatInterval, 0.015), repeats: true) { [weak self] _ in
            self?.press(k, true, again: true)
        }
        RunLoop.main.add(t, forMode: .common)
        repeater = t
        repeatKey = k
    }

    private func press(_ k: Int, _ down: Bool, again: Bool) {
        let e = CGEvent(keyboardEventSource: source, virtualKey: CGKeyCode(k), keyDown: down)
        var f = flags
        // Стрелки и функциональные клавиши macOS узнаёт в системных сочетаниях (Control+←) только с этими флагами.
        if (123...126).contains(k) { f.formUnion([.maskSecondaryFn, .maskNumericPad]) }
        else if k >= 96 { f.insert(.maskSecondaryFn) }
        else if (65...92).contains(k) { f.insert(.maskNumericPad) }
        e?.flags = f
        if again { e?.setIntegerValueField(.keyboardEventAutorepeat, value: 1) }
        emit(e)
    }
}
