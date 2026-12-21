import AppKit
import Foundation

// Автоматизация: адреса mostik:// (для «Команд», Raycast, Alfred, ссылок) и команды AppleScript.
//
// Адреса (to — имя устройства или начало его ID; без него — быстрый получатель):
//   mostik://send?text=Привет&to=Pixel     текст в буфер устройства
//   mostik://send?url=https://…             ссылка — откроется на устройстве
//   mostik://send?file=/путь&file=/путь2    файлы (с подтверждением)
//   mostik://clipboard                      буфер Mac на устройство (с подтверждением)
//   mostik://request                        забрать буфер устройства (подтверждается на нём)
//   mostik://ring                           найти устройство
// Адрес может открыть любая веб-страница, поэтому всё, что уходит на устройство, — только после вопроса
// с показом содержимого («Отмена» по умолчанию); пока висит один вопрос, новые адреса не принимаются.
//
// AppleScript (словарь macos/Mostik.sdef): send files, send text, send clipboard, device names.
// Сценарии запускает сам пользователь — без вопросов.

enum Automation {
    static let actions: Set<String> = ["send", "clipboard", "request", "ring"]
    /// Висит вопрос — новые адреса не принимаем (страница не завалит экран окнами).
    private static var busy = false
    private static var last: Date = .distantPast

    /// Вопрос для действий по адресу: «Отмена» — кнопка по умолчанию, чтобы случайный Return ничего не отправил.
    static func ask(_ text: String, _ button: String, info: String) -> Bool {
        busy = true
        defer { busy = false }
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = text
        a.informativeText = info
        a.addButton(withTitle: button)
        a.addButton(withTitle: "Отмена")
        a.buttons[0].keyEquivalent = ""
        a.buttons[1].keyEquivalent = "\r"
        return a.runModal() == .alertFirstButtonReturn
    }

    /// Обычные файлы по адресу: путь без «..» и ссылок, без устройств и каналов (/dev/zero и т. п.).
    static func regularFiles(_ raw: [String]) -> [String] {
        raw.compactMap { p in
            let url = URL(fileURLWithPath: (p as NSString).expandingTildeInPath).standardizedFileURL.resolvingSymlinksInPath()
            return (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true ? url.path : nil
        }
    }
    /// Устройство по имени или началу ID; без имени — быстрый получатель.
    static func device(_ model: Model, _ name: String?) -> Result<Device, DeskError> {
        let wanted = (name ?? "").trimmingCharacters(in: .whitespaces)
        // Имя из адреса может быть чем угодно: в сообщениях показываем коротко.
        let shown = wanted.count > 30 ? String(wanted.prefix(30)) + "…" : wanted
        if wanted.isEmpty {
            if let d = model.quickTarget { return .success(d) }
            return .failure(DeskError(model.paired.contains(where: \.connected)
                ? "Укажите устройство (to) или отметьте одно избранным (★)" : "Нет устройства на связи"))
        }
        let lower = wanted.lowercased()
        let match = model.paired.filter { $0.name.lowercased() == lower || (lower.count >= 4 && $0.id.hasPrefix(lower)) }
        guard let d = match.first(where: \.connected) ?? match.first else { return .failure(DeskError("Нет устройства «\(shown)»")) }
        return .success(d)
    }

    /// mostik://… На главном потоке.
    static func open(_ url: URL, _ app: Mostik) {
        let model = app.model
        guard url.scheme?.lowercased() == "mostik", let parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }
        let items = parts.queryItems ?? []
        func value(_ k: String) -> String? { items.first { $0.name == k }?.value }
        let action = (url.host ?? "").lowercased()
        func fail(_ text: String) { model.notify("Мостик · адрес mostik://", text) }
        guard actions.contains(action) else { return fail("Неизвестная команда: send, clipboard, request, ring") }
        // Пока висит вопрос или адреса сыплются чаще раза в секунду — пропускаем.
        guard !busy, Date().timeIntervalSince(last) > 1 else { return }
        last = Date()
        let target = device(model, value("to"))
        guard case .success(let d) = target else {
            if case .failure(let e) = target { fail(e.message) }
            return
        }
        switch action {
        case "send":
            if let text = value("text"), !text.isEmpty {
                guard d.connected else { return fail("«\(d.name)» не на связи") }
                guard ask("Положить текст в буфер «\(d.name)»?", "Отправить", info: String(text.prefix(300))) else { return }
                model.send("clip", d.id, text)
                model.notify("Текст → «\(d.name)»", String(text.prefix(80)))
            } else if let link = value("url") {
                guard link.hasPrefix("https://") || link.hasPrefix("http://"), !link.contains(where: \.isWhitespace) else { return fail("Это не веб-ссылка") }
                guard d.connected else { return fail("«\(d.name)» не на связи") }
                guard ask("Открыть ссылку на «\(d.name)»?", "Отправить", info: String(link.prefix(300))) else { return }
                model.send("url", d.id, link)
            } else {
                let files = regularFiles(items.filter { $0.name == "file" }.compactMap(\.value))
                guard !files.isEmpty else { return fail("Нечего отправлять: нужен text, url или file") }
                guard files.count <= 10 else { return fail("По адресу — не больше 10 файлов за раз") }
                // Полные пути всех файлов: по одному имени не понять, что именно уходит.
                let list = files.map { ($0 as NSString).abbreviatingWithTildeInPath }.joined(separator: "\n")
                guard ask("Отправить на «\(d.name)» файлов: \(files.count)?", "Отправить", info: list) else { return }
                model.sendFiles(d.id, files)
            }
        case "clipboard":
            guard d.connected else { return fail("«\(d.name)» не на связи") }
            let preview = NSPasteboard.general.string(forType: .string).map { String($0.prefix(300)) } ?? "Картинка из буфера"
            guard ask("Отправить буфер Mac на «\(d.name)»?", "Отправить", info: preview) else { return }
            if !model.clipboard(d.id, quiet: true) { fail("В буфере нет текста или картинки") }
        case "request":
            guard d.connected else { return fail("«\(d.name)» не на связи") }
            model.send("request", d.id)
        case "ring":
            guard d.connected else { return fail("«\(d.name)» не на связи") }
            model.send("ring", d.id)
        default:
            break
        }
    }
}

