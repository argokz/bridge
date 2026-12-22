import AVFoundation
import CoreMedia
import Foundation
import VideoToolbox

// Снимок и запись экрана устройства из окна (PhoneScreen.swift). Видео пишется как пришло (H.264, без пересжатия),
// звук устройства — AAC. Поворот меняет размер кадра, а в одном файле он постоянный: запись продолжается в новом.

let screenAlbum = "С экрана"
/// Начало имени незаконченной записи.
private let unfinishedPrefix = ".mostik-rec-"
/// Снимки сохраняются по одному: иначе два за одну секунду выбрали бы одно имя.
let shotQueue = DispatchQueue(label: "mostik.phone.shot", qos: .userInitiated)

struct RecordError: LocalizedError {
    let text: String
    init(_ text: String) { self.text = text }
    var errorDescription: String? { text }
}

/// Куда класть снимки и записи: в папку устройства рядом со снимками умных папок, поэтому они видны и в «Фото».
/// folder — имя этой папки, как у ядра («имя · код»); занятые имена не затираются.
func screenShotURL(_ folder: String, _ ext: String, now: Date = Date()) throws -> URL {
    let dir = albumsDir.appendingPathComponent(folder.isEmpty ? "Устройство" : folder).appendingPathComponent(screenAlbum)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let f = DateFormatter()
    f.locale = Locale(identifier: "en_US_POSIX")
    f.dateFormat = "yyyy-MM-dd HH.mm.ss"
    let base = (ext == "png" ? "Снимок " : "Запись ") + f.string(from: now)
    var n = 1
    while true {
        let url = dir.appendingPathComponent(base + (n == 1 ? "" : " (\(n))") + "." + ext)
        if !FileManager.default.fileExists(atPath: url.path) { return url }
        n += 1
    }
}

/// Последняя картинка: кадры от опорного до последнего раскодируются заново (слой показа свою не отдаёт).
func lastPicture(_ group: [CMSampleBuffer]) -> CGImage? {
    guard let format = group.first.flatMap(CMSampleBufferGetFormatDescription) else { return nil }
    var session: VTDecompressionSession?
    guard VTDecompressionSessionCreate(allocator: nil, formatDescription: format, decoderSpecification: nil, imageBufferAttributes: nil,
                                       outputCallback: nil, decompressionSessionOut: &session) == noErr, let s = session else { return nil }
    defer { VTDecompressionSessionInvalidate(s) }
    var last: CVImageBuffer?
    let lock = NSLock()
    for sample in group {
        VTDecompressionSessionDecodeFrame(s, sampleBuffer: sample, flags: [], infoFlagsOut: nil) { _, _, image, _, _ in
            lock.lock()
            if let i = image { last = i }
            lock.unlock()
        }
    }
    VTDecompressionSessionWaitForAsynchronousFrames(s)
    lock.lock()
    defer { lock.unlock() }
    guard let image = last else { return nil }
    var out: CGImage?
    VTCreateCGImageFromCVPixelBuffer(image, options: nil, imageOut: &out)
    return out
}

func savePNG(_ image: CGImage, _ url: URL) throws {
    guard let to = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { throw RecordError("Не удалось создать файл снимка") }
    CGImageDestinationAddImage(to, image, nil)
    guard CGImageDestinationFinalize(to) else { throw RecordError("Не удалось записать снимок") }
}

/// Незаконченная запись лежит под скрытым именем: «Фото» и Finder её не показывают, пока её нельзя открыть.
/// Готовая (или уцелевшая после сбоя часть) получает обычное имя; пустая удаляется. nil — сохранять нечего.
func settleRecording(_ part: URL, _ name: () throws -> URL) throws -> URL? {
    let asset = AVURLAsset(url: part)
    guard !asset.tracks(withMediaType: .video).isEmpty, asset.duration.isNumeric, asset.duration.seconds > 0 else {
        try? FileManager.default.removeItem(at: part)
        return nil
    }
    let url = try name()
    try FileManager.default.moveItem(at: part, to: url)
    return url
}

