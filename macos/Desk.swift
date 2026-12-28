import AppKit
import Carbon
import CoreMedia
import Foundation
import ScreenCaptureKit
import VideoToolbox

// «Экран Mac на планшете» (как daemon/src/share.rs в Linux). Планшет просит экран по готовому протоколу ядра:
// режим 0 — второй экран (новый виртуальный монитор под размер планшета, справа от основного),
// режим 1 — основной экран Mac (управление Mac с планшета).
// Захват — ScreenCaptureKit, сжатие — VideoToolbox (H.264 на аппаратном кодировщике в режиме низкой задержки),
// кадры уходят в mostik-host (команда frame), а оттуда по QUIC. Касания, клавиши и прокрутка с планшета
// превращаются в события мыши и клавиатуры macOS.

struct DeskError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

/// Что запросил планшет.
struct DeskRequest {
    let mode: Int, width: Int, height: Int, fps: Int, kbps: Int
    /// С какой стороны от основного экрана стоит планшет: там и появится второй экран.
    var side = EdgeSide.right
}

/// Левый верхний угол второго экрана: с нужной стороны, вплотную к крайнему там экрану — за тем же краем,
/// за который уходит общая мышь. screens — основной первым; координаты CG, y вниз.
func deskOrigin(_ side: EdgeSide, _ screens: [CGRect], _ size: CGSize) -> CGPoint {
    var main = screens.first ?? .zero
    for s in screens {
        switch side {
        case .left: if s.minX < main.minX { main = s }
        case .right: if s.maxX > main.maxX { main = s }
        case .top: if s.minY < main.minY { main = s }
        case .bottom: if s.maxY > main.maxY { main = s }
        }
    }
    switch side {
    case .left: return CGPoint(x: main.minX - size.width, y: main.minY)
    case .right: return CGPoint(x: main.maxX, y: main.minY)
    case .top: return CGPoint(x: main.minX, y: main.minY - size.height)
    case .bottom: return CGPoint(x: main.minX, y: main.maxY)
    }
}

/// Сеанс показа: остановить и получить ввод.
protocol DeskRunning: AnyObject {
    var input: DeskInput { get }
    func stop()
}

/// Все сеансы: по одному на устройство. Управление и ввод идут по порядку через одну очередь.
final class Desks: @unchecked Sendable {
    private let queue = DispatchQueue(label: "mostik.desk", qos: .userInteractive)
    private var sessions: [String: DeskRunning] = [:]
    private var modes: [String: Int] = [:]
    /// Запуски в процессе: устройство → номер запуска (устаревший запуск закрывается сам).
    private var pending: [String: Int] = [:]
    private var generation = 0

    /// Режимы открытых сеансов (на главном потоке).
    let changed: ([String: Int]) -> Void
    /// Сеанс начался: устройство, режим.
    let started: (String, Int) -> Void
    /// Сеанс закончился на Mac (ошибка или закрыли здесь): устройство, причина. Планшету надо сообщить.
    let ended: (String, String, Bool) -> Void
    /// Отдать кадр в службу (из любого потока).
    let frame: (String, Data, UInt64) -> Void

    init(changed: @escaping ([String: Int]) -> Void, started: @escaping (String, Int) -> Void,
         ended: @escaping (String, String, Bool) -> Void, frame: @escaping (String, Data, UInt64) -> Void) {
        self.changed = changed
        self.started = started
        self.ended = ended
        self.frame = frame
    }

