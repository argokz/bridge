import AppKit
import OSLog
import Security
import SwiftUI
import UserNotifications

// «Диагностика»: что мешает «Мостику» на этом Mac и с каждым устройством — словами и с кнопкой, где это чинится.
// Отчёт для разработчика — текстом в буфер: без адресов, кодов и содержимого.

enum CheckLevel: String {
    case ok, info, warn, bad
    var icon: String {
        ["ok": "checkmark.circle.fill", "info": "info.circle", "warn": "exclamationmark.triangle.fill", "bad": "xmark.octagon.fill"][rawValue]!
    }
    var color: Color { [.ok: .green, .info: .secondary, .warn: .orange, .bad: .red][self]! }
    /// Знак в текстовом отчёте.
    var mark: String { ["ok": "[+]", "info": "[ ]", "warn": "[!]", "bad": "[x]"][rawValue]! }
}

/// Куда ведёт кнопка строки.
enum CheckFix: Equatable {
    case privacy(String), notifications, firewall, restart, refresh, page(Page, SettingsTab = .mac)
    var title: String {
        switch self {
        case .restart: return "Перезапустить"
        case .refresh: return "Найти"
        default: return "Открыть"
        }
    }
}

struct Check {
    var level: CheckLevel
    var title: String
    var text: String
    var fix: CheckFix?
    init(_ level: CheckLevel, _ title: String, _ text: String = "", fix: CheckFix? = nil) {
        self.level = level
        self.title = title
        self.text = text
        self.fix = fix
    }
}

/// То, что узнаётся не сразу или вне Model. nil — ещё не знаем.
struct DiagState: Equatable {
    /// На диске лежит сборка новее запущенной.
    var newBuild = false
    var notifications: UNAuthorizationStatus?
    /// Брандмауэр блокирует все входящие подключения.
    var firewallBlocks: Bool?
    /// Подпись ad-hoc: разрешения macOS слетят после пересборки.
    var adhoc: Bool?
}

/// Запущенная сборка и та, что лежит на диске: install.sh заменяет программу, но не перезапускает её.
enum Build {
    private static func modified() -> Date? {
        // Подпись ставится последней: к этому времени новая сборка уже целиком на месте.
        let path = Bundle.main.bundlePath + "/Contents/_CodeSignature/CodeResources"
        return try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate] as? Date
    }
    /// Время подписи при запуске (первое обращение — из Model.start).
    static let started = modified()
    static var replaced: Bool {
        guard let was = started, let now = modified() else { return false }
        return now > was
    }
    static var version: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let v = info["CFBundleShortVersionString"] as? String ?? "?"
        return v + ((info["MostikCommit"] as? String).map { " (\($0))" } ?? "")
    }

    /// Закрыть «Мостик» и открыть заново: новую копию запускает отдельная оболочка, когда эта закончится.
    static func restart() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "n=0; while kill -0 \"$1\" 2>/dev/null && [ $n -lt 100 ]; do sleep 0.2; n=$((n+1)); done; exec /usr/bin/open \"$2\"",
                       "sh", "\(ProcessInfo.processInfo.processIdentifier)", Bundle.main.bundlePath]
        do { try p.run() } catch {
            alert("Не удалось перезапустить: \(error.localizedDescription). Закройте «Мостик» и откройте его снова.")
            return
        }
        NSApp.terminate(nil)
    }

    static func adhoc() -> Bool? {
        var code: SecCode?
        var file: SecStaticCode?
        var info: CFDictionary?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let c = code,
              SecCodeCopyStaticCode(c, [], &file) == errSecSuccess, let f = file,
              SecCodeCopySigningInformation(f, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let flags = (info as? [String: Any])?[kSecCodeInfoFlags as String] as? UInt32 else { return nil }
        return flags & SecCodeSignatureFlags.adhoc.rawValue != 0
    }

    static func firewallBlocks() -> Bool? {
        let p = Process(), out = Pipe()
        p.executableURL = URL(fileURLWithPath: "/usr/libexec/ApplicationFirewall/socketfilterfw")
        p.arguments = ["--getblockall"]
        p.standardOutput = out
        p.standardError = FileHandle.nullDevice
        guard (try? p.run()) != nil else { return nil }
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.lowercased() ?? ""
        p.waitUntilExit()
        // «…block all state set to disabled.» / «…set to enabled.»; незнакомый ответ — не гадаем.
        return text.contains("disabled") ? false : text.contains("enabled") ? true : nil
    }
}