/// Записи, которые прервало аварийное завершение «Мостика»: вызывается один раз при запуске.
func recoverRecordings() {
    let fm = FileManager.default
    for device in (try? fm.contentsOfDirectory(atPath: albumsDir.path)) ?? [] {
        let dir = albumsDir.appendingPathComponent(device).appendingPathComponent(screenAlbum)
        for file in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] where file.hasPrefix(unfinishedPrefix) {
            let part = dir.appendingPathComponent(file)
            let began = (try? fm.attributesOfItem(atPath: part.path)[.creationDate] as? Date) ?? Date()
            _ = try? settleRecording(part) { try screenShotURL(device, "mp4", now: began) }
        }
    }
}

/// Запись. Кадры и звук приходят из разных потоков; время — часы Mac в момент прихода.
final class PhoneRecorder {
    /// Незаконченные файлы: при выходе из приложения их нужно дождаться.
    static let unfinished = DispatchGroup()

    private let queue = DispatchQueue(label: "mostik.phone.record", qos: .userInitiated)
    private let withSound: Bool
    /// Имя готового файла по времени его начала.
    private let makeURL: (Date) throws -> URL
    /// Файл готов или запись не удалась (failed — больше не пишем). Не на главном потоке.
    private let saved: (URL) -> Void
    private let failed: (Error) -> Void
    private var part: Part?
    private var over = false
    private var timer: DispatchSourceTimer?

    init(sound: Bool, url: @escaping (Date) throws -> URL, saved: @escaping (URL) -> Void, failed: @escaping (Error) -> Void) {
        withSound = sound
        makeURL = url
        self.saved = saved
        self.failed = failed
    }

