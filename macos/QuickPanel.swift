import AppKit
import Carbon
import SwiftUI

// Быстрые действия (⌃⌥M): строка поиска поверх любой программы, как Spotlight. Действия — те же, что в меню
// и в окне; ещё записи полки и истории, разделы окна и отправка набранного текста или ссылки.

// MARK: - Что умеет панель

struct QuickAction: Identifiable {
    let id: String
    let icon: String
    let title: String
    var subtitle = ""
    /// По каким ещё словам найдётся (кроме заголовка и подписи).
    var words = ""
    /// Выделять ли сразу, без выбора стрелкой. Набранный текст — никогда: опечатка + Return ушла бы на устройство.
    var automatic = true
    /// Отправляет данные не быстрому получателю: сразу выделяется, только если другого получателя в списке нет.
    var guess = false
    let run: () -> Void
}

enum QuickActions {
    /// Что панель просит у приложения: окно с разделом и отправку выделенного в Finder.
    struct Host {
        let show: (Page) -> Void
        let sendSelection: (String) -> Void
    }

    static func webLink(_ text: String) -> URL? {
        let lower = text.lowercased()
        guard lower.hasPrefix("https://") || lower.hasPrefix("http://"), !text.contains(where: \.isWhitespace),
              // Схему — строчными: «HTTPS://…» из QR-кода служба иначе не примет.
              let colon = text.firstIndex(of: ":"), let url = URL(string: text[..<colon].lowercased() + text[colon...]),
              !(url.host ?? "").isEmpty else { return nil }
        return url
    }

    /// Устройства по порядку: быстрый получатель, остальные на связи, потом без связи.
    static func ordered(_ m: Model) -> [Device] {
        let quick = m.quickTarget?.id
        func rank(_ d: Device) -> Int { d.id == quick ? 0 : d.connected ? 1 : 2 }
        return m.paired.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
    }

    static func all(_ m: Model, _ host: Host) -> [QuickAction] {
        var out: [QuickAction] = []
        if let o = m.offer, Date().timeIntervalSince(o.at) < 900 {
            out.append(QuickAction(id: "offer", icon: "safari", title: "Продолжить: \(o.title)", subtitle: m.device(o.source)?.name ?? "",
                                   words: "открыть ссылку страницу") { m.takeOffer() })
        }
        let devices = ordered(m)
        for d in devices { out += actions(m, d, title(d, devices), host) }
        for d in m.nearby {
            out.append(QuickAction(id: "pair/\(d.id)", icon: "plus.circle", title: "Подключить «\(d.name)»", subtitle: "Рядом · \(d.short)",
                                   words: "сопряжение") { m.send("pair", d.id) })
        }
        for p in Page.allCases {
            out.append(QuickAction(id: "page/\(p.rawValue)", icon: p.icon, title: p.title, subtitle: "Окно «Мостика»",
                                   words: "открыть раздел") { host.show(p) })
        }
        out.append(QuickAction(id: "refresh", icon: "arrow.clockwise", title: "Найти устройства в сети", subtitle: "Мостик",
                               words: "поиск обновить") { m.send("refresh") })
        return out
    }

    /// Имя для подписи; у тёзок — с кодом, чтобы не перепутать.
    static func title(_ d: Device, _ all: [Device]) -> String {
        all.filter { $0.name == d.name }.count > 1 ? "\(d.name) · \(d.short)" : d.name
    }

