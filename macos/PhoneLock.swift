import AppKit

// Разблокировка устройства, экран которого открыт в окне Mac (mostik/17). Код набирают здесь, вводит его служба
// «Мостик · управление» на самом устройстве, а проверяет Android. На Mac код не хранится. Нужно разрешение на устройстве.

/// Что сказало устройство: погашено, заблокировано или открыто, чем открывается и почему не вышло.
struct PhoneLock: Equatable {
    enum State: Int { case open, locked, asleep }
    enum Kind: Int { case unknown, pin, password, pattern }
    let state: State, kind: Kind, reason: String

    init(state: Int, kind: Int, reason: String) {
        self.state = State(rawValue: state) ?? .open
        self.kind = Kind(rawValue: kind) ?? .unknown
        self.reason = reason
    }
}

/// Плашка с текстом поверх картинки; нажатия проходят сквозь неё.
final class PhoneNote: NSView {
    init(_ text: String) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.16, alpha: 0.92).cgColor
        layer?.cornerRadius = 10
        let t = NSTextField(wrappingLabelWithString: text)
        t.textColor = .white
        t.alignment = .center
        t.isSelectable = false
        t.translatesAutoresizingMaskIntoConstraints = false
        addSubview(t)
        NSLayoutConstraint.activate([
            t.topAnchor.constraint(equalTo: topAnchor, constant: 12), t.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -12),
            t.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 14), t.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -14),
        ])
    }
    required init?(coder: NSCoder) { nil }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Поле 3×3 для узора: ведите мышью через точки.
final class PatternPad: NSView {
    var done: (String) -> Void = { _ in }
    private(set) var points: [Int] = []
    private var mouse: CGPoint?
    var isEnabled = true

    override var isFlipped: Bool { true }
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityLabel() -> String? { "Узор разблокировки" }

    func center(_ i: Int) -> CGPoint {
        let cell = min(bounds.width, bounds.height) / 3
        return CGPoint(x: (CGFloat(i % 3) + 0.5) * cell, y: (CGFloat(i / 3) + 0.5) * cell)
    }
    func clear() {
        points = []
        mouse = nil
        needsDisplay = true
    }
    /// Точка под мышью; пропущенную посередине Android добавляет сам — так же и здесь.
    private func reach(_ p: CGPoint) {
        mouse = p
        needsDisplay = true
        let r = min(bounds.width, bounds.height) / 9
        guard let i = (0..<9).first(where: { hypot(center($0).x - p.x, center($0).y - p.y) < r }), !points.contains(i) else { return }
        if let last = points.last, (last % 3 + i % 3) % 2 == 0, (last / 3 + i / 3) % 2 == 0 {
            let middle = (last + i) / 2
            if !points.contains(middle) { points.append(middle) }
        }
        points.append(i)
    }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with e: NSEvent) {
        guard isEnabled else { return }
        clear()
        reach(convert(e.locationInWindow, from: nil))
    }
    override func mouseDragged(with e: NSEvent) { if isEnabled { reach(convert(e.locationInWindow, from: nil)) } }
    override func mouseUp(with e: NSEvent) {
        guard isEnabled else { return }
        mouse = nil
        needsDisplay = true
        if points.count > 1 { done(points.map { String($0 + 1) }.joined()) } else { clear() }
    }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.controlAccentColor.setStroke()
        let line = NSBezierPath()
        line.lineWidth = 4
        line.lineJoinStyle = .round
        for (n, i) in points.enumerated() { n == 0 ? line.move(to: center(i)) : line.line(to: center(i)) }
        if let m = mouse, !points.isEmpty { line.line(to: m) }
        if !points.isEmpty { line.stroke() }
        for i in 0..<9 {
            let c = center(i), r: CGFloat = points.contains(i) ? 9 : 6
            (points.contains(i) ? NSColor.controlAccentColor : NSColor.white).setFill()
            NSBezierPath(ovalIn: CGRect(x: c.x - r, y: c.y - r, width: r * 2, height: r * 2)).fill()
        }
    }
}