    /// Планшет просит экран. Прежний сеанс этого устройства закрывается.
    func request(_ fp: String, _ r: DeskRequest) {
        queue.async {
            self.drop(fp)
            self.generation += 1
            let g = self.generation
            self.pending[fp] = g
            guard #available(macOS 12.3, *) else {
                self.pending[fp] = nil
                self.finish(fp, "Для показа экрана нужна macOS 12.3 или новее", notify: true)
                return
            }
            let end: (DeskRunning, String) -> Void = { [weak self] s, reason in self?.failed(fp, s, reason) }
            Task {
                do {
                    let s = try await DeskSession.start(fp: fp, r, frame: self.frame, end: end)
                    self.queue.async {
                        guard self.pending[fp] == g else { s.stop(); return }
                        self.pending[fp] = nil
                        self.sessions[fp] = s
                        self.modes[fp] = r.mode
                        self.publish()
                        DispatchQueue.main.async { self.started(fp, r.mode) }
                    }
                } catch {
                    self.queue.async {
                        guard self.pending[fp] == g else { return }
                        self.pending[fp] = nil
                        self.finish(fp, error.localizedDescription, notify: true)
                    }
                }
            }
        }
    }

    /// Планшет вышел из режима: закрыть без ответа.
    func stopped(_ fp: String) { queue.async { self.drop(fp) } }

    /// Закрыли на Mac: планшет тоже выходит.
    func close(_ fp: String) {
        queue.async {
            guard self.sessions[fp] != nil || self.pending[fp] != nil else { return }
            self.drop(fp)
            self.finish(fp, "Показ экрана закрыт на Mac", notify: false)
        }
    }

    /// Устройства ушли со связи: их сеансы закрываются.
    func keep(_ online: Set<String>) {
        queue.async {
            for fp in Set(self.sessions.keys).union(self.pending.keys) where !online.contains(fp) { self.drop(fp) }
        }
    }

    /// Закрыть всё (выход из приложения): виртуальные мониторы исчезают.
    func stopAll() {
        queue.sync {
            for fp in Set(self.sessions.keys).union(self.pending.keys) { self.drop(fp) }
        }
    }

    // MARK: Ввод с планшета (из потока чтения службы)

    func touch(_ fp: String, slot: UInt32, phase: Int, x: Double, y: Double) {
        queue.async { self.sessions[fp]?.input.touch(slot: slot, phase: phase, x: x, y: y) }
    }
    func key(_ fp: String, keysym: UInt32, down: Bool) {
        queue.async { self.sessions[fp]?.input.key(keysym, down: down) }
    }
    func scroll(_ fp: String, dx: Double, dy: Double) {
        queue.async { self.sessions[fp]?.input.scroll(dx: dx, dy: dy) }
    }
    func pointer(_ fp: String, dx: Double, dy: Double) {
        queue.async { self.sessions[fp]?.input.pointer(dx: dx, dy: dy) }
    }
    func button(_ fp: String, button: Int, down: Bool) {
        queue.async { self.sessions[fp]?.input.button(button, down: down) }
    }

    // MARK: Внутреннее (на очереди)

    private func drop(_ fp: String) {
        pending[fp] = nil
        if let s = sessions.removeValue(forKey: fp) {
            s.input.release()
            s.stop()
        }
        if modes.removeValue(forKey: fp) != nil { publish() }
    }

    private func failed(_ fp: String, _ s: DeskRunning, _ reason: String) {
        queue.async {
            guard self.sessions[fp] === s else { return }
            self.drop(fp)
            self.finish(fp, reason, notify: true)
        }
    }

    private func finish(_ fp: String, _ reason: String, notify: Bool) {
        DispatchQueue.main.async { self.ended(fp, reason, notify) }
    }

    private func publish() {
        let m = modes
        DispatchQueue.main.async { self.changed(m) }
    }
}

// MARK: - Захват и сжатие

