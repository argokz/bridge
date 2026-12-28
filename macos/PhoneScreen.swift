import AppKit
import AVFoundation
import CoreMedia
import Foundation

// Экран устройства в окне Mac без отладки (протокол mostik/14). Mac просит — устройство спрашивает пользователя
// (системный вопрос Android) и шлёт H.264 по соединению «Мостика». Мышь — палец, колесо и тачпад — прокрутка,
// правая кнопка и Esc — «Назад», клавиатура печатает в активное поле. Управление выполняет служба
// «Мостик · управление» на устройстве. Кнопка звука — то, что играют приложения устройства (mostik/15).
// Качество меняется на ходу, а экран устройства поворачивается, пока открыт (mostik/16). Заблокированное устройство
// открывается кодом, набранным здесь (mostik/17, PhoneLock.swift). scrcpy (Screen.swift) — запасной вариант с отладкой.

/// Поток службы: строки JSON, а за заголовком кадра или звука — столько байт, сколько в нём сказано.
struct HostStream {
    private var buffer = Data()
    /// Кадр или звук, байты которого ещё идут: устройство, номер показа, длина, звук ли это.
    private var body: (String, Int, Int, Bool)?

    mutating func feed(_ chunk: Data, line: (Object) -> Void, frame: (String, Int, Data) -> Void, sound: (String, Int, Data) -> Void) {
        buffer.append(chunk)
        var i = buffer.startIndex
        while true {
            if let (fp, session, length, isSound) = body {
                guard buffer.endIndex - i >= length else { break }
                (isSound ? sound : frame)(fp, session, Data(buffer[i..<(i + length)]))
                i += length
                body = nil
                continue
            }
            guard let end = buffer[i...].firstIndex(of: 10) else { break }
            let message = (try? JSONSerialization.jsonObject(with: Data(buffer[i..<end]))) as? Object
            i = end + 1
            guard let m = message else { continue }
            let e = m["event"] as? Object
            if let e = e, let length = (e["screen_frame"] ?? e["screen_sound"]) as? Int {
                body = (m["from"] as? String ?? "", e["session"] as? Int ?? 0, length, e["screen_sound"] != nil)
            } else {
                line(m)
            }
        }
        if i > buffer.startIndex { buffer = Data(buffer[i...]) }
    }
}

/// Границы NAL в Annex-B (коды начала 00 00 01 и 00 00 00 01).
func nalUnits(_ d: Data) -> [Data] {
    let b = [UInt8](d)
    var starts: [(code: Int, body: Int)] = []
    var i = 0
    while i + 2 < b.count {
        if b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 {
            starts.append((i > 0 && b[i - 1] == 0 ? i - 1 : i, i + 3))
            i += 3
        } else {
            i += 1
        }
    }
    return starts.enumerated().compactMap { n, s in
        let end = n + 1 < starts.count ? starts[n + 1].code : b.count
        return end > s.body ? Data(b[s.body..<end]) : nil
    }
}

/// Кадры устройства → слой показа. Свой поток на окно.
final class PhoneVideo {
    let layer = AVSampleBufferDisplayLayer()
    private let queue = DispatchQueue(label: "mostik.phone.video", qos: .userInteractive)
    private var format: CMVideoFormatDescription?
    private var sps = Data(), pps = Data()
    /// После сбоя слоя и до первого опорного кадра показывать нечего.
    private var waitKey = true
    /// Кадры от последнего опорного: из них собирается снимок и начинается запись.
    private var group: [CMSampleBuffer] = []
    private var groupSize = 0
    private var recorder: PhoneRecorder?
    /// Размер кадра (первый и после поворота) — на главном потоке.
    var resized: (CGSize) -> Void = { _ in }
    /// Приложение закрыло себя от показа: вместо него чёрное (главный поток).
    var hidden: (Bool) -> Void = { _ in }
    private var isHidden = false

    init() {
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = .black
    }

    func push(_ data: Data) { queue.async { self.decode(data) } }

    /// Картинка на экране сейчас (nil — кадров ещё не было). done — на очереди снимков.
    func picture(_ done: @escaping (CGImage?) -> Void) {
        queue.async {
            let group = self.group
            shotQueue.async { done(lastPicture(group)) }
        }
    }
    /// Писать кадры сюда (nil — перестать). Начинается с текущей картинки.
    func record(_ r: PhoneRecorder?) {
        queue.async {
            self.recorder = r
            r?.begin(self.group)
        }
    }

    private func decode(_ data: Data) {
        var slices: [Data] = []
        var key = false
        for n in nalUnits(data) {
            switch n[n.startIndex] & 0x1f {
            case 7: if n != sps { sps = n; format = nil }
            case 8: if n != pps { pps = n; format = nil }
            case 5: key = true; slices.append(n)
            case 1: slices.append(n)
            default: break
            }
        }
        if format == nil && !sps.isEmpty && !pps.isEmpty {
            format = makeFormat()
            if let f = format {
                let d = CMVideoFormatDescriptionGetDimensions(f)
                DispatchQueue.main.async { self.resized(CGSize(width: Int(d.width), height: Int(d.height))) }
            }
        }
        if layer.status == .failed {
            layer.flush()
            waitKey = true
        }
        guard let format = format, !slices.isEmpty, let sample = makeSample(slices, format, key: key) else { return }
        remember(sample, key)
        guard key || !waitKey else { return }
        waitKey = false
        layer.enqueue(sample)
        frames += 1
        if key { suspect(sample) }
    }

    /// С какого времени картинка чёрная; идёт ли проверка; сколько кадров было к прошлой.
    private var blackSince: DispatchTime?
    private var checking = false
    private var frames = 0, checked = 0

