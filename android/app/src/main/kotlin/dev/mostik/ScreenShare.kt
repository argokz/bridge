package dev.mostik

import android.Manifest
import android.app.Activity
import android.app.KeyguardManager
import android.app.Notification
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.hardware.display.DisplayManager
import android.hardware.display.VirtualDisplay
import android.media.MediaCodec
import android.media.MediaCodecInfo
import android.media.MediaFormat
import android.media.projection.MediaProjection
import android.media.projection.MediaProjectionConfig
import android.media.projection.MediaProjectionManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.HandlerThread
import android.os.IBinder
import android.os.Looper
import android.util.DisplayMetrics
import android.util.Log
import android.view.Display
import android.view.Surface

/**
 * Экран этого устройства в окне компьютера (протокол mostik/14), без отладки и кабеля.
 * Компьютер просит показать экран → Android каждый раз спрашивает пользователя (MediaProjection) →
 * кадры H.264 уходят по защищённому соединению «Мостика». Управление с компьютера — через службу
 * «Мостик · управление» и только если для него включена «Общая мышь и клавиатура» (ScreenInput).
 * Главный поток, кроме кодировщика.
 */
object ScreenShare {
    /// seq отличает просьбы друг от друга: согласие и запуск службы относятся ровно к одной.
    data class Request(val id: String, val name: String, val width: Int, val height: Int, val fps: Int, val kbps: Int, val seq: Int = 0)
    private const val NOTE = 12
    private const val WAIT_MS = 90_000L
    private val main = Handler(Looper.getMainLooper())
    private var count = 0
    /// Ждёт согласия пользователя.
    var pending: Request? = null
        private set
    /// Согласие получено, служба показа ещё запускается.
    private var starting: Request? = null
    var ask: ScreenActivity? = null
    /// Компьютер, который хочет ещё и звук (просьба приходит сразу за просьбой об экране).
    var soundFor: String? = null
    private var expiry: Runnable? = null

