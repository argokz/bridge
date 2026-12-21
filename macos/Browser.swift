import AppKit
import Foundation

// Расширение браузера: программа mostik-native (её запускает браузер) подключается к этому сокету
// и передаёт запросы расширения строками JSON. Сокет лежит в папке приложения с правами только для владельца.
// Команды как у linux/mostik-native: devices, url, text, note, image, screen, activity, input, camera.

final class BrowserBridge {
    static let path = home.appendingPathComponent("Library/Application Support/Mostik/browser.sock").path
    private var listener: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    /// Подключённый мост: непрочитанные строки и до какого места в них уже искали перевод строки.
    private final class Client {
        let source: DispatchSourceRead
        var buffer = Data()
        var scanned = 0
        init(_ source: DispatchSourceRead) { self.source = source }
    }
    private var clients: [Int32: Client] = [:]
    private let queue = DispatchQueue(label: "mostik.browser")
    /// Запрос → ответ (на главном потоке).
    private let handle: ([String: Any]) -> [String: Any]

    init(handle: @escaping ([String: Any]) -> [String: Any]) {
        self.handle = handle
    }

    func start() {
        let dir = (BrowserBridge.path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        unlink(BrowserBridge.path)
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(BrowserBridge.path.utf8CString)
        guard bytes.count <= MemoryLayout.size(ofValue: addr.sun_path) else { close(fd); return }
        withUnsafeMutableBytes(of: &addr.sun_path) { $0.copyBytes(from: bytes.map { UInt8(bitPattern: $0) }) }
        // Права 0600 с самого создания: между bind и chmod сокет не должен быть доступен другим.
        let old = umask(0o177)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        umask(old)
        guard bound == 0, listen(fd, 8) == 0 else { close(fd); return }
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        listener = fd
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in self?.accept() }
        // Дескриптор закрывается только после отмены источника (так требует libdispatch).
        source.setCancelHandler { close(fd) }
        source.resume()
        acceptSource = source
    }

    func stop() {
        acceptSource?.cancel()
        acceptSource = nil
        queue.sync {
            for c in clients.values { c.source.cancel() }
            clients.removeAll()
        }
        listener = -1
        unlink(BrowserBridge.path)
    }

    /// Всем подключённым расширениям (список устройств изменился).
    func broadcast(_ message: [String: Any]) {
        guard var line = try? JSONSerialization.data(withJSONObject: message) else { return }
        line.append(10)
        queue.async { for fd in self.clients.keys { self.write(fd, line) } }
    }

    private func accept() {
        while true {
            let fd = Darwin.accept(listener, nil, nil)
            if fd < 0 { return }
            // Только тот же пользователь (сокет и так в его папке с правами 0600).
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else { close(fd); continue }
            var on: Int32 = 1
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.read(fd) }
            source.setCancelHandler { close(fd) }
            source.resume()
            clients[fd] = Client(source)
        }
    }

    private func drop(_ fd: Int32) {
        guard let c = clients.removeValue(forKey: fd) else { return }
        c.source.cancel()
    }

    private func read(_ fd: Int32) {
        guard let c = clients[fd] else { return }
        var chunk = [UInt8](repeating: 0, count: 1 << 20)
        while true {
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n == 0 || (n < 0 && errno != EAGAIN && errno != EINTR) { drop(fd); return }
            if n < 0 { break }
            c.buffer.append(contentsOf: chunk[0..<n])
            // Картинка до 12 МБ в base64 — с запасом 32 МБ на строку.
            if c.buffer.count > 32 << 20 { drop(fd); return }
        }
        // Ищем перевод строки только в новых байтах: длинная строка с картинкой не просматривается заново.
        while let i = c.buffer[(c.buffer.startIndex + c.scanned)...].firstIndex(of: 10) {
            let line = Data(c.buffer[c.buffer.startIndex..<i])
            c.buffer = Data(c.buffer[(i + 1)...])
            c.scanned = 0
            guard let request = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { continue }
            DispatchQueue.main.async {
                // Ответ — после обработки; соединение могло уже закрыться (тогда write ничего не делает).
                var reply = self.handle(request)
                reply["id"] = request["id"] ?? NSNull()
                guard var out = try? JSONSerialization.data(withJSONObject: reply) else { return }
                out.append(10)
                // Ответ — тому же клиенту: номер дескриптора мог достаться новому подключению.
                self.queue.async { if self.clients[fd] === c { self.write(fd, out) } }
            }
        }
        c.scanned = c.buffer.count
    }

    private func write(_ fd: Int32, _ data: Data) {
        guard clients[fd] != nil else { return }
        let ok = data.withUnsafeBytes { buf -> Bool in
            var off = 0
            var tries = 0
            while off < buf.count {
                let w = Darwin.write(fd, buf.baseAddress! + off, buf.count - off)
                if w > 0 { off += w; continue }
                // Браузер не успевает читать: подождать немного, но не вечно.
                if w < 0 && errno == EAGAIN && tries < 200 { tries += 1; usleep(5000); continue }
                return false
            }
            return true
        }
        if !ok { drop(fd) }
    }
}