@available(macOS 12.3, *)
final class DeskSession: NSObject, DeskRunning, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let fp: String
    let input: DeskInput
    private let fps: Int
    private var display: CGVirtualDisplay?
    private var stream: SCStream?
    private var encoder: H264Encoder?
    /// Захват, повтор кадра и кодирование — по порядку на одной очереди.
    private let capture = DispatchQueue(label: "mostik.desk.capture", qos: .userInteractive)
    private var keepalive: DispatchSourceTimer?
    private var last: CVPixelBuffer?
    private var lastAt: CFTimeInterval = 0
    private var lastPts: Int64 = -1
    private let origin = CACurrentMediaTime()
    private var stopped = false
    private let frame: (String, Data, UInt64) -> Void
    private let end: (DeskRunning, String) -> Void

    private init(fp: String, input: DeskInput, fps: Int, display: CGVirtualDisplay?,
                 frame: @escaping (String, Data, UInt64) -> Void, end: @escaping (DeskRunning, String) -> Void) {
        self.fp = fp
        self.input = input
        self.fps = fps
        self.display = display
        self.frame = frame
        self.end = end
    }

    static func start(fp: String, _ r: DeskRequest, frame: @escaping (String, Data, UInt64) -> Void,
                      end: @escaping (DeskRunning, String) -> Void) async throws -> DeskSession {
        if !CGPreflightScreenCaptureAccess() {
            // Системный запрос появляется один раз; дальше — только через Системные настройки.
            await MainActor.run { _ = CGRequestScreenCaptureAccess() }
            throw DeskError("Разрешите «Мостику» запись экрана: Системные настройки → Конфиденциальность и безопасность → Запись экрана и аудио. Затем откройте экран на планшете снова.")
        }
        var virtual: CGVirtualDisplay?
        /// Сеанс, созданный до ошибки запуска: его надо закрыть, иначе монитор и кодировщик останутся.
        var made: DeskSession?
        let id: CGDirectDisplayID
        if r.mode == 0 {
            let v = try await MainActor.run { try makeDisplay(fp: fp, r) }
            virtual = v
            id = v.displayID
        } else {
            id = CGMainDisplayID()
        }
        do {
            // Новый монитор появляется в списке ScreenCaptureKit не сразу.
            var scDisplay: SCDisplay?
            for attempt in 0..<20 {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                scDisplay = content.displays.first { $0.displayID == id }
                if scDisplay != nil { break }
                if attempt < 19 { try await Task.sleep(nanoseconds: 150_000_000) }
            }
            guard let target = scDisplay else { throw DeskError("Экран Mac не найден для захвата") }

            let (w, h) = videoSize(id, r)
            let bounds = CGDisplayBounds(id)
            await MainActor.run { KeyLayout.shared.refresh() }
            let input = DeskInput(display: id, videoWidth: Double(w), fallback: bounds)
            let s = DeskSession(fp: fp, input: input, fps: r.fps, display: virtual, frame: frame, end: end)
            made = s
            let fpCopy = fp
            s.encoder = try H264Encoder(width: w, height: h, fps: r.fps, kbps: r.kbps) { [weak s] result in
                guard let s = s, !s.stopped else { return }
                switch result {
                case .success(let (data, pts)): s.frame(fpCopy, data, pts)
                case .failure(let e): s.end(s, e.localizedDescription)
                }
            }

            let config = SCStreamConfiguration()
            config.width = w
            config.height = h
            config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(r.fps))
            config.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            config.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
            config.showsCursor = true
            config.queueDepth = 5
            let stream = SCStream(filter: SCContentFilter(display: target, excludingWindows: []), configuration: config, delegate: s)
            try stream.addStreamOutput(s, type: .screen, sampleHandlerQueue: s.capture)
            s.stream = stream
            try await stream.startCapture()
            s.startKeepalive()
            if !AXIsProcessTrusted() {
                // Видео идёт и без этого, но касания и клавиши macOS примет только с разрешением.
                await MainActor.run {
                    _ = AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
                }
            }
            return s
        } catch {
            made?.stop()
            virtual = nil
            throw error
        }
    }

    /// Монитор под размер планшета рядом с основным; живёт, пока жив объект.
    @MainActor
    private static func makeDisplay(fp: String, _ r: DeskRequest) throws -> CGVirtualDisplay {
        let (width, height, fps) = (r.width, r.height, r.fps)
        let d = CGVirtualDisplayDescriptor()
        d.queue = DispatchQueue.main
        d.name = "Мостик"
        d.maxPixelsWide = UInt32(width)
        d.maxPixelsHigh = UInt32(height)
        // Около 140 точек на дюйм: размер в миллиметрах нужен macOS для масштаба по умолчанию.
        d.sizeInMillimeters = CGSize(width: Double(width) * 25.4 / 140, height: Double(height) * 25.4 / 140)
        // Свой серийный номер у каждого устройства: macOS запоминает расположение монитора.
        d.serialNum = UInt32(truncatingIfNeeded: fp.utf8.reduce(UInt32(5381)) { ($0 &* 33) &+ UInt32($1) })
        d.productID = 0x4d53
        d.vendorID = 0x4d4b
        d.terminationHandler = { _, _ in }
        guard let v = CGVirtualDisplay(descriptor: d) else { throw DeskError("macOS не создала виртуальный монитор") }
        let settings = CGVirtualDisplaySettings()
        settings.hiDPI = 0
        settings.modes = [CGVirtualDisplayMode(width: UInt32(width), height: UInt32(height), refreshRate: Double(max(fps, 30)))]
        guard v.apply(settings), v.displayID != 0 else { throw DeskError("macOS не включила виртуальный монитор") }
        // Там, где стоит сам планшет: иначе курсор уходил бы на него с другой стороны.
        let at = deskOrigin(r.side, displayBounds(except: v.displayID), CGSize(width: width, height: height))
        var config: CGDisplayConfigRef?
        if CGBeginDisplayConfiguration(&config) == .success {
            CGConfigureDisplayOrigin(config, v.displayID, Int32(at.x), Int32(at.y))
            if CGCompleteDisplayConfiguration(config, .forSession) != .success { CGCancelDisplayConfiguration(config) }
        }
        return v
    }

    /// Второй экран — ровно размер планшета; основной — его пиксели, уменьшенные до размера планшета.
    private static func videoSize(_ id: CGDirectDisplayID, _ r: DeskRequest) -> (Int, Int) {
        if r.mode == 0 { return (r.width & ~1, r.height & ~1) }
        let mode = CGDisplayCopyDisplayMode(id)
        let pw = Double(mode?.pixelWidth ?? Int(CGDisplayPixelsWide(id)))
        let ph = Double(mode?.pixelHeight ?? Int(CGDisplayPixelsHigh(id)))
        let k = min(1, Double(r.width) / pw, Double(r.height) / ph)
        return (max(Int(pw * k) & ~1, 320), max(Int(ph * k) & ~1, 240))
    }

    /// Экран не меняется — ScreenCaptureKit кадров не шлёт, а аппаратный декодер планшета держит последние кадры,
    /// пока не придёт следующий. Повтор кадра каждые 50 мс выталкивает их сразу (как keepalive в Linux).
    private func startKeepalive() {
        let t = DispatchSource.makeTimerSource(queue: capture)
        t.schedule(deadline: .now() + .milliseconds(50), repeating: .milliseconds(50), leeway: .milliseconds(5))
        t.setEventHandler { [weak self] in
            guard let self = self, let pb = self.last, CACurrentMediaTime() - self.lastAt >= 0.045 else { return }
            self.encode(pb)
        }
        t.resume()
        keepalive = t
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, !stopped,
              let info = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
              let raw = info[.status] as? Int, SCFrameStatus(rawValue: raw) == .complete,
              let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        encode(pb)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        guard !stopped else { return }
        end(self, "Захват экрана остановлен: \(error.localizedDescription)")
    }

    /// На очереди захвата.
    private func encode(_ pb: CVPixelBuffer) {
        guard !stopped, let enc = encoder else { return }
        last = pb
        lastAt = CACurrentMediaTime()
        var us = Int64((lastAt - origin) * 1_000_000)
        if us <= lastPts { us = lastPts + 1 }
        lastPts = us
        enc.encode(pb, us: us)
    }

    func stop() {
        capture.sync {
            stopped = true
            keepalive?.cancel()
            keepalive = nil
            last = nil
        }
        let display = self.display
        self.display = nil
        let finish = { [encoder] in
            encoder?.invalidate()
            // Монитор убираем после остановки захвата; окна macOS вернёт на основной экран.
            DispatchQueue.main.async { withExtendedLifetime(display) {} }
        }
        encoder = nil
        if let s = stream {
            stream = nil
            try? s.removeStreamOutput(self, type: .screen)
            s.stopCapture { _ in self.capture.async(execute: finish) }
        } else {
            capture.async(execute: finish)
        }
    }
}