    fun request(c: Context, asked: Request) {
        val r = asked.copy(seq = ++count)
        soundFor = null
        // Тот же компьютер просит заново: о конце прежнего показа не сообщаем — он принял бы это за конец нового.
        cancelPending(c, if (pending?.id == r.id) null else "Экран попросил другой компьютер")
        starting?.let { if (it.id != r.id) Core.node?.deskEnd(it.id, "Экран попросил другой компьютер") }
        starting = null
        // Прежний показ (в том числе другому компьютеру) заменяется новым.
        ScreenService.current?.let { s -> s.finish(if (s.request?.id == r.id) null else "Экран показан другому компьютеру") }
        if (!c.allowed(r.id, "screen")) {
            Core.node?.deskEnd(r.id, "Показ экрана выключен на устройстве: карточка этого компьютера → «Показывать экран»")
            return
        }
        pending = r
        expiry = Runnable { cancelPending(c, "На устройстве не подтвердили показ экрана") }.also { main.postDelayed(it, WAIT_MS) }
        // CLEAR_TASK: вопрос от прошлой просьбы, если остался, закрывается, и появляется новый.
        val open = Intent(c, ScreenActivity::class.java).putExtra("seq", r.seq)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
        // Уведомление — всегда: из фона Android может не дать открыть окно.
        val tap = PendingIntent.getActivity(c, NOTE, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        c.getSystemService(NotificationManager::class.java).notify(NOTE, Notification.Builder(c, LinkService.CH_ALERT)
            .setSmallIcon(R.drawable.ic).setContentTitle("«${r.name}» просит показать экран")
            .setContentText("Нажмите и подтвердите. Остановить можно в любой момент")
            .setContentIntent(tap).setAutoCancel(true).setTimeoutAfter(WAIT_MS).build())
        if (c.getSystemService(KeyguardManager::class.java)?.isKeyguardLocked != true) {
            // Службе специальных возможностей Android разрешает открывать окна из фона.
            runCatching { (EdgeInput.current.value ?: c).startActivity(open) }
        }
    }

    /** Компьютер включил или выключил у себя звук этого экрана. До начала показа — просто запоминаем. */
    fun sound(id: String, on: Boolean) {
        if (on) soundFor = id else if (soundFor == id) soundFor = null
        ScreenService.current?.takeIf { it.request?.id == id }?.sound()
    }

    /** Компьютер выбрал другое качество (mostik/16). Просьба та же, второй раз спрашивать не нужно. */
    fun quality(id: String, width: Int, height: Int, fps: Int, kbps: Int) {
        fun Request.with() = copy(width = width, height = height, fps = fps, kbps = kbps)
        pending?.takeIf { it.id == id }?.let { pending = it.with() }
        starting?.takeIf { it.id == id }?.let { starting = it.with() }
        ScreenService.current?.takeIf { it.request?.id == id }?.let { s -> s.request?.let { s.quality(it.with()) } }
    }

    /** Компьютер закрыл окно, передумал или пропал. */
    fun stopped(c: Context, id: String) {
        if (soundFor == id) soundFor = null
        if (pending?.id == id) cancelPending(c, null)
        if (starting?.id == id) starting = null
        ScreenService.current?.takeIf { it.request?.id == id }?.finish(null)
    }

    /** Пользователь выключил «Показывать экран» для этого компьютера. */
    fun revoked(c: Context, id: String) {
        val active = pending?.id == id || starting?.id == id || ScreenService.current?.request?.id == id
        if (!active) return
        stopped(c, id)
        Core.node?.deskEnd(id, "Показ экрана выключен на устройстве")
    }

    /** Соединение пропало — показывать некому. */
    fun online(c: Context, ids: Set<String>) {
        listOfNotNull(pending?.id, starting?.id, ScreenService.current?.request?.id).filter { it !in ids }.forEach { stopped(c, it) }
    }

    /** Пользователь ответил на вопрос Android. Ответ на уже отменённую просьбу ничего не значит. */
    fun answered(a: Activity, seq: Int, code: Int, data: Intent?) {
        val r = pending?.takeIf { it.seq == seq } ?: return
        if (code != Activity.RESULT_OK || data == null) return cancelPending(a, "На устройстве отказались показать экран")
        clear(a)
        starting = r
        val i = Intent(a, ScreenService::class.java).putExtra("code", code).putExtra("data", data).putExtra("seq", seq)
        runCatching { a.startForegroundService(i) }.onFailure {
            Log.w(LinkService.TAG, "показ экрана", it)
            starting = null
            Core.node?.deskEnd(r.id, "Android не дал начать показ экрана")
        }
    }

    /** Служба запустилась: просьба, ради которой её звали, или null, если показ уже не нужен. */
    fun started(seq: Int): Request? = starting?.takeIf { it.seq == seq }?.also { starting = null }

    /** reason null — компьютер сам закончил, отвечать не нужно. */
    private fun cancelPending(c: Context, reason: String?) {
        val r = pending ?: return
        clear(c)
        if (reason != null) Core.node?.deskEnd(r.id, reason)
        // Сначала системный вопрос, потом своё окно: иначе вопрос остался бы на экране без хозяина.
        ask?.let { it.finishActivity(ScreenActivity.ASK); it.finish() }
    }

    private fun clear(c: Context) {
        pending = null
        expiry?.let(main::removeCallbacks)
        expiry = null
        c.getSystemService(NotificationManager::class.java).cancel(NOTE)
    }
}

/** Прозрачное окно: только показать системный вопрос «Начать запись или трансляцию?». */
class ScreenActivity : Activity() {
    companion object { const val ASK = 1 }
    private val seq get() = intent.getIntExtra("seq", 0)
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        ScreenShare.ask?.takeIf { it !== this }?.finish()
        ScreenShare.ask = this
        // Запрос уже закончился (окно открыли из старого уведомления) или окно пересоздано — вопрос уже на экране.
        if (ScreenShare.pending?.seq != seq) return finish()
        if (b != null) return
        val m = getSystemService(MediaProjectionManager::class.java)
        // Android 14+: сразу весь экран, а не одно приложение.
        val ask = if (Build.VERSION.SDK_INT >= 34) m.createScreenCaptureIntent(MediaProjectionConfig.createConfigForDefaultDisplay())
        else m.createScreenCaptureIntent()
        @Suppress("DEPRECATION")
        runCatching { startActivityForResult(ask, ASK) }.onFailure { ScreenShare.answered(this, seq, RESULT_CANCELED, null); finish() }
    }
    @Deprecated("Deprecated in Java")
    override fun onActivityResult(request: Int, code: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(request, code, data)
        ScreenShare.answered(this, seq, code, data)
        finish()
    }
    override fun onDestroy() {
        if (ScreenShare.ask === this) ScreenShare.ask = null
        super.onDestroy()
    }
}

