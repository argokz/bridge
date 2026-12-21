import AVFoundation
import CoreAudio
import Foundation

// «Звук Mac на устройстве» (как daemon/src/audio.rs в Linux). Core Audio process tap (macOS 14.2+) снимает весь звук
// системы и глушит его на колонках Mac, пока включено. Звук переводится в PCM s16le 48 кГц стерео и уходит
// на устройство пакетами по 10 мс (команда pcm службы → audio_push ядра → QUIC). Остановка — вернуть звук на Mac:
// tap снимается, колонки снова звучат.

private func property<T>(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T) -> OSStatus {
    var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size = UInt32(MemoryLayout<T>.size)
    return withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(object, &address, 0, nil, &size, $0) }
}

/// Строковое свойство (UID устройства): Core Audio отдаёт его с +1, забираем владение.
private func stringProperty(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
    var value: Unmanaged<CFString>?
    guard property(object, selector, &value) == noErr, let v = value else { return nil }
    return v.takeRetainedValue() as String
}

/// Захват всего звука Mac с заглушёнными колонками.
@available(macOS 14.2, *)
final class SystemAudioTap {
    static let rate = 48000.0
    static let channels: AVAudioChannelCount = 2
    /// 10 мс s16 стерео.
    static let packet = Int(rate / 100) * Int(channels) * 2

    private var tap = AudioObjectID(kAudioObjectUnknown)
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "mostik.audio", qos: .userInteractive)
    private var converter: AVAudioConverter?
    /// Формат того, что приходит: как у tap, но с частотой агрегатного устройства (её задаёт выход Mac).
    private var input: AVAudioFormat?
    private var tapFormat = AudioStreamBasicDescription()
    /// Слушатели Core Audio: смена частоты, выхода по умолчанию, исчезновение устройства.
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    /// Выход Mac сменился или пропал: сеанс надо пересоздать на новом выходе (главный поток).
    private let lost: () -> Void
    private let output = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: rate, channels: channels, interleaved: true)!
    private var pending = Data()
    private let send: (Data) -> Void

    init(send: @escaping (Data) -> Void, lost: @escaping () -> Void) throws {
        self.send = send
        self.lost = lost
        do { try start() } catch {
            stop()
            throw error
        }
    }

    private func start() throws {
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = UUID()
        desc.name = "Мостик"
        desc.isPrivate = true
        // Колонки Mac молчат, пока звук идёт на устройство.
        desc.muteBehavior = .muted
        var status = AudioHardwareCreateProcessTap(desc, &tap)
        guard status == noErr else { throw DeskError("macOS не дала снять звук системы (\(status))") }

        status = property(tap, kAudioTapPropertyFormat, &tapFormat)
        guard status == noErr, tapFormat.mChannelsPerFrame > 0 else { throw DeskError("Неизвестный формат звука системы (\(status))") }

        // Tap читается через частное агрегатное устройство; его часы — текущий выход Mac.
        var device = AudioObjectID(kAudioObjectUnknown)
        _ = property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, &device)
        guard let uid = stringProperty(device, kAudioDevicePropertyDeviceUID) else { throw DeskError("Нет выхода звука Mac") }
        clock = device
        let description: [String: Any] = [
            kAudioAggregateDeviceNameKey: "Мостик",
            kAudioAggregateDeviceUIDKey: "dev.mostik.audio." + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: uid,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: uid]],
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: desc.uuid.uuidString]],
        ]
        status = AudioHardwareCreateAggregateDevice(description as CFDictionary, &aggregate)
        guard status == noErr else { throw DeskError("Не удалось подключиться к звуку системы (\(status))") }

        // Tap сообщает 48 кГц всегда, а звук приходит с частотой выхода (44,1 кГц у USB-ЦАП, 16–24 кГц у гарнитуры).
        try queue.sync { try makeConverter() }
        listen(aggregate, kAudioDevicePropertyNominalSampleRate) { [weak self] in
            self?.queue.async { try? self?.makeConverter() }
        }
        // Выход сменили или он пропал (наушники выключили): пересоздать на новом, иначе колонки так и молчат.
        let system = AudioObjectID(kAudioObjectSystemObject)
        listen(system, kAudioHardwarePropertyDefaultSystemOutputDevice) { [weak self] in self?.lostOutput() }
        listen(aggregate, kAudioDevicePropertyDeviceIsAlive) { [weak self] in self?.lostOutput() }
        listen(device, kAudioDevicePropertyDeviceIsAlive) { [weak self] in self?.lostOutput() }

        status = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, queue) { [weak self] _, data, _, _, _ in
            self?.receive(data)
        }
        guard status == noErr else { throw DeskError("Не удалось читать звук системы (\(status))") }
        status = AudioDeviceStart(aggregate, proc)
        guard status == noErr else { throw DeskError("Звук системы не запустился (\(status))") }
    }

    /// На очереди звука.
    private func makeConverter() throws {
        var rate = Float64(0)
        _ = property(aggregate, kAudioDevicePropertyNominalSampleRate, &rate)
        var format = tapFormat
        if rate > 0 { format.mSampleRate = rate }
        guard let f = AVAudioFormat(streamDescription: &format), let c = AVAudioConverter(from: f, to: output) else {
            throw DeskError("Не удалось перевести звук в формат устройства")
        }
        input = f
        converter = c
    }

    private func listen(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector, _ action: @escaping () -> Void) {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let block: AudioObjectPropertyListenerBlock = { _, _ in action() }
        if AudioObjectAddPropertyListenerBlock(object, &address, DispatchQueue.main, block) == noErr {
            listeners.append((object, address, block))
        }
    }

    /// На главном потоке: выход по умолчанию сменился или устройство пропало.
    private var lostReported = false
    /// Выход, по часам которого идёт захват.
    private var clock = AudioObjectID(kAudioObjectUnknown)
    private func lostOutput() {
        // Уведомления приходят и без настоящей смены (например, при создании агрегатного устройства): проверяем сами.
        var current = AudioObjectID(kAudioObjectUnknown)
        _ = property(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultSystemOutputDevice, &current)
        var alive: UInt32 = 0
        let readable = property(clock, kAudioDevicePropertyDeviceIsAlive, &alive) == noErr
        guard !lostReported, current != clock || !readable || alive == 0 else { return }
        lostReported = true
        lost()
    }

    /// На очереди звука: перевести в s16 48 кГц и отдать пакетами по 10 мс.
    private func receive(_ data: UnsafePointer<AudioBufferList>) {
        guard let converter = converter, let format = input,
              let source = AVAudioPCMBuffer(pcmFormat: format, bufferListNoCopy: data, deallocator: nil),
              source.frameLength > 0 else { return }
        let capacity = AVAudioFrameCount(Double(source.frameLength) * output.sampleRate / format.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: capacity) else { return }
        var given = false
        var error: NSError?
        converter.convert(to: out, error: &error) { _, status in
            if given {
                status.pointee = .noDataNow
                return nil
            }
            given = true
            status.pointee = .haveData
            return source
        }
        guard error == nil, out.frameLength > 0, let samples = out.int16ChannelData else { return }
        pending.append(Data(bytes: samples[0], count: Int(out.frameLength) * Int(SystemAudioTap.channels) * 2))
        while pending.count >= SystemAudioTap.packet {
            send(pending.prefix(SystemAudioTap.packet))
            pending.removeFirst(SystemAudioTap.packet)
        }
    }

    /// Вернуть звук на колонки Mac.
    func stop() {
        for (object, address, block) in listeners {
            var a = address
            AudioObjectRemovePropertyListenerBlock(object, &a, DispatchQueue.main, block)
        }
        listeners.removeAll()
        if aggregate != kAudioObjectUnknown {
            if let p = proc {
                AudioDeviceStop(aggregate, p)
                AudioDeviceDestroyIOProcID(aggregate, p)
            }
            AudioHardwareDestroyAggregateDevice(aggregate)
        }
        if tap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tap) }
        proc = nil
        aggregate = AudioObjectID(kAudioObjectUnknown)
        tap = AudioObjectID(kAudioObjectUnknown)
        queue.sync { pending.removeAll() }
    }
}

