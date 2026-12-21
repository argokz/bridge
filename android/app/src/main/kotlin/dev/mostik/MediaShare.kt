package dev.mostik

import android.content.ComponentName
import android.content.Context
import android.graphics.Bitmap
import android.media.MediaMetadata
import android.media.session.MediaController
import android.media.session.MediaSessionManager
import android.media.session.PlaybackState
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import java.io.ByteArrayOutputStream
import kotlin.math.abs

/**
 * «Сейчас играет» для компьютера (протокол mostik/13): активный плеер телефона уходит на Mac,
 * кнопки и медиаклавиши Mac управляют им. Плееры видны благодаря доступу к уведомлениям (NotifService).
 * Шлём только изменения: смену трека (с обложкой), игру и паузу, перемотку. Только главный поток.
 */
object MediaShare {
    private var manager: MediaSessionManager? = null
    private var controller: MediaController? = null
    private var app = ""
    private var artFor = ""
    /// Что отправили: трек, играет ли, позиция и когда.
    private var sent: Triple<String, Boolean, Long>? = null
    private var sentAt = 0L

    private val callback = object : MediaController.Callback() {
        override fun onMetadataChanged(metadata: MediaMetadata?) = push()
        override fun onPlaybackStateChanged(state: PlaybackState?) = push()
        override fun onSessionDestroyed() = pick(manager?.let { m -> sessions(m) }.orEmpty())
    }
    private val listener = MediaSessionManager.OnActiveSessionsChangedListener { pick(it.orEmpty()) }
    private lateinit var component: ComponentName
    private lateinit var context: Context

    fun start(service: NotifService) {
        context = service.applicationContext
        component = ComponentName(service, NotifService::class.java)
        val m = service.getSystemService(MediaSessionManager::class.java) ?: return
        runCatching {
            m.addOnActiveSessionsChangedListener(listener, component, Handler(Looper.getMainLooper()))
            manager = m
            pick(sessions(m))
        }
    }

    fun stop() {
        runCatching { manager?.removeOnActiveSessionsChangedListener(listener) }
        manager = null
        controller?.unregisterCallback(callback)
        controller = null
        clear()
    }

    /** Переключатель устройства: выключили — у него «ничего не играет», остальным — текущее заново. */
    fun changed(id: String) {
        if (::context.isInitialized && !context.allowed(id, "media")) {
            Core.node?.mediaUpdate(listOf(id), "", "", "", "", 0u, 0u, false, byteArrayOf())
        }
        refresh()
    }

    /** Устройство подключилось (или ядро запустилось позже службы): отправить текущее заново. */
    fun refresh() {
        sent = null
        artFor = ""
        push()
    }

    private fun sessions(m: MediaSessionManager) = runCatching { m.getActiveSessions(component) }.getOrNull().orEmpty()

    /** Играющий плеер, иначе стоящий на паузе, иначе первый (последний активный). */
    private fun pick(list: List<MediaController>) {
        val best = list.firstOrNull { it.playbackState?.state == PlaybackState.STATE_PLAYING }
            ?: list.firstOrNull { it.playbackState?.state == PlaybackState.STATE_PAUSED }
            ?: list.firstOrNull()
        if (best?.sessionToken == controller?.sessionToken) return push()
        controller?.unregisterCallback(callback)
        controller = best
        best?.registerCallback(callback, Handler(Looper.getMainLooper()))
        app = best?.packageName?.let { pkg ->
            runCatching { context.packageManager.getApplicationLabel(context.packageManager.getApplicationInfo(pkg, 0)).toString() }.getOrDefault(pkg)
        } ?: ""
        sent = null
        push()
    }

    private fun clear() {
        if (sent == null && artFor.isEmpty()) return
        sent = null
        artFor = ""
        Core.node?.mediaUpdate(targets(), "", "", "", "", 0u, 0u, false, byteArrayOf())
    }

    /** Кому можно: сопряжённые устройства с включённой «Музыкой в „Сейчас играет“». */
    private fun targets() = Core.state.value.devices.filter { it.paired && context.allowed(it.id, "media") }.map { it.id }