    static func actions(_ m: Model, _ d: Device, _ name: String, _ host: Host) -> [QuickAction] {
        let id = d.id
        var out: [QuickAction] = []
        let quick = m.quickTarget?.id == id
        func add(_ key: String, _ icon: String, _ title: String, _ words: String = "", sends: Bool = false, _ run: @escaping () -> Void) {
            out.append(QuickAction(id: "\(key)/\(id)", icon: icon, title: title, subtitle: name + (d.connected ? "" : " · нет связи"), words: words,
                                   guess: sends && !quick, run: run))
        }
        /// Пока панель была открыта, связь могла пропасть.
        func online(_ run: @escaping () -> Void) -> () -> Void {
            { if m.device(id)?.connected == true { run() } else { m.notify("Мостик", "«\(name)» не на связи") } }
        }
        if d.connected {
            add("clip", "doc.on.clipboard", "Отправить буфер", "скопированное clipboard", sends: true, online {
                if m.clipboard(id, quiet: true) { m.notify("Буфер → «\(name)»", "") }
                else { m.notify("Мостик", "В буфере нет текста или картинки") }
            })
            add("request", "arrow.down.doc", "Запросить буфер", "забрать получить clipboard", online {
                m.send("request", id)
                m.notify("Буфер «\(name)»", "Подтвердите передачу на устройстве — текст появится в буфере Mac")
            })
        }
        add("selection", "cursorarrow.rays", "Отправить выделенное в Finder", "файлы file", sends: true) { host.sendSelection(id) }
        add("files", "doc.badge.arrow.up", d.connected ? "Отправить файлы…" : "Файлы в очередь…", "выбрать file") { m.pickFiles(id) }
        if d.connected {
            if isAndroid(d) {
                switch m.screens[id] {
                case nil: add("screen", "rectangle.on.rectangle", "Экран устройства", "показать screen scrcpy", online { m.openScreen(d) })
                case .connecting: add("screen-cancel", "xmark.rectangle", "Отменить подключение экрана", "screen") { m.closeScreen(id) }
                case .open:
                    add("screen", "rectangle.on.rectangle", "Показать экран устройства", "screen", online { m.openScreen(d) })
                    add("screen-close", "xmark.rectangle", "Закрыть экран устройства", "screen") { m.closeScreen(id) }
                }
            }
            if d.remoteFiles > 0 { add("remote", "folder", "Файлы устройства", "память finder", online { m.openFiles(id) }) }
            if d.audio && MacSound.supported {
                let on = m.soundTarget == id
                add(on ? "sound-off" : "sound-on", on ? "speaker.wave.2.fill" : "speaker.wave.2", on ? "Вернуть звук на Mac" : "Звук Mac на устройстве",
                    "музыка колонки sound") {
                    // Состояние могло смениться, пока панель открыта: делаем то, что написано, а не наоборот.
                    if (m.soundTarget == id) == on { m.toggleSound(id) }
                }
            }
            if let mode = m.desks[id] {
                add("desk", "display.2", mode == 0 ? "Закрыть второй экран Mac" : "Закрыть управление Mac", "display") { m.desk.close(id) }
            }
            if d.scan {
                add("scan", "scanner", "Отсканировать", "документ сканер pdf scan", online {
                    m.scan(id)
                    m.notify("Снимите документ на «\(name)»", "PDF откроется здесь")
                })
            }
            add("ring", "bell.and.waves.left.and.right", "Найти устройство", "позвонить звонок громкий ring", online { m.send("ring", id) })
        }
        let auto = d.autoclip
        add(auto ? "autoclip-off" : "autoclip-on", auto ? "checkmark.circle.fill" : "circle", auto ? "Выключить автобуфер" : "Включить автобуфер", "clipboard") { m.setAutoclip(id, !auto) }
        add("inbox", "tray.and.arrow.down", "Открыть входящие", "папка приёма принятые файлы") { m.openFolder(m.device(id)?.folder ?? d.folder) }
        return out
    }