    /// Черноту замечаем по опорному кадру (обычный экран весит больше), а потом следим, не прошла ли она:
    /// затемнение в видео или загрузка игры — не запрет приложения.
    private func suspect(_ sample: CMSampleBuffer) {
        guard !checking, CMSampleBufferGetTotalSampleSize(sample) < 80_000 else { return }
        checking = true
        look()
    }
    private func look() {
        let group = self.group, count = frames
        shotQueue.async { [weak self] in
            let black = lastPicture(group).map(isBlack) ?? false
            self?.queue.async { self?.looked(black, count) }
        }
    }
    private func looked(_ black: Bool, _ count: Int) {
        guard checking else { return }
        checked = count
        guard black else { return forgetBlack() }
        let since = blackSince ?? .now()
        blackSince = since
        if !isHidden && DispatchTime.now() > since + 2 { setHidden(true) }
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self = self, self.checking, self.blackSince == since else { return }
            // Новых кадров нет — на экране всё та же чернота.
            if self.frames == self.checked { self.looked(true, count) } else { self.look() }
        }
    }
    private func forgetBlack() {
        (checking, blackSince) = (false, nil)
        if isHidden { setHidden(false) }
    }
    private func setHidden(_ on: Bool) {
        isHidden = on
        DispatchQueue.main.async { self.hidden(on) }
    }
    /// Устройство открыли: чернота экрана блокировки к приложению не относится.
    func unlocked() { queue.async { self.forgetBlack() } }

    private func remember(_ sample: CMSampleBuffer, _ key: Bool) {
        if key { (group, groupSize) = ([], 0) } else if group.isEmpty { return }
        group.append(sample)
        groupSize += CMSampleBufferGetTotalSampleSize(sample)
        // Опорного кадра давно нет: память не растим, следующий опорный начнёт заново.
        if groupSize > 64 << 20 { (group, groupSize) = ([], 0) }
        recorder?.video(sample, key: key)
    }

    private func makeFormat() -> CMVideoFormatDescription? {
        var out: CMVideoFormatDescription?
        let s = [UInt8](sps), p = [UInt8](pps)
        s.withUnsafeBufferPointer { sp in
            p.withUnsafeBufferPointer { pp in
                let sets = [sp.baseAddress!, pp.baseAddress!]
                let sizes = [sp.count, pp.count]
                CMVideoFormatDescriptionCreateFromH264ParameterSets(allocator: nil, parameterSetCount: 2, parameterSetPointers: sets,
                                                                    parameterSetSizes: sizes, nalUnitHeaderLength: 4, formatDescriptionOut: &out)
            }
        }
        return out
    }

    private func makeSample(_ slices: [Data], _ format: CMVideoFormatDescription, key: Bool) -> CMSampleBuffer? {
        var avcc = Data()
        for s in slices {
            var n = UInt32(s.count).bigEndian
            avcc.append(Data(bytes: &n, count: 4))
            avcc.append(s)
        }
        var block: CMBlockBuffer?
        guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: avcc.count, blockAllocator: nil, customBlockSource: nil,
                                                 offsetToData: 0, dataLength: avcc.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
              let b = block,
              avcc.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: b, offsetIntoDestination: 0, dataLength: avcc.count) }) == noErr
        else { return nil }
        var sample: CMSampleBuffer?
        var size = avcc.count
        guard CMSampleBufferCreateReady(allocator: nil, dataBuffer: b, formatDescription: format, sampleCount: 1, sampleTimingEntryCount: 0,
                                        sampleTimingArray: nil, sampleSizeEntryCount: 1, sampleSizeArray: &size, sampleBufferOut: &sample) == noErr,
              let out = sample else { return nil }
        // Показывать сразу, без расписания: задержка важнее плавности.
        if let list = CMSampleBufferGetSampleAttachmentsArray(out, createIfNecessary: true), CFArrayGetCount(list) > 0 {
            let dict = unsafeBitCast(CFArrayGetValueAtIndex(list, 0), to: CFMutableDictionary.self)
            CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_DisplayImmediately).toOpaque(),
                                 Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            // Для записи: с каких кадров файл можно открыть и перематывать.
            if !key {
                CFDictionarySetValue(dict, Unmanaged.passUnretained(kCMSampleAttachmentKey_NotSync).toOpaque(),
                                     Unmanaged.passUnretained(kCFBooleanTrue).toOpaque())
            }
        }
        return out
    }
}