    private fun push() {
        val node = Core.node ?: return
        val c = controller ?: return clear()
        val md = c.metadata
        val st = c.playbackState
        val title = md?.getString(MediaMetadata.METADATA_KEY_TITLE) ?: md?.getString(MediaMetadata.METADATA_KEY_DISPLAY_TITLE) ?: ""
        // Остановленный, сломанный или без названия плеер — ничего не играет. Приложения из списка
        // «не передавать уведомления» не показываем и здесь.
        val state = st?.state ?: PlaybackState.STATE_NONE
        if (title.isEmpty() || state == PlaybackState.STATE_NONE || state == PlaybackState.STATE_STOPPED ||
            state == PlaybackState.STATE_ERROR || context.prefs().getBoolean("block:${c.packageName}", false)) return clear()
        val artist = md?.getString(MediaMetadata.METADATA_KEY_ARTIST) ?: md?.getString(MediaMetadata.METADATA_KEY_ALBUM_ARTIST) ?: ""
        val album = md?.getString(MediaMetadata.METADATA_KEY_ALBUM) ?: ""
        val duration = md?.getLong(MediaMetadata.METADATA_KEY_DURATION)?.coerceAtLeast(0) ?: 0
        val playing = st?.state == PlaybackState.STATE_PLAYING
        // Позиция «сейчас»: плеер сообщает её на момент последнего обновления.
        var position = st?.position?.coerceAtLeast(0) ?: 0
        if (playing && st != null && st.lastPositionUpdateTime > 0) {
            position += ((SystemClock.elapsedRealtime() - st.lastPositionUpdateTime) * st.playbackSpeed).toLong()
        }
        if (duration > 0) position = position.coerceAtMost(duration)
        val key = c.packageName + "\n" + title + "\n" + artist
        // Альбом, длительность и обложка часто приходят позже названия — они тоже повод отправить.
        val art = if (key != artFor) cover(md) else byteArrayOf()
        val sig = key + "\n" + album + "\n" + duration + "\n" + art.isNotEmpty()
        // Тот же трек и состояние, позиция идёт как положено — не шлём (плееры обновляют её часто).
        sent?.let { (k, p, pos) ->
            val expected = pos + if (p) SystemClock.elapsedRealtime() - sentAt else 0
            if (k == sig && p == playing && art.isEmpty() && abs(position - expected) < 2500) return
        }
        // Обложку считаем отправленной только когда она была: пришедшая позже уйдёт следующим обновлением.
        if (art.isNotEmpty()) artFor = key
        sent = Triple(sig, playing, position)
        sentAt = SystemClock.elapsedRealtime()
        node.mediaUpdate(targets(), app, title, artist, album, duration.toULong(), position.toULong(), playing, art)
    }

    /** Обложка до 320 px JPEG (ядро не шлёт больше 256 КБ). */
    private fun cover(md: MediaMetadata?): ByteArray {
        val bmp = md?.getBitmap(MediaMetadata.METADATA_KEY_ALBUM_ART)
            ?: md?.getBitmap(MediaMetadata.METADATA_KEY_ART)
            ?: md?.getBitmap(MediaMetadata.METADATA_KEY_DISPLAY_ICON)
            ?: return byteArrayOf()
        return runCatching {
            val k = 320f / maxOf(bmp.width, bmp.height)
            val small = if (k < 1) Bitmap.createScaledBitmap(bmp, (bmp.width * k).toInt().coerceAtLeast(1), (bmp.height * k).toInt().coerceAtLeast(1), true) else bmp
            ByteArrayOutputStream().also { small.compress(Bitmap.CompressFormat.JPEG, 82, it) }.toByteArray()
        }.getOrDefault(byteArrayOf())
    }

    /** Команда с компьютера (msg::media): 0 играть/пауза, 1 играть, 2 пауза, 3 следующий, 4 предыдущий, 5 перейти. */
    fun control(action: Int, positionMs: Long) {
        val c = controller ?: return
        val t = c.transportControls
        when (action) {
            0 -> if (c.playbackState?.state == PlaybackState.STATE_PLAYING) t.pause() else t.play()
            1 -> t.play()
            2 -> t.pause()
            3 -> t.skipToNext()
            4 -> t.skipToPrevious()
            5 -> t.seekTo(positionMs.coerceAtLeast(0))
        }
    }
}