    /// Набранное — текстом или ссылкой на устройства, что на связи.
    static func typed(_ m: Model, _ query: String) -> [QuickAction] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return [] }
        let devices = ordered(m)
        let link = webLink(text), quick = m.quickTarget?.id
        return devices.filter(\.connected).map { d in
            let name = title(d, devices), id = d.id
            return QuickAction(id: "typed/\(id)", icon: link != nil ? "link" : "text.bubble",
                               title: link != nil ? "Открыть ссылку на «\(name)»" : "Отправить текст на «\(name)»",
                               subtitle: String(text.prefix(120)), automatic: link != nil, guess: id != quick) {
                guard m.device(id)?.connected == true else { return m.notify("Мостик", "«\(name)» не на связи") }
                m.send(link != nil ? "url" : "clip", id, link?.absoluteString ?? text)
                m.notify((link != nil ? "Ссылка" : "Текст") + " → «\(name)»", String(text.prefix(80)))
            }
        }
    }

    /// Записи полки и истории: текст — в буфер Mac, ссылка — в браузер, файл — открыть.
    static func records(_ m: Model) -> [QuickAction] {
        m.items.compactMap { i in
            // Длинный текст — только начало: список пересчитывается на каждую букву.
            let words = String(i.text.prefix(500))
            let line = words.split(whereSeparator: \.isNewline).first.map { String($0.prefix(200)) } ?? ""
            let who = (["page", "open"].contains(i.kind) ? "на " : i.incoming ? "от " : "для ") + m.name(i.peer)
            func row(_ icon: String, _ what: String, _ run: @escaping () -> Void) -> QuickAction {
                QuickAction(id: "item/\(i.id)", icon: icon, title: line.isEmpty ? "Без названия" : line, subtitle: "\(what) · \(who)", words: words, run: run)
            }
            switch i.kind {
            case "link", "page":
                guard let url = webLink(i.kind == "page" ? i.path : i.text) else { return nil }
                return row(i.kind == "page" ? "safari" : "link", "Открыть в браузере") { NSWorkspace.shared.open(url) }
            case "clip", "text":
                return row(i.kind == "text" ? "note.text" : "doc.on.clipboard", "Скопировать") { m.copyText(i.text) }
            case "image":
                guard i.localFile != nil else { return nil }
                return row("photo", "Скопировать картинку") { m.copyImage(i.path) }
            default:
                guard let file = i.localFile else { return nil }
                // Одним Return открываем только документы; остальное (в том числе программы) — показываем в Finder.
                if isImageFile(i.path) || isVideoFile(i.path) || file.pathExtension.lowercased() == "pdf" {
                    return row("doc", "Открыть файл") { NSWorkspace.shared.open(file) }
                }
                return row("doc", "Показать в Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
            }
        }
    }

    // MARK: Поиск

    private static let latin = Array("`qwertyuiop[]asdfghjkl;'zxcvbnm,."), cyrillic = Array("ёйцукенгшщзхъфывапролджэячсмитьбю")
    /// То же, набранное в другой раскладке: «,eath» → «буфер», «ыскуут» → «screen».
    static func otherLayout(_ s: String) -> String {
        let russian = s.contains { cyrillic.contains($0) }
        let from = russian ? cyrillic : latin, to = russian ? latin : cyrillic
        return String(s.map { c in from.firstIndex(of: c).map { to[$0] } ?? c })
    }

    private static func fold(_ s: String) -> String { s.lowercased().replacingOccurrences(of: "ё", with: "е") }

    /// Насколько подходит: меньше — лучше, nil — не подходит. Каждое слово запроса должно найтись.
    static func score(_ a: QuickAction, _ tokens: [String]) -> Int? {
        let title = fold(a.title), rest = fold(a.subtitle + " " + a.words)
        let heads = title.split { !$0.isLetter && !$0.isNumber }
        var sum = 0
        for t in tokens {
            if heads.first?.hasPrefix(t) == true { continue }
            if heads.contains(where: { $0.hasPrefix(t) }) { sum += 1 }
            else if title.contains(t) { sum += 2 }
            else if rest.contains(t) { sum += 3 }
            else { return nil }
        }
        return sum
    }

    static func search(_ list: [QuickAction], _ query: String) -> [QuickAction] {
        func run(_ q: String) -> [QuickAction] {
            let tokens = fold(q).split(whereSeparator: \.isWhitespace).map(String.init)
            return list.enumerated().compactMap { n, a in score(a, tokens).map { ($0, n, a) } }
                .sorted { ($0.0, $0.1) < ($1.0, $1.1) }.map { $0.2 }
        }
        let found = run(query)
        return found.isEmpty ? run(otherLayout(query.lowercased())) : found
    }

    static func results(_ m: Model, _ query: String, _ host: Host) -> [QuickAction] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        if q.isEmpty { return all(m, host) + records(m).prefix(5) }
        let typed = typed(m, q)
        // Действия всегда выше записей: иначе «экран» нашёл бы сначала старую заметку.
        let found = Array(search(all(m, host), q).prefix(30)) + search(records(m), q).prefix(20)
        return webLink(q) != nil ? typed + found : found + typed
    }
}

// MARK: - Окно

/// Панель без активации «Мостика»: программа, в которой работали, остаётся впереди.
final class QuickPanelWindow: NSPanel {
    var onClose: () -> Void = {}
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
    override func cancelOperation(_ sender: Any?) { onClose() }
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // ⌘Q, ⌘W, ⌘H, ⌘M здесь — «убрать панель», а не «выйти из Мостика»: впереди видна другая программа.
        if event.modifierFlags.intersection([.command, .control, .option]) == .command,
           Self.closing(event) {
            onClose()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
    /// По букве, как в меню (AZERTY, Dvorak); по месту клавиши — только если буква не латинская.
    static func closing(_ event: NSEvent) -> Bool {
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        if key.unicodeScalars.first?.isASCII == true { return ["q", "w", "h", "m"].contains(key) }
        return [kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_M].contains(Int(event.keyCode))
    }
}

final class QuickPanelState: ObservableObject {
    @Published var query = "" { didSet { if query != oldValue { reset() } } }
    /// Выделенная строка: первая подходящая или выбранная стрелками. Держится за действие, а не за место: если устройство
    /// отключилось и список сдвинулся, Return не выполнит то, что оказалось первым, — выделения просто не будет.
    @Published var picked: String?
    var list: () -> [QuickAction] = { [] }