/// Середина картинки (без строки состояния и кнопок) — сплошь чёрная.
func isBlack(_ image: CGImage) -> Bool {
    let side = 48
    var px = [UInt8](repeating: 255, count: side * side * 4)
    let drawn = px.withUnsafeMutableBytes { raw -> Bool in
        guard let c = CGContext(data: raw.baseAddress, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
        c.interpolationQuality = .medium
        c.draw(image, in: CGRect(x: 0, y: 0, width: side, height: side))
        return true
    }
    guard drawn else { return false }
    for y in side / 8..<side * 7 / 8 {
        for x in 1..<side - 1 {
            let i = (y * side + x) * 4
            if px[i] > 6 || px[i + 1] > 6 || px[i + 2] > 6 { return false }
        }
    }
    return true
}

/// Клавиши Mac (kVK_*) → X11, которые понимает устройство.
private let phoneKeys: [UInt16: UInt32] = [
    51: 0xff08, 117: 0xffff, 36: 0xff0d, 76: 0xff0d, 53: 0xff1b,
    123: 0xff51, 124: 0xff53, 115: 0xff50, 119: 0xff57,
]
enum PhoneKey {
    static let back: UInt32 = 0x1008ff26, home: UInt32 = 0x1008ff18, recents: UInt32 = 0x1008ff7f, ctrl: UInt32 = 0xffe3
}

/// Прокрутка — один палец на экране устройства. Первое движение решает, листают вбок или прокручивают вверх-вниз;
/// отпущенный на ходу палец даёт инерцию самого устройства. Координаты — доли кадра (y вниз).
struct PhoneScroll {
    typealias Move = (phase: Int, at: CGPoint)
    private enum Axis { case free, x, y }
    private var from = CGPoint.zero, at = CGPoint.zero
    private var axis = Axis.free
    private var sent = false
    /// Страница уже перелистнута: остаток того же движения вторую не листает.
    private var spent = false
    private(set) var active = false
    /// Недавний путь пальца: из него скорость при отпускании.
    private var trail: [(at: CGPoint, time: TimeInterval)] = []
    /// Столько времени устройство ведёт последний отрезок (ScreenInput.PART_MS).
    private static let part = 0.01

    /// Сдвиг в точках окна; size — размер картинки в окне.
    mutating func move(_ dx: CGFloat, _ dy: CGFloat, from p: CGPoint, in size: CGSize, at time: TimeInterval, trackpad: Bool) -> [Move] {
        guard dx != 0 || dy != 0, !(active && spent) else { return [] }
        // Палец ставим не у края: там Android ждёт свои жесты, и вести его было бы некуда.
        func inside(_ v: CGFloat, _ gap: CGFloat) -> CGFloat { min(max(v, gap), 1 - gap) }
        if !active {
            active = true
            from = CGPoint(x: inside(p.x, 0.15), y: inside(p.y, 0.15))
            at = from
            trail = [(at, time)]
        }
        if axis != .y { at.x += dx / size.width }
        if axis != .x { at.y += dy / size.height }
        var out: [Move] = []
        if !sent {
            // Сдвиг меньше порога Android принял бы за нажатие: копим и до порога ничего не шлём.
            let x = abs(at.x - from.x) * size.width, y = abs(at.y - from.y) * size.height
            guard hypot(x, y) > 0.03 * min(size.width, size.height) else { return [] }
            axis = x > 1.5 * y ? .x : y > 1.5 * x ? .y : .free
            if axis == .x { at.y = from.y } else if axis == .y { at.x = from.x }
            if axis == .x && trackpad {
                // Листают: пальцу нужен запас в сторону движения, иначе страница не перевернётся. На широком экране
                // его обычно хватает, и палец остаётся там, где курсор: рядом может быть другая панель.
                let room = min(0.6, 220 / size.width) + 0.04
                let start = at.x < from.x ? max(from.x, room) : min(from.x, 1 - room), shift = start - from.x
                from.x = start
                at.x += shift
                trail = trail.map { (CGPoint(x: $0.at.x + shift, y: $0.at.y), $0.time) }
            }
            sent = true
            out.append((0, from))
        }
        trail.append((at, time))
        trail.removeAll { time - $0.time > 0.1 }
        let shown = CGPoint(x: inside(at.x, 0.04), y: inside(at.y, 0.04))
        out.append((1, shown))
        // Палец дошёл до края. Прокрутку следующее движение продолжит новым пальцем, а страница уже перевёрнута.
        if shown != at {
            let side = trackpad && axis == .x
            at = shown
            out += lift(fling: trackpad, at: time)
            if side { (active, spent) = (true, true) }
        }
        return out
    }

    /// fling — палец сняли на ходу.
    mutating func end(fling: Bool, at time: TimeInterval) -> [Move] {
        defer { self = PhoneScroll() }
        return sent ? lift(fling: fling, at: time) : []
    }

    private mutating func lift(fling: Bool, at time: TimeInterval) -> [Move] {
        defer { self = PhoneScroll() }
        var to = at
        // Пальцы постояли перед тем, как отпустить, — инерции нет.
        if fling, let first = trail.first, let last = trail.last, time - last.time < 0.05, last.time - first.time > 0.004 {
            let k = PhoneScroll.part / (last.time - first.time)
            to.x += (last.at.x - first.at.x) * k
            to.y += (last.at.y - first.at.y) * k
        }
        return [(2, CGPoint(x: min(max(to.x, 0), 1), y: min(max(to.y, 0), 1)))]
    }
}

/// Экран устройства: видео и ввод.
final class PhoneView: NSView {
    private let video: PhoneVideo
    /// phase 0 — нажать, 1 — вести, 2 — отпустить; доли кадра.
    var touch: (Int, Double, Double) -> Void = { _, _, _ in }
    var key: (UInt32, Bool) -> Void = { _, _ in }
    /// ⌘V: текст Mac уходит в буфер устройства, затем вставляется.
    var paste: () -> Void = {}
    /// Файлы Mac, брошенные на экран; ⌘S.
    var files: ([String]) -> Void = { _ in }
    var snapshot: () -> Void = {}
    private let frameLayer = CALayer()
    var videoSize = CGSize.zero { didSet { needsLayout = true } }
    private var pressed = false
    private var scroll = PhoneScroll()
    private var scrollEnd: DispatchWorkItem?

    init(_ video: PhoneVideo) {
        self.video = video
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = .black
        layer?.addSublayer(video.layer)
        frameLayer.borderWidth = 4
        frameLayer.borderColor = NSColor.controlAccentColor.cgColor
        frameLayer.isHidden = true
        layer?.addSublayer(frameLayer)
        registerForDraggedTypes([.fileURL])
    }

    // Файлы из Finder → на устройство, как на его карточке.
    private func dropped(_ info: NSDraggingInfo) -> [String] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.map(\.path).filter { path in
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && !dir.boolValue
        }
    }
    private func target(_ on: Bool) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        frameLayer.isHidden = !on
        CATransaction.commit()
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !dropped(sender).isEmpty else { return [] }
        target(true)
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { target(false) }
    override func draggingEnded(_ sender: NSDraggingInfo) { target(false) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        target(false)
        let paths = dropped(sender)
        guard !paths.isEmpty else { return false }
        files(paths)
        return true
    }
    required init?(coder: NSCoder) { nil }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        video.layer.frame = bounds
        frameLayer.frame = bounds
        CATransaction.commit()
    }

    /// Где в окне сам кадр (по краям могут быть чёрные поля).
    var videoRect: CGRect {
        videoSize == .zero || bounds.isEmpty ? .zero : AVMakeRect(aspectRatio: videoSize, insideRect: bounds)
    }
    /// Точка окна → доли кадра (y вниз). strict: nil за пределами кадра.
    func fraction(_ p: CGPoint, strict: Bool) -> CGPoint? {
        let r = videoRect
        guard r.width > 0, r.height > 0, !strict || r.contains(p) else { return nil }
        return CGPoint(x: min(max((p.x - r.minX) / r.width, 0), 1), y: min(max(1 - (p.y - r.minY) / r.height, 0), 1))
    }
    private func send(_ phase: Int, _ f: CGPoint) { touch(phase, Double(f.x), Double(f.y)) }

    override func mouseDown(with e: NSEvent) {
        window?.makeFirstResponder(self)
        endScroll()
        guard let f = fraction(convert(e.locationInWindow, from: nil), strict: true) else { return }
        pressed = true
        send(0, f)
    }
    override func mouseDragged(with e: NSEvent) {
        guard pressed, let f = fraction(convert(e.locationInWindow, from: nil), strict: false) else { return }
        send(1, f)
    }
    override func mouseUp(with e: NSEvent) {
        guard pressed else { return }
        pressed = false
        send(2, fraction(convert(e.locationInWindow, from: nil), strict: false) ?? .zero)
    }
    override func rightMouseDown(with e: NSEvent) { tap(PhoneKey.back) }
    override func otherMouseDown(with e: NSEvent) { tap(PhoneKey.home) }
    func tap(_ keysym: UInt32) {
        key(keysym, true)
        key(keysym, false)
    }

    override func scrollWheel(with e: NSEvent) {
        // Инерцию добавит само устройство: палец отпущен с той скоростью, с которой его вели.
        guard e.momentumPhase.isEmpty else { return }
        let r = videoRect, trackpad = !e.phase.isEmpty
        if e.phase.contains(.ended) || e.phase.contains(.cancelled) { return endScroll(fling: e.phase.contains(.ended), at: e.timestamp) }
        guard !pressed, r.width > 0 else { return }
        if e.phase.contains(.began) { endScroll() }
        // Палец ведут дальше края картинки — жест продолжается; начать его можно только на ней.
        guard let p = fraction(convert(e.locationInWindow, from: nil), strict: !scroll.active) else { return }
        // Колесо мыши шлёт строки (медленное — сотые доли), тачпад — точки.
        // Один щелчок колеса — всегда заметный сдвиг, какого бы размера ни было окно.
        let line = max(24, 0.04 * min(r.width, r.height))
        func points(_ d: CGFloat) -> CGFloat {
            e.hasPreciseScrollingDeltas || d == 0 ? d : (d < 0 ? -1 : 1) * max(abs(d), 1) * line
        }
        let moves = scroll.move(points(e.scrollingDeltaX), points(e.scrollingDeltaY), from: p, in: r.size, at: e.timestamp, trackpad: trackpad)
        for (phase, at) in moves { send(phase, at) }
        // Колесо не скажет, что остановилось; у тачпада это запас на случай потерянного конца жеста.
        scrollEnd?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.endScroll() }
        scrollEnd = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (trackpad ? 5 : 0.12), execute: work)
    }
    private func endScroll(fling: Bool = false, at time: TimeInterval = 0) {
        scrollEnd?.cancel()
        for (phase, at) in scroll.end(fling: fling, at: time) { send(phase, at) }
    }

    override func keyDown(with e: NSEvent) {
        if let k = phoneKeys[e.keyCode] { return tap(k) }
        guard !e.modifierFlags.contains(.command), !e.modifierFlags.contains(.control) else { return }
        for u in (e.characters ?? "").unicodeScalars where u.value >= 0x20 && !(0xf700...0xf8ff).contains(u.value) {
            tap(u.value < 0x7f ? u.value : 0x0100_0000 + u.value)
        }
    }
    /// ⌘A, ⌘C, ⌘X, ⌘V — на устройстве, раньше меню «Правка» Mac; ⌘S — снимок его экрана.
    override func performKeyEquivalent(with e: NSEvent) -> Bool {
        guard window?.firstResponder === self, e.type == .keyDown,
              e.modifierFlags.intersection([.command, .option, .control, .shift]) == .command,
              let c = KeyLayout.shared.latin(CGKeyCode(e.keyCode), command: true), "acxvs".contains(c) else { return super.performKeyEquivalent(with: e) }
        if c == "v" { paste() } else if c == "s" { if !e.isARepeat { snapshot() } } else { shortcut(c) }
        return true
    }
    func shortcut(_ c: Character) {
        key(PhoneKey.ctrl, true)
        tap(c.unicodeScalars.first!.value)
        key(PhoneKey.ctrl, false)
    }
}

