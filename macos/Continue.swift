import AppKit
import Foundation

// «Продолжить на устройстве» для PDF, видео и музыки (как daemon/src/cont.rs в Linux).
// Раз в 2 секунды смотрим, что открыто на Mac, и предлагаем устройствам продолжить с того же места:
// PDF — Просмотр (путь — AppleScript, страница — заголовок окна через Универсальный доступ) или Skim (страница напрямую),
// видео и музыка — QuickTime Player и VLC (AppleScript: файл, позиция, играет ли).
// Опрашиваются только уже запущенные программы, каждая отдельным osascript с пределом времени.
// Устройство открыло предложение — видео на Mac встаёт на паузу. Вернули с устройства — открываем здесь с той же точки.

enum ContinueKind {
    static let pdf = 1, video = 2, audio = 3
}

private let audioExt: Set<String> = ["mp3", "flac", "ogg", "oga", "opus", "m4a", "aac", "wav", "wma", "aiff", "aif"]
/// Что QuickTime открывает сам; остальное (mkv, avi…) — в VLC, если он есть.
private let quickTimeExt: Set<String> = ["mp4", "m4v", "mov", "m4a", "mp3", "aac", "wav", "aiff", "aif", "caf"]

private let quickTime = "com.apple.QuickTimePlayerX"
private let vlc = "org.videolan.vlc"
private let preview = "com.apple.Preview"
private let skim = "net.sourceforge.skim-app.skim"

struct ContinueCandidate: Equatable {
    let kind: Int
    let path: String
    let title: String
    /// PDF — страница с 0, видео и звук — миллисекунды.
    let position: UInt64
    let playing: Bool
}

/// Строка для AppleScript в кавычках.
func appleScriptString(_ s: String) -> String {
    "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

/// Выполнить AppleScript отдельным процессом: зависшая программа не держит «Мостик». nil — ошибка или таймаут.
@discardableResult
func runAppleScript(_ source: String, timeout: TimeInterval = 3) -> String? {
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
    p.arguments = ["-e", source]
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return nil }
    let done = DispatchSemaphore(value: 0)
    var data = Data()
    DispatchQueue.global().async {
        data = out.fileHandleForReading.readDataToEndOfFile()
        done.signal()
    }
    if done.wait(timeout: .now() + timeout) == .timedOut {
        p.terminate()
        return nil
    }
    p.waitUntilExit()
    guard p.terminationStatus == 0 else { return nil }
    return String(data: data, encoding: .utf8)
}

/// file:///… или обычный путь → путь к существующему файлу.
func localPath(_ raw: String) -> String? {
    var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
    if s.hasPrefix("file://"), let url = URL(string: s) { s = url.path }
    var dir: ObjCBool = false
    guard s.hasPrefix("/"), FileManager.default.fileExists(atPath: s, isDirectory: &dir), !dir.boolValue else { return nil }
    return s
}

/// Страница «3 из 10» / «Page 3 of 10» в заголовке окна Просмотра → 2 (с нуля).
func pageFromTitle(_ text: String) -> UInt64? {
    let pattern = #"(\d+)\s+(?:из|of|von|de|sur|di|van|z)\s+(\d+)"#
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
          let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let r = Range(m.range(at: 1), in: text), let page = UInt64(text[r]), page >= 1,
          let t = Range(m.range(at: 2), in: text), let total = UInt64(text[t]), page <= total else { return nil }
    return page - 1
}