    func reset() {
        let all = list()
        guard let first = all.first, first.automatic else { picked = nil; return }
        let kind = first.id.prefix { $0 != "/" } + "/"
        picked = first.guess && all.contains { $0.id != first.id && $0.id.hasPrefix(kind) } ? nil : first.id
    }
    /// Что выполнит Return.
    func current(_ list: [QuickAction]) -> QuickAction? { list.first { $0.id == picked } }
    func move(_ step: Int, _ list: [QuickAction]) {
        guard !list.isEmpty else { return }
        guard let now = current(list), let n = list.firstIndex(where: { $0.id == now.id }) else {
            picked = (step > 0 ? list.first : list.last)?.id
            return
        }
        picked = list[(n + step + list.count) % list.count].id
    }
}

final class QuickPanel: NSObject, NSWindowDelegate {
    static let size = NSSize(width: 640, height: 430)
    private let model: Model
    private let host: QuickActions.Host
    private let state = QuickPanelState()
    private var window: QuickPanelWindow?

    init(_ model: Model, _ host: QuickActions.Host) {
        self.model = model
        self.host = host
        super.init()
        state.list = { [weak state] in state.map { QuickActions.results(model, $0.query, host) } ?? [] }
    }

    var visible: Bool { window?.isVisible == true }

    func toggle() {
        if visible { return close() }
        // Открыт вопрос «Мостика» (сопряжение, выбор получателя): он не пустит ввод в панель — показываем его.
        if let modal = NSApp.modalWindow {
            NSApp.activate(ignoringOtherApps: true)
            modal.makeKeyAndOrderFront(nil)
            return
        }
        // Файлы могли убрать или вернуть, пока окно «Мостика» закрыто.
        model.refreshLocalFiles()
        state.query = ""
        state.reset()
        let w = window ?? make()
        window = w
        // Экран, где курсор; чуть выше середины.
        let mouse = NSEvent.mouseLocation
        if let area = (NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main)?.visibleFrame {
            w.setFrame(NSRect(x: (area.midX - Self.size.width / 2).rounded(),
                              y: max(area.minY, (area.maxY - area.height * 0.18 - Self.size.height).rounded()),
                              width: Self.size.width, height: Self.size.height), display: true)
        }
        w.contentView = NSHostingView(rootView: QuickPanelView(host: host, run: { [weak self] in self?.run($0) }, close: { [weak self] in self?.close() })
            .environmentObject(model).environmentObject(state))
        w.makeKeyAndOrderFront(nil)
    }

    func close() {
        guard let w = window, w.isVisible else { return }
        w.orderOut(nil)
        // Скрытая панель не должна пересчитывать список при каждом изменении модели.
        w.contentView = nil
    }

    private func run(_ a: QuickAction) {
        close()
        // После закрытия: действие может открыть своё окно или вопрос. Не через главную очередь: пока из неё открыт выбор
        // файлов, она стоит, и события устройств не доходили бы.
        RunLoop.main.perform(inModes: [.common]) { a.run() }
    }

    private func make() -> QuickPanelWindow {
        let w = QuickPanelWindow(contentRect: NSRect(origin: .zero, size: Self.size), styleMask: [.borderless, .nonactivatingPanel],
                                 backing: .buffered, defer: false)
        w.title = "Быстрые действия «Мостика»"
        w.isReleasedWhenClosed = false
        w.isOpaque = false
        w.backgroundColor = .clear
        w.hasShadow = true
        w.level = .floating
        w.hidesOnDeactivate = false
        w.animationBehavior = .utilityWindow
        // Поверх полноэкранных программ и на текущем рабочем столе.
        w.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        w.delegate = self
        w.onClose = { [weak self] in self?.close() }
        return w
    }