/// Звук устройства → выход Mac. PCM s16le 48 кГц стерео пакетами по 10 мс из потока чтения службы.
/// Небольшой запас сглаживает неровности Wi‑Fi; если он вырос, лишнее выбрасывается: звук не должен отставать от картинки.
final class PhoneSound {
    /// В кадрах (48 кГц): с какого запаса начинать играть и больше какого не копить.
    static let start = 48 * 60, limit = 48 * 200
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48000, channels: 2, interleaved: false)!
    private var engine: AVAudioEngine?
    private var observer: NSObjectProtocol?
    /// Выход Mac пропал, и завести звук заново не вышло (главный поток).
    var failed: (Error) -> Void = { _ in }
    private let lock = NSLock()
    /// Кольцо стереокадров: читаем с head, лежит count.
    private var ring = [Int16](repeating: 0, count: PhoneSound.capacity * 2)
    private var head = 0, count = 0
    private var playing = false
    private static let capacity = 48 * 400

    /// Главный поток. Ошибка — у Mac нет выхода звука.
    func start() throws {
        stop()
        let e = AVAudioEngine()
        let source = AVAudioSourceNode(format: format) { [weak self] silence, _, frames, list in
            let out = UnsafeMutableAudioBufferListPointer(list)
            guard let self = self, out.count == 2, let l = out[0].mData?.assumingMemoryBound(to: Float.self),
                  let r = out[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }
            silence.pointee = ObjCBool(!self.read(Int(frames), l, r))
            return noErr
        }
        e.attach(source)
        e.connect(source, to: e.mainMixerNode, format: format)
        // Наушники подключили или выход сменили: движок останавливается, заводим его на новом выходе.
        // Сам движок трогаем уже после уведомления: внутри него останавливать и освобождать нельзя (взаимная блокировка).
        observer = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: e, queue: nil) { [weak self, weak e] _ in
            DispatchQueue.main.async {
                guard let self = self, let e = e, self.engine === e else { return }
                self.restart()
            }
        }
        engine = e
        do { try e.start() } catch {
            stop()
            throw error
        }
    }

    /// Новый выход бывает готов не сразу: вторая попытка через секунду.
    private func restart() {
        do { try start() } catch {
            let work = DispatchWorkItem { [weak self] in
                guard let self = self else { return }
                do { try self.start() } catch { self.failed(error) }
            }
            retry = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1, execute: work)
        }
    }
    private var retry: DispatchWorkItem?

    func stop() {
        retry?.cancel()
        retry = nil
        if let o = observer { NotificationCenter.default.removeObserver(o) }
        observer = nil
        engine?.stop()
        engine = nil
        lock.lock()
        (head, count, playing) = (0, 0, false)
        lock.unlock()
    }

    func push(_ data: Data) {
        let frames = min(data.count / 4, PhoneSound.capacity)
        guard frames > 0 else { return }
        lock.lock()
        defer { lock.unlock() }
        if count + frames > PhoneSound.limit {
            // Отстали: оставить обычный запас вместе с новым пакетом.
            let drop = max(count + frames - max(PhoneSound.start, frames), 0)
            head = (head + min(drop, count)) % PhoneSound.capacity
            count -= min(drop, count)
        }
        data.withUnsafeBytes { raw in
            for i in 0..<frames {
                let at = (head + count + i) % PhoneSound.capacity * 2
                ring[at] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: Int16.self))
                ring[at + 1] = Int16(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4 + 2, as: Int16.self))
            }
        }
        count += frames
    }

    /// Поток звука. false — тишина (запаса нет или он ещё набирается).
    func read(_ frames: Int, _ l: UnsafeMutablePointer<Float>, _ r: UnsafeMutablePointer<Float>) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if !playing && count >= max(PhoneSound.start, min(frames, PhoneSound.limit)) { playing = true }
        let n = playing ? min(frames, count) : 0
        for i in 0..<n {
            let at = (head + i) % PhoneSound.capacity * 2
            l[i] = Float(ring[at]) / 32768
            r[i] = Float(ring[at + 1]) / 32768
        }
        for i in n..<frames { l[i] = 0; r[i] = 0 }
        head = (head + n) % PhoneSound.capacity
        count -= n
        // Кончилось: набрать запас заново, а не щёлкать на каждом пакете.
        if n < frames { playing = false }
        return n > 0
    }
}

