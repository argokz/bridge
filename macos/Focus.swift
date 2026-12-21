import AppKit
import Foundation

// «Не беспокоить» вместе с телефоном (протокол mostik/13).
// Mac → телефон: состояние «Фокуса» читаем из ~/Library/DoNotDisturb/DB/Assertions.json (macOS не даёт другого
// способа без особого разрешения Apple), для этого «Мостику» нужен «Полный доступ к диску». Учитывается фокус,
// включённый вручную (из Пункта управления, сочетанием); фокус по расписанию в этом файле не виден.
// Телефон → Mac: включить «Фокус» программно нельзя — запускаем Команды пользователя «Мостик: фокус включён»
// и «Мостик: фокус выключен» (в каждой одно действие «Включить/выключить фокус»).

enum FocusFile {
    static let url = home.appendingPathComponent("Library/DoNotDisturb/DB/Assertions.json")

    /// nil — файл не прочитать (нет «Полного доступа к диску»).
    static func read() -> Bool? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return parse(data)
    }

    /// Фокус включён, если в каком-нибудь хранилище есть запись о его включении.
    static func parse(_ data: Data) -> Bool {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let stores = json["data"] as? [[String: Any]] else { return false }
        return stores.contains { !(($0["storeAssertionRecords"] as? [Any]) ?? []).isEmpty }
    }
}

/// Главный поток.
final class FocusSync {
    static let onShortcut = "Мостик: фокус включён"
    static let offShortcut = "Мостик: фокус выключен"
    /// Устройства, с которыми синхронизируется «Не беспокоить».
    private(set) var devices: Set<String>
    private var timer: Timer?
    private(set) var focused: Bool?
    private(set) var denied = false
    private var warned = false
    /// Отправить состояние Mac: кому, включён ли.
    private let send: ([String], Bool) -> Void
    private let notify: (String, String) -> Void
    /// Изменилось то, что показывает окно (доступ, устройства).
    var changed: () -> Void = {}

    init(send: @escaping ([String], Bool) -> Void, notify: @escaping (String, String) -> Void) {
        self.send = send
        self.notify = notify
        devices = Set(UserDefaults.standard.stringArray(forKey: "dndDevices") ?? [])
        restart()
    }

    func set(_ fp: String, _ on: Bool) {
        if on { devices.insert(fp) } else { devices.remove(fp) }
        UserDefaults.standard.set(Array(devices), forKey: "dndDevices")
        restart()
        // Ядро запоминает, кому повторять состояние при подключении: обновляем список и при выключении.
        // Новому устройству — текущее состояние сразу; остальным это не новость.
        if let f = focused { send(Array(devices), f) }
        changed()
    }

    private func restart() {
        timer?.invalidate()
        timer = nil
        guard !devices.isEmpty else { return }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in self?.poll() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        poll()
    }

    private func poll() {
        // Пока Команда меняет «Фокус» по просьбе телефона, о результате сообщит она сама.
        guard running == nil else { return }
        let now = FocusFile.read()
        if (now == nil) != denied {
            denied = now == nil
            changed()
        }
        guard let on = now, on != focused else { return }
        let first = focused == nil
        focused = on
        // При запуске не дёргаем телефон: сообщаем только перемены (и новым устройствам — при включении).
        if !first { send(Array(devices), on) }
    }

    /// Команда, которая сейчас выполняется, и что попросили после неё (быстрые переключения сливаются в одно).
    private var running: Bool?
    private var next: Bool?
    private let queue = DispatchQueue(label: "mostik.focus")

    /// Телефон включил или выключил «Не беспокоить».
    func remote(_ fp: String, _ on: Bool) {
        guard devices.contains(fp) else { return }
        if running != nil { next = on; return }
        guard on != focused else { return }
        run(on)
    }

    private func run(_ on: Bool) {
        running = on
        let name = on ? FocusSync.onShortcut : FocusSync.offShortcut
        queue.async {
            let status = shell("/usr/bin/shortcuts", ["run", name])
            let missing = status != 0 && !(shellOutput("/usr/bin/shortcuts", ["list"]) ?? "").split(separator: "\n").contains { $0 == name }
            // Что стало на самом деле (если файл читается), а не что просили.
            let real = FocusFile.read()
            DispatchQueue.main.async {
                self.running = nil
                if status == 0 {
                    self.warned = false
                    self.focused = real ?? on
                    // Ядру — новое состояние (его повторят при переподключении), другим телефонам — тоже.
                    // Телефон, который попросил, его уже знает и ничего не сделает.
                    self.send(Array(self.devices), self.focused!)
                } else if !self.warned {
                    self.warned = true
                    if missing {
                        self.notify("Создайте команду «\(name)»",
                                    "В «Командах» — новая команда с этим названием и действием «Включить/выключить фокус». Тогда «Не беспокоить» телефона будет включаться и на Mac.")
                    } else {
                        self.notify("Команда «\(name)» не сработала", "Код \(status). Запустите её один раз в «Командах» — macOS может спросить разрешение.")
                    }
                }
                if let n = self.next {
                    self.next = nil
                    if n != self.focused { self.run(n) }
                }
            }
        }
    }
}

/// Запустить программу и дождаться: код выхода (-1 — не запустилась).
private func shell(_ path: String, _ args: [String]) -> Int32 {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return -1 }
    p.waitUntilExit()
    return p.terminationStatus
}

private func shellOutput(_ path: String, _ args: [String]) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: path)
    p.arguments = args
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    guard (try? p.run()) != nil else { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    return String(data: data, encoding: .utf8)
}