    /// Щёлкнули в другом окне — панель больше не нужна.
    func windowDidResignKey(_ notification: Notification) { DispatchQueue.main.async { [weak self] in if self?.window?.isKeyWindow == false { self?.close() } } }
}

// MARK: - Вид

struct QuickPanelView: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var state: QuickPanelState
    let host: QuickActions.Host
    let run: (QuickAction) -> Void
    let close: () -> Void

    var body: some View {
        let list = QuickActions.results(m, state.query, host)
        let current = state.current(list)
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.system(size: 20)).foregroundColor(.secondary)
                QuickField(text: $state.query, up: { state.move(-1, list) }, down: { state.move(1, list) },
                           enter: { if let a = current { run(a) } }, cancel: close)
                    .frame(height: 30)
            }
            .padding(.horizontal, 18).padding(.vertical, 13)
            Divider()
            if list.isEmpty {
                Text("Ничего не нашлось").foregroundColor(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { scroll in
                    ScrollView {
                        LazyVStack(spacing: 1) {
                            ForEach(list) { a in
                                row(a, a.id == current?.id).id(a.id).onTapGesture { run(a) }
                            }
                        }
                        .padding(8)
                    }
                    .onChange(of: state.picked) { id in if let id = id { scroll.scrollTo(id) } }
                    .onChange(of: state.query) { _ in if let first = list.first { scroll.scrollTo(first.id, anchor: .top) } }
                }
            }
            Divider()
            HStack {
                Text(current == nil && !list.isEmpty ? "Выберите строку стрелкой ↓ — сама она не выполнится" : "↑↓ — выбрать · ↩ — выполнить · esc — закрыть")
                Spacer()
            }
            .font(.caption).foregroundColor(.secondary).padding(.horizontal, 18).padding(.vertical, 7)
        }
        .frame(width: QuickPanel.size.width, height: QuickPanel.size.height)
        .background(QuickBackdrop())
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(Color(nsColor: .separatorColor)))
    }

    func row(_ a: QuickAction, _ on: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: a.icon).frame(width: 22).foregroundColor(on ? .white : .accentColor)
            Text(a.title).lineLimit(1).foregroundColor(on ? .white : .primary)
            Spacer(minLength: 12)
            Text(a.subtitle).font(.callout).lineLimit(1).foregroundColor(on ? .white.opacity(0.85) : .secondary)
                .frame(maxWidth: 260, alignment: .trailing)
        }
        .padding(.horizontal, 10).padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 7).fill(on ? Color.accentColor : .clear))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }
}

private struct QuickBackdrop: NSViewRepresentable {
    func makeNSView(context: Context) -> NSVisualEffectView {
        let v = NSVisualEffectView()
        v.material = .menu
        v.blendingMode = .behindWindow
        v.state = .active
        return v
    }
    func updateNSView(_ v: NSVisualEffectView, context: Context) {}
}

/// Поле поиска: стрелки, Return и Esc идут списку, остальное — обычный ввод.
private struct QuickField: NSViewRepresentable {
    @Binding var text: String
    let up: () -> Void, down: () -> Void, enter: () -> Void, cancel: () -> Void

    final class Field: NSTextField {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            DispatchQueue.main.async { [weak self] in if let self = self { self.window?.makeFirstResponder(self) } }
        }
    }
    final class Coordinator: NSObject, NSTextFieldDelegate {
        var owner: QuickField
        init(_ owner: QuickField) { self.owner = owner }
        func controlTextDidChange(_ n: Notification) {
            if let f = n.object as? NSTextField { owner.text = f.stringValue }
        }
        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)): owner.up()
            case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)): owner.down()
            case #selector(NSResponder.insertNewline(_:)): owner.enter()
            case #selector(NSResponder.cancelOperation(_:)): owner.cancel()
            default: return false
            }
            return true
        }
    }
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeNSView(context: Context) -> Field {
        let f = Field()
        f.isBordered = false
        f.drawsBackground = false
        f.focusRingType = .none
        f.font = .systemFont(ofSize: 21)
        f.placeholderString = "Действие, устройство или текст"
        f.cell?.usesSingleLineMode = true
        f.cell?.isScrollable = true
        f.delegate = context.coordinator
        return f
    }
    func updateNSView(_ f: Field, context: Context) {
        context.coordinator.owner = self
        // Незаконченный ввод (иероглифы, буква с ударением) не трогаем: запись в поле его оборвала бы.
        if (f.currentEditor() as? NSTextView)?.hasMarkedText() == true { return }
        if f.stringValue != text { f.stringValue = text }
    }
}