/// H.264 на аппаратном кодировщике с наименьшей задержкой: без B-кадров, опорный кадр раз в 2 секунды.
/// Готовые кадры — в Annex-B (как ждёт планшет) с меткой времени в микросекундах.
final class H264Encoder {
    private let session: VTCompressionSession
    private let output: (Result<(Data, UInt64), DeskError>) -> Void

    init(width: Int, height: Int, fps: Int, kbps: Int, output: @escaping (Result<(Data, UInt64), DeskError>) -> Void) throws {
        self.output = output
        var session: VTCompressionSession?
        // Режим низкой задержки: без буфера на несколько кадров, кодировщик выдаёт кадр сразу.
        let spec = [kVTVideoEncoderSpecification_EnableLowLatencyRateControl: true] as CFDictionary
        var status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: spec,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        if status != noErr {
            status = VTCompressionSessionCreate(allocator: nil, width: Int32(width), height: Int32(height),
                                                codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                                imageBufferAttributes: nil, compressedDataAllocator: nil,
                                                outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        }
        guard status == noErr, let s = session else { throw DeskError("Кодировщик видео недоступен (\(status))") }
        self.session = s
        let set = { (key: CFString, value: CFTypeRef) in _ = VTSessionSetProperty(s, key: key, value: value) }
        set(kVTCompressionPropertyKey_RealTime, kCFBooleanTrue)
        set(kVTCompressionPropertyKey_AllowFrameReordering, kCFBooleanFalse)
        set(kVTCompressionPropertyKey_ProfileLevel, kVTProfileLevel_H264_ConstrainedHigh_AutoLevel)
        set(kVTCompressionPropertyKey_AverageBitRate, NSNumber(value: kbps * 1000))
        set(kVTCompressionPropertyKey_ExpectedFrameRate, NSNumber(value: fps))
        // Опорный кадр раз в 2 секунды: после перегрузки сети ядро ждёт именно его.
        set(kVTCompressionPropertyKey_MaxKeyFrameInterval, NSNumber(value: fps * 2))
        set(kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, NSNumber(value: 2))
        set(kVTCompressionPropertyKey_ColorPrimaries, kCVImageBufferColorPrimaries_ITU_R_709_2)
        set(kVTCompressionPropertyKey_TransferFunction, kCVImageBufferTransferFunction_ITU_R_709_2)
        set(kVTCompressionPropertyKey_YCbCrMatrix, kCVImageBufferYCbCrMatrix_ITU_R_709_2)
        VTCompressionSessionPrepareToEncodeFrames(s)
    }

    func encode(_ pb: CVPixelBuffer, us: Int64) {
        let output = self.output
        let status = VTCompressionSessionEncodeFrame(session, imageBuffer: pb, presentationTimeStamp: CMTime(value: us, timescale: 1_000_000),
                                                     duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { status, _, sb in
            guard status == noErr else { output(.failure(DeskError("Кодировщик видео остановился (\(status))"))); return }
            if let sb = sb, let data = annexB(sb) { output(.success((data, UInt64(us)))) }
        }
        if status != noErr { output(.failure(DeskError("Кодировщик видео остановился (\(status))"))) }
    }

    func invalidate() {
        VTCompressionSessionCompleteFrames(session, untilPresentationTimeStamp: .invalid)
        VTCompressionSessionInvalidate(session)
    }
}

/// Кадр VideoToolbox (AVCC) → Annex-B, как от кодировщика в Linux: AUD, у опорного кадра SPS и PPS, затем срезы.
func annexB(_ sb: CMSampleBuffer) -> Data? {
    guard let block = CMSampleBufferGetDataBuffer(sb), let format = CMSampleBufferGetFormatDescription(sb) else { return nil }
    let start: [UInt8] = [0, 0, 0, 1]
    var out = Data(start + [0x09, 0xf0])
    let attachments = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
    let key = !(attachments?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
    var count = 0
    var lengthSize: Int32 = 4
    CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: 0, parameterSetPointerOut: nil,
                                                       parameterSetSizeOut: nil, parameterSetCountOut: &count,
                                                       nalUnitHeaderLengthOut: &lengthSize)
    if key {
        for i in 0..<count {
            var ptr: UnsafePointer<UInt8>?
            var size = 0
            if CMVideoFormatDescriptionGetH264ParameterSetAtIndex(format, parameterSetIndex: i, parameterSetPointerOut: &ptr,
                                                                  parameterSetSizeOut: &size, parameterSetCountOut: nil,
                                                                  nalUnitHeaderLengthOut: nil) == noErr, let p = ptr {
                out.append(contentsOf: start)
                out.append(p, count: size)
            }
        }
    }
    var total = 0
    var raw: UnsafeMutablePointer<CChar>?
    guard CMBlockBufferGetDataPointer(block, atOffset: 0, lengthAtOffsetOut: nil, totalLengthOut: &total, dataPointerOut: &raw) == noErr else {
        return nil
    }
    // Буфер может быть несплошным: тогда копируем целиком.
    var bytes = Data(count: total)
    let copied = bytes.withUnsafeMutableBytes { CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: total, destination: $0.baseAddress!) }
    guard copied == noErr else { return nil }
    let n = Int(lengthSize)
    var i = 0
    while i + n <= total {
        var len = 0
        for k in 0..<n { len = len << 8 | Int(bytes[i + k]) }
        i += n
        guard len > 0, i + len <= total else { break }
        let type = bytes[i] & 0x1f
        // AUD у нас свой, SPS/PPS — из описания формата.
        if type != 9 && !(key && (type == 7 || type == 8)) {
            out.append(contentsOf: start)
            out.append(bytes[i..<(i + len)])
        }
        i += len
    }
    return out
}

// MARK: - Ввод

/// Касания, мышь, клавиши и прокрутка с планшета → события macOS. Нужен «Универсальный доступ» для «Мостика».
/// Все вызовы — на очереди Desks.
final class DeskInput {
    let display: CGDirectDisplayID
    /// Пиксели видео по ширине: планшет двигает курсор в пикселях кадра.
    let videoWidth: Double
    private let fallback: CGRect
    private let source = CGEventSource(stateID: .hidSystemState)
    /// Палец, который сейчас ведёт мышь (касание без трекпада).
    private var touchSlot: UInt32?
    private var buttons: Set<Int> = []
    /// Нажатые модификаторы: клавиша X11 → флаг.
    private var held: [UInt32: CGEventFlags] = [:]
    /// Как ушло нажатие клавиши: код клавиши или символ (отпускание должно совпасть).
    private var downKeys: [UInt32: (code: CGKeyCode?, text: String)] = [:]
    private var lastClick: (at: CFTimeInterval, at2: CGPoint, button: Int, count: Int) = (0, .zero, -1, 0)
    private var scrollRest = (x: 0.0, y: 0.0)
    /// Где курсор по нашим событиям: чтение назад отстаёт, и быстрые сдвиги подряд терялись бы.
    private var pos: CGPoint?

