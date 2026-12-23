import AppKit
import Combine
import PDFKit
import SwiftUI

// «Мостик» для macOS: окно (Views.swift), меню в строке меню и служба mostik-host (Model.swift).

final class Mostik: NSObject, NSApplicationDelegate, NSMenuDelegate, NSWindowDelegate {
    let model = Model()
    let nav = Navigation()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var window: NSWindow?
    var pendingFiles: [String] = []
    var pendingText: String?

    func applicationWillFinishLaunching(_ notification: Notification) {
        // mostik://… — до запуска окна, чтобы адрес, которым открыли приложение, не потерялся.
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(openURL(_:reply:)),
                                                     forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL))
    }
    @objc func openURL(_ event: NSAppleEventDescriptor, reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue, let url = URL(string: text) else { return }
        // Приложение только что запущено адресом: ждём, пока нужное устройство выйдет на связь (до 10 с).
        let to = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "to" }?.value
        func run(_ tries: Int) {
            let ready: Bool
            if model.hostReady, case .success(let d) = Automation.device(model, to), d.connected { ready = true } else { ready = false }
            if ready || tries == 0 { Automation.open(url, self) } else {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { run(tries - 1) }
            }
        }
        run(40)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        NSApp.mainMenu = mainMenu()
        if let button = item.button {
            button.image = bridgeGlyph()
            button.imagePosition = .imageLeading
            button.toolTip = "Мостик · бросьте сюда файлы, чтобы отправить"
            button.addSubview(StatusDropView(button: button) { [weak self] in self?.quickSend($0) })
        }
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        model.onQuit = { NSApp.terminate(nil) }
        model.onPair = { [weak self] token, code, name in self?.pair(token, code, name) }
        model.onShowPhotos = { [weak self] in self?.show(.photos) }
        model.onShowWindow = { [weak self] in self?.show(.devices) }
        // Пробел в окне «Мостика» — Quick Look выделенного файла (как в Finder), если не набирают текст.
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] e in
            // Не перехватываем: удержание (повтор), набор текста и кнопки или переключатели с фокусом клавиатуры.
            guard let self = self, e.keyCode == 49, !e.isARepeat, e.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                  let w = self.window, w.isKeyWindow, !(w.firstResponder is NSText), !(w.firstResponder is NSControl) else { return e }
            if self.model.previewURL != nil {
                self.model.previewURL = nil
                return nil
            }
            guard let url = self.model.selectedFile, self.model.previewList.contains(url),
                  FileManager.default.fileExists(atPath: url.path) else { return e }
            self.model.previewURL = url
            return nil
        }
        model.start()
        // Рядом со значком — заряд быстрого устройства или число устройств на связи; там же ждущие отправки файлы.
        model.$devices.combineLatest(model.$batteryInBar).receive(on: RunLoop.main).sink { [weak self] list, battery in
            guard let self = self else { return }
            let count = list.filter { $0.paired && $0.connected }.count
            self.item.button?.title = self.barTitle(count: count, battery: battery)
            if count > 0 && (!self.pendingFiles.isEmpty || self.pendingText != nil) { self.chooseTarget() }
        }.store(in: &subscriptions)
        model.$hotkeysOn.receive(on: RunLoop.main).sink { [weak self] on in
            guard let self = self else { return }
            self.hotkeys.setEnabled(on)
            self.model.hotkeysBusy = on ? self.hotkeys.busy : []
            // При запуске не напоминаем каждый раз: занятые видны в настройках. Сообщаем, когда включили сами.
            defer { self.hotkeysStarted = true }
            if on && self.hotkeysStarted && !self.hotkeys.busy.isEmpty {
                self.model.notify("Сочетания заняты другой программой", self.hotkeys.busy.joined(separator: "\n"))
            }
        }.store(in: &subscriptions)
        show(.devices)
    }
    var subscriptions: Set<AnyCancellable> = []
    lazy var hotkeys = Hotkeys { [weak self] in self?.hotkey($0) }
    var hotkeysStarted = false
    lazy var quickPanel = QuickPanel(model, QuickActions.Host(show: { [weak self] in self?.show($0) },
                                                              sendSelection: { [weak self] in self?.sendSelection(to: $0) }))

    /// « 52%» у быстрого устройства (⚡ — заряжается); иначе число устройств на связи.
    func barTitle(count: Int, battery: Bool) -> String {
        if battery, let d = model.quickTarget, d.battery >= 0 {
            return " \(d.battery)%" + (d.charging ? "⚡︎" : "")
        }
        return count > 0 ? " \(count)" : ""
    }

    /// Файлы на значок или ⌃⌥S: быстрому устройству сразу, иначе — выбор получателя.
    func quickSend(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        if let d = model.quickTarget {
            send(paths, to: d.id)
        } else {
            pendingFiles.append(contentsOf: paths)
            chooseTarget()
        }
    }

    func hotkey(_ id: UInt32) {
        let target = model.quickTarget
        switch id {
        case 1:
            if let d = target {
                if model.clipboard(d.id, quiet: true) { model.notify("Буфер → «\(d.name)»", "") }
                else { model.notify("Мостик", "В буфере нет текста или картинки") }
            } else if !model.paired.contains(where: \.connected) {
                model.notify("Мостик", "Нет устройства на связи")
            } else if let text = NSPasteboard.general.string(forType: .string) {
                pendingText = text
                chooseTarget()
            } else {
                model.notify("Мостик", "Отметьте одно устройство избранным (★), чтобы ⌃⌥C знало, куда отправить")
            }
        case 2:
            guard let d = target else {
                model.notify("Мостик", model.paired.contains(where: \.connected)
                    ? "Отметьте одно устройство избранным (★), чтобы ⌃⌥V знало, у кого забрать буфер" : "Нет устройства на связи")
                return
            }
            model.send("request", d.id)
            model.notify("Буфер «\(d.name)»", "Подтвердите передачу на устройстве — текст появится в буфере Mac")
        case 3:
            sendSelection(to: nil)
        case 4:
            quickPanel.toggle()
        default:
            break
        }
    }

    /// Выделенное в Finder — устройству (из панели) или быстрому получателю (⌃⌥S).
    func sendSelection(to id: String?) {
        DispatchQueue.global(qos: .userInitiated).async {
            let paths = finderSelection()
            DispatchQueue.main.async {
                guard let paths = paths else {
                    self.model.notify("Разрешите «Мостику» управлять Finder",
                                      "Системные настройки → Конфиденциальность и безопасность → Автоматизация → «Мостик» → Finder")
                    return
                }
                if paths.isEmpty { self.model.notify("Мостик", "Выделите файлы в Finder") }
                else if let id = id { self.send(paths, to: id) }
                else { self.quickSend(paths) }
            }
        }
    }
    func send(_ paths: [String], to id: String) {
        guard let d = model.device(id), d.paired else { return model.notify("Мостик", "Устройство больше не подключено") }
        model.sendFiles(id, paths)
        model.notify((d.connected ? "Отправляю на" : "В очереди для") + " «\(d.name)»",
                     paths.count == 1 ? (paths[0] as NSString).lastPathComponent : "Файлов: \(paths.count)")
    }

    func applicationWillTerminate(_ notification: Notification) { model.stop() }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        show(nil)
        return true
    }

    // MARK: Окно

    func show(_ page: Page?) {
        if let page = page { nav.page = page }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 980, height: 680),
                             styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                             backing: .buffered, defer: false)
            w.title = "Мостик"
            w.isReleasedWhenClosed = false
            w.delegate = self
            w.setFrameAutosaveName("Mostik")
            w.contentView = NSHostingView(rootView: MainView().environmentObject(model).environmentObject(nav))
            if !w.setFrameUsingName("Mostik") { w.center() }
            window = w
        }
        // Пока окно открыто, «Мостик» — обычное приложение: значок в Dock и в ⌘-Tab.
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    // MARK: Сопряжение

    func pair(_ token: String, _ code: String, _ name: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Подключить «\(name)»?"
        a.informativeText = "Сравните код на обоих устройствах. Подтверждайте только свои устройства."
        let label = NSTextField(labelWithString: code.count == 6 ? "\(code.prefix(3)) \(code.suffix(3))" : code)
        label.font = .monospacedDigitSystemFont(ofSize: 34, weight: .semibold)
        label.alignment = .center
        label.frame = NSRect(x: 0, y: 0, width: 260, height: 44)
        a.accessoryView = label
        a.addButton(withTitle: "Совпадает")
        a.addButton(withTitle: "Отклонить")
        let ok = a.runModal() == .alertFirstButtonReturn
        if model.prompted == token { model.send("consent", token, ok ? "yes" : "no") }
    }

    // MARK: Отправка из Finder и других программ

    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        pendingFiles.append(contentsOf: filenames)
        sender.reply(toOpenOrPrint: .success)
        chooseTarget()
    }
    @objc func share(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        // Файлы из Finder («Отправить через Мостик») — быстрому получателю, как брошенные на значок.
        if !urls.isEmpty { quickSend(urls.map(\.path)); return }
        else if let text = board.string(forType: .string) { pendingText = text }
        else { error.pointee = "Не удалось прочитать текст или файлы" as NSString; return }
        chooseTarget()
    }
    // MARK: Скан с телефона в папку или документ

    /// Устройство со сканером: быстрый получатель, единственное на связи или выбор.
    func scanDevice() -> Device? {
        let able = model.paired.filter { $0.connected && $0.scan }
        if let q = model.quickTarget, able.contains(q) { return q }
        if able.count == 1 { return able[0] }
        guard !able.isEmpty else {
            model.notify("Мостик", "Нет устройства со сканером на связи")
            return nil
        }
        let a = NSAlert()
        a.messageText = "Каким устройством отсканировать?"
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        for d in able { picker.addItem(withTitle: d.label) }
        a.accessoryView = picker
        a.addButton(withTitle: "Отсканировать")
        a.addButton(withTitle: "Отмена")
        NSApp.activate(ignoringOtherApps: true)
        return a.runModal() == .alertFirstButtonReturn ? able[picker.indexOfSelectedItem] : nil
    }

    /// Finder → Службы → «Отсканировать на телефоне сюда»: PDF ляжет в выбранную папку (или рядом с файлом).
    @objc func scanHere(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let url = (board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL])?.first else {
            error.pointee = "Выберите папку или файл в Finder" as NSString
            return
        }
        var dir: ObjCBool = false
        FileManager.default.fileExists(atPath: url.path, isDirectory: &dir)
        let folder = dir.boolValue ? url : url.deletingLastPathComponent()
        guard FileManager.default.isWritableFile(atPath: folder.path) else {
            error.pointee = "В эту папку нельзя записать" as NSString
            return
        }
        guard let d = scanDevice() else { return }
        let token = model.scan(d.id) { [weak self] path in
            let from = URL(fileURLWithPath: path)
            var to = folder.appendingPathComponent(from.lastPathComponent)
            var n = 2
            while FileManager.default.fileExists(atPath: to.path) {
                to = folder.appendingPathComponent("\(from.deletingPathExtension().lastPathComponent) \(n).\(from.pathExtension)")
                n += 1
            }
            do {
                try FileManager.default.moveItem(at: from, to: to)
                NSWorkspace.shared.activateFileViewerSelecting([to])
                return to.path
            } catch {
                self?.model.notify("Скан не перенесён в папку", "\(error.localizedDescription). Он в папке приёма.")
                NSWorkspace.shared.activateFileViewerSelecting([from])
                return path
            }
        }
        guard token != nil else {
            error.pointee = "С этого устройства скан уже ждут" as NSString
            return
        }
        model.notify("Снимите документ на «\(d.name)»", "PDF появится в папке «\(folder.lastPathComponent)»")
    }

    /// Службы → «Вставить скан с телефона»: документ ждёт, пока телефон пришлёт PDF (до 5 минут), и вставляет его.
    @objc func insertScan(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        // Программа ждёт ответа 300 с с момента вызова — считаем от него (выбор устройства тоже в счёт).
        let start = Date()
        guard let d = scanDevice() else {
            error.pointee = "Нет устройства со сканером" as NSString
            return
        }
        var result: String?
        var waiting = true
        guard let token = model.scan(d.id, then: { path in
            result = path
            waiting = false
            return path
        }) else {
            error.pointee = "С этого устройства скан уже ждут" as NSString
            return
        }
        model.notify("Снимите документ на «\(d.name)»", "Скан вставится туда, где стоит курсор")
        // Служба должна ответить сразу, поэтому ждём здесь, не останавливая «Мостик» (события идут дальше).
        let deadline = start.addingTimeInterval(280)
        while waiting && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.2))
        }
        guard let path = result, let pdf = try? Data(contentsOf: URL(fileURLWithPath: path)) else {
            model.dropScan(d.id, token)
            error.pointee = "Скан не пришёл" as NSString
            return
        }
        board.clearContents()
        board.setData(pdf, forType: .pdf)
        // Для программ, которые вставляют только картинки: первая страница в 200 dpi (а не 72 — мелкий текст читается).
        if let tiff = firstPageImage(pdf) { board.setData(tiff, forType: .tiff) }
    }

    func chooseTarget() {
        guard !pendingFiles.isEmpty || pendingText != nil else { return }
        let available = model.paired.filter { pendingText == nil || $0.connected }
        guard !available.isEmpty else {
            model.notify("Мостик", "Подключите устройство в окне «Мостика». Затем выберите получателя.")
            show(.devices)
            return
        }
        let text = pendingText
        let paths = pendingFiles
        pendingText = nil
        pendingFiles = []
        let a = NSAlert()
        a.messageText = paths.isEmpty ? "Кому отправить текст?" : "Кому отправить? Файлов · \(paths.count)"
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        for d in available { picker.addItem(withTitle: d.label + (d.connected ? "" : " · в очередь")) }
        a.accessoryView = picker
        a.addButton(withTitle: "Отправить")
        a.addButton(withTitle: "Отмена")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn {
            let fp = available[picker.indexOfSelectedItem].id
            model.sendFiles(fp, paths)
            if let text = text { model.send("clip", fp, text) }
        }
    }

    // MARK: Меню в строке меню

    func add(_ m: NSMenu, _ title: String, _ action: @escaping () -> Void) {
        let entry = m.addItem(withTitle: title, action: #selector(runMenuAction(_:)), keyEquivalent: "")
        entry.target = self
        entry.representedObject = Action(action)
    }
    @objc func runMenuAction(_ item: NSMenuItem) { (item.representedObject as? Action)?.run() }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        add(menu, "Открыть Мостик") { [weak self] in self?.show(.devices) }
        add(menu, "Быстрые действия…") { [weak self] in self?.quickPanel.toggle() }
        // Только подпись: само сочетание ловит Hotkeys.
        if model.hotkeysOn && !model.hotkeysBusy.contains(where: { $0.hasPrefix("⌃⌥M") }) {
            menu.items.last?.keyEquivalent = "m"
            menu.items.last?.keyEquivalentModifierMask = [.control, .option]
        }
        menu.addItem(.separator())
        if let o = model.offer {
            add(menu, "Продолжить · \(o.title)") { [weak self] in self?.model.takeOffer() }
        }
        for d in model.paired {
            let row = menu.addItem(withTitle: d.label + (d.connected ? "" : " · нет связи"), action: nil, keyEquivalent: "")
            row.image = NSImage(systemSymbolName: d.connected ? "circle.fill" : "circle", accessibilityDescription: nil)
            let sub = NSMenu()
            row.submenu = sub
            let id = d.id
            add(sub, d.connected ? "Отправить файлы…" : "Файлы в очередь…") { [weak self] in self?.model.pickFiles(id) }
            if d.connected {
                add(sub, "Отправить буфер") { [weak self] in self?.model.clipboard(id) }
                add(sub, "Запросить буфер") { [weak self] in self?.model.send("request", id) }
                if d.remoteFiles > 0 { add(sub, "Файлы устройства") { [weak self] in self?.model.openFiles(id) } }
                if isAndroid(d) {
                    switch model.screens[id] {
                    case .open:
                        add(sub, "Показать экран устройства") { [weak self] in self?.model.openScreen(d) }
                        add(sub, "Закрыть экран устройства") { [weak self] in self?.model.closeScreen(id) }
                    case .connecting:
                        add(sub, "Экран: подключение… (отменить)") { [weak self] in self?.model.closeScreen(id) }
                    case nil:
                        add(sub, "Экран устройства") { [weak self] in self?.model.openScreen(d) }
                    }
                }
                if d.audio && MacSound.supported {
                    add(sub, model.soundTarget == id ? "Вернуть звук на Mac" : "Звук Mac на устройстве") { [weak self] in self?.model.toggleSound(id) }
                }
                if let mode = model.desks[id] {
                    add(sub, mode == 0 ? "Закрыть второй экран Mac" : "Закрыть управление Mac") { [weak self] in self?.model.desk.close(id) }
                }
                if d.scan { add(sub, "Отсканировать") { [weak self] in self?.model.scan(id) } }
                add(sub, "Найти устройство") { [weak self] in self?.model.send("ring", id) }
            }
            sub.addItem(.separator())
            add(sub, "Автобуфер") { [weak self] in self?.model.setAutoclip(id, !d.autoclip) }
            sub.items.last?.state = d.autoclip ? .on : .off
            add(sub, "Открыть входящие") { [weak self] in self?.model.openFolder(d.folder) }
        }
        if !model.nearby.isEmpty {
            menu.addItem(.separator())
            for d in model.nearby {
                let id = d.id
                add(menu, "Подключить · \(d.name)") { [weak self] in self?.model.send("pair", id) }
            }
        }
        if !pendingFiles.isEmpty || pendingText != nil {
            add(menu, "Отменить отправку · \(pendingFiles.count)") { [weak self] in self?.pendingFiles = []; self?.pendingText = nil }
        }
        menu.addItem(.separator())
        add(menu, "Фото") { [weak self] in self?.show(.photos) }
        add(menu, "Полка") { [weak self] in self?.show(.shelf) }
        add(menu, "История буфера") { [weak self] in self?.show(.history) }
        add(menu, "Найти устройства") { [weak self] in self?.model.send("refresh") }
        menu.addItem(.separator())
        add(menu, "Выйти из Мостика") { NSApp.terminate(nil) }
    }
}

