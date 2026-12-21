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
    private var warnedShortcut = false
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
        // Новому устройству — текущее состояние сразу; выключенное больше ничего не получит.
        if on, let f = focused { send(Array(devices), f) }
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

    /// Телефон включил или выключил «Не беспокоить».
    func remote(_ fp: String, _ on: Bool) {
        guard devices.contains(fp), on != focused else { return }
        let name = on ? FocusSync.onShortcut : FocusSync.offShortcut
        DispatchQueue.global(qos: .userInitiated).async {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/shortcuts")
            p.arguments = ["run", name]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            let ok = (try? p.run()) != nil && { p.waitUntilExit(); return p.terminationStatus == 0 }()
            DispatchQueue.main.async {
                // Состояние Mac считаем новым: опрос не будет отправлять его обратно на телефон.
                if ok { self.focused = on } else if !self.warnedShortcut {
                    self.warnedShortcut = true
                    self.notify("Создайте команду «\(name)»",
                                "В «Командах» — новая команда с этим названием и действием «Включить/выключить фокус». Тогда «Не беспокоить» телефона будет включаться и на Mac.")
                }
            }
        }
    }
}