extension Model {
    /// Быстро: только сверка файла программы (при каждом возвращении в «Мостик»).
    func refreshBuild() {
        if diag.newBuild != Build.replaced { diag.newBuild = Build.replaced }
    }

    func refreshDiagnostics() {
        refreshBuild()
        refreshPermissions()
        // Задержку служба присылает только с событиями: просим свежую.
        if hostReady { send("state") }
        UNUserNotificationCenter.current().getNotificationSettings { s in
            DispatchQueue.main.async { if self.diag.notifications != s.authorizationStatus { self.diag.notifications = s.authorizationStatus } }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let blocks = Build.firewallBlocks(), adhoc = Build.adhoc()
            DispatchQueue.main.async {
                if self.diag.firewallBlocks != blocks { self.diag.firewallBlocks = blocks }
                if self.diag.adhoc != adhoc { self.diag.adhoc = adhoc }
            }
        }
    }

    func apply(_ fix: CheckFix, _ nav: Navigation) {
        switch fix {
        case .privacy(let pane): openPrivacy(pane)
        case .notifications: NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.notifications")!)
        case .firewall: NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Firewall")!)
        case .restart: Build.restart()
        case .refresh: send("refresh")
        case .page(let p, let tab):
            nav.page = p
            if p == .settings { nav.settings = tab }
        }
    }

    /// Этот Mac: сборка, сеть, разрешения.
    var macChecks: [Check] {
        var out: [Check] = []
        if diag.newBuild {
            out.append(Check(.bad, "Работает старая сборка", "На диске уже новая, но запущена прежняя. Перезапустите «Мостик».", fix: .restart))
        } else {
            out.append(Check(.ok, "Сборка \(Build.version)"))
        }
        if !hostReady { out.append(Check(.bad, "Служба не отвечает", "Сеть и устройства не работают. Перезапустите «Мостик».", fix: .restart)) }
        if diag.firewallBlocks == true {
            out.append(Check(.bad, "Брандмауэр блокирует входящие подключения", "Устройства не смогут подключиться к Mac: выключите «Блокировать все входящие подключения».", fix: .firewall))
        }
        if hostReady && !devices.contains(where: { $0.connected || !$0.paired }) {
            out.append(Check(.warn, "В сети никого не видно", "Проверьте, что устройства в той же Wi‑Fi (не гостевой) и на них открыт «Мостик», а «Мостику» на Mac разрешена «Локальная сеть».",
                             fix: .privacy("Privacy_LocalNetwork")))
        }
        let mouse = edgeOn && !edgeSides.isEmpty || !edgeAccept.isEmpty
        out.append(permissions.accessibility ? Check(.ok, "Универсальный доступ")
                   : Check(mouse ? .bad : .warn, "Нет «Универсального доступа»", "Не работают общая мышь и касания второго экрана.", fix: .privacy("Privacy_Accessibility")))
        out.append(permissions.screen ? Check(.ok, "Запись экрана")
                   : Check(.warn, "Нет «Записи экрана»", "Планшет не покажет экран Mac. После выдачи перезапустите «Мостик».", fix: .privacy("Privacy_ScreenCapture")))
        out.append(permissions.disk ? Check(.ok, "Полный доступ к диску")
                   : Check(dndDevices.isEmpty ? .info : .bad, "Нет «Полного доступа к диску»", "Нужен только для «Не беспокоить» вместе с телефоном.", fix: .privacy("Privacy_AllFiles")))
        switch diag.notifications {
        case .denied: out.append(Check(.bad, "Уведомления выключены", "Не видны уведомления телефона, звонки и принятые файлы.", fix: .notifications))
        case .notDetermined: out.append(Check(.warn, "Уведомления не разрешены", "macOS ещё не получила ответа на вопрос об уведомлениях.", fix: .notifications))
        case .some: out.append(Check(.ok, "Уведомления"))
        case nil: break
        }
        if !hotkeysBusy.isEmpty && hotkeysOn {
            out.append(Check(.warn, "Горячие клавиши заняты другой программой", hotkeysBusy.joined(separator: ", "), fix: .page(.settings)))
        }
        if diag.adhoc == true {
            out.append(Check(.warn, "Временная подпись", "Разрешения macOS слетят после следующей сборки. Один раз запустите macos/make-signing-cert.sh и соберите заново."))
        }
        return out
    }

