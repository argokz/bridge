package dev.mostik

import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioTrack
import uniffi.mostik_core.AudioSink

/**
 * «Звук ПК на устройстве»: ядро кладёт сюда PCM s16le пакетами по 10 мс, AudioTrack играет его
 * через текущий выход планшета (динамик или подключённые наушники).
 *
 * Запись неблокирующая: ядро не ждёт динамик. Буфер ~120 мс: если ПК присылает быстрее, чем
 * планшет играет, лишнее выбрасывается, и задержка не растёт.
 */
class PcSound(val fp: String, rate: Int, channels: Int, private val ended: (String) -> Unit) : AudioSink {
    private val track: AudioTrack

    init {
        val mask = if (channels == 1) AudioFormat.CHANNEL_OUT_MONO else AudioFormat.CHANNEL_OUT_STEREO
        val min = AudioTrack.getMinBufferSize(rate, mask, AudioFormat.ENCODING_PCM_16BIT)
        val perSecond = rate * channels * 2
        track = AudioTrack.Builder()
            .setAudioAttributes(AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC).build())
            .setAudioFormat(AudioFormat.Builder().setSampleRate(rate).setChannelMask(mask)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).build())
            .setBufferSizeInBytes(maxOf(min * 2, perSecond * 12 / 100))
            .setTransferMode(AudioTrack.MODE_STREAM)
            .setPerformanceMode(AudioTrack.PERFORMANCE_MODE_LOW_LATENCY)
            .build()
        track.play()
    }

    override fun onAudio(pcm: ByteArray) {
        runCatching { track.write(pcm, 0, pcm.size, AudioTrack.WRITE_NON_BLOCKING) }
    }

    override fun onEnd(reason: String) {
        release()
        ended(reason)
    }

    @Synchronized fun release() {
        runCatching { track.pause(); track.flush(); track.release() }
    }
}