/// Качество картинки, которое выбрал человек.
enum PhoneQuality: String, CaseIterable {
    case auto, sharp, light
    var title: String {
        switch self {
        case .auto: return "Авто — под размер окна"
        case .sharp: return "Чётко — разрешение устройства"
        case .light: return "Экономно — для слабого Wi‑Fi"
        }
    }
    /// Что просить у устройства. side — длинная сторона картинки на экране Mac, в точках экрана.
    func picture(_ side: CGFloat) -> PhonePicture {
        switch self {
        case .sharp: return PhonePicture(side: PhonePicture.full, fps: 60, kbps: 24000)
        case .light: return PhonePicture(side: 1280, fps: 30, kbps: 3000)
        case .auto:
            // Ступени, чтобы кодировщик не перезапускался от каждого сдвига края; чуть меньше окна — не заметно.
            let step = [1280, 1600, 1920, 2400].first { CGFloat($0) >= side * 0.95 } ?? PhonePicture.full
            let known: [Int: Int] = [1280: 6000, 1600: 9000, 1920: 12000, 2400: 18000]
            return PhonePicture(side: step, fps: 60, kbps: known[step] ?? 24000)
        }
    }
}
/// Просьба к устройству: наибольшая длинная сторона (для любой ориентации), кадры в секунду, битрейт.
struct PhonePicture: Equatable {
    /// Больше любого экрана: устройство отдаёт своё разрешение.
    static let full = 7680
    let side: Int, fps: Int, kbps: Int
    var fields: [String: Any] { ["width": side, "height": side, "fps": fps, "kbps": kbps] }
}
/// Поворот экрана устройства на время показа (коды mostik/16).
enum PhoneTurn: Int, CaseIterable {
    case auto = 0, portrait, landscape
    var title: String { ["Как решит устройство", "Вертикально", "Горизонтально"][rawValue] }
}

/// Окно одного устройства.
final class PhoneWindow: NSObject, NSWindowDelegate {
    let session: Int
    let name: String
    /// Папка устройства на этом Mac («имя · код»).
    let folder: String
    let video = PhoneVideo()
    let window: NSWindow
    let view: PhoneView
    private let hint = NSTextField(wrappingLabelWithString: "")
    private let closed: () -> Void
    /// Кнопка звука нажата.
    var soundPressed: () -> Void = {}
    private var soundButton: NSButton!
    var recordPressed: () -> Void = {}
    private var shotButton: NSButton!
    private var recordButton: NSButton!
    /// Качество и поворот выбраны; размер картинки на экране Mac изменился.
    var qualityChosen: (PhoneQuality) -> Void = { _ in }
    var turnChosen: (PhoneTurn) -> Void = { _ in }
    var viewChanged: () -> Void = {}
    /// Устройство умеет менять качество на ходу и поворачиваться.
    var flexible = false { didSet { showTurn() } }
    var turn = PhoneTurn.auto
    var quality = PhoneQuality.auto
    /// Код, набранный на Mac (пусто — разбудить устройство и показать ввод).
    let lockPanel = PhoneLockPanel()
    private let blackNote = PhoneNote("Это приложение запретило показывать себя на других экранах, и вместо картинки Android отдаёт чёрное. "
        + "Так защищены банки, пароли и часть видео. Посмотрите на само устройство; мышь и клавиатура работают.")
    private var turnButton: NSButton!
    private var viewButton: NSButton!
    private var clock: Timer?
    private static let bar: CGFloat = 34