    /// Одно устройство: связь, сборка, общая мышь, экран.
    func checks(_ d: Device) -> [Check] {
        guard d.connected else {
            return [Check(.warn, "Не на связи", "Откройте «Мостик» на устройстве и проверьте, что оно в той же сети. Файлы подождут в очереди.", fix: .refresh)]
        }
        let pc = !isAndroid(d)
        var out = [d.rtt > 150 ? Check(.warn, "Медленная связь: \(d.rtt) мс", "Мышь, экран и звук будут запаздывать: подойдите ближе к роутеру или перейдите на Wi‑Fi 5 ГГц.")
                   : Check(.ok, "На связи", "Задержка \(d.rtt) мс")]
        if !d.screen {
            out.append(Check(.warn, "Старая сборка «Мостика» \(pc ? "на компьютере" : "на устройстве")",
                             pc ? "Общая мышь с этим компьютером может не работать: обновите там «Мостик»."
                             : "Нет экрана без отладки; обновите «Мостик» на устройстве."))
        }
        out.append(mouseCheck(d, pc))
        if pc && edgeAccept.contains(d.id) {
            out.append(permissions.accessibility ? Check(.ok, "Может управлять этим Mac")
                       : Check(.bad, "Не сможет управлять этим Mac", "Разрешено, но у «Мостика» нет «Универсального доступа».", fix: .privacy("Privacy_Accessibility")))
        }
        if dndDevices.contains(d.id) && !permissions.disk {
            out.append(Check(.bad, "«Не беспокоить» работает только с телефона на Mac", "Чтобы Mac сообщал о своём «Фокусе», нужен «Полный доступ к диску».", fix: .privacy("Privacy_AllFiles")))
        }
        return out
    }

    private func mouseCheck(_ d: Device, _ pc: Bool) -> Check {
        guard let side = edgeSide(d.id) else {
            return Check(.info, "Общая мышь не настроена", "Поставьте устройство к краю экрана: Настройки → Мышь и клавиатура.", fix: .page(.settings, .mouse))
        }
        if !edgeOn { return Check(.info, "Общая мышь выключена на этом Mac", "Включается в настройках: «Мышь и клавиатура».", fix: .page(.settings, .mouse)) }
        if edgeActive == d.id { return Check(.ok, "Мышь сейчас \(pc ? "на том компьютере" : "на устройстве")") }
        if edgeDenied || !permissions.accessibility {
            return Check(.bad, "Мышь не перейдёт", "У «Мостика» на этом Mac нет «Универсального доступа».", fix: .privacy("Privacy_Accessibility"))
        }
        if desks[d.id] != nil { return Check(.info, "Общая мышь ждёт", "Устройство сейчас показывает экран Mac: курсор на нём и так есть.") }
        if edgeReady.contains(d.id) { return Check(.ok, "Общая мышь готова", "Край: \(side.title.lowercased())") }
        guard let why = edgeIssues[d.id] else { return Check(.info, "Общая мышь подключается…") }
        let text = EdgeIssue.text(why, pc: pc)
        return Check(["locked", "busy", "blocked"].contains(why) ? .info : .bad, "Мышь не перейдёт", text.prefix(1).uppercased() + text.dropFirst() + ".")
    }