/// Что сейчас открыто на Mac. Вызывать не на главном потоке.
/// known — последние известные страницы PDF: если страницу сейчас не прочитать, не скачем на первую.
func continueCandidates(known: [String: UInt64] = [:]) -> [ContinueCandidate] {
    let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
    var out: [ContinueCandidate] = []
    func kind(_ path: String) -> Int {
        audioExt.contains((path as NSString).pathExtension.lowercased()) ? ContinueKind.audio : ContinueKind.video
    }
    func title(_ path: String) -> String { (path as NSString).lastPathComponent }

    if running.contains(quickTime), let text = runAppleScript("""
        with timeout of 2 seconds
        if application id "\(quickTime)" is running then
        tell application id "\(quickTime)"
            set out to ""
            repeat with d in documents
                try
                    set f to POSIX path of (file of d)
                    set out to out & f & tab & (round ((current time of d) * 1000)) & tab & (playing of d) & linefeed
                end try
            end repeat
            return out
        end tell
        end if
        return ""
        end timeout
        """) {
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 3, let path = localPath(f[0]) else { continue }
            out.append(ContinueCandidate(kind: kind(path), path: path, title: title(path),
                                         position: UInt64(max(0, Int(f[1]) ?? 0)), playing: f[2] == "true"))
        }
    }
    if running.contains(vlc), let text = runAppleScript("""
        with timeout of 2 seconds
        if application id "\(vlc)" is running then
        tell application id "\(vlc)"
            try
                set p to path of current item
                if p is missing value then return ""
                return p & tab & ((current time) * 1000) & tab & playing
            end try
            return ""
        end tell
        end if
        return ""
        end timeout
        """) {
        let f = text.trimmingCharacters(in: .newlines).split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
        if f.count == 3, let path = localPath(f[0]) {
            let ms = Int(f[1].components(separatedBy: CharacterSet(charactersIn: ".,")).first ?? "") ?? 0
            out.append(ContinueCandidate(kind: kind(path), path: path, title: title(path), position: UInt64(max(0, ms)), playing: f[2] == "true"))
        }
    }
    if running.contains(skim), let text = runAppleScript("""
        with timeout of 2 seconds
        if application id "\(skim)" is running then
        tell application id "\(skim)"
            set out to ""
            repeat with d in documents
                try
                    set out to out & (POSIX path of (file of d)) & tab & (index of current page of d) & linefeed
                end try
            end repeat
            return out
        end tell
        end if
        return ""
        end timeout
        """) {
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\t").map(String.init)
            guard f.count == 2, let path = localPath(f[0]), let page = UInt64(f[1]), page >= 1 else { continue }
            out.append(ContinueCandidate(kind: ContinueKind.pdf, path: path, title: title(path), position: page - 1, playing: false))
        }
    }
    if running.contains(preview), let text = runAppleScript("""
        with timeout of 2 seconds
        if application id "\(preview)" is running then
        tell application id "\(preview)"
            set out to ""
            repeat with w in windows
                try
                    set out to out & (path of document of w) & tab & (name of w) & linefeed
                end try
            end repeat
            return out
        end tell
        end if
        return ""
        end timeout
        """) {
        let pdfs = text.split(separator: "\n").compactMap { line -> String? in
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            guard f.count == 2, let path = localPath(f[0]), (path as NSString).pathExtension.lowercased() == "pdf" else { return nil }
            return path
        }
        let trusted = AXIsProcessTrusted()
        let pages = pdfs.isEmpty || !trusted ? [:] : previewPages(Set(pdfs))
        for path in Set(pdfs) {
            // Страница из окна этого документа; не прочиталась — прежняя; не знаем вовсе — не предлагаем (как Linux),
            // а без Универсального доступа страницу узнать нельзя — тогда с первой.
            guard let page = pages[path] ?? known[path] ?? (trusted ? nil : 0) else { continue }
            out.append(ContinueCandidate(kind: ContinueKind.pdf, path: path, title: title(path), position: page, playing: false))
        }
    }
    return out
}

/// Страницы PDF в окнах Просмотра (путь → страница): окно узнаём по его документу (AXDocument), страницу —
/// по «N из M» в заголовке окна и панели инструментов. Содержимое документа не просматриваем.
private func previewPages(_ paths: Set<String>) -> [String: UInt64] {
    guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == preview }) else { return [:] }
    let ax = AXUIElementCreateApplication(app.processIdentifier)
    AXUIElementSetMessagingTimeout(ax, 1)
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(ax, kAXWindowsAttribute as CFString, &value) == .success,
          let windows = value as? [AXUIElement] else { return [:] }
    var out: [String: UInt64] = [:]
    for w in windows {
        AXUIElementSetMessagingTimeout(w, 1)
        var doc: CFTypeRef?
        guard AXUIElementCopyAttributeValue(w, kAXDocumentAttribute as CFString, &doc) == .success,
              let raw = doc as? String, let path = localPath(raw), paths.contains(path), out[path] == nil else { continue }
        // Сам заголовок окна — имя файла («Часть 2 из 5.pdf»): его не читаем, только подзаголовок и детей.
        var sub: CFTypeRef?
        if AXUIElementCopyAttributeValue(w, "AXSubtitle" as CFString, &sub) == .success, let s = sub as? String, let p = pageFromTitle(s) {
            out[path] = p
            continue
        }
        var budget = 300
        if let p = findPage(w, depth: 0, budget: &budget, root: true) { out[path] = p }
    }
    return out
}

