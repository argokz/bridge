import AppKit
import Foundation

// «Экран устройства»: окно scrcpy с управлением мышью и клавиатурой (как daemon/src/screen.rs в Linux).
// Подключение — отладка Android по Wi-Fi (adb tcpip). Если её ещё нет, но устройство подключено кабелем,
// включаем её один раз через USB (до перезагрузки устройства). Доступ получают только компьютеры,
// чей ключ ADB устройство уже разрешило.

struct ScreenError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Только Android отдаёт экран через scrcpy: у компьютеров «Мостика» модель — «Linux» или «macOS».
func isAndroid(_ d: Device) -> Bool { !["Linux", "macOS"].contains(d.model) }

/// Читает трубу по мере поступления и знает, когда она закрылась. На конце трубы обработчик снимается сразу:
/// иначе FileHandle вызывает его снова и снова с пустыми данными и занимает ядро процессора.
final class PipeReader {
    let pipe = Pipe()
    private let lock = NSLock()
    private var data = Data()
    private let limit: Int
    private let eof = DispatchSemaphore(value: 0)

    init(limit: Int = .max) {
        self.limit = limit
        pipe.fileHandleForReading.readabilityHandler = { [weak self] h in
            let chunk = h.availableData
            guard let self = self else { h.readabilityHandler = nil; return }
            if chunk.isEmpty {
                h.readabilityHandler = nil
                self.eof.signal()
                return
            }
            self.lock.lock()
            self.data.append(chunk)
            if self.data.count > self.limit { self.data.removeFirst(self.data.count - self.limit) }
            self.lock.unlock()
        }
    }
    /// Дождаться конца трубы, но не дольше seconds: сервер adb, запущенный первым вызовом,
    /// может унаследовать трубу и держать её открытой. Затем перестать читать.
    func finish(within seconds: Double) -> String {
        _ = eof.wait(timeout: .now() + seconds)
        pipe.fileHandleForReading.readabilityHandler = nil
        lock.lock(); defer { lock.unlock() }
        return String(decoding: data, as: UTF8.self)
    }
}

enum ScreenState { case connecting, open }

final class Screens {
    static let adbPort = 5555
    /// Окна scrcpy по устройствам. Всё состояние — только на главном потоке.
    private var running: [String: Process] = [:]
    /// Поиск устройства отменён кнопкой «Отмена»: найденное окно не открываем.
    private var cancelled: Set<String> = []
    /// Окна, которые закрыли мы сами: их быстрый выход — не ошибка.
    private var closing: Set<String> = []
    private let changed: ([String: ScreenState]) -> Void
    private let notify: (String, String) -> Void
    /// Подключаются (поиск устройства может занять больше минуты) или открыты.
    private var states: [String: ScreenState] = [:] { didSet { changed(states) } }

    init(changed: @escaping ([String: ScreenState]) -> Void, notify: @escaping (String, String) -> Void) {
        self.changed = changed
        self.notify = notify
    }

    // MARK: Программы

    /// Где искать: Android SDK (тот же adb, что у Android Studio, — как в Linux), затем Homebrew и PATH.
    /// У приложений из Finder в PATH только системные каталоги.
    static var searchPath: [String] {
        let env = ProcessInfo.processInfo.environment
        let sdk = [env["ANDROID_HOME"], env["ANDROID_SDK_ROOT"], home.appendingPathComponent("Library/Android/sdk").path]
            .compactMap { $0 }.filter { !$0.isEmpty }.map { ($0 as NSString).appendingPathComponent("platform-tools") }
        let path = (env["PATH"] ?? "").split(separator: ":").map(String.init)
        var seen = Set<String>()
        return (sdk + ["/opt/homebrew/bin", "/usr/local/bin"] + path).filter { seen.insert($0).inserted }
    }
    /// Переменная окружения (MOSTIK_ADB, MOSTIK_SCRCPY) берётся как есть: опечатка даст ошибку, а не другую программу.
    static func tool(_ name: String, override: String) -> String? {
        if let p = ProcessInfo.processInfo.environment[override], !p.isEmpty { return p }
        return searchPath.map { ($0 as NSString).appendingPathComponent(name) }.first { FileManager.default.isExecutableFile(atPath: $0) }
    }
    /// Тот же adb передаём scrcpy, чтобы не было двух серверов разных версий.
    static var adb: String? { tool("adb", override: "MOSTIK_ADB") }
    static var scrcpy: String? { tool("scrcpy", override: "MOSTIK_SCRCPY") }
    static var environment: [String: String] {
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = searchPath.joined(separator: ":")
        if let adb = adb { env["ADB"] = adb }
        return env
    }

