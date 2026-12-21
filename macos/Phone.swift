import AppKit
import Foundation
import MediaPlayer

// Телефон на Mac (протокол mostik/13).
// «Сейчас играет»: то, что играет на телефоне, видно в Пункте управления Mac; кнопки и медиаклавиши
// управляют плеером телефона (MPNowPlayingInfoCenter и MPRemoteCommandCenter).

/// Что играет на устройстве.
struct PhoneTrack: Equatable {
    var device = "", app = "", title = "", artist = "", album = ""
    var duration: Double = 0, position: Double = 0
    var playing = false
    /// Когда пришла позиция: дальше она идёт сама, пока играет.
    var at = Date()
    /// Трек — та же программа, название и исполнитель (так решает и телефон, когда слать обложку).
    var key: String { app + "\n" + title + "\n" + artist }
}

/// Главный поток.
final class PhoneNowPlaying {
    /// Последнее от каждого устройства: трек и его обложка.
    private var tracks: [String: (track: PhoneTrack, art: MPMediaItemArtwork?)] = [:]
    /// Что показано сейчас.
    private(set) var shown: String?
    private var commandsReady = false
    /// action — msg::media (0 играть/пауза, 1 играть, 2 пауза, 3 следующий, 4 предыдущий, 5 перейти), position — мс.
    private let control: (String, Int, UInt64) -> Void
    var enabled = true {
        didSet {
            guard enabled != oldValue else { return }
            // Выключили — только убираем из Пункта управления; включили — показываем то, что уже знаем.
            if enabled { publish() } else { unpublish() }
        }
    }

    init(control: @escaping (String, Int, UInt64) -> Void) {
        self.control = control
    }

    var track: PhoneTrack? { shown.flatMap { tracks[$0]?.track } }

    /// Событие от устройства. art — путь к временному файлу обложки (служба его не удаляет — удаляем мы).
    func update(device: String, _ m: [String: Any]) {
        let str = { (k: String) in m[k] as? String ?? "" }
        let num = { (k: String) in (m[k] as? NSNumber)?.doubleValue ?? 0 }
        let artPath = str("art")
        var image: NSImage?
        if !artPath.isEmpty {
            image = NSImage(contentsOfFile: artPath)
            try? FileManager.default.removeItem(atPath: artPath)
        }
        // Пустая программа — на устройстве ничего не играет.
        if str("app").isEmpty && str("title").isEmpty {
            tracks[device] = nil
        } else {
            let t = PhoneTrack(device: device, app: str("app"), title: str("title"), artist: str("artist"), album: str("album"),
                               duration: num("duration_ms") / 1000, position: num("position_ms") / 1000,
                               playing: m["playing"] as? Bool ?? false, at: Date())
            // Обложка — при смене трека; без новой у того же трека остаётся прежняя.
            var art = tracks[device].flatMap { $0.track.key == t.key ? $0.art : nil }
            if let image = image { art = MPMediaItemArtwork(boundsSize: image.size) { _ in image } }
            tracks[device] = (t, art)
        }
        publish()
    }

    /// Устройства ушли со связи — их треки больше не показываем.
    func keep(_ online: Set<String>) {
        let before = tracks.count
        tracks = tracks.filter { online.contains($0.key) }
        if tracks.count != before { publish() }
    }

    /// Показать: играющее устройство, иначе то, что обновлялось последним.
    private func publish() {
        let best = tracks.values.filter(\.track.playing).max { $0.track.at < $1.track.at }
            ?? tracks.values.max { $0.track.at < $1.track.at }
        shown = best?.track.device
        guard enabled, let (t, art) = best else { return unpublish() }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title.isEmpty ? t.app : t.title,
            MPMediaItemPropertyArtist: t.artist.isEmpty ? t.app : t.artist,
            MPMediaItemPropertyAlbumTitle: t.album,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: position(t),
            MPNowPlayingInfoPropertyPlaybackRate: t.playing ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        if t.duration > 0 { info[MPMediaItemPropertyPlaybackDuration] = t.duration }
        if let a = art { info[MPMediaItemPropertyArtwork] = a }
        setupCommands()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = t.playing ? .playing : .paused
    }

    /// Убрать из Пункта управления и отпустить медиаклавиши: иначе они уходили бы «Мостику» впустую.
    private func unpublish() {
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        guard commandsReady else { return }
        commandsReady = false
        let c = MPRemoteCommandCenter.shared()
        for command in [c.togglePlayPauseCommand, c.playCommand, c.pauseCommand, c.nextTrackCommand, c.previousTrackCommand,
                        c.changePlaybackPositionCommand] as [MPRemoteCommand] {
            command.removeTarget(nil)
            command.isEnabled = false
        }
    }

    /// Кнопки Пункта управления и медиаклавиши → плеер показанного устройства.
    private func setupCommands() {
        guard !commandsReady else { return }
        commandsReady = true
        let c = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ action: Int) {
            command.isEnabled = true
            command.addTarget { [weak self] _ in
                guard let self = self, let id = self.shown, var t = self.tracks[id]?.track else { return .noActionableNowPlayingItem }
                self.control(id, action, 0)
                // Сразу показываем ожидаемое; устройство пришлёт настоящее состояние.
                if action <= 2 {
                    t.position = self.position(t)
                    t.playing = action == 1 || (action == 0 && !t.playing)
                    t.at = Date()
                    self.tracks[id]?.track = t
                    self.publish()
                }
                return .success
            }
        }
        on(c.togglePlayPauseCommand, 0)
        on(c.playCommand, 1)
        on(c.pauseCommand, 2)
        on(c.nextTrackCommand, 3)
        on(c.previousTrackCommand, 4)
        c.changePlaybackPositionCommand.isEnabled = true
        c.changePlaybackPositionCommand.addTarget { [weak self] e in
            guard let self = self, let id = self.shown, let e = e as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            self.control(id, 5, UInt64(max(0, e.positionTime) * 1000))
            return .success
        }
    }

    /// Текущая позиция с учётом того, что трек играет.
    private func position(_ t: PhoneTrack) -> Double {
        let p = t.position + (t.playing ? Date().timeIntervalSince(t.at) : 0)
        return t.duration > 0 ? min(p, t.duration) : p
    }
}
