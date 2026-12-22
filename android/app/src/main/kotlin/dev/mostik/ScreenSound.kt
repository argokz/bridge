package dev.mostik

import android.Manifest
import android.annotation.SuppressLint
import android.annotation.TargetApi
import android.app.Activity
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.projection.MediaProjection
import android.os.Bundle
import android.os.Process

/**
 * Звук этого устройства к его экрану на компьютере (протокол mostik/15, Android 10+).
 * Android снимает то, что играют приложения (музыка, видео, игры); приложения, которые это запретили,
 * и звонки не слышны. На самом устройстве звук тоже остаётся. Микрофон не записывается, хотя разрешение
 * Android называет так же.
 */
@TargetApi(29)
class ScreenSound(private val id: String, projection: MediaProjection, private val failed: (ScreenSound) -> Unit) {
    companion object {
        private const val RATE = 48_000
        /// 10 мс s16 стерео.
        private const val PACKET = RATE / 100 * 4
        /// Столько тишины подряд ещё шлём (1 с), дальше бережём сеть и батарею.
        private const val QUIET = 100
    }
    @Volatile private var running = true
    private val record: AudioRecord

    init {
        // Свой звук («Звук компьютера на устройстве») не снимаем: он вернулся бы на компьютер эхом.
        val what = AudioPlaybackCaptureConfiguration.Builder(projection)
            .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
            .addMatchingUsage(AudioAttributes.USAGE_GAME)
            .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
            .excludeUid(Process.myUid())
            .build()
        val format = AudioFormat.Builder().setEncoding(AudioFormat.ENCODING_PCM_16BIT).setSampleRate(RATE)
            .setChannelMask(AudioFormat.CHANNEL_IN_STEREO).build()
        val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_STEREO, AudioFormat.ENCODING_PCM_16BIT)
        @SuppressLint("MissingPermission") // разрешение проверяет ScreenService
        val r = AudioRecord.Builder().setAudioFormat(format).setBufferSizeInBytes(maxOf(min * 2, PACKET * 8))
            .setAudioPlaybackCaptureConfig(what).build()
        record = r
        try {
            r.startRecording()
            check(r.recordingState == AudioRecord.RECORDSTATE_RECORDING) { "запись не началась" }
        } catch (e: Exception) {
            r.release()
            throw e
        }
        Thread({ loop() }, "mostik-screen-sound").start()
    }

    private fun loop() {
        Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
        val packet = ByteArray(PACKET)
        var quiet = 0
        var broken = false
        try {
            while (running) {
                val n = record.read(packet, 0, PACKET, AudioRecord.READ_BLOCKING)
                if (n <= 0) { broken = running; break }
                quiet = if (packet.all { it == 0.toByte() }) quiet + 1 else 0
                if (quiet > QUIET) continue
                // Компьютер больше не слушает: остановку сообщит событие ядра.
                if (Core.node?.deskSound(id, packet.copyOf(n)) != true) break
            }
        } finally {
            record.release()
        }
        if (broken) failed(this)
    }

    fun close() {
        running = false
        // Будит read(); сам AudioRecord освобождает поток записи.
        runCatching { record.stop() }
    }
}

/** Прозрачное окно: только спросить у пользователя разрешение на запись звука. */
class SoundActivity : Activity() {
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        // Открыли из старого уведомления, а звук уже не нужен.
        if (ScreenService.current?.waitsSound != true) return finish()
        if (b == null) requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 1)
    }
    override fun onRequestPermissionsResult(request: Int, permissions: Array<out String>, results: IntArray) {
        super.onRequestPermissionsResult(request, permissions, results)
        ScreenService.current?.soundAnswered(checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED)
        finish()
    }
}