    /// Запустить adb и дождаться выхода (не конца трубы: её может держать сервер adb).
    static func run(_ args: [String], _ seconds: Double) throws -> String {
        guard let adb = adb else { throw ScreenError("adb не найден: brew install --cask android-platform-tools") }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: adb)
        p.arguments = args
        p.environment = environment
        p.standardInput = FileHandle.nullDevice
        let out = PipeReader()
        p.standardOutput = out.pipe
        p.standardError = out.pipe
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        try p.run()
        if done.wait(timeout: .now() + seconds) == .timedOut {
            p.terminate()
            _ = out.finish(within: 0)
            throw ScreenError("adb не ответил")
        }
        return out.finish(within: 0.3)
    }

    static func ready(_ serial: String) -> Bool {
        (try? run(["-s", serial, "get-state"], 4))?.trimmingCharacters(in: .whitespacesAndNewlines) == "device"
    }
    /// Сравнение моделей: «HUAWEI TGR-W09» ↔ «TGR_W09» из `adb devices -l`.
    static func norm(_ s: String) -> String { String(s.filter { $0.isASCII && ($0.isLetter || $0.isNumber) }).uppercased() }

    /// Найти устройство: сначала по Wi-Fi, иначе по кабелю (и включить Wi-Fi-отладку). Возвращает serial для scrcpy.
    static func find(addr: String, model: String) throws -> String {
        let wifi = addr.isEmpty ? "" : "\(addr):\(adbPort)"
        if !wifi.isEmpty {
            if ready(wifi) { return wifi }
            _ = try? run(["connect", wifi], 5)
            if ready(wifi) { return wifi }
        }
        let list = try run(["devices", "-l"], 5)
        let want = norm(model)
        let usb = list.split(separator: "\n").compactMap { line -> String? in
            let parts = line.split(whereSeparator: \.isWhitespace).map(String.init)
            guard parts.count > 2, parts[1] == "device", parts.contains(where: { $0.hasPrefix("usb:") }) else { return nil }
            guard let m = parts.first(where: { $0.hasPrefix("model:") }).map({ norm(String($0.dropFirst(6))) }),
                  !want.isEmpty, !m.isEmpty, want.contains(m) || m.contains(want) else { return nil }
            return parts[0]
        }.first
        guard let cable = usb else {
            if list.contains("unauthorized") {
                throw ScreenError("Разрешите отладку на экране устройства («Разрешить отладку по USB») и повторите.")
            }
            throw ScreenError("Нет отладки по Wi-Fi. Подключите устройство кабелем один раз (с включённой «Отладкой по USB») и повторите — дальше будет работать по Wi-Fi до перезагрузки.")
        }
        if !wifi.isEmpty {
            // Wi-Fi-отладка живёт до перезагрузки устройства; доступ всё равно только для доверенных ключей adb.
            _ = try? run(["-s", cable, "tcpip", String(adbPort)], 8)
            for _ in 0..<6 {
                Thread.sleep(forTimeInterval: 0.7)
                _ = try? run(["connect", wifi], 4)
                if ready(wifi) { return wifi }
            }
        }
        // Не вышло по Wi-Fi — показываем по кабелю.
        return cable
    }

    // MARK: Окно

    /// Открыть экран устройства. Уже открыт — вывести окно scrcpy вперёд.
    func open(_ d: Device) {
        if let p = running[d.id], p.isRunning {
            // Из меню в строке меню «Мостик» не активен: без этого macOS не отдаст фокус окну scrcpy.
            NSApp.activate(ignoringOtherApps: true)
            NSRunningApplication(processIdentifier: p.processIdentifier)?.activate(options: [.activateIgnoringOtherApps])
            return
        }
        guard states[d.id] == nil else { return }
        guard let scrcpy = Screens.scrcpy else {
            notify("«\(d.name)»: экран не открыт", "scrcpy не установлен: brew install scrcpy")
            return
        }
        cancelled.remove(d.id)
        states[d.id] = .connecting
        let (id, name, addr, model) = (d.id, d.name, d.addr, d.model)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = Result { try Screens.find(addr: addr, model: model) }
            DispatchQueue.main.async {
                if self.cancelled.remove(id) != nil { return }
                switch result {
                case .success(let serial): self.launch(scrcpy, serial, id, name)
                case .failure(let error): self.fail(id, name, error.localizedDescription)
                }
            }
        }
    }
    /// Закрыть окно или отменить поиск устройства.
    func close(_ id: String) {
        if let p = running[id], p.isRunning {
            closing.insert(id)
            p.terminate()
        } else if states[id] == .connecting {
            cancelled.insert(id)
            states[id] = nil
        }
    }

    private func fail(_ id: String, _ name: String, _ reason: String) {
        running[id] = nil
        states[id] = nil
        notify("«\(name)»: экран не открыт", reason)
    }
    private func launch(_ scrcpy: String, _ serial: String, _ id: String, _ name: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: scrcpy)
        // Звук остаётся на устройстве; экран не гаснет, пока окно открыто. Горячие клавиши scrcpy — с Option.
        p.arguments = ["-s", serial, "--no-audio", "--shortcut-mod=lalt,ralt", "--window-title=\(name) · Мостик",
                       "--stay-awake", "--max-size=2400", "--video-bit-rate=12M", "--max-fps=60"]
        p.environment = Screens.environment
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        // Журнал scrcpy читаем всё время работы (иначе полная труба остановит его), храним только хвост.
        let log = PipeReader(limit: 16_384)
        p.standardError = log.pipe
        let started = Date()
        p.terminationHandler = { proc in
            // Последнюю строку с ERROR scrcpy пишет перед самым выходом: дочитываем трубу до конца.
            let text = log.finish(within: 0.5)
            let quick = Date().timeIntervalSince(started) < 5
            let ok = proc.terminationReason == .exit && proc.terminationStatus == 0
            DispatchQueue.main.async {
                guard self.running[id] === proc else { return }
                let ours = self.closing.remove(id) != nil
                // Упал сразу (в том числе по сигналу) — покажем причину. Закрыли окно — просто убираем.
                if quick && !ok && !ours {
                    let line = text.split(separator: "\n").last { $0.contains("ERROR") }.map(String.init) ?? "scrcpy завершился"
                    self.fail(id, name, line)
                } else {
                    self.running[id] = nil
                    self.states[id] = nil
                }
            }
        }
        do {
            try p.run()
            running[id] = p
            states[id] = .open
        } catch {
            fail(id, name, "scrcpy не запустился: \(error.localizedDescription)")
        }
    }
}