    static func now() -> Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }

    /// Начать с того, что сейчас на экране: кадры от опорного до последнего.
    func begin(_ group: [CMSampleBuffer]) {
        let at = PhoneRecorder.now()
        queue.async { self.open(group, at) }
    }

    func video(_ sample: CMSampleBuffer, key: Bool) {
        let at = PhoneRecorder.now()
        queue.async {
            guard !self.over, let format = CMSampleBufferGetFormatDescription(sample) else { return }
            if let p = self.part, CMFormatDescriptionEqual(p.format, otherFormatDescription: format) {
                p.video(sample, at)
                self.check(p)
            } else if key {
                // Экран повернули: прежний файл закончен, дальше — новый.
                self.close(at)
                self.open([sample], at)
            }
        }
    }

    func sound(_ pcm: Data) {
        guard withSound else { return }
        let at = PhoneRecorder.now()
        queue.async {
            guard let p = self.part, !self.over else { return }
            p.sound(pcm, at)
            self.check(p)
        }
    }

    func finish() {
        let at = PhoneRecorder.now()
        // Войти в группу сразу: выход из приложения может ждать её раньше, чем дойдёт очередь.
        PhoneRecorder.unfinished.enter()
        queue.async {
            self.close(at)
            self.over = true
            self.timer?.cancel()
            PhoneRecorder.unfinished.leave()
        }
    }

    // На очереди записи.

    private func open(_ group: [CMSampleBuffer], _ at: Double) {
        guard !over, !group.isEmpty else { return }
        do { part = try Part(makeURL, group, at, sound: withSound) } catch { return stop(error) }
        // Экран стоит и звука нет — дорожку звука всё равно ведём, иначе за долгую паузу пришлось бы платить в конце.
        guard withSound, timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 2, repeating: 2)
        t.setEventHandler { [weak self] in
            guard let self = self, let p = self.part else { return }
            p.silence(until: PhoneRecorder.now() - 0.3)
            self.check(p)
        }
        timer = t
        t.resume()
    }
    private func check(_ p: Part) {
        if p.writer.status == .failed { stop(p.writer.error ?? RecordError("Запись прервалась")) }
    }
    private func stop(_ error: Error) {
        let broken = part
        part = nil
        timer?.cancel()
        if let url = broken?.salvage() { saved(url) }
        guard !over else { return }
        over = true
        failed(error)
    }
    private func close(_ at: Double) {
        guard let p = part else { return }
        part = nil
        PhoneRecorder.unfinished.enter()
        p.finish(at) { [saved, failed] error in
            var error = error
            if error == nil {
                do { saved(try p.settle()) } catch let e { error = e }
            } else if let url = p.salvage() { saved(url) }
            if let e = error { failed(e) }
            PhoneRecorder.unfinished.leave()
        }
    }

    /// Один файл.
    private final class Part {
        let writer: AVAssetWriter
        let format: CMFormatDescription
        private let video: AVAssetWriterInput
        private var audio: AVAssetWriterInput?
        private var audioFormat: CMAudioFormatDescription?
        private let from: Double
        private var lastVideo = CMTime.zero
        /// Записано звука, кадров 48 кГц от начала файла.
        private var written = 0
        /// Писатель не всегда готов принять сразу; пропускать кадры H.264 нельзя.
        private var waiting: [(AVAssetWriterInput, CMSampleBuffer)] = []
        private static let rate = 48000
        private let name: () throws -> URL
        private let file: URL

        init(_ makeURL: @escaping (Date) throws -> URL, _ group: [CMSampleBuffer], _ at: Double, sound: Bool) throws {
            format = CMSampleBufferGetFormatDescription(group[0])!
            from = at
            let began = Date()
            name = { try makeURL(began) }
            file = try makeURL(began).deletingLastPathComponent().appendingPathComponent(unfinishedPrefix + UUID().uuidString + ".mp4")
            writer = try AVAssetWriter(url: file, fileType: .mp4)
            // Кончился диск или приложение упало — уцелеет всё, кроме последних секунд.
            writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
            video = AVAssetWriterInput(mediaType: .video, outputSettings: nil, sourceFormatHint: format)
            video.expectsMediaDataInRealTime = true
            guard writer.canAdd(video) else { throw RecordError("Это видео нельзя записать в файл") }
            writer.add(video)
            if sound {
                let a = AVAssetWriterInput(mediaType: .audio, outputSettings: [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: Part.rate,
                                                                              AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000])
                a.expectsMediaDataInRealTime = true
                var d = AudioStreamBasicDescription(mSampleRate: Float64(Part.rate), mFormatID: kAudioFormatLinearPCM,
                                                    mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 4,
                                                    mFramesPerPacket: 1, mBytesPerFrame: 4, mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
                CMAudioFormatDescriptionCreate(allocator: nil, asbd: &d, layoutSize: 0, layout: nil, magicCookieSize: 0, magicCookie: nil,
                                               extensions: nil, formatDescriptionOut: &audioFormat)
                if audioFormat != nil, writer.canAdd(a) {
                    writer.add(a)
                    audio = a
                }
            }
            guard writer.startWriting() else { throw writer.error ?? RecordError("Запись не началась") }
            writer.startSession(atSourceTime: Part.time(at))
            // Кадры до последнего нужны только декодеру: их время — раньше начала файла, и на экране их не видно.
            for (i, s) in group.enumerated() { put(s, Part.time(at) - CMTime(value: CMTimeValue(group.count - 1 - i) * 90, timescale: 90000)) }
        }

        func settle() throws -> URL {
            guard let url = try settleRecording(file, name) else { throw RecordError("Запись вышла пустой") }
            return url
        }
        /// После сбоя: сохранить то, что успело записаться, остальное убрать.
        func salvage() -> URL? {
            if writer.status == .writing { writer.cancelWriting() }
            return (try? settleRecording(file, name)) ?? nil
        }

        private static func time(_ s: Double) -> CMTime { CMTime(seconds: s, preferredTimescale: 90000) }

        func video(_ s: CMSampleBuffer, _ at: Double) {
            put(s, max(Part.time(at), lastVideo + CMTime(value: 90, timescale: 90000)))
            // Звука нет (тишина или выключен) — дорожка всё равно идёт рядом с видео, иначе писатель ждал бы её.
            silence(until: at - 0.3)
        }
        private func put(_ s: CMSampleBuffer, _ at: CMTime) {
            var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: at, decodeTimeStamp: .invalid)
            var copy: CMSampleBuffer?
            guard CMSampleBufferCreateCopyWithNewTiming(allocator: nil, sampleBuffer: s, sampleTimingEntryCount: 1, sampleTimingArray: &timing,
                                                        sampleBufferOut: &copy) == noErr, let c = copy else { return }
            lastVideo = at
            append(video, c)
        }

        func sound(_ pcm: Data, _ at: Double) {
            let frames = pcm.count / 4
            let expected = Int((at - from) * Double(Part.rate))
            // Пакеты приходят неровно: паузой считаем только заметный разрыв; ушедшее вперёд выбрасываем.
            if written + frames < expected - Part.rate * 15 / 100 { silence(until: at - Double(frames) / Double(Part.rate)) }
            if frames > 0, written + frames <= expected + Part.rate / 10 { samples(pcm.prefix(frames * 4), frames) }
        }
        func silence(until: Double) {
            guard audio != nil else { return }
            var left = Int((until - from) * Double(Part.rate)) - written
            while left > 0 {
                let n = min(left, Part.rate / 10)
                samples(Data(count: n * 4), n)
                left -= n
            }
        }
        private func samples(_ pcm: Data, _ frames: Int) {
            guard let input = audio, let format = audioFormat else { return }
            var block: CMBlockBuffer?
            var sample: CMSampleBuffer?
            let at = Part.time(from) + CMTime(value: CMTimeValue(written), timescale: CMTimeScale(Part.rate))
            guard CMBlockBufferCreateWithMemoryBlock(allocator: nil, memoryBlock: nil, blockLength: pcm.count, blockAllocator: nil, customBlockSource: nil,
                                                     offsetToData: 0, dataLength: pcm.count, flags: kCMBlockBufferAssureMemoryNowFlag, blockBufferOut: &block) == noErr,
                  let b = block,
                  pcm.withUnsafeBytes({ CMBlockBufferReplaceDataBytes(with: $0.baseAddress!, blockBuffer: b, offsetIntoDestination: 0, dataLength: pcm.count) }) == noErr,
                  CMAudioSampleBufferCreateReadyWithPacketDescriptions(allocator: nil, dataBuffer: b, formatDescription: format, sampleCount: frames,
                                                                       presentationTimeStamp: at, packetDescriptions: nil, sampleBufferOut: &sample) == noErr,
                  let s = sample else { return }
            written += frames
            append(input, s)
        }

        private func append(_ input: AVAssetWriterInput, _ s: CMSampleBuffer) {
            waiting.append((input, s))
            flush()
        }
        /// Каждая дорожка — в своём порядке: неготовая не держит другую.
        private func flush() {
            var stuck: [ObjectIdentifier] = []
            waiting.removeAll { input, s in
                guard writer.status == .writing, !stuck.contains(ObjectIdentifier(input)), input.isReadyForMoreMediaData else {
                    stuck.append(ObjectIdentifier(input))
                    return false
                }
                input.append(s)
                return true
            }
        }

        func finish(_ at: Double, _ done: @escaping (Error?) -> Void) {
            let end = max(at, lastVideo.seconds + 0.01)
            silence(until: end)
            var tries = 0
            while !waiting.isEmpty, writer.status == .writing, tries < 400 {
                usleep(5000)
                flush()
                tries += 1
            }
            guard writer.status == .writing else {
                return done(writer.error ?? RecordError("Запись прервалась"))
            }
            video.markAsFinished()
            audio?.markAsFinished()
            writer.endSession(atSourceTime: Part.time(end))
            writer.finishWriting { [writer] in done(writer.status == .completed ? nil : writer.error ?? RecordError("Файл записи не закрылся")) }
        }
    }
}