/** Захват и кодирование. Отдельная служба: Android требует тип mediaProjection на время показа. */
class ScreenService : Service() {
    companion object {
        var current: ScreenService? = null
            private set
        private const val STOP = "dev.mostik.SCREEN_STOP"
        private const val NOTE = 13
        private const val SOUND_NOTE = 14
    }
    var request: ScreenShare.Request? = null
        private set
    private var projection: MediaProjection? = null
    private var display: VirtualDisplay? = null
    @Volatile private var codec: MediaCodec? = null
    private var thread: HandlerThread? = null
    private var input: ScreenInput? = null
    private var turn: ScreenTurn? = null
    private var lock: ScreenLock? = null
    private var sound: ScreenSound? = null
    /// Ждём разрешения Android на запись звука.
    var waitsSound = false
        private set
    /// Вход текущего кодировщика.
    private var surface: Surface? = null
    @Volatile private var keyCheck = false
    private var size = 0 to 0
    @Volatile private var done = false
    private val main = Handler(Looper.getMainLooper())

    override fun onBind(i: Intent?): IBinder? = null

    override fun onStartCommand(i: Intent?, flags: Int, startId: Int): Int {
        if (i?.action == STOP) {
            finish("Показ остановлен на устройстве")
            return START_NOT_STICKY
        }
        val r = i?.let { ScreenShare.started(it.getIntExtra("seq", 0)) }
        // startForeground обязателен в ответ на startForegroundService — даже если показывать уже нечего.
        val ok = runCatching {
            val n = note(r?.name ?: request?.name ?: "компьютере")
            // Android 11 даёт записывать звук приложений поверх чужого окна только службе с типом «микрофон».
            // Новее он не нужен, а Android 14 потребовал бы для него разрешение заранее.
            val type = if (Build.VERSION.SDK_INT == 30) ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
            else ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION
            if (Build.VERSION.SDK_INT >= 29) startForeground(NOTE, n, type)
            else startForeground(NOTE, n)
        }
        @Suppress("DEPRECATION")
        val data = i?.getParcelableExtra<Intent>("data")
        if (r == null || data == null || ok.isFailure) {
            r?.let { Core.node?.deskEnd(it.id, "Android не дал начать показ экрана") }
            // Просьбу успели отменить; идущий показ (если есть) не трогаем.
            if (current !== this) { stopForeground(STOP_FOREGROUND_REMOVE); stopSelf(startId) }
            return START_NOT_STICKY
        }
        // Android мог оставить ту же службу с прошлого показа: всё его уже освобождено в finish().
        if (current === this) release(null)
        done = false
        request = r
        current = this
        runCatching { begin(r, i?.getIntExtra("code", 0) ?: 0, data) }.onFailure {
            Log.w(LinkService.TAG, "показ экрана", it)
            finish("Не удалось начать показ экрана: ${it.message}")
        }
        return START_NOT_STICKY
    }

    private fun note(name: String): Notification {
        val stop = PendingIntent.getService(this, NOTE, Intent(this, ScreenService::class.java).setAction(STOP), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, LinkService.CH_SOUND).setSmallIcon(R.drawable.ic)
            .setContentTitle(if (sound == null) "Экран виден на «$name»" else "Экран виден, звук слышен на «$name»").setContentText("Уведомления и пароли на экране тоже видны")
            .setOngoing(true).setShowWhen(false)
            .addAction(Notification.Action.Builder(null, "Остановить", stop).build()).build()
    }

    private fun begin(r: ScreenShare.Request, code: Int, data: Intent) {
        val p = getSystemService(MediaProjectionManager::class.java).getMediaProjection(code, data) ?: error("нет разрешения")
        projection = p
        // Android 14+: слушатель обязателен до создания экрана; onStop — остановили из шторки или заблокировали.
        p.registerCallback(object : MediaProjection.Callback() {
            override fun onStop() {
                if (projection !== p) return
                // Новые версии Android сами заканчивают показ при блокировке, и начать его снова можно только с вопросом.
                val locked = getSystemService(KeyguardManager::class.java).isKeyguardLocked
                finish(if (locked) "Устройство заблокировалось, и Android закончил показ. Разблокируйте его и откройте экран снова" else "Показ остановлен на устройстве")
            }
        }, main)
        thread = HandlerThread("mostik-screen", android.os.Process.THREAD_PRIORITY_URGENT_DISPLAY).apply { start() }
        input = ScreenInput(this)
        turn = ScreenTurn(this)
        restart(r)
        lock = ScreenLock(this)
        getSystemService(DisplayManager::class.java).registerDisplayListener(rotation, main)
        sound()
    }

