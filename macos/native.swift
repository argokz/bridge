import AppKit
import Foundation

// mostik-native для Mac: мост native messaging браузерного расширения (как linux/mostik-native).
// Браузер запускает эту программу и говорит с ней через stdin/stdout: 4 байта длины (little-endian) + JSON.
// Программа передаёт запросы приложению «Мостик» по его сокету (строки JSON) и возвращает ответы,
// а изменения списка устройств, которые приложение присылает само, — тоже расширению.

// Браузер закрыл трубу или приложение вышло: запись не должна убивать программу сигналом.
signal(SIGPIPE, SIG_IGN)

let socketPath = FileManager.default.homeDirectoryForCurrentUser
    .appendingPathComponent("Library/Application Support/Mostik/browser.sock").path
let outLock = NSLock()

/// Ответ браузеру. Браузер закрыл трубу — выходим тихо (FileHandle тут бросил бы исключение и упал).
func emit(_ data: Data) {
    var n = UInt32(data.count).littleEndian
    let frame = Data(bytes: &n, count: 4) + data
    outLock.lock()
    defer { outLock.unlock() }
    frame.withUnsafeBytes { buf in
        var off = 0
        while off < buf.count {
            let w = write(1, buf.baseAddress! + off, buf.count - off)
            if w > 0 { off += w } else if w < 0 && errno == EINTR { continue } else { exit(0) }
        }
    }
}

func emit(_ object: [String: Any]) {
    if let d = try? JSONSerialization.data(withJSONObject: object) { emit(d) }
}

func connectApp() -> Int32? {
    let fd = socket(AF_UNIX, SOCK_STREAM, 0)
    guard fd >= 0 else { return nil }
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let path = Array(socketPath.utf8CString)
    guard path.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return nil }
    withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: path.map { UInt8(bitPattern: $0) }) }
    let ok = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
    }
    if ok != 0 { close(fd); return nil }
    return fd
}

/// Запустить приложение и ждать его сокет до 8 секунд.
func launchApp() -> Int32? {
    if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "dev.mostik.mac") {
        let config = NSWorkspace.OpenConfiguration()
        config.activates = false
        NSWorkspace.shared.openApplication(at: url, configuration: config) { _, _ in }
    }
    for _ in 0..<40 {
        usleep(200_000)
        if let fd = connectApp() { return fd }
    }
    return nil
}

func readExact(_ fd: Int32, _ count: Int) -> Data? {
    var data = Data(count: count)
    var done = 0
    while done < count {
        let n = data.withUnsafeMutableBytes { read(fd, $0.baseAddress! + done, count - done) }
        if n <= 0 { return nil }
        done += n
    }
    return data
}

func readMessage() -> Data? {
    guard let head = readExact(0, 4) else { return nil }
    let n = Int(UInt32(littleEndian: head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }))
    return n <= 64 << 20 ? readExact(0, n) : nil
}

/// Действия, которые пользователь сделал сам: ради них закрытый «Мостик» открывается.
/// Фоновые запросы расширения (список устройств, открытая вкладка) приложение не будят — его можно закрыть.
let userActions: Set<String> = ["url", "text", "note", "image", "screen", "input"]

var first: Data?
var connected = connectApp()
if connected == nil {
    // Как в Linux: на каждый запрос — понятная ошибка, пока браузер держит соединение.
    // Приложение могли открыть позже (или перезапустить): раз в 3 секунды пробуем подключиться сами.
    while true {
        var input = pollfd(fd: 0, events: Int16(POLLIN), revents: 0)
        let ready = poll(&input, 1, 3000)
        if ready < 0 && errno == EINTR { continue }
        if let fd = connectApp() { connected = fd; break }
        if ready == 0 { continue }
        guard let msg = readMessage() else { break }
        let object = (try? JSONSerialization.jsonObject(with: msg)) as? [String: Any] ?? [:]
        if userActions.contains(object["cmd"] as? String ?? ""), let fd = launchApp() {
            connected = fd
            first = msg
            break
        }
        emit(["id": object["id"] ?? NSNull(), "ok": false, "devices": [Any](), "error": "«Мостик» не запущен: откройте его из Программ"])
    }
}
guard let app = connected else { exit(0) }

/// Сообщение расширения → приложению одной строкой (JSON не содержит сырых переводов строки).
func forward(_ body: Data) -> Bool {
    guard let object = try? JSONSerialization.jsonObject(with: body), var line = try? JSONSerialization.data(withJSONObject: object) else { return true }
    line.append(10)
    return line.withUnsafeBytes { buf -> Bool in
        var off = 0
        while off < buf.count {
            let w = write(app, buf.baseAddress! + off, buf.count - off)
            if w > 0 { off += w } else if w < 0 && errno == EINTR { continue } else { return false }
        }
        return true
    }
}

// Приложение → расширение: строки JSON.
Thread.detachNewThread {
    var buffer = Data()
    var chunk = [UInt8](repeating: 0, count: 65536)
    while true {
        let n = read(app, &chunk, chunk.count)
        if n <= 0 { exit(0) }
        buffer.append(contentsOf: chunk[0..<n])
        while let i = buffer.firstIndex(of: 10) {
            let line = buffer[buffer.startIndex..<i]
            if !line.isEmpty { emit(Data(line)) }
            buffer.removeSubrange(buffer.startIndex...i)
        }
    }
}

// Расширение → приложение.
if let m = first, !forward(m) { exit(0) }
// Свежий список устройств — расширению: оно могло остаться с «не запущен».
if !forward(Data(#"{"id":-1,"cmd":"devices"}"#.utf8)) { exit(0) }
while let body = readMessage() {
    if !forward(body) { break }
}
exit(0)