    init(display: CGDirectDisplayID, videoWidth: Double, fallback: CGRect) {
        self.display = display
        self.videoWidth = videoWidth
        self.fallback = fallback
    }

    private var bounds: CGRect {
        let b = CGDisplayBounds(display)
        return b.isEmpty ? fallback : b
    }
    private var flags: CGEventFlags { held.values.reduce(into: CGEventFlags()) { $0.formUnion($1) } }
    private var real: CGPoint { CGEvent(source: nil)?.location ?? CGPoint(x: bounds.midX, y: bounds.midY) }
    /// Курсор: наш, если его не сдвинули мышью Mac (тогда — настоящий).
    private var cursor: CGPoint {
        let r = real
        guard let p = pos, abs(r.x - p.x) < 40, abs(r.y - p.y) < 40 else { return r }
        return p
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        let b = bounds
        return CGPoint(x: min(max(p.x, b.minX), b.maxX - 1), y: min(max(p.y, b.minY), b.maxY - 1))
    }
    private func post(_ e: CGEvent?) {
        guard let e = e else { return }
        e.setIntegerValueField(.eventSourceUserData, value: injectedMark)
        if e.type != .scrollWheel && e.type != .keyDown && e.type != .keyUp && e.type != .flagsChanged { pos = e.location }
        e.post(tap: .cghidEventTap)
    }