    /** Включить или выключить звук показа — как сейчас хочет компьютер. Экран показывается в любом случае. */
    fun sound() {
        val r = request ?: return
        val p = projection ?: return
        if (done) return
        val had = sound != null
        closeSound()
        if (ScreenShare.soundFor == r.id) {
            if (Build.VERSION.SDK_INT < 29) return refuseSound("Звук вместе с экраном умеет Android 10 и новее")
            if (checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) return askSound(r)
            sound = runCatching { ScreenSound(r.id, p) { s -> main.post { if (sound === s) { closeSound(); refuseSound("Запись звука на устройстве прервалась") } } } }
                .getOrElse { Log.w(LinkService.TAG, "звук экрана", it); return refuseSound("Android не дал записать звук: ${it.message}") }
        }
        if (had != (sound != null)) getSystemService(NotificationManager::class.java).notify(NOTE, note(r.name))
    }

    private fun closeSound() {
        sound?.close()
        sound = null
        waitsSound = false
        getSystemService(NotificationManager::class.java).cancel(SOUND_NOTE)
    }

    private fun refuseSound(reason: String) {
        val r = request ?: return
        ScreenShare.soundFor = null
        Core.node?.deskSoundEnd(r.id, reason)
        getSystemService(NotificationManager::class.java).notify(NOTE, note(r.name))
    }

    private fun askSound(r: ScreenShare.Request) {
        waitsSound = true
        val open = Intent(this, SoundActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)
        val tap = PendingIntent.getActivity(this, SOUND_NOTE, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)
        getSystemService(NotificationManager::class.java).notify(SOUND_NOTE, Notification.Builder(this, LinkService.CH_ALERT)
            .setSmallIcon(R.drawable.ic).setContentTitle("«${r.name}» просит звук вместе с экраном")
            .setContentText("Нажмите и разрешите запись аудио: Android так называет и звук приложений. Микрофон не записывается")
            .setContentIntent(tap).setAutoCancel(true).build())
        runCatching { (EdgeInput.current.value ?: this).startActivity(open) }
    }

    /** Пользователь ответил на вопрос о записи звука. */
    fun soundAnswered(granted: Boolean) {
        if (!waitsSound) return
        if (granted) return sound()
        closeSound()
        refuseSound("На устройстве не разрешили запись звука. Разрешить: настройки Android → Приложения → Мостик → Разрешения → Микрофон")
    }

