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
    static var enabled: Bool {
        if #available(macOS 13, *) { return SMAppService.mainApp.status == .enabled }
        return false
    }
    /// Включить или выключить; nil — получилось, иначе причина.
    static func set(_ on: Bool) -> String? {
        guard #available(macOS 13, *) else { return "Нужна macOS 13 или новее" }
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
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
        drop(paths)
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
    ]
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
            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil,
                              MemoryLayout<EventHotKeyID>.size, nil, &id)
            let hotkeys = Unmanaged<Hotkeys>.fromOpaque(info).takeUnretainedValue()
            DispatchQueue.main.async { hotkeys.action(id.id) }
            return noErr
        }, 1, &spec, me, &handler)
        busy = []
        for k in Hotkeys.keys {
            var ref: EventHotKeyRef?
            let status = RegisterEventHotKey(k.code, UInt32(controlKey | optionKey), EventHotKeyID(signature: OSType(0x4D535448), id: k.id),
                                             GetApplicationEventTarget(), 0, &ref)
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

/// Выделенные файлы в Finder (папки пропускаем). Не на главном потоке: AppleScript.
func finderSelection() -> [String] {
    let text = runAppleScript("""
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
        """) ?? ""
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
        return online.first(where: \.favorite) ?? (online.count == 1 ? online.first : nil)
    }

    /// Низкий заряд: предупредить один раз за разряд (до зарядки или выше 25 %).
    func watchBattery() {
        for d in devices where d.paired && d.connected && d.battery >= 0 {
            if d.charging || d.battery > 25 {
                lowBattery.remove(d.id)
            } else if d.battery <= 15 && !lowBattery.contains(d.id) && batteryWarn {
                lowBattery.insert(d.id)
                notify("«\(d.name)»: заряд \(d.battery) %", "Пора поставить на зарядку")
            }
        }
    }
}