    init(session: Int, name: String, folder: String, closed: @escaping () -> Void) {
        self.session = session
        self.name = name
        self.folder = folder
        self.closed = closed
        view = PhoneView(video)
        window = NSWindow(contentRect: CGRect(x: 0, y: 0, width: 360, height: 640 + PhoneWindow.bar),
                          styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        super.init()
        window.title = name + " · Мостик"
        window.isReleasedWhenClosed = false
        window.delegate = self
        window.contentMinSize = CGSize(width: 220, height: 220)
        window.collectionBehavior = .fullScreenPrimary

        hint.stringValue = "Подтвердите показ экрана на «\(name)».\n\nВопрос появится сам; если его нет — нажмите уведомление «Мостика» на устройстве."
        hint.alignment = .center
        hint.textColor = .white
        let buttons = [("chevron.backward", "Назад (Esc или правая кнопка)", #selector(back)), ("circle", "Домой", #selector(goHome)),
                       ("square.on.square", "Недавние", #selector(recents))].map { icon, help, action -> NSButton in
            let b = NSButton(image: NSImage(systemSymbolName: icon, accessibilityDescription: help)!, target: self, action: action)
            b.isBordered = false
            b.toolTip = help
            b.refusesFirstResponder = true
            return b
        }
        soundButton = NSButton(image: NSImage(), target: self, action: #selector(toggleSound))
        soundButton.isBordered = false
        soundButton.refusesFirstResponder = true
        shotButton = NSButton(image: NSImage(systemSymbolName: "camera", accessibilityDescription: "Снимок экрана")!, target: self, action: #selector(shot))
        recordButton = NSButton(image: NSImage(), target: self, action: #selector(record))
        for b in [shotButton!, recordButton!] {
            b.isBordered = false
            b.refusesFirstResponder = true
            // Пока устройство не прислало кадров, снимать нечего.
            b.isEnabled = false
        }
        shotButton.toolTip = "Снимок экрана устройства (⌘S) — в «Фото»"
        turnButton = NSButton(image: NSImage(systemSymbolName: "rotate.right", accessibilityDescription: "Повернуть экран устройства")!, target: self, action: #selector(turnOver))
        viewButton = NSButton(image: NSImage(systemSymbolName: "slider.horizontal.3", accessibilityDescription: "Картинка и поворот")!, target: self, action: #selector(options))
        for b in [turnButton!, viewButton!] {
            b.isBordered = false
            b.refusesFirstResponder = true
        }
        viewButton.toolTip = "Качество картинки и поворот"
        let bar = NSStackView(views: buttons + [turnButton, viewButton, shotButton, recordButton, soundButton])
        bar.distribution = .fillEqually
        let root = NSView()
        for v in [view, hint, blackNote, lockPanel, bar] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(v)
        }
        NSLayoutConstraint.activate([
            view.topAnchor.constraint(equalTo: root.topAnchor), view.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            view.trailingAnchor.constraint(equalTo: root.trailingAnchor), view.bottomAnchor.constraint(equalTo: bar.topAnchor),
            bar.leadingAnchor.constraint(equalTo: root.leadingAnchor), bar.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            bar.bottomAnchor.constraint(equalTo: root.bottomAnchor), bar.heightAnchor.constraint(equalToConstant: PhoneWindow.bar),
            hint.centerXAnchor.constraint(equalTo: view.centerXAnchor), hint.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            hint.widthAnchor.constraint(equalTo: view.widthAnchor, constant: -40),
            lockPanel.topAnchor.constraint(equalTo: view.topAnchor), lockPanel.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            lockPanel.leadingAnchor.constraint(equalTo: view.leadingAnchor), lockPanel.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            blackNote.centerXAnchor.constraint(equalTo: view.centerXAnchor), blackNote.centerYAnchor.constraint(equalTo: view.centerYAnchor),
            blackNote.widthAnchor.constraint(lessThanOrEqualTo: view.widthAnchor, constant: -32), blackNote.widthAnchor.constraint(lessThanOrEqualToConstant: 340),
        ])
        window.contentView = root
        window.center()
        video.resized = { [weak self] in self?.fit($0) }
        lockPanel.isHidden = true
        blackNote.isHidden = true
        video.hidden = { [weak self] in
            self?.black = $0
            self?.showBlack()
        }
        showRecording(false)
        showTurn()
    }

    /// Картинка чёрная; экран устройства заблокирован (тогда чернота — не вина приложения).
    private var black = false
    private func showBlack() { blackNote.isHidden = !black || !lockPanel.isHidden }

    /// Устройство заблокировали, погасили или открыли.
    func show(_ lock: PhoneLock) {
        let was = !lockPanel.isHidden
        lockPanel.show(lock, name: name)
        if was && lockPanel.isHidden {
            black = false
            video.unlocked()
            window.makeFirstResponder(view)
        }
        showBlack()
    }

    /// Длинная сторона картинки в точках экрана Mac. До первого кадра — какой она будет, когда окно подстроится.
    var pictureSide: CGFloat {
        let scale = window.screen?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2
        let r = view.videoRect
        guard r.width > 0 else { return (area.height * 0.9 - PhoneWindow.bar - 30) * scale }
        return max(r.width, r.height) * scale
    }
    private var area: CGRect { (window.screen ?? NSScreen.main)?.visibleFrame ?? CGRect(x: 0, y: 0, width: 1200, height: 800) }

    /// Первый кадр или поворот: окно — по пропорциям кадра, не больше экрана. Другое качество окна не трогает.
    private func fit(_ size: CGSize) {
        hint.isHidden = true
        shotButton.isEnabled = true
        recordButton.isEnabled = true
        guard size.width > 0, size.height > 0 else { return }
        let old = view.videoSize
        view.videoSize = size
        showTurn()
        // Кодировщик округляет стороны, поэтому у той же картинки пропорции чуть гуляют. На такой кадр не отвечаем:
        // он сам — ответ на просьбу о качестве, и на границе двух ступеней просьбы шли бы без конца.
        guard old == .zero || abs(old.width / old.height * size.height / size.width - 1) >= 0.06 else { return }
        reshape()
        viewChanged()
    }
    /// Экран повернули, пока окно во весь экран: размер — когда из этого режима выйдут.
    private var reshapeLater = false
    private func reshape() {
        reshapeLater = window.styleMask.contains(.fullScreen)
        guard !reshapeLater else { return }
        let size = view.videoSize
        let area = self.area
        let k = min(area.width * 0.85 / size.width, (area.height * 0.9 - PhoneWindow.bar - 30) / size.height)
        let content = CGSize(width: max(size.width * k, 220), height: size.height * k + PhoneWindow.bar)
        var frame = window.frameRect(forContentRect: CGRect(origin: .zero, size: content))
        let was = window.frame
        frame.origin = CGPoint(x: min(max(was.midX - frame.width / 2, area.minX), max(area.maxX - frame.width, area.minX)),
                               y: min(max(was.midY - frame.height / 2, area.minY), max(area.maxY - frame.height, area.minY)))
        window.setFrame(frame, display: true, animate: false)
    }

    /// Как выглядит кнопка звука. off — почему включить нельзя.
    func showSound(on: Bool, off reason: String?) {
        let help = reason ?? (on ? "Звук устройства играет на Mac. Нажмите, чтобы выключить"
            : "Включить звук устройства на Mac. На самом устройстве он тоже останется — убавьте там громкость")
        soundButton.image = NSImage(systemSymbolName: on ? "speaker.wave.2.fill" : "speaker.slash", accessibilityDescription: help)
        soundButton.toolTip = help
        soundButton.isEnabled = reason == nil
    }
    /// Идёт ли запись: красная кнопка и время в заголовке.
    func showRecording(_ on: Bool) {
        clock?.invalidate()
        clock = nil
        let help = on ? "Остановить запись" : "Записать экран устройства в видео — в «Фото»"
        recordButton.image = NSImage(systemSymbolName: on ? "stop.circle.fill" : "record.circle", accessibilityDescription: help)
        recordButton.contentTintColor = on ? .systemRed : nil
        recordButton.toolTip = help
        window.title = name + " · Мостик"
        guard on else { return }
        let since = Date()
        let tick = { [weak self] in
            guard let self = self else { return }
            let s = Int(Date().timeIntervalSince(since))
            self.window.title = String(format: "● %d:%02d · ", s / 60, s % 60) + self.name
        }
        tick()
        clock = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in tick() }
    }
    /// Кнопка поворота: что она сделает или почему нельзя.
    private func showTurn() {
        turnButton.isEnabled = flexible && view.videoSize != .zero
        turnButton.toolTip = !flexible ? "Для поворота нужна новая версия «Мостика» на устройстве"
            : "Повернуть экран устройства " + (across ? "вертикально" : "горизонтально")
    }
    private var across: Bool { view.videoSize.width > view.videoSize.height }
    @objc private func turnOver() { turnChosen(across ? .portrait : .landscape) }

    @objc private func options() {
        let menu = optionsMenu()
        menu.popUp(positioning: nil, at: CGPoint(x: 0, y: viewButton.bounds.maxY + 4), in: viewButton)
    }
    func optionsMenu() -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        func head(_ s: String) {
            let i = NSMenuItem(title: s, action: nil, keyEquivalent: "")
            i.isEnabled = false
            menu.addItem(i)
        }
        head(flexible ? "Качество картинки" : "Качество — со следующего открытия окна")
        for q in PhoneQuality.allCases {
            let i = NSMenuItem(title: q.title, action: #selector(pickQuality), keyEquivalent: "")
            i.target = self
            i.representedObject = q.rawValue
            i.state = q == quality ? .on : .off
            menu.addItem(i)
        }
        menu.addItem(.separator())
        head(flexible ? "Экран устройства" : "Поворот — с новой версией «Мостика» на устройстве")
        for t in PhoneTurn.allCases {
            let i = NSMenuItem(title: t.title, action: #selector(pickTurn), keyEquivalent: "")
            i.target = self
            i.tag = t.rawValue
            i.state = t == turn ? .on : .off
            i.isEnabled = flexible && view.videoSize != .zero
            menu.addItem(i)
        }
        return menu
    }
    @objc private func pickQuality(_ i: NSMenuItem) {
        if let q = (i.representedObject as? String).flatMap(PhoneQuality.init(rawValue:)) { qualityChosen(q) }
    }
    @objc private func pickTurn(_ i: NSMenuItem) {
        if let t = PhoneTurn(rawValue: i.tag) { turnChosen(t) }
    }
    func windowDidResize(_ notification: Notification) { viewChanged() }
    func windowDidDeminiaturize(_ notification: Notification) { viewChanged() }
    func windowDidExitFullScreen(_ notification: Notification) { if reshapeLater { reshape() } }
    func windowDidChangeBackingProperties(_ notification: Notification) { viewChanged() }

    @objc private func shot() { view.snapshot() }
    @objc private func record() { recordPressed() }
    @objc private func toggleSound() { soundPressed() }
    @objc private func back() { view.tap(PhoneKey.back) }
    @objc private func goHome() { view.tap(PhoneKey.home) }
    @objc private func recents() { view.tap(PhoneKey.recents) }
    func windowWillClose(_ notification: Notification) { closed() }
}

/// Окна экранов устройств. Главный поток, кроме frame.
final class PhoneScreens {
    private var windows: [String: PhoneWindow] = [:]
    /// Для потока чтения службы: чей кадр в какое окно.
    private let lock = NSLock()
    private var videos: [String: (Int, PhoneVideo)] = [:]
    /// Звук открытых экранов: играет, пока устройство в этом словаре (тоже под замком).
    private var sounds: [String: (Int, PhoneSound)] = [:]
    /// Устройства, чей «Мостик» умеет звук экрана; куда сейчас идёт звук самого Mac.
    private var capable: Set<String> = []
    private var macSoundOn: String?
    /// Устройства, чей звук молчит только из-за звука Mac на них: вернуть вместе с ним.
    private var paused: Set<String> = []
    /// Включать звук вместе с экраном — последний выбор человека.
    private var wanted: Bool {
        get { UserDefaults.standard.bool(forKey: "phoneSound") }
        set { UserDefaults.standard.set(newValue, forKey: "phoneSound") }
    }
    private var opened: Set<String> = []
    /// Качество — последний выбор человека, общий для всех устройств.
    private var quality: PhoneQuality {
        get { UserDefaults.standard.string(forKey: "phoneQuality").flatMap(PhoneQuality.init(rawValue:)) ?? .auto }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "phoneQuality") }
    }
    /// Что сейчас попросили у устройства и отложенная проверка, подходит ли это окну.
    private var pictures: [String: PhonePicture] = [:]
    private var refits: [String: DispatchWorkItem] = [:]
    private var sessions = 0
    private let send: (String, String, [String: Any]) -> Void
    private let paste: (String) -> Void
    private let changed: ([String: ScreenState]) -> Void
    private let notify: (String, String) -> Void
    private let files: (String, [String]) -> Void
    private let saved: (String, String) -> Void
    /// Идущие записи (под замком: звук приходит из потока чтения).
    private var recorders: [String: (Int, PhoneRecorder)] = [:]

    /// send — команда службе: имя, устройство, поля; files — отправить файлы; saved — снимок или запись готовы: имя устройства, путь.
    init(send: @escaping (String, String, [String: Any]) -> Void, paste: @escaping (String) -> Void,
         changed: @escaping ([String: ScreenState]) -> Void, notify: @escaping (String, String) -> Void,
         files: @escaping (String, [String]) -> Void, saved: @escaping (String, String) -> Void) {
        self.files = files
        self.saved = saved
        self.send = send
        self.paste = paste
        self.changed = changed
        self.notify = notify
    }

    func has(_ id: String) -> Bool { windows[id] != nil }

    func open(_ d: Device) {
        if let w = windows[d.id] {
            NSApp.activate(ignoringOtherApps: true)
            w.window.makeKeyAndOrderFront(nil)
            return
        }
        sessions += 1
        let id = d.id
        let w = PhoneWindow(session: sessions, name: d.name, folder: (d.folder as NSString).lastPathComponent) { [weak self] in self?.closed(id) }
        w.view.touch = { [weak self] phase, x, y in self?.send("screen-touch", id, ["phase": phase, "x": x, "y": y]) }
        w.view.key = { [weak self] sym, down in self?.send("screen-key", id, ["keysym": Int(sym), "down": down]) }
        w.view.paste = { [weak self, weak w] in
            self?.paste(id)
            // Буфер устройства обновляется не мгновенно.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { w?.view.shortcut("v") }
        }
        windows[id] = w
        lock.lock()
        videos[id] = (w.session, w.video)
        lock.unlock()
        w.lockPanel.unlock = { [weak self] in self?.send("screen-unlock", id, ["secret": $0]) }
        w.view.files = { [weak self] in self?.files(id, $0) }
        w.view.snapshot = { [weak self] in self?.snapshot(id) }
        w.recordPressed = { [weak self] in self?.toggleRecording(id) }
        w.soundPressed = { [weak self] in self?.toggleSound(id) }
        if d.screenSound { capable.insert(id) } else { capable.remove(id) }
        w.flexible = d.screenView
        w.quality = quality
        w.qualityChosen = { [weak self] in self?.choose($0, in: id) }
        w.turnChosen = { [weak self] in self?.turn(id, $0) }
        w.viewChanged = { [weak self] in self?.refitLater(id) }
        publish()
        // Старый «Мостик» на устройстве не сменит качество вслед за окном: ему сразу хорошее среднее.
        let picture = quality.picture(d.screenView ? w.pictureSide : 1920)
        pictures[id] = picture
        send("screen-start", id, picture.fields.merging(["session": w.session]) { $1 })
        if wanted && macSoundOn == id { paused.insert(id) } else if wanted { startSound(id) }
        refreshSound(id)
        NSApp.activate(ignoringOtherApps: true)
        w.window.makeKeyAndOrderFront(nil)
        w.window.makeFirstResponder(w.view)
    }

    func close(_ id: String) { windows[id]?.window.close() }
    func closeAll() { for w in Array(windows.values) { w.window.close() } }

    /// Окно закрыто здесь: устройство перестаёт снимать экран.
    private func closed(_ id: String) {
        guard forget(id) else { return }
        send("screen-stop", id, [:])
    }

    // MARK: качество и поворот

    /// Выбор общий, но запись в чужом окне он не рвёт: там качество сменится после неё.
    private func choose(_ q: PhoneQuality, in chosen: String) {
        quality = q
        for (id, w) in windows {
            w.quality = q
            refit(id, auto: id != chosen)
        }
    }

    /// Окно тянут за край: ждём, пока размер устоится.
    private func refitLater(_ id: String) {
        refits[id]?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refit(id, auto: true) }
        refits[id] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }
    /// auto — изменилось окно, а не выбор человека.
    private func refit(_ id: String, auto: Bool = false) {
        guard let w = windows[id], w.flexible else { return }
        if auto {
            // Новый размер кадра начал бы новый файл записи: само качество во время неё не меняется.
            lock.lock()
            let recording = recorders[id] != nil
            lock.unlock()
            guard !recording, opened.contains(id), !w.window.isMiniaturized else { return }
        }
        let picture = quality.picture(w.pictureSide)
        guard pictures[id] != picture else { return }
        pictures[id] = picture
        send("screen-quality", id, picture.fields)
    }

    private func turn(_ id: String, _ to: PhoneTurn) {
        guard let w = windows[id], w.flexible else { return }
        w.turn = to
        send("screen-turn", id, ["turn": to.rawValue])
    }
    /// Устройство не повернулось и вернулось к своей ориентации. Ответ на прежнюю просьбу ничего не значит.
    func turnFailed(_ id: String, _ turn: Int, _ reason: String) {
        guard let w = windows[id], w.turn.rawValue == turn else { return }
        w.turn = .auto
        notify("Экран «\(w.name)» не повёрнут", reason)
    }

    /// Экран устройства погас, заблокирован или открыт.
    func locked(_ id: String, _ lock: PhoneLock) { windows[id]?.show(lock) }

    // MARK: снимок и запись

    private func snapshot(_ id: String) {
        guard let w = windows[id], opened.contains(id) else { return }
        let name = w.name, folder = w.folder
        w.video.picture { image in
            let result = Result { () throws -> URL in
                guard let i = image else { throw RecordError("Картинка ещё не пришла с устройства") }
                let url = try screenShotURL(folder, "png")
                try savePNG(i, url)
                return url
            }
            DispatchQueue.main.async {
                switch result {
                case .success(let url): self.saved(name, url.path)
                case .failure(let e): self.notify("Снимок «\(name)» не сохранён", e.localizedDescription)
                }
            }
        }
    }

    private func toggleRecording(_ id: String) {
        guard !stopRecording(id), let w = windows[id], opened.contains(id) else { return }
        let name = w.name, folder = w.folder
        weak var own: PhoneRecorder?
        let r = PhoneRecorder(sound: capable.contains(id), url: { try screenShotURL(folder, "mp4", now: $0) }, saved: { [weak self] url in
            DispatchQueue.main.async { self?.saved(name, url.path) }
        }, failed: { [weak self] error in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.lock.lock()
                let mine = self.recorders[id].map { $0.1 === own } ?? false
                self.lock.unlock()
                if mine { self.stopRecording(id) }
                self.notify("Запись «\(name)» не удалась", error.localizedDescription)
            }
        })
        own = r
        lock.lock()
        recorders[id] = (w.session, r)
        lock.unlock()
        w.video.record(r)
        w.showRecording(true)
    }

    @discardableResult
    private func stopRecording(_ id: String) -> Bool {
        lock.lock()
        let old = recorders.removeValue(forKey: id)
        lock.unlock()
        guard let (_, r) = old else { return false }
        windows[id]?.video.record(nil)
        windows[id]?.showRecording(false)
        r.finish()
        refitLater(id)
        return true
    }

    // MARK: звук

    private func toggleSound(_ id: String) {
        lock.lock()
        let on = sounds[id] != nil
        lock.unlock()
        wanted = !on
        if on { stopSound(id) } else { startSound(id) }
        refreshSound(id)
    }

    /// Звук Mac и так играет на этом устройстве — снимать его обратно незачем.
    private func startSound(_ id: String) {
        guard let w = windows[id], capable.contains(id), macSoundOn != id else { return }
        let player = PhoneSound()
        player.failed = { [weak self, weak player] error in
            guard let self = self, let player = player else { return }
            self.lock.lock()
            let mine = self.sounds[id]?.1 === player
            self.lock.unlock()
            guard mine else { return }
            self.stopSound(id)
            self.refreshSound(id)
            self.notify("Звук устройства выключен", error.localizedDescription)
        }
        do { try player.start() } catch {
            notify("Звук устройства не включён", error.localizedDescription)
            return
        }
        lock.lock()
        let old = sounds.updateValue((w.session, player), forKey: id)
        lock.unlock()
        old?.1.stop()
        send("screen-sound", id, ["on": true, "session": w.session])
    }

    /// tell — сообщить устройству (закрытый экран оно и так перестаёт озвучивать).
    @discardableResult
    private func stopSound(_ id: String, tell: Bool = true) -> Bool {
        lock.lock()
        let old = sounds.removeValue(forKey: id)
        lock.unlock()
        guard let player = old?.1 else { return false }
        player.stop()
        if tell { send("screen-sound", id, ["on": false]) }
        return true
    }

    private func refreshSound(_ id: String) {
        lock.lock()
        let on = sounds[id] != nil
        lock.unlock()
        windows[id]?.showSound(on: on, off: !capable.contains(id) ? "Для звука нужна новая версия «Мостика» на устройстве"
            : macSoundOn == id ? "Звук Mac сейчас играет на этом устройстве" : nil)
    }

    /// Звук Mac ушёл на устройство (или вернулся, nil).
    func macSound(on id: String?) {
        let old = macSoundOn
        guard old != id else { return }
        macSoundOn = id
        if let id = id, stopSound(id) { paused.insert(id) }
        if let old = old, paused.remove(old) != nil { startSound(old) }
        for w in windows.keys { refreshSound(w) }
    }

    /// Устройство не может отдать звук: экран остаётся.
    func soundEnded(_ id: String, _ session: Int, _ reason: String) {
        guard let w = windows[id], w.session == session else { return }
        stopSound(id, tell: false)
        paused.remove(id)
        wanted = false
        refreshSound(id)
        notify("Звук «\(w.name)» не включён", reason)
    }

    /// Пакет звука (из потока чтения службы).
    func sound(_ id: String, _ session: Int, _ data: Data) {
        lock.lock()
        let s = sounds[id]
        let r = recorders[id]
        lock.unlock()
        if let (own, recorder) = r, own == session { recorder.sound(data) }
        if let (own, player) = s, own == session { player.push(data) }
    }

    private func forget(_ id: String) -> Bool {
        stopRecording(id)
        stopSound(id, tell: false)
        paused.remove(id)
        lock.lock()
        videos[id] = nil
        lock.unlock()
        opened.remove(id)
        pictures[id] = nil
        refits.removeValue(forKey: id)?.cancel()
        let had = windows.removeValue(forKey: id) != nil
        if had { publish() }
        return had
    }

    /// Показ закончился на устройстве (остановили, отказались, связь пропала).
    func ended(_ id: String, _ session: Int, _ reason: String) {
        guard let w = windows[id], w.session == session, forget(id) else { return }
        // Конец мог относиться к прежнему показу: пусть устройство точно перестанет снимать экран.
        send("screen-stop", id, [:])
        w.window.close()
        notify("Экран «\(w.name)»", reason)
    }

    /// Кадр (из потока чтения службы).
    func frame(_ id: String, _ session: Int, _ data: Data) {
        lock.lock()
        let v = videos[id]
        lock.unlock()
        guard let (s, video) = v, s == session else { return }
        video.push(data)
        DispatchQueue.main.async {
            guard self.windows[id]?.session == session, self.opened.insert(id).inserted else { return }
            self.publish()
        }
    }

    private func publish() {
        changed(windows.keys.reduce(into: [:]) { $0[$1] = opened.contains($1) ? .open : .connecting })
    }
}