/// Поверх картинки, пока устройство заблокировано. Главный поток.
final class PhoneLockPanel: NSView {
    /// Пусто — разбудить и показать ввод кода; иначе код.
    var unlock: (String) -> Void = { _ in }
    private let icon = NSImageView()
    private let title = NSTextField(labelWithString: "")
    private let note = NSTextField(wrappingLabelWithString: "")
    let field = NSSecureTextField()
    let pad = PatternPad()
    let button = NSButton(title: "", target: nil, action: nil)
    private let spinner = NSProgressIndicator()
    private var lock = PhoneLock(state: 0, kind: 0, reason: "")
    private var name = ""
    /// Ждём ответа устройства. Не ответило — поле снова доступно.
    private(set) var waiting = false
    private var timeout: DispatchWorkItem?

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.backgroundColor = NSColor(white: 0.08, alpha: 0.94).cgColor
        appearance = NSAppearance(named: .darkAqua)
        icon.image = NSImage(systemSymbolName: "lock.fill", accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 30, weight: .regular)
        icon.contentTintColor = .white
        title.font = .boldSystemFont(ofSize: 15)
        title.textColor = .white
        title.lineBreakMode = .byTruncatingMiddle
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        note.alignment = .center
        note.textColor = NSColor(white: 0.8, alpha: 1)
        field.alignment = .center
        field.target = self
        field.action = #selector(submit)
        // Ввод по Return, а не когда поле потеряло фокус.
        (field.cell as? NSTextFieldCell)?.sendsActionOnEndEditing = false
        pad.done = { [weak self] in self?.ask($0) }
        button.target = self
        button.action = #selector(submit)
        button.bezelStyle = .rounded
        button.keyEquivalent = "\r"
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        let stack = NSStackView(views: [icon, title, note, field, pad, button, spinner])
        stack.orientation = .vertical
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let width = field.widthAnchor.constraint(equalToConstant: 180)
        width.priority = .defaultHigh
        let square = pad.heightAnchor.constraint(equalToConstant: 180)
        square.priority = .defaultLow
        NSLayoutConstraint.activate([
            square, pad.widthAnchor.constraint(equalTo: pad.heightAnchor), stack.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor, constant: -12),
            width, stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -32), stack.widthAnchor.constraint(lessThanOrEqualToConstant: 320),
        ])
    }
    required init?(coder: NSCoder) { nil }
    // Нажатие мимо поля не отбирает у него ввод: иначе часть кода пропала бы.
    override var acceptsFirstResponder: Bool { field.isHidden || !field.isEnabled }
    override func keyDown(with e: NSEvent) {
        if (e.keyCode == 36 || e.keyCode == 76) && !button.isHidden && !e.isARepeat { submit() }
    }
    override func layout() {
        // В низком окне значок и подсказка уступают место узору; причину отказа оставляем.
        icon.isHidden = bounds.height < 320
        note.isHidden = note.stringValue.isEmpty || (bounds.height < 260 && !pad.isHidden && !waiting && lock.reason.isEmpty)
        super.layout()
    }
    // Нажатия мимо кнопок не должны уходить картинке под плашкой.
    override func mouseDown(with event: NSEvent) {}
    override func rightMouseDown(with event: NSEvent) {}
    override func scrollWheel(with event: NSEvent) {}

    /// Известно, чем открывается: спрашиваем код, даже если экран снова погас, — устройство проснётся само.
    private var asks: Bool { lock.state != .open && lock.kind != .unknown }

    func show(_ lock: PhoneLock, name: String) {
        // Экран погас, пока человек набирал: набранное не трогаем.
        if waiting || lock.state == .open || lock.kind != self.lock.kind {
            field.stringValue = ""
            pad.clear()
        }
        self.lock = lock
        self.name = name
        stopWaiting()
        isHidden = lock.state == .open
        refresh()
    }

    private func refresh() {
        title.stringValue = lock.state == .asleep && !asks ? "«\(name)»: экран погашен" : "«\(name)» заблокировано"
        field.isHidden = !asks || lock.kind == .pattern
        pad.isHidden = !asks || lock.kind != .pattern
        button.isHidden = asks && lock.kind == .pattern
        button.title = asks ? "Разблокировать" : "Разбудить и разблокировать"
        field.placeholderString = lock.kind == .pin ? "Код" : "Пароль"
        field.isEnabled = !waiting
        pad.isEnabled = !waiting
        button.isEnabled = !waiting
        note.stringValue = waiting ? (asks ? "Проверяю…" : "Бужу устройство…")
            : !lock.reason.isEmpty ? lock.reason
            : asks ? (lock.kind == .pattern ? "Нарисуйте свой узор." : "Введите код устройства.") + " Он не сохраняется." : ""
        spinner.isHidden = !waiting
        needsLayout = true
        guard !isHidden else { return }
        // Клавиши не должны уходить картинке под плашкой; набранное в поле не сбиваем.
        if field.isHidden || waiting { window?.makeFirstResponder(self) } else if field.currentEditor() == nil { window?.makeFirstResponder(field) }
    }

    @objc private func submit() {
        if asks && field.stringValue.isEmpty { return }
        ask(asks ? field.stringValue : "")
    }
    private func ask(_ secret: String) {
        guard !waiting else { return }
        waiting = true
        refresh()
        field.stringValue = ""
        spinner.startAnimation(nil)
        unlock(secret)
        let work = DispatchWorkItem { [weak self] in
            guard let self = self else { return }
            self.show(PhoneLock(state: self.lock.state.rawValue, kind: self.lock.kind.rawValue, reason: "Устройство не ответило. Попробуйте ещё раз"), name: self.name)
        }
        timeout = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }
    private func stopWaiting() {
        timeout?.cancel()
        timeout = nil
        waiting = false
        spinner.stopAnimation(nil)
    }
}