// MARK: - Команды расширения

extension Model {
    /// Сопряжённые устройства — для меню и окна расширения.
    var browserDevices: [String: Any] {
        ["devices": paired.map { ["id": $0.id, "name": $0.name, "connected": $0.connected, "favorite": $0.favorite, "battery": $0.battery] as [String: Any] },
         // Веб-камеры на Mac нет: расширение прячет её кнопку.
         "camera": false]
    }

    func browserRequest(_ m: [String: Any]) -> [String: Any] {
        let cmd = m["cmd"] as? String ?? ""
        let id = m["device"] as? String ?? ""
        let str = { (k: String) in m[k] as? String ?? "" }
        if cmd == "devices" {
            // Только что запущенное приложение ещё не знает устройств: не показываем «нет сопряжённых».
            if !hostReady { return ["devices": [Any](), "camera": false, "error": "«Мостик» запускается… откройте окно расширения ещё раз"] }
            return browserDevices
        }
        guard worker.isRunning else { return ["ok": false, "error": "Служба «Мостик» не запущена"] }
        if cmd == "activity" {
            send("activity", "", str("url"), ["title": str("title")])
            return ["ok": true, "sent": devices.filter { $0.paired && $0.connected }.count]
        }
        if cmd == "camera" { return ["ok": false, "error": "Веб-камеры для Mac нет"] }
        guard let d = device(id), d.paired else { return ["ok": false, "error": "Устройство не найдено"] }
        guard d.connected else { return ["ok": false, "error": "«\(d.name)» не на связи"] }
        switch cmd {
        case "url":
            let url = str("url")
            guard url.hasPrefix("https://") || url.hasPrefix("http://"), url.count <= 8192,
                  !url.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.union(.controlCharacters).contains($0) }) else { return ["ok": false, "error": "Это не веб-ссылка"] }
            send("url", id, url)
        case "text":
            guard !str("text").isEmpty else { return ["ok": false, "error": "Пустой текст"] }
            send("clip", id, str("text"))
        case "note":
            guard !str("text").isEmpty else { return ["ok": false, "error": "Пустой текст"] }
            send("note", id, str("text"))
        case "image":
            guard let data = Data(base64Encoded: str("data")) else { return ["ok": false, "error": "Картинка повреждена"] }
            guard data.count <= 12 << 20 else { return ["ok": false, "error": "Картинка больше 12 МБ"] }
            // Служба читает и удаляет файл сама (как у картинки из буфера).
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("mostik-\(UUID().uuidString)")
            guard FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
                return ["ok": false, "error": "Не удалось сохранить картинку"]
            }
            send("clip-image", id, file.path, ["mime": str("mime")])
        case "screen":
            guard isAndroid(d) else { return ["ok": false, "error": "Экран показывают только Android-устройства"] }
            screen.open(d)
        case "input":
            onShowWindow?()
        default:
            return ["ok": false, "error": "Неизвестная команда"]
        }
        return ["ok": true]
    }
}