    /// Касание: phase 0 — нажатие, 1 — движение, 2 — отпускание; x, y — доли кадра. Ведёт один палец, как мышь.
    func touch(slot: UInt32, phase: Int, x: Double, y: Double) {
        let b = bounds
        let p = clamp(CGPoint(x: b.minX + x * b.width, y: b.minY + y * b.height))
        switch phase {
        case 0:
            if touchSlot != nil {
                // Отпускание прошлого пальца потерялось: не держим кнопку и не игнорируем новые касания.
                if slot != touchSlot { return }
                mouse(0, down: false, at: p)
            }
            touchSlot = slot
            mouse(0, down: true, at: p)
        case 1:
            guard touchSlot == slot else { return }
            let e = CGEvent(mouseEventSource: source, mouseType: .leftMouseDragged, mouseCursorPosition: p, mouseButton: .left)
            e?.flags = flags
            post(e)
        default:
            guard touchSlot == slot else { return }
            touchSlot = nil
            mouse(0, down: false, at: p)
        }
    }

    /// Трекпад: сдвиг курсора в пикселях кадра.
    func pointer(dx: Double, dy: Double) {
        endTouch()
        let k = videoWidth > 0 ? bounds.width / videoWidth : 1
        let c = cursor
        let p = clamp(CGPoint(x: c.x + dx * k, y: c.y + dy * k))
        let (type, button): (CGEventType, CGMouseButton) =
            buttons.contains(0) ? (.leftMouseDragged, .left) :
            buttons.contains(1) ? (.rightMouseDragged, .right) :
            buttons.contains(2) ? (.otherMouseDragged, .center) : (.mouseMoved, .left)
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        e?.flags = flags
        post(e)
    }

    /// Кнопка мыши: 0 — левая, 1 — правая, 2 — средняя.
    func button(_ b: Int, down: Bool) {
        endTouch()
        var p = cursor
        // Курсор на другом мониторе: кнопка нажимается на показанном экране.
        if !bounds.contains(p) { p = clamp(p) }
        mouse(b, down: down, at: p)
    }

    /// Планшет перешёл в трекпад посреди касания: отпустить кнопку касания.
    private func endTouch() {
        guard touchSlot != nil else { return }
        touchSlot = nil
        if buttons.contains(0) { mouse(0, down: false, at: cursor) }
    }

    private func mouse(_ b: Int, down: Bool, at p: CGPoint) {
        let (type, button): (CGEventType, CGMouseButton) = switch b {
        case 1: (down ? .rightMouseDown : .rightMouseUp, .right)
        case 2: (down ? .otherMouseDown : .otherMouseUp, .center)
        default: (down ? .leftMouseDown : .leftMouseUp, .left)
        }
        if down {
            // Двойной щелчок macOS узнаёт по счётчику в событии, а не по времени между событиями.
            let now = CACurrentMediaTime()
            let near = abs(p.x - lastClick.at2.x) < 6 && abs(p.y - lastClick.at2.y) < 6
            let count = lastClick.button == b && near && now - lastClick.at < NSEvent.doubleClickInterval ? lastClick.count + 1 : 1
            lastClick = (now, p, b, count)
            buttons.insert(b)
        } else {
            buttons.remove(b)
        }
        let e = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: p, mouseButton: button)
        e?.setIntegerValueField(.mouseEventClickState, value: Int64(lastClick.button == b ? lastClick.count : 1))
        e?.flags = flags
        post(e)
    }

