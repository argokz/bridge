import AppKit
import Foundation
import IOKit.pwr_mgt

// «Блокировать Mac, когда уходите с устройством»: выбранное устройство пропало со связи и не вернулось
// за заданное время — Mac блокируется. Если в эту минуту за Mac работают (ввод за последние 30 с), телефон,
// скорее всего, просто потерял Wi-Fi: не блокируем. Разблокировать Mac телефоном нельзя: открытого API нет.

/// Заблокировать экран сразу (как ⌃⌘Q). Частная функция login.framework; нет её — гасим экран через pmset
/// и проверяем, что экран действительно заблокирован (это зависит от настройки «Запрашивать пароль»).
func lockScreen(_ done: @escaping (Bool) -> Void) {
    if let h = dlopen("/System/Library/PrivateFrameworks/login.framework/Versions/Current/login", RTLD_NOW),
       let f = dlsym(h, "SACLockScreenImmediate") {
        typealias Lock = @convention(c) () -> Int32
        if unsafeBitCast(f, to: Lock.self)() == 0 { return done(true) }
    }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
    p.arguments = ["displaysleepnow"]
    try? p.run()
    DispatchQueue.main.asyncAfter(deadline: .now() + 2) { done(AwayLock.screenLocked) }
}

/// Главный поток.
final class AwayLock {
    /// Сколько секунд без ввода считается «за Mac никого».
    static let idleNeeded: TimeInterval = 30
    /// Какое устройство отслеживаем и было ли оно на связи с тех пор (после запуска, смены устройства или сна).
    private var tracked: String?
    private var wasConnected = false
    /// Когда устройство ушло и через сколько блокировать.
    private var leftAt: Date?
    private var delay: TimeInterval = 60
    private var timer: DispatchWorkItem?
    private var name = ""
    private let locked: (String, Bool) -> Void
    /// Устройство сейчас нужно рядом с Mac (открыт его экран, второй экран, мышь на нём): не блокируем.
    var busy: (String) -> Bool = { _ in false }

    /// locked — имя устройства и получилось ли заблокировать.
    init(locked: @escaping (String, Bool) -> Void) {
        self.locked = locked
        // Mac заснул — связь всё равно пропадёт. Считаем уходом только разрыв после нового подключения.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            self?.reset()
        }
    }

    /// Новое состояние. device — выбранное сопряжённое устройство (nil — выключено), delay — секунды.
    func update(_ device: Device?, delay: TimeInterval) {
        guard let d = device else {
            tracked = nil
            reset()
            return
        }
        if d.id != tracked {
            // Сменили устройство: прежний таймер не наш, а новое ещё должно побыть на связи.
            reset()
            tracked = d.id
            wasConnected = d.connected
            return
        }
        name = d.name
        if d.connected {
            reset()
            wasConnected = true
            return
        }
        if leftAt == nil {
            // Ушло со связи (а не просто ещё не подключилось после запуска или сна) — ждём возвращения.
            guard wasConnected else { return }
            leftAt = Date()
        }
        if delay != self.delay || timer == nil {
            self.delay = delay
            schedule(after: max(0, leftAt!.addingTimeInterval(delay).timeIntervalSinceNow))
        }
    }

    private func reset() {
        timer?.cancel()
        timer = nil
        leftAt = nil
        wasConnected = false
    }

    private func schedule(after seconds: TimeInterval) {
        timer?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.check() }
        timer = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    /// Срок вышел. Нельзя блокировать сейчас — проверим ещё раз, пока устройство не вернётся.
    private func check() {
        guard let id = tracked, leftAt != nil else { return }
        let idle = AwayLock.idle
        if idle < AwayLock.idleNeeded { return schedule(after: max(1, AwayLock.idleNeeded - idle)) }
        if AwayLock.screenLocked || AwayLock.watching || busy(id) { return schedule(after: 10) }
        timer = nil
        let shown = name
        // Заблокировали один раз: снова — только после нового подключения и нового ухода.
        leftAt = nil
        wasConnected = false
        lockScreen { [weak self] ok in self?.locked(shown, ok) }
    }

    static var idle: TimeInterval {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }
    /// Идёт видео или показ: плеер или браузер не дают экрану погаснуть. Человек смотрит, хоть и не трогает Mac.
    /// Смотрим на название запрета: запреты программ «на всякий случай» (Electron и т. п.) не считаются.
    static var watching: Bool {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let byPid = raw?.takeRetainedValue() as? [AnyHashable: [[String: Any]]] else { return false }
        let display: Set<String> = ["PreventUserIdleDisplaySleep", "NoDisplaySleepAssertion"]
        return byPid.values.joined().contains { a in
            guard let type = a["AssertType"] as? String, display.contains(type) else { return false }
            return isMedia(a["AssertName"] as? String ?? "")
        }
    }
    /// «Video Wake Lock» (Chrome), «WebKit Media Playback» (Safari), QuickTime, VLC, Keynote, Zoom и т. п.
    static func isMedia(_ name: String) -> Bool {
        let n = name.lowercased()
        return ["video", "media", "playback", "movie", "presentation", "slideshow", "vlc", "quicktime", "fullscreen", "meeting", "call"]
            .contains { n.contains($0) }
    }
    static var screenLocked: Bool {
        (CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool ?? false
    }
}
