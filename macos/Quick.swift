import AppKit
import Carbon
import ServiceManagement

// Удобства Mac: автозапуск при входе, файлы на значок в строке меню, глобальные горячие клавиши,
// заряд устройства в строке меню и предупреждение о низком заряде.

// MARK: - Автозапуск

enum LoginItem {
    static var supported: Bool {
        if #available(macOS 13, *) { return true }
        return false
    }
    /// Включён или ждёт подтверждения в «Объектах входа» (тогда он уже зарегистрирован).
    static var enabled: Bool {
        if #available(macOS 13, *) { return [.enabled, .requiresApproval].contains(SMAppService.mainApp.status) }
        return false
    }
    static var pending: Bool {
        if #available(macOS 13, *) { return SMAppService.mainApp.status == .requiresApproval }
        return false
    }
    /// Включить или выключить; nil — получилось, иначе причина.
    static func set(_ on: Bool) -> String? {
        guard #available(macOS 13, *) else { return "Нужна macOS 13 или новее" }
        do {
            if on {
                try SMAppService.mainApp.register()
            } else if [.enabled, .requiresApproval].contains(SMAppService.mainApp.status) {
                // Уже убран (например, в Системных настройках) — выключать нечего.
                try SMAppService.mainApp.unregister()
            }
        } catch {
            return error.localizedDescription
        }
        // macOS может попросить подтвердить в настройках «Объекты входа».
        if on && SMAppService.mainApp.status == .requiresApproval {
            SMAppService.openSystemSettingsLoginItems()
            return "Разрешите «Мостик» в Системных настройках → Основные → Объекты входа"
        }
        return nil
    }
}

// MARK: - Файлы на значок в строке меню

/// Прозрачный слой поверх кнопки в строке меню: принимает перетаскиваемые файлы, клики пропускает к кнопке.
final class StatusDropView: NSView {
    private let drop: ([String]) -> Void
    private weak var button: NSStatusBarButton?

    init(button: NSStatusBarButton, drop: @escaping ([String]) -> Void) {
        self.drop = drop
        self.button = button
        super.init(frame: button.bounds)
        autoresizingMask = [.width, .height]
        registerForDraggedTypes([.fileURL])
    }
    required init?(coder: NSCoder) { nil }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    private func files(_ info: NSDraggingInfo) -> [String] {
        let urls = info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        return urls.map(\.path).filter { path in
            var dir: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && !dir.boolValue
        }
    }
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard !files(sender).isEmpty else { return [] }
        button?.highlight(true)
        return .copy
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { button?.highlight(false) }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        button?.highlight(false)
        let paths = files(sender)
        guard !paths.isEmpty else { return false }
        // Выбор получателя — окно с вопросом: не держим им сеанс перетаскивания.
        DispatchQueue.main.async { [drop] in drop(paths) }
        return true
    }
}

// MARK: - Горячие клавиши

/// Глобальные сочетания через Carbon: работают в любой программе и не требуют Универсального доступа.
final class Hotkeys {
    struct Key {
        let id: UInt32
        let code: UInt32
        let title: String
    }
    /// ⌃⌥ + клавиша (коды kVK_ANSI_*: по месту клавиши, в любой раскладке).
    static let keys = [
        Key(id: 1, code: UInt32(kVK_ANSI_C), title: "⌃⌥C — отправить буфер Mac на устройство"),
        Key(id: 2, code: UInt32(kVK_ANSI_V), title: "⌃⌥V — забрать буфер устройства"),
        Key(id: 3, code: UInt32(kVK_ANSI_S), title: "⌃⌥S — отправить выделенное в Finder"),
        Key(id: 4, code: UInt32(kVK_ANSI_M), title: "⌃⌥M — быстрые действия: поиск по всему, что умеет «Мостик»"),
    ]
    static let signature = OSType(0x4D535448)
    private var refs: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?
    private let action: (UInt32) -> Void
    /// Сочетания, которые занял кто-то другой.
    private(set) var busy: [String] = []

    init(action: @escaping (UInt32) -> Void) {
        self.action = action
    }

    func setEnabled(_ on: Bool) {
        unregister()
        guard on else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let me = Unmanaged.passUnretained(self).toOpaque()
        InstallEventHandler(GetApplicationEventTarget(), { _, event, info in
            guard let event = event, let info = info else { return OSStatus(eventNotHandledErr) }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                                    MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr, id.signature == Hotkeys.signature else {
                return OSStatus(eventNotHandledErr)
            }
            let hotkeys = Unmanaged<Hotkeys>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { hotkeys.action(id.id) }
            return noErr
        }, 1, &spec, me, &handler)
        busy = []
        for k in Hotkeys.keys {
            var ref: EventHotKeyRef?
            // Исключительно: если сочетание уже занято другой программой, не делим его с ней, а сообщаем.
            let status = RegisterEventHotKey(k.code, UInt32(controlKey | optionKey), EventHotKeyID(signature: Hotkeys.signature, id: k.id),
                                             GetApplicationEventTarget(), OptionBits(kEventHotKeyExclusive), &ref)
            if status == noErr, let r = ref { refs.append(r) } else { busy.append(k.title) }
        }
    }

    private func unregister() {
        refs.forEach { UnregisterEventHotKey($0) }
        refs.removeAll()
        if let h = handler { RemoveEventHandler(h) }
        handler = nil
    }
}

/// Выделенные файлы в Finder (папки пропускаем). nil — Finder не ответил (обычно нет разрешения на управление им).
/// Не на главном потоке: в первый раз macOS ждёт ответа на вопрос о разрешении.
func finderSelection() -> [String]? {
    guard let text = runAppleScript("""
        if application id "com.apple.finder" is running then
        tell application id "com.apple.finder"
            set out to ""
            repeat with i in (get selection)
                try
                    set out to out & POSIX path of (i as alias) & linefeed
                end try
            end repeat
            return out
        end tell
        end if
        return ""
        """, timeout: 60) else { return nil }
    return text.split(separator: "\n").map(String.init).filter { path in
        var dir: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &dir) && !dir.boolValue
    }
}

// MARK: - Быстрый получатель и заряд

extension Model {
    /// Кому отправлять без вопроса: избранное устройство на связи, иначе единственное на связи.
    var quickTarget: Device? {
        let online = paired.filter(\.connected)
        let favorites = online.filter(\.favorite)
        // Несколько избранных на связи — не угадываем, спрашиваем.
        if favorites.count == 1 { return favorites[0] }
        return favorites.isEmpty && online.count == 1 ? online[0] : nil
    }

    /// Низкий (15 %) и критический (5 %) заряд: предупредить по одному разу за разряд (до зарядки или выше 25 %).
    func watchBattery() {
        for d in devices where d.paired && d.connected && d.battery >= 0 {
            // Зарядили (в том числе пока устройство было не на связи) — следующий разряд предупредим снова.
            if d.charging || d.battery > 25 || (lowBattery[d.id].map { d.battery > $0 } ?? false) {
                lowBattery[d.id] = nil
            } else if d.battery <= 15 && batteryWarn {
                let was = lowBattery[d.id]
                lowBattery[d.id] = d.battery
                if d.battery <= 5 && (was ?? 100) > 5 {
                    notify("«\(d.name)» почти разряжен: \(d.battery) %", "Поставьте на зарядку: устройство скоро выключится", urgent: true)
                } else if was == nil {
                    notify("«\(d.name)»: заряд \(d.battery) %", "Пора поставить на зарядку", urgent: true)
                }
            }
        }
    }
}