    /// Прокрутка двумя пальцами (пиксели, как у тачпада). Знак как в Linux: dy > 0 — вниз по содержимому.
    func scroll(dx: Double, dy: Double) {
        scrollRest.x -= dx
        scrollRest.y -= dy
        let ix = Int32(scrollRest.x.rounded(.towardZero))
        let iy = Int32(scrollRest.y.rounded(.towardZero))
        scrollRest.x -= Double(ix)
        scrollRest.y -= Double(iy)
        guard ix != 0 || iy != 0 else { return }
        let e = CGEvent(scrollWheelEvent2Source: source, units: .pixel, wheelCount: 2, wheel1: iy, wheel2: ix, wheel3: 0)
        e?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        e?.location = cursor
        e?.flags = flags
        post(e)
    }

    /// Клавиша X11 (keysym). Ctrl планшета — это ⌘ на Mac (копировать, вставить, отменить), Super — Control, Alt — Option.
    func key(_ sym: UInt32, down: Bool) {
        if let (code, flag) = modifiers[sym] {
            if down { held[sym] = flag } else { held[sym] = nil }
            let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down)
            e?.type = .flagsChanged
            e?.flags = flags
            post(e)
            return
        }
        if !down {
            guard let k = downKeys.removeValue(forKey: sym) else { return }
            send(k.code, k.text, down: false)
            return
        }
        let how: (code: CGKeyCode?, text: String)
        if let code = specialKeys[sym] {
            how = (code, "")
        } else if let scalar = keysymScalar(sym) {
            let ch = Character(scalar)
            // AltGr (правый Alt) — не сочетание, а третий ряд символов: такой символ планшет уже прислал готовым.
            let shortcut = held.contains { !altGr.contains($0.key) && !$0.value.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty }
            if shortcut, let code = KeyLayout.shared.code(ch) {
                how = (code, "")
            } else if ch == " " {
                how = (49, "")
            } else {
                // Текст — символом, а не кодом клавиши: не зависит от раскладки Mac. Планшет шлёт символ уже с Shift.
                how = (nil, String(ch))
            }
        } else {
            return
        }
        downKeys[sym] = how
        send(how.code, how.text, down: true)
    }

    /// Отпустить всё, что зажато с планшета (сеанс закрыт посреди нажатия).
    func release() {
        for (sym, k) in downKeys { downKeys[sym] = nil; send(k.code, k.text, down: false) }
        for (sym, _) in held { key(sym, down: false) }
        for b in buttons { mouse(b, down: false, at: cursor) }
        if touchSlot != nil { touchSlot = nil }
    }

    private func send(_ code: CGKeyCode?, _ text: String, down: Bool) {
        let e = CGEvent(keyboardEventSource: source, virtualKey: code ?? 0, keyDown: down)
        if code == nil {
            let units = Array(text.utf16)
            e?.keyboardSetUnicodeString(stringLength: units.count, unicodeString: units)
            e?.flags = []
        } else {
            e?.flags = flags
        }
        post(e)
    }
}

/// Правый Alt и ISO_Level3_Shift: на европейских клавиатурах это AltGr.
private let altGr: Set<UInt32> = [0xffea, 0xfe03]

/// Модификаторы X11 → код клавиши Mac и флаг.
private let modifiers: [UInt32: (CGKeyCode, CGEventFlags)] = [
    0xffe1: (56, .maskShift), 0xffe2: (60, .maskShift),
    0xffe3: (55, .maskCommand), 0xffe4: (54, .maskCommand),
    0xffe9: (58, .maskAlternate), 0xffea: (61, .maskAlternate), 0xfe03: (61, .maskAlternate),
    0xffeb: (59, .maskControl), 0xffec: (62, .maskControl), 0xffe7: (59, .maskControl), 0xffe8: (62, .maskControl),
]

/// Служебные клавиши X11 → коды клавиш Mac (kVK_*).
private let specialKeys: [UInt32: CGKeyCode] = [
    0xff08: 51, 0xffff: 117, 0xff09: 48, 0xff0d: 36, 0xff8d: 76, 0xff1b: 53,
    0xff51: 123, 0xff52: 126, 0xff53: 124, 0xff54: 125,
    0xff50: 115, 0xff57: 119, 0xff55: 116, 0xff56: 121,
    0xffbe: 122, 0xffbf: 120, 0xffc0: 99, 0xffc1: 118, 0xffc2: 96, 0xffc3: 97,
    0xffc4: 98, 0xffc5: 100, 0xffc6: 101, 0xffc7: 109, 0xffc8: 103, 0xffc9: 111,
]