// MARK: - AppleScript

/// Общая часть команд: модель приложения и устройство из параметра «to».
class MostikCommand: NSScriptCommand {
    var model: Model? { (NSApp.delegate as? Mostik)?.model }

    func target() -> Device? {
        guard let model = model else { return fail("«Мостик» ещё запускается") }
        switch Automation.device(model, evaluatedArguments?["to"] as? String) {
        case .success(let d): return d
        case .failure(let e): return fail(e.message)
        }
    }

    func fail<T>(_ text: String) -> T? {
        scriptErrorNumber = -10000
        scriptErrorString = text
        return nil
    }
}

@objc(MostikSendFiles)
final class MostikSendFiles: MostikCommand {
    override func performDefaultImplementation() -> Any? {
        let urls: [URL]
        if let list = directParameter as? [URL] { urls = list } else if let one = directParameter as? URL { urls = [one] } else { urls = [] }
        let files = urls.map(\.path).filter { p in
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: p, isDirectory: &dir) && !dir.boolValue
        }
        guard !files.isEmpty else { return fail("Нет файлов (папки не отправляются)") as Bool? }
        guard let d = target(), let model = model else { return false }
        model.sendFiles(d.id, files)
        return true
    }
}

@objc(MostikSendText)
final class MostikSendText: MostikCommand {
    override func performDefaultImplementation() -> Any? {
        guard let text = directParameter as? String, !text.isEmpty else { return fail("Пустой текст") as Bool? }
        guard let d = target(), let model = model else { return false }
        guard d.connected else { return fail("«\(d.name)» не на связи") as Bool? }
        model.send("clip", d.id, text)
        return true
    }
}

@objc(MostikSendClipboard)
final class MostikSendClipboard: MostikCommand {
    override func performDefaultImplementation() -> Any? {
        guard let d = target(), let model = model else { return false }
        guard d.connected else { return fail("«\(d.name)» не на связи") as Bool? }
        guard model.clipboard(d.id, quiet: true) else { return fail("В буфере нет текста или картинки") as Bool? }
        return true
    }
}

@objc(MostikDeviceNames)
final class MostikDeviceNames: MostikCommand {
    override func performDefaultImplementation() -> Any? {
        model?.paired.map(\.name) ?? []
    }
}