    private fun metrics() = DisplayMetrics().also {
        @Suppress("DEPRECATION")
        getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY).getRealMetrics(it)
    }

    fun screenSize() = metrics().let { it.widthPixels to it.heightPixels }

    /** Другое качество в том же показе. Не вышло — остаётся прежнее. */
    fun quality(r: ScreenShare.Request) {
        val before = request ?: return
        if (done || r == before) return
        val old = codec
        request = r
        runCatching { restart(r) }.onFailure {
            Log.w(LinkService.TAG, "качество экрана", it)
            if (codec === old) request = before else finish("Кодировщик видео не перезапустился: ${it.message}")
        }
    }

    /** Повернуть экран на время показа. */
    fun turn(to: Int) {
        val id = request?.id ?: return
        if (!done) turn?.set(to) { reason -> Core.node?.deskTurnFailed(id, to.toUByte(), reason) }
    }

    /** Разблокировать по просьбе компьютера: пусто — разбудить и показать ввод кода. */
    fun unlock(secret: String) { if (!done) lock?.unlock(secret) }
    /** Проверить, не изменилась ли блокировка или разрешение на неё. */
    fun lockChanged() { if (!done) lock?.changed() }

    /** Компьютеру запретили управлять: экран возвращается к своей ориентации. */
    fun turnRevoked() { turn?.revoked() }

    /** Экран повернули или сложили: новый размер кадра в том же показе (второй раз спрашивать не нужно). */
    private val rotation = object : DisplayManager.DisplayListener {
        override fun onDisplayAdded(id: Int) {}
        override fun onDisplayRemoved(id: Int) {}
        override fun onDisplayChanged(id: Int) {
            val r = request ?: return
            if (id != Display.DEFAULT_DISPLAY || done) return
            val m = metrics()
            if (m.widthPixels to m.heightPixels == size) return
            runCatching { restart(r) }.onFailure { finish("Кодировщик видео не перезапустился: ${it.message}") }
        }
    }

    private fun restart(r: ScreenShare.Request) {
        val m = metrics()
        val c = MediaCodec.createEncoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        val video = c.codecInfo.getCapabilitiesForType(MediaFormat.MIMETYPE_VIDEO_AVC).videoCapabilities
        // Вписать экран в запрошенный размер (он — для любой ориентации) с шагом, который понимает кодировщик.
        val limit = maxOf(r.width, r.height).toFloat()
        var k = minOf(1f, limit / maxOf(m.widthPixels, m.heightPixels))
        fun fit(v: Int, step: Int) = ((v * k).toInt() / step * step).coerceAtLeast(step)
        val sw = maxOf(2, video?.widthAlignment ?: 16)
        val sh = maxOf(2, video?.heightAlignment ?: 16)
        while (video != null && !video.isSizeSupported(fit(m.widthPixels, sw), fit(m.heightPixels, sh)) && k > 0.25f) k *= 0.9f
        val w = fit(m.widthPixels, sw)
        val h = fit(m.heightPixels, sh)
        // Крупный кадр не каждый кодировщик тянет с запрошенной частотой.
        val top = runCatching { video?.getSupportedFrameRatesFor(w, h)?.upper?.toInt() }.getOrNull() ?: r.fps
        val fps = minOf(r.fps, maxOf(top, 10))
        val rate = (r.kbps * 1000).let { video?.bitrateRange?.clamp(it) ?: it }
        // quick: кадр — сразу на выход, без очереди внутри кодировщика.
        fun format(quick: Boolean) = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, w, h).apply {
            setInteger(MediaFormat.KEY_COLOR_FORMAT, MediaCodecInfo.CodecCapabilities.COLOR_FormatSurface)
            setInteger(MediaFormat.KEY_BIT_RATE, rate)
            setInteger(MediaFormat.KEY_FRAME_RATE, fps)
            // Экран с частотой 90–120 Гц отдаёт больше кадров, чем просили: лишние — мимо кодировщика.
            if (Build.VERSION.SDK_INT >= 29) setFloat(MediaFormat.KEY_MAX_FPS_TO_ENCODER, fps.toFloat())
            // Опорный кадр раз в 2 секунды: после перегрузки сети ядро ждёт именно его.
            setInteger(MediaFormat.KEY_I_FRAME_INTERVAL, 2)
            // Экран стоит — повторяем кадр, чтобы последний не застрял в декодере.
            setLong(MediaFormat.KEY_REPEAT_PREVIOUS_FRAME_AFTER, 100_000)
            setInteger(MediaFormat.KEY_PRIORITY, 0)
            if (quick) {
                setInteger(MediaFormat.KEY_LATENCY, 1)
                if (Build.VERSION.SDK_INT >= 29) setInteger(MediaFormat.KEY_MAX_B_FRAMES, 0)
            }
        }
        val next = try {
            val output = Output(r.id, c, rate)
            c.setCallback(output, Handler(thread!!.looper))
            // Быстрый режим принимает не каждый кодировщик: тогда как обычно.
            runCatching { c.configure(format(true), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE) }.onFailure {
                Log.w(LinkService.TAG, "кодировщик без быстрого режима", it)
                c.reset()
                c.setCallback(output, Handler(thread!!.looper))
                c.configure(format(false), null, null, MediaCodec.CONFIGURE_FLAG_ENCODE)
            }
            c.createInputSurface()
        } catch (e: Exception) {
            c.release()
            throw e
        }
        val old = codec
        val oldSurface = surface
        val oldSize = size
        size = m.widthPixels to m.heightPixels
        surface = next
        codec = c
        // Два кодировщика сразу тянет не каждое устройство: не запустился — показ продолжает прежний.
        try {
            c.start()
        } catch (e: Exception) {
            codec = old
            surface = oldSurface
            size = oldSize
            c.release()
            next.release()
            throw e
        }
        val d = display
        if (d == null) {
            // Один экран на показ: Android 14+ не даёт создать второй, при повороте меняем размер этого.
            display = projection!!.createVirtualDisplay("Мостик", w, h, m.densityDpi,
                DisplayManager.VIRTUAL_DISPLAY_FLAG_AUTO_MIRROR, next, null, null)
        } else {
            d.surface = null
            d.resize(w, h, m.densityDpi)
            d.surface = next
        }
        old?.let { runCatching { it.stop() }; it.release() }
        oldSurface?.release()
    }

    /** Кадры ждут опорного, а экран может стоять: просим опорный и заново подаём картинку, пока он не уйдёт. */
    private fun checkKey(id: String) {
        if (keyCheck) return
        keyCheck = true
        fun ask() = runCatching { codec?.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_REQUEST_SYNC_FRAME, 0) }) }
        // Первая просьба — сразу: каждые лишние 100 мс — замершая картинка.
        main.post { if (!done) ask() }
        main.postDelayed({
            keyCheck = false
            if (done || Core.node?.deskNeedsKey(id) != true) return@postDelayed
            ask()
            runCatching {
                display?.let { it.surface = null; it.surface = surface }
            }
            checkKey(id)
        }, 400)
    }

    private inner class Output(val id: String, val own: MediaCodec, val rate: Int) : MediaCodec.Callback() {
        /// Какую долю битрейта сейчас тянет сеть, в процентах.
        private var share = 100
        private var head = ByteArray(0)
        override fun onInputBufferAvailable(c: MediaCodec, index: Int) {}
        override fun onOutputFormatChanged(c: MediaCodec, format: MediaFormat) {}
        override fun onError(c: MediaCodec, e: MediaCodec.CodecException) {
            main.post { if (codec === own) finish("Кодировщик видео остановился") }
        }
        override fun onOutputBufferAvailable(c: MediaCodec, index: Int, info: MediaCodec.BufferInfo) {
            val data = try {
                val b = c.getOutputBuffer(index)
                ByteArray(info.size).also {
                    if (b != null) { b.position(info.offset); b.limit(info.offset + info.size); b.get(it) }
                    c.releaseOutputBuffer(index, false)
                }
            } catch (_: IllegalStateException) { return } // кодировщик уже сменили или остановили
            if (done || codec !== own || data.isEmpty()) return
            // SPS и PPS приходят один раз отдельно: ставим их перед каждым опорным кадром.
            if (info.flags and MediaCodec.BUFFER_FLAG_CODEC_CONFIG != 0) { head = data; return }
            val key = info.flags and MediaCodec.BUFFER_FLAG_KEY_FRAME != 0
            val frame = if (key) head + data else data
            if (Core.node?.deskFrame(id, frame, info.presentationTimeUs.coerceAtLeast(0).toULong()) != true) main.post { if (codec === own) finish(null) }
            else if (Core.node?.deskNeedsKey(id) == true) checkKey(id)
            val now = Core.node?.deskRate(id)?.toInt() ?: return
            if (now != share) {
                share = now
                runCatching { c.setParameters(Bundle().apply { putInt(MediaCodec.PARAMETER_KEY_VIDEO_BITRATE, (rate.toLong() * now / 100).toInt()) }) }
            }
        }
    }

    fun touch(phase: Int, x: Float, y: Float) { if (!done) lock?.used(); if (!done) input?.touch(phase, (x * size.first).toInt(), (y * size.second).toInt(), size.first, size.second) }
    fun key(keysym: Long, down: Boolean) { if (!done) lock?.used(); if (!done) input?.key(keysym, down) }

    /** reason null — компьютер сам закончил или пропал: отвечать не нужно. */
    fun finish(reason: String?) {
        if (done) return
        release(reason)
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun release(reason: String?) {
        done = true
        if (current === this) current = null
        val id = request?.id
        if (id != null && reason != null) Core.node?.deskEnd(id, reason)
        runCatching { getSystemService(DisplayManager::class.java).unregisterDisplayListener(rotation) }
        closeSound()
        input?.close()
        input = null
        turn?.close()
        turn = null
        lock?.close()
        lock = null
        display?.release()
        display = null
        codec?.let { runCatching { it.stop() }; it.release() }
        codec = null
        surface?.release()
        surface = null
        projection?.also { projection = null }?.stop()
        thread?.quitSafely()
        thread = null
    }

    override fun onDestroy() {
        finish("Показ остановлен на устройстве")
        super.onDestroy()
    }
}