/// Символ клавиши X11: Latin-1 совпадает с Unicode, остальное — 0x01000000 + код.
func keysymScalar(_ sym: UInt32) -> Unicode.Scalar? {
    if (0x20...0x7e).contains(sym) || (0xa0...0xff).contains(sym) { return Unicode.Scalar(sym) }
    if sym & 0xff00_0000 == 0x0100_0000 { return Unicode.Scalar(sym & 0x00ff_ffff) }
    return nil
}

/// Буква → код клавиши в текущей латинской раскладке Mac (для ⌘C, ⌘V на AZERTY, QWERTZ и т. п.).
/// Раскладку читаем на главном потоке (Text Input Sources требуют его) и обновляем при её смене.
final class KeyLayout {
    static let shared = KeyLayout()
    private let lock = NSLock()
    private var map: [Character: CGKeyCode] = [:]
    private var chars: [CGKeyCode: Character] = [:]
    /// То же с ⌘: у раскладок вроде «Dvorak – QWERTY ⌘» сочетания берутся из другого ряда.
    private var commandChars: [CGKeyCode: Character] = [:]
    private var observing = false

    /// На главном потоке.
    func refresh() {
        var m: [Character: CGKeyCode] = [:]
        var back: [CGKeyCode: Character] = [:]
        var backCommand: [CGKeyCode: Character] = [:]
        if let src = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
           let raw = TISGetInputSourceProperty(src, kTISPropertyUnicodeKeyLayoutData) {
            let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue() as Data
            data.withUnsafeBytes { buf in
                guard let layout = buf.baseAddress?.assumingMemoryBound(to: UCKeyboardLayout.self) else { return }
                for code in 0..<51 {
                    var dead: UInt32 = 0
                    var len = 0
                    var chars = [UniChar](repeating: 0, count: 4)
                    let st = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), 0, UInt32(LMGetKbdType()),
                                            OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &len, &chars)
                    guard st == noErr, len == 1, let s = String(utf16CodeUnits: chars, count: 1).first else { continue }
                    let c = Character(s.lowercased())
                    if m[c] == nil { m[c] = CGKeyCode(code) }
                    back[CGKeyCode(code)] = c
                    dead = 0
                    var n = 0
                    var withCommand = [UniChar](repeating: 0, count: 4)
                    if UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8), UInt32(LMGetKbdType()),
                                      OptionBits(kUCKeyTranslateNoDeadKeysBit), &dead, 4, &n, &withCommand) == noErr, n == 1,
                       let x = String(utf16CodeUnits: withCommand, count: 1).first {
                        backCommand[CGKeyCode(code)] = Character(x.lowercased())
                    }
                }
            }
        }
        lock.lock()
        map = m
        chars = back
        commandChars = backCommand
        let first = !observing
        observing = true
        lock.unlock()
        if first {
            DistributedNotificationCenter.default().addObserver(forName: NSNotification.Name(kTISNotifySelectedKeyboardInputSourceChanged as String),
                                                                object: nil, queue: .main) { _ in KeyLayout.shared.refresh() }
        }
    }

    /// Латинский символ клавиши в текущей латинской раскладке (для сочетаний на устройстве).
    func latin(_ code: CGKeyCode, command: Bool = false) -> Character? {
        lock.lock()
        let empty = chars.isEmpty
        lock.unlock()
        if empty && Thread.isMainThread { refresh() }
        lock.lock()
        defer { lock.unlock() }
        return command ? commandChars[code] ?? chars[code] : chars[code]
    }

    /// Код клавиши для сочетания. Русские буквы — как латинские на тех же местах (Ctrl+С → ⌘C).
    func code(_ ch: Character) -> CGKeyCode? {
        var s = String(ch).lowercased()
        if let i = russian.firstIndex(of: Character(s)) { s = String(latinRow[i]) }
        guard s.count == 1, let c = s.first else { return nil }
        lock.lock()
        let found = map[c]
        lock.unlock()
        return found ?? ansiCodes[c]
    }
}

private let latinRow = Array("qwertyuiop[]asdfghjkl;'zxcvbnm,.`")
private let russian = Array("йцукенгшщзхъфывапролджэячсмитьбюё")

private let ansiCodes: [Character: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
    "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
    "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
    "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
]