private func findPage(_ e: AXUIElement, depth: Int, budget: inout Int, root: Bool = false) -> UInt64? {
    budget -= 1
    guard budget > 0, depth < 8 else { return nil }
    if !root {
        var role: CFTypeRef?
        AXUIElementCopyAttributeValue(e, kAXRoleAttribute as CFString, &role)
        // Область документа — текст страниц (там бывают свои «стр. 2 из 9»): пропускаем.
        if let r = role as? String, r == kAXScrollAreaRole as String || r == "AXGroup" && depth > 3 { return nil }
        for attr in [kAXTitleAttribute, kAXValueAttribute, kAXDescriptionAttribute] {
            var v: CFTypeRef?
            if AXUIElementCopyAttributeValue(e, attr as CFString, &v) == .success, let s = v as? String, let p = pageFromTitle(s) { return p }
        }
    }
    var kids: CFTypeRef?
    guard AXUIElementCopyAttributeValue(e, kAXChildrenAttribute as CFString, &kids) == .success, let list = kids as? [AXUIElement] else { return nil }
    for k in list {
        if let p = findPage(k, depth: depth + 1, budget: &budget) { return p }
    }
    return nil
}

/// Решает, что предложить устройствам, и шлёт только изменения (логика watch() из Linux). Главный поток.
final class MacContinue {
    private let offer: (ContinueCandidate?) -> Void
    private var timer: Timer?
    private var busy = false
    private var seen: [String: (position: UInt64, playing: Bool, at: Date)] = [:]
    private var sent: (offer: ContinueCandidate, at: Date)?
    private var peers = 0
    /// Что сейчас предложено (для паузы, когда устройство его открыло).
    private(set) var current: ContinueCandidate?
    var online: () -> Int = { 0 }

    init(offer: @escaping (ContinueCandidate?) -> Void) {
        self.offer = offer
    }