/// Звук Mac на одном устройстве за раз (как в Linux). Только главный поток.
final class MacSound {
    private(set) var target: String?
    private var running: AnyObject?
    private let host: (String, String) -> Void
    private let pcm: (String, Data) -> Void
    private let changed: (String?) -> Void
    private let failed: (String, String) -> Void

    init(host: @escaping (String, String) -> Void, pcm: @escaping (String, Data) -> Void, changed: @escaping (String?) -> Void,
         failed: @escaping (String, String) -> Void) {
        self.failed = failed
        self.host = host
        self.pcm = pcm
        self.changed = changed
    }

    static var supported: Bool {
        if #available(macOS 14.2, *) { return true }
        return false
    }

    /// Включить на устройстве `fp`: служба просит устройство играть, затем идёт звук.
    func start(_ fp: String) throws {
        stop(tell: true)
        guard #available(macOS 14.2, *) else { throw DeskError("Нужна macOS 14.2 или новее") }
        host("audio-start", fp)
        do {
            running = try SystemAudioTap(send: { [pcm] in pcm(fp, $0) }, lost: { [weak self] in self?.restart(fp) })
        } catch {
            host("audio-stop", fp)
            throw error
        }
        target = fp
        changed(fp)
    }

    /// Выход Mac сменился: тот же сеанс на новом выходе. Не вышло — звук возвращается на Mac.
    private func restart(_ fp: String) {
        guard target == fp, #available(macOS 14.2, *) else { return }
        (running as? SystemAudioTap)?.stop()
        running = nil
        do {
            running = try SystemAudioTap(send: { [pcm] in pcm(fp, $0) }, lost: { [weak self] in self?.restart(fp) })
        } catch {
            stop(tell: true)
            failed(fp, error.localizedDescription)
        }
    }

    /// Вернуть звук на Mac. tell — сообщить устройству (если оно само остановило, не нужно).
    func stop(tell: Bool) {
        guard let fp = target else { return }
        if #available(macOS 14.2, *) { (running as? SystemAudioTap)?.stop() }
        running = nil
        target = nil
        if tell { host("audio-stop", fp) }
        changed(nil)
    }
}
