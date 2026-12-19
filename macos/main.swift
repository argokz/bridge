import AppKit
import Foundation
import UserNotifications

// Интерфейс живёт в строке меню. Команды и события передаются только через две трубы.
typealias Object = [String: Any]

final class Mostik: NSObject, NSApplicationDelegate, NSMenuDelegate {
    let worker = Process()
    let input = Pipe()
    let output = Pipe()
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    var state: Object = [:]
    var offers: [String: (URL, String, Date)] = [:]
    var shelf: Object = [:]
    var cards: [Object] { shelf["items"] as? [Object] ?? [] }
    var devices: [Object] { state["devices"] as? [Object] ?? [] }
    var pendingFiles: [String] = []
    var pendingText: String?
    var prompted: String?
    var stopping = false
    let notices = UNUserNotificationCenter.current()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.servicesProvider = self
        item.button?.title = "Мостик"
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        notices.requestAuthorization(options: [.alert, .sound]) { _,_ in }
        worker.executableURL = Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("mostik-host")
        worker.arguments = [Host.current().localizedName ?? "Mac"]
        worker.standardInput = input
        worker.standardOutput = output
        worker.terminationHandler = { [weak self] _ in
            DispatchQueue.main.async {
                guard let self = self, !self.stopping else { return }
                self.alert("Служба Мостика остановилась. Проверьте доступ к сети и порты 47820–47821.")
                NSApp.terminate(nil)
            }
        }
        do { try worker.run() } catch {
            alert("Не удалось запустить Мостик. \(error.localizedDescription)")
            NSApp.terminate(nil)
            return
        }
        send("shelf")
        DispatchQueue.global(qos: .userInitiated).async {
            var buffer = Data()
            while true {
                let chunk = self.output.fileHandleForReading.availableData
                if chunk.isEmpty { break }
                buffer.append(chunk)
                while let i = buffer.firstIndex(of: 10) {
                    let line = buffer.prefix(upTo: i)
                    if let message = (try? JSONSerialization.jsonObject(with: Data(line))) as? Object {
                        DispatchQueue.main.async { self.receive(message) }
                    }
                    buffer.removeSubrange(...i)
                }
            }
        }
    }
    func applicationWillTerminate(_ notification: Notification) {
        stopping = true
        send("shutdown")
        input.fileHandleForWriting.closeFile()
    }
    func send(_ op: String, _ id: String = "", _ value: String = "") {
        guard worker.isRunning else { return }
        do {
            var data = try JSONSerialization.data(withJSONObject: ["op": op, "id": id, "value": value])
            data.append(10)
            try input.fileHandleForWriting.write(contentsOf: data)
        } catch { alert("Не удалось передать команду") }
    }
    @discardableResult func alert(_ text: String, confirm: String? = nil) -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = text
        a.addButton(withTitle: confirm ?? "OK")
        if confirm != nil { a.addButton(withTitle: "Отмена") }
        return a.runModal() == .alertFirstButtonReturn
    }
    func notify(_ title: String, _ text: String, _ key: String = UUID().uuidString) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = text
        notices.add(UNNotificationRequest(identifier: key, content: content, trigger: nil), withCompletionHandler: nil)
    }
    func receive(_ message: Object) {
        guard let e = message["event"] as? Object, let source = message["from"] as? String else { return }
        if e["refresh_shelf"] as? Bool == true { send("shelf"); return }
        if let data = e["shelf"] as? Object { shelf = data; return }
        if let s = e["state"] as? Object {
            state = s
            let online = Set(devices.compactMap { $0["connected"] as? Bool == true ? $0["id"] as? String : nil })
            offers = offers.filter { online.contains($0.key) }
            let count = devices.filter { $0["connected"] as? Bool == true }.count
            item.button?.title = count > 0 ? "Мостик · \(count)" : "Мостик"
            if let token = s["request_id"] as? String, let code = s["pairing_code"] as? String,
               let name = s["pairing_name"] as? String, token != prompted {
                prompted = token
                let ok = alert("Сопряжение с «\(name)»\nКод \(code) совпадает на обоих экранах?", confirm: "Совпадает")
                if state["request_id"] as? String == token { send("consent", token, ok ? "yes" : "no") }
            }
            if count > 0 && (!pendingFiles.isEmpty || pendingText != nil) { chooseTarget() }
            return
        }
        let name = devices.first { $0["id"] as? String == source }?["name"] as? String ?? "Мостик"
        let key = source + "/" + (e["key"] as? String ?? "")
        if let activity = e["handoff"] as? String {
            offers[source] = nil
            if let url = URL(string: activity), ["http", "https"].contains(url.scheme ?? ""), let host = url.host {
                offers[source] = (url, host, Date())
            }
            return
        }
        if let path = e["clip_image"] as? String, let image = NSImage(contentsOfFile: path) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.writeObjects([image])
            return
        }
        if let error = e["error"] as? String { notify("Мостик", error) }
        else if let clip = e["clip"] as? String {
            send("received-clip", source, clip)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(clip, forType: .string)
        } else if e["request"] as? Bool == true, alert("Передать текст из буфера на «\(name)»?", confirm: "Передать") {
            clipboard(source)
        } else if let link = e["url"] as? String, let url = URL(string: link),
                  alert("Открыть ссылку от \(name)?\n\(link)", confirm: "Открыть") {
            NSWorkspace.shared.open(url)
        } else if let title = e["title"] as? String {
            notify("\(title) · \(name)", e["text"] as? String ?? "", key)
        } else if let remove = e["remove"] as? String {
            notices.removeDeliveredNotifications(withIdentifiers: [source + "/" + remove])
        } else if e["ok"] as? Bool == true {
            let path = e["path"] as? String
            let incoming = e["incoming"] as? Bool == true
            if let path = path { send(incoming ? "received-file" : "sent-file", source, path) }
            notify((!incoming ? "Отправлено · " : "Получено · ") + name, path ?? (e["name"] as? String ?? ""))
        }
    }
    func clipboard(_ id: String) {
        if let text = NSPasteboard.general.string(forType: .string) { send("clip", id, text) }
        else { alert("В буфере нет текста") }
    }
    func application(_ sender: NSApplication, openFiles filenames: [String]) {
        pendingFiles.append(contentsOf: filenames)
        sender.reply(toOpenOrPrint: .success)
        chooseTarget()
    }
    @objc func share(_ board: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        if !urls.isEmpty { pendingFiles.append(contentsOf: urls.map { $0.path }) }
        else if let text = board.string(forType: .string) { pendingText = text }
        else { error.pointee = "Не удалось прочитать текст или файлы" as NSString; return }
        chooseTarget()
    }
    func chooseTarget() {
        let available = devices.filter { $0["paired"] as? Bool == true && (pendingText == nil || $0["connected"] as? Bool == true) }
        guard !pendingFiles.isEmpty || pendingText != nil else { return }
        guard !available.isEmpty else {
            notify("Мостик", "Откройте меню Мостика и подключите устройство. Затем выберите получателя.")
            return
        }
        let text = pendingText
        pendingText = nil
        let paths = pendingFiles
        pendingFiles = []
        let a = NSAlert()
        a.messageText = paths.isEmpty ? "Кому отправить текст?" : "Кому отправить? Файлов · \(paths.count)"
        let picker = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 320, height: 28))
        for d in available { picker.addItem(withTitle: label(d) + (d["connected"] as? Bool == true ? "" : " · в очередь")) }
        a.accessoryView = picker
        a.addButton(withTitle: "Отправить")
        a.addButton(withTitle: "Отмена")
        NSApp.activate(ignoringOtherApps: true)
        if a.runModal() == .alertFirstButtonReturn, let fp = available[picker.indexOfSelectedItem]["id"] as? String {
            for path in paths { send("file", fp, path) }
            if let text = text { send("clip", fp, text) }
        }
    }
    func label(_ d: Object) -> String {
        let name = d["name"] as? String ?? ""
        return (d["favorite"] as? Bool == true ? "★ " : "") + name + " · " + String((d["id"] as? String ?? "").prefix(6))
    }
    func add(_ m: NSMenu, _ title: String, _ op: String, _ fp: String = "") {
        let entry = m.addItem(withTitle: title, action: #selector(performItem(_:)), keyEquivalent: "")
        entry.target = self
        entry.representedObject = [op, fp]
    }
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        add(menu, "Обновить устройства", "refresh")
        for section in 0...2 {
            let history = section == 1
            let title = ["Общая полка", "История буфера", "Лента"][section]
            let group = NSMenu(title: title)
            menu.addItem(withTitle: title, action: nil, keyEquivalent: "").submenu = group
            if history {
                let enabled = shelf["history"] as? Bool == true
                add(group, enabled ? "Отключить и очистить…" : "Сохранять текст из Мостика", enabled ? "history-off" : "history-on")
            }
            let entries = cards.filter { section == 2 || (["image", "clip"].contains($0["kind"] as? String ?? "") == history) }
            for entry in entries {
                guard let key = entry["id"] as? String, let text = entry["text"] as? String else { continue }
                let pin = entry["pinned"] as? Bool == true
                let pending = entry["pending"] as? Bool == true
                let preview = String(text.prefix(52)).replacingOccurrences(of: "\n", with: " ")
                let actions = NSMenu()
                let prefix = pin ? "★ " : (pending ? "◷ " : "")
                group.addItem(withTitle: prefix + preview, action: nil, keyEquivalent: "").submenu = actions
                if let peer = devices.first(where: { ($0["id"] as? String) == (entry["peer"] as? String) }) {
                    let direction = entry["incoming"] as? Bool == true ? "От " : "Для "
                    actions.addItem(withTitle: direction + label(peer), action: nil, keyEquivalent: "")
                }
                let file = entry["kind"] as? String == "file"
                add(actions, file ? "Показать в Finder" : "Копировать", "use", key)
                if !pending { add(actions, pin ? "Открепить" : "Закрепить", "pin", key) }
                add(actions, "Убрать здесь", "remove", key)
            }
            if entries.isEmpty { group.addItem(withTitle: "Здесь пока пусто", action: nil, keyEquivalent: "") }
        }
        if !pendingFiles.isEmpty || pendingText != nil { add(menu, "Отменить отправку · \(pendingFiles.count)", "cancel") }
        for d in devices {
            guard let fp = d["id"] as? String else { continue }
            if d["paired"] as? Bool != true { add(menu, "Подключить · " + label(d), "pair", fp); continue }
            let online = d["connected"] as? Bool == true
            let row = menu.addItem(withTitle: label(d) + (online ? " · на связи" : " · нет связи"), action: nil, keyEquivalent: "")
            let sub = NSMenu()
            row.submenu = sub
            let favorite = d["favorite"] as? Bool == true
            add(sub, favorite ? "Убрать из избранного" : "В избранное", favorite ? "unstar" : "star", fp)
            add(sub, "Текст буфера на полку…", "note", fp)
            add(sub, online ? "Отправить файлы…" : "Файлы в очередь…", "select", fp)
            if online {
                if let offer = offers[fp], Date().timeIntervalSince(offer.2) < 900 {
                    add(sub, "Продолжить · " + offer.1, "continue", fp)
                }
                add(sub, "Отправить буфер", "clipboard", fp)
                add(sub, "Запросить буфер", "request", fp)
                add(sub, "Найти устройство", "ring", fp)
            }
            add(sub, "Открыть входящие", "open", fp)
            add(sub, "Выбрать папку…", "folder", fp)
            add(sub, "Сбросить папку", "reset", fp)
            add(sub, "Забыть устройство", "forget", fp)
        }
        menu.addItem(.separator())
        add(menu, "Общая папка приёма…", "folder")
        add(menu, "Выйти", "quit")
    }
    @objc func performItem(_ item: NSMenuItem) {
        guard let cmd = item.representedObject as? [String] else { return }
        let id = cmd[1]
        switch cmd[0] {
        case "select", "folder":
            let panel = NSOpenPanel()
            let folder = cmd[0] == "folder"
            panel.canChooseDirectories = folder
            panel.canChooseFiles = !folder
            panel.allowsMultipleSelection = !folder
            panel.canCreateDirectories = folder
            NSApp.activate(ignoringOtherApps: true)
            if panel.runModal() == .OK {
                for url in panel.urls { send(folder ? "folder" : "file", id, url.path) }
            }
        case "continue":
            if let offer = offers.removeValue(forKey: id), Date().timeIntervalSince(offer.2) < 900,
               alert(offer.0.absoluteString, confirm: "Открыть") { NSWorkspace.shared.open(offer.0) }
        case "star", "unstar": send("favorite", id, cmd[0] == "star" ? "yes" : "no")
        case "history-off":
            if alert("Удалить историю буфера на этом Mac, включая закреплённые?", confirm: "Отключить") { send("edit", "", cmd[0]) }
        case "history-on", "pin", "remove": send("edit", id, cmd[0])
        case "note":
            if let text = NSPasteboard.general.string(forType: .string),
               alert("Добавить текст на полку выбранного устройства?", confirm: "Добавить") { send("note", id, text) }
        case "use":
            guard let card = cards.first(where: { $0["id"] as? String == id }) else { return }
            if let path = card["path"] as? String, !path.isEmpty {
                if card["kind"] as? String == "image", let image = NSImage(contentsOfFile: path) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([image])
                } else {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                }
            } else if let text = card["text"] as? String {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        case "clipboard": clipboard(id)
        case "cancel": pendingFiles = []; pendingText = nil
        case "open":
            if let path = devices.first(where: { $0["id"] as? String == id })?["folder"] as? String {
                let url = URL(fileURLWithPath: path, isDirectory: true)
                try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
                NSWorkspace.shared.open(url)
            }
        case "reset": send("folder", id)
        case "forget": if alert("Забыть устройство и отменить его очередь?", confirm: "Забыть") { send("forget", id) }
        case "quit": NSApp.terminate(nil)
        default: send(cmd[0], id)
        }
    }
}

let app = NSApplication.shared
let delegate = Mostik()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