/// Мост из значка приложения (android/.../drawable/ic.xml) — шаблон для строки меню, сам красится под тему.
func bridgeGlyph() -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: true) { rect in
        let path = NSBezierPath()
        path.appendRect(NSRect(x: 3, y: 16, width: 18, height: 2))
        path.appendRect(NSRect(x: 11, y: 10, width: 2, height: 6))
        path.move(to: NSPoint(x: 5, y: 16))
        path.line(to: NSPoint(x: 5, y: 9))
        path.curve(to: NSPoint(x: 12, y: 4), controlPoint1: NSPoint(x: 5, y: 6.2), controlPoint2: NSPoint(x: 8.1, y: 4))
        path.curve(to: NSPoint(x: 19, y: 9), controlPoint1: NSPoint(x: 15.9, y: 4), controlPoint2: NSPoint(x: 19, y: 6.2))
        path.line(to: NSPoint(x: 19, y: 16))
        path.line(to: NSPoint(x: 17, y: 16))
        path.line(to: NSPoint(x: 17, y: 9.5))
        path.curve(to: NSPoint(x: 12, y: 6), controlPoint1: NSPoint(x: 17, y: 7.6), controlPoint2: NSPoint(x: 14.8, y: 6))
        path.curve(to: NSPoint(x: 7, y: 9.5), controlPoint1: NSPoint(x: 9.2, y: 6), controlPoint2: NSPoint(x: 7, y: 7.6))
        path.line(to: NSPoint(x: 7, y: 16))
        path.close()
        // Глиф 24×24 → 18×18.
        let t = AffineTransform(scale: rect.width / 24)
        path.transform(using: t)
        NSColor.black.setFill()
        path.fill()
        return true
    }
    image.isTemplate = true
    return image
}