    func setEnabled(_ on: Bool) {
        if on, timer == nil {
            let t = Timer(timeInterval: 2, repeats: true) { [weak self] _ in self?.poll() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if !on, timer != nil {
            timer?.invalidate()
            timer = nil
            if sent != nil { offer(nil) }
            sent = nil
            current = nil
            seen.removeAll()
        }
    }

    private func poll() {
        // Без устройств на связи и опрашивать незачем (и программы не спрашиваем лишний раз).
        let now = online()
        // Никого на связи: программы не опрашиваем, а вернувшееся устройство получит предложение заново.
        if now == 0 {
            peers = 0
            sent = nil
            current = nil
            seen.removeAll()
            return
        }
        guard !busy else { return }
        busy = true
        let known = seen.mapValues(\.position)
        DispatchQueue.global(qos: .utility).async {
            let found = continueCandidates(known: known)
            DispatchQueue.main.async {
                self.busy = false
                guard self.timer != nil else { return }
                self.decide(found, online: now)
            }
        }
    }

    func decide(_ candidates: [ContinueCandidate], online: Int, now: Date = Date()) {
        for o in candidates {
            var e = seen[o.path] ?? (o.position, o.playing, now)
            // Видео во время игры движется само; «изменением» считаем перемотку, паузу и страницы.
            let jumped = o.playing ? false : e.position != o.position
            if jumped || e.playing != o.playing { e = (o.position, o.playing, now) }
            e.position = o.position
            seen[o.path] = e
        }
        seen = seen.filter { p, _ in candidates.contains { $0.path == p } }
        // Играющее — главное; иначе то, с чем работали последним.
        let best = candidates.first(where: \.playing) ?? candidates.max { (seen[$0.path]?.at ?? .distantPast) < (seen[$1.path]?.at ?? .distantPast) }
        let resend = online > peers
        peers = online
        guard let o = best else {
            if sent != nil || resend {
                if sent != nil { offer(nil) }
                sent = nil
                current = nil
            }
            return
        }
        var due = true
        if let (s, at) = sent {
            let elapsed = UInt64(max(0, now.timeIntervalSince(at)) * 1000)
            let expected = s.playing ? s.position + elapsed : s.position
            let drift = o.position > expected ? o.position - expected : expected - o.position
            due = resend || s.kind != o.kind || s.path != o.path || s.playing != o.playing
                || (o.kind == ContinueKind.pdf && s.position != o.position)
                || (o.kind != ContinueKind.pdf && drift > 3000)
                || (o.playing && now.timeIntervalSince(at) > 15)
        }
        if due {
            offer(o)
            current = o
            sent = (o, now)
        }
    }

    /// Устройство открыло предложенное: видео и музыку на Mac — на паузу.
    func taken(_ opened: String) {
        // Пауза — только тому файлу, который устройство и открыло (предложение могло смениться).
        guard let c = current, c.kind != ContinueKind.pdf, c.path == opened else { return }
        let path = appleScriptString(c.path)
        DispatchQueue.global(qos: .userInitiated).async {
            let running = Set(NSWorkspace.shared.runningApplications.compactMap(\.bundleIdentifier))
            if running.contains(quickTime) {
                runAppleScript("""
                    if application id "\(quickTime)" is running then
                    tell application id "\(quickTime)"
                        repeat with d in documents
                            try
                                if POSIX path of (file of d) is \(path) and playing of d then pause d
                            end try
                        end repeat
                    end tell
                    end if
                    """)
            }
            if running.contains(vlc) {
                // У VLC «play» переключает игру и паузу.
                runAppleScript("""
                    if application id "\(vlc)" is running then
                    tell application id "\(vlc)"
                        try
                            if playing and (path of current item) is \(path) then play
                        end try
                    end tell
                    end if
                    """)
            }
        }
    }

    /// Вернули с устройства: открыть здесь на той же странице или с той же секунды.
    static func openBack(kind: Int, path: String, position: UInt64, playing: Bool) {
        guard localPath(path) != nil else { return }
        let file = appleScriptString(path)
        let ws = NSWorkspace.shared
        DispatchQueue.global(qos: .userInitiated).async {
            if kind == ContinueKind.pdf {
                if ws.urlForApplication(withBundleIdentifier: skim) != nil {
                    runAppleScript("""
                        tell application id "\(skim)"
                            activate
                            set d to open (POSIX file \(file))
                            go d to page \(position + 1) of d
                        end tell
                        """, timeout: 10)
                } else {
                    openInPreview(path, page: position)
                }
                return
            }
            let seconds = Double(position) / 1000
            let ext = (path as NSString).pathExtension.lowercased()
            if quickTimeExt.contains(ext) || ws.urlForApplication(withBundleIdentifier: vlc) == nil {
                runAppleScript("""
                    tell application id "\(quickTime)"
                        activate
                        set d to open (POSIX file \(file))
                        set current time of d to \(String(format: "%.3f", seconds))
                        \(playing ? "play d" : "pause d")
                    end tell
                    """, timeout: 10)
            } else {
                runAppleScript("""
                    tell application id "\(vlc)"
                        activate
                        open (POSIX file \(file))
                        -- Холодный запуск: ждём, пока файл начнёт играть, иначе перемотка потеряется.
                        repeat 25 times
                            if playing then exit repeat
                            delay 0.2
                        end repeat
                        set current time to \(Int(seconds))
                        \(playing ? "" : "if playing then play")
                    end tell
                    """, timeout: 10)
            }
        }
    }

    /// Просмотр не умеет открывать на странице: открываем и вводим номер в «Перейти к странице» (⌥⌘G).
    private static func openInPreview(_ path: String, page: UInt64) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: preview) else { return }
        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        let opened = DispatchSemaphore(value: 0)
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: app, configuration: config) { _, _ in opened.signal() }
        _ = opened.wait(timeout: .now() + 5)
        guard page > 0, AXIsProcessTrusted() else { return }
        Thread.sleep(forTimeInterval: 1.2)
        guard let target = NSWorkspace.shared.frontmostApplication, target.bundleIdentifier == preview else { return }
        let source = CGEventSource(stateID: .hidSystemState)
        // Клавиши — только Просмотру и только пока он впереди: иначе номер страницы ушёл бы в чужое окно.
        func post(_ code: CGKeyCode, _ flags: CGEventFlags = [], text: String? = nil) {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == target.processIdentifier else { return }
            for down in [true, false] {
                let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
                e?.flags = flags
                if let t = text { let u = Array(t.utf16); e?.keyboardSetUnicodeString(stringLength: u.count, unicodeString: u) }
                e?.setIntegerValueField(.eventSourceUserData, value: injectedMark)
                e?.postToPid(target.processIdentifier)
            }
        }
        post(KeyLayout.shared.code("g") ?? 5, [.maskCommand, .maskAlternate])
        Thread.sleep(forTimeInterval: 0.4)
        post(0, text: String(page + 1))
        Thread.sleep(forTimeInterval: 0.1)
        post(36)
    }
}