    /// Текст отчёта (без журнала).
    var diagnosticsText: String {
        func lines(_ list: [Check]) -> [String] { list.map { "\($0.level.mark) \($0.title)" + ($0.text.isEmpty ? "" : " — \($0.text)") } }
        let v = ProcessInfo.processInfo.operatingSystemVersion
        #if arch(arm64)
        let arch = "Apple Silicon"
        #else
        let arch = "Intel"
        #endif
        var out = ["«Мостик» для Mac \(Build.version) · macOS \(v.majorVersion).\(v.minorVersion).\(v.patchVersion) · \(arch)", ""]
        out += lines(macChecks)
        for d in paired { out += ["", "\(d.name) (\(d.model))"] + lines(checks(d)) }
        return out.joined(separator: "\n")
    }
}

/// Журнал этого запуска: переходы мыши и отказы (нажатий клавиш в нём нет). Медленно — не на главном потоке.
func recentLog(minutes: Double = 30, limit: Int = 80) -> [String] {
    guard let store = try? OSLogStore(scope: .currentProcessIdentifier),
          let entries = try? store.getEntries(at: store.position(date: Date().addingTimeInterval(-minutes * 60)),
                                              matching: NSPredicate(format: "subsystem == %@", "dev.mostik.mac")) else { return [] }
    let f = DateFormatter()
    f.dateFormat = "HH:mm:ss"
    return entries.compactMap { e in (e as? OSLogEntryLog).map { f.string(from: $0.date) + " " + $0.composedMessage } }.suffix(limit)
}

struct CheckRow: View {
    @EnvironmentObject var m: Model
    @EnvironmentObject var nav: Navigation
    let c: Check
    let last: Bool
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: c.level.icon).frame(width: 22).foregroundColor(c.level.color)
                VStack(alignment: .leading, spacing: 2) {
                    Text(c.title)
                    if !c.text.isEmpty {
                        Text(c.text).font(.caption).foregroundColor(.secondary).fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 12)
                if let fix = c.fix { Button(fix.title) { m.apply(fix, nav) } }
            }
            .padding(.horizontal, 12).padding(.vertical, 9)
            if !last { Divider().padding(.leading, 46) }
        }
    }
}

struct DiagnosticsPage: View {
    @EnvironmentObject var m: Model
    @State private var copying = false
    @State private var copied = false
    /// Разрешения меняют в Системных настройках, а блокировку и отказы — на устройствах: сверяемся, пока страница открыта.
    /// @State: иначе каждое изменение Model заводило бы отсчёт заново.
    @State private var timer = Timer.publish(every: 5, on: .main, in: .common).autoconnect()

    var body: some View {
        PageScroll {
            Card(title: "Этот Mac", header: {
                Button(copying ? "Собираю…" : copied ? "Скопировано" : "Скопировать отчёт") { copy() }.disabled(copying)
                    .help("Проверки и журнал за полчаса. В отчёте есть имена устройств; адресов, кодов и содержимого нет.")
            }) { rows(m.macChecks) }
            ForEach(m.paired) { d in Card(title: d.name, subtitle: d.model) { rows(m.checks(d)) } }
            if m.paired.isEmpty {
                Text("Устройства появятся здесь после подключения в разделе «Устройства».").foregroundColor(.secondary)
            }
        }
        .navigationTitle("Диагностика")
        .onAppear { m.refreshDiagnostics() }
        .onReceive(timer) { _ in m.refreshDiagnostics() }
    }

    func rows(_ list: [Check]) -> some View {
        ForEach(Array(list.enumerated()), id: \.offset) { i, c in CheckRow(c: c, last: i == list.count - 1) }
    }

    func copy() {
        copying = true
        let text = m.diagnosticsText
        DispatchQueue.global(qos: .userInitiated).async {
            let log = recentLog()
            DispatchQueue.main.async {
                m.copyText(text + "\n\nЖурнал за 30 минут:\n" + (log.isEmpty ? "пусто" : log.joined(separator: "\n")))
                copying = false
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { copied = false }
            }
        }
    }
}

/// Поверх «Устройств»: сборку обновили, а работает прежняя.
struct NewBuildBanner: View {
    var body: some View {
        HStack {
            Image(systemName: "arrow.triangle.2.circlepath").foregroundColor(.accentColor)
            Text("Установлена новая сборка, но работает прежняя.")
            Spacer()
            Button("Перезапустить") { Build.restart() }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.accentColor.opacity(0.12)))
    }
}