/// Главное меню: без «Правки» в полях ввода не работают ⌘C, ⌘V и ⌘A.
func mainMenu() -> NSMenu {
    let main = NSMenu()
    func submenu(_ title: String, _ items: [(String, Selector?, String)]) -> NSMenu {
        let m = NSMenu(title: title)
        for (name, action, key) in items {
            if name == "-" { m.addItem(.separator()); continue }
            m.addItem(withTitle: name, action: action, keyEquivalent: key)
        }
        main.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = m
        return m
    }
    _ = submenu("Мостик", [("О Мостике", #selector(NSApplication.orderFrontStandardAboutPanel(_:)), ""), ("-", nil, ""),
                            ("Скрыть Мостик", #selector(NSApplication.hide(_:)), "h"), ("-", nil, ""),
                            ("Выйти из Мостика", #selector(NSApplication.terminate(_:)), "q")])
    _ = submenu("Правка", [("Отменить", Selector(("undo:")), "z"), ("Повторить", Selector(("redo:")), "Z"), ("-", nil, ""),
                            ("Вырезать", #selector(NSText.cut(_:)), "x"), ("Копировать", #selector(NSText.copy(_:)), "c"),
                            ("Вставить", #selector(NSText.paste(_:)), "v"), ("Выделить всё", #selector(NSText.selectAll(_:)), "a")])
    let window = submenu("Окно", [("Свернуть", #selector(NSWindow.performMiniaturize(_:)), "m"),
                                  ("Закрыть", #selector(NSWindow.performClose(_:)), "w")])
    NSApp.windowsMenu = window
    return main
}

/// Первая страница PDF картинкой 200 dpi.
func firstPageImage(_ pdf: Data) -> Data? {
    // Документ держим до конца: страница ссылается на него слабо.
    guard let doc = PDFDocument(data: pdf), let page = doc.page(at: 0) else { return nil }
    defer { withExtendedLifetime(doc) {} }
    let box = page.bounds(for: .mediaBox)
    let scale: CGFloat = 200 / 72
    guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(box.width * scale), pixelsHigh: Int(box.height * scale),
                                     bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                     colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
          let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: rep.pixelsWide, height: rep.pixelsHigh).fill()
    ctx.cgContext.scaleBy(x: scale, y: scale)
    page.draw(with: .mediaBox, to: ctx.cgContext)
    NSGraphicsContext.restoreGraphicsState()
    return rep.tiffRepresentation
}

final class Action: NSObject {
    let run: () -> Void
    init(_ run: @escaping () -> Void) { self.run = run }
}

let app = NSApplication.shared
let delegate = Mostik()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
