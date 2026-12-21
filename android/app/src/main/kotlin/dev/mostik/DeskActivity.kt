package dev.mostik

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.text.InputType
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.KeyCharacterMap
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.SurfaceHolder
import android.view.SurfaceView
import android.view.View
import android.view.WindowInsets
import android.view.WindowInsetsController
import android.view.WindowManager
import android.view.inputmethod.BaseInputConnection
import android.view.inputmethod.EditorInfo
import android.view.inputmethod.InputConnection
import android.view.inputmethod.InputMethodManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.RadioButton
import android.widget.RadioGroup
import android.widget.TextView
import android.widget.Toast
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import kotlin.math.abs
import kotlin.math.hypot
import uniffi.mostik_core.VideoSink

/** Настройки «Экрана компьютера» для конкретного ПК. */
object DeskPrefs {
    /** Размер второго экрана: доля физического разрешения планшета. */
    val SIZES = listOf("Крупно" to 0.5f, "Средне" to 0.67f, "Чётко" to 1.0f)
    val QUALITY = listOf("Экономно" to 8000, "Обычно" to 15000, "Высокое" to 30000)
    val FPS = listOf("60 к/с" to 60, "30 к/с" to 30)

    /** mode 0 — второй экран (по умолчанию касание), 1 — управление ПК (по умолчанию трекпад). */
    fun trackpad(c: Context, id: String, mode: Int) = c.prefs().getBoolean("desk_pad$mode:$id", mode == 1)
    fun setTrackpad(c: Context, id: String, mode: Int, v: Boolean) = c.prefs().edit().putBoolean("desk_pad$mode:$id", v).apply()
    fun size(c: Context, id: String) = c.prefs().getInt("desk_size:$id", 0)
    fun quality(c: Context, id: String) = c.prefs().getInt("desk_q:$id", 1)
    fun fps(c: Context, id: String) = c.prefs().getInt("desk_fps:$id", 0)
    fun set(c: Context, key: String, id: String, v: Int) = c.prefs().edit().putInt("$key:$id", v).apply()

    /** Второй экран закрылся не по кнопке (обрыв, погас экран): вернуть его при следующей встрече, сутки. */
    private const val RESTORE_S = 24 * 3600L
    fun wantRestore(c: Context, id: String) =
        System.currentTimeMillis() / 1000 - c.prefs().getLong("desk_restore:$id", 0) < RESTORE_S
    fun markRestore(c: Context, id: String) = c.prefs().edit().putLong("desk_restore:$id", System.currentTimeMillis() / 1000).apply()
    fun clearRestore(c: Context, id: String) = c.prefs().edit().remove("desk_restore:$id").apply()
}

/**
 * «Экран компьютера»: видео H.264 от ПК на весь экран (аппаратный декодер с низкой задержкой),
 * ввод — касаниями (как сенсорный монитор) или трекпадом (курсор, клики, прокрутка двумя пальцами),
 * экранная клавиатура сжимает изображение, а не закрывает его. Панель сверху: выход, клавиатура, режим, настройки.
 * Режим 0 — второй экран (новый монитор под размер планшета), 1 — основной экран ПК.
 */
class DeskActivity : Activity(), SurfaceHolder.Callback {
    companion object {
        private const val TAG = "MostikDesk"
        fun start(c: Context, device: String, mode: Int) =
            c.startActivity(Intent(c, DeskActivity::class.java).putExtra("device", device).putExtra("mode", mode))
        fun intent(c: Context, device: String, mode: Int): Intent =
            Intent(c, DeskActivity::class.java).putExtra("device", device).putExtra("mode", mode)
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        /** Открыт ли сейчас «Экран компьютера» (чтобы не открыть второй поверх). */
        @Volatile var showing = false
    }

    /** Вы сами закрыли экран (✕, «Назад», ушли в другое приложение): не возвращать его сам. */
    private var userExit = false

    private fun exit() {
        userExit = true
        if (mode == 0) DeskPrefs.clearRestore(this, device)
        finish()
    }

    private lateinit var device: String
    private var mode = 0
    private lateinit var root: FrameLayout
    private lateinit var surface: SurfaceView
    private lateinit var keyInput: KeyInput
    private lateinit var bar: LinearLayout
    private lateinit var handle: TextView
    private lateinit var modeBtn: TextView
    private val ui = Handler(Looper.getMainLooper())
    private val frames = ArrayBlockingQueue<Pair<ByteArray, Long>>(30)
    @Volatile private var running = false
    /** Поколение декодера: после перезапуска старый поток видит чужой номер и выходит. */
    @Volatile private var gen = 0
    private var decoder: Thread? = null
    private var reqW = 0
    private var reqH = 0
    @Volatile private var videoW = 0
    @Volatile private var videoH = 0
    private var imeBottom = 0
    private var trackpad = false
    private var gesturePad = false
    /** Нажатые клавиши внешней клавиатуры → отправленный символ. */
    private val pressed = HashMap<Int, Int>()
    /// Mac набирает текст символами: ему нужен готовый символ (с Shift и AltGr), а не клавиша без них.
    private val toMac by lazy { Core.device(device)?.model == "macOS" }

    private val sink = object : VideoSink {
        override fun onFrame(data: ByteArray, ptsUs: ULong) {
            // Декодер не успевает — лучше пропустить старое, чем копить задержку.
            if (!frames.offer(data to ptsUs.toLong())) {
                frames.clear()
                frames.offer(data to ptsUs.toLong())
            }
        }
        override fun onEnd(reason: String) {
            runOnUiThread { if (!isFinishing) { Toast.makeText(this@DeskActivity, reason, Toast.LENGTH_LONG).show(); finish() } }
        }
    }

    private fun dp(v: Float) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, resources.displayMetrics)

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        device = intent.getStringExtra("device") ?: return finish()
        mode = intent.getIntExtra("mode", 0)
        showing = true
        // Предложение «Вернуть второй экран» больше не нужно.
        getSystemService(android.app.NotificationManager::class.java).cancel(12)
        trackpad = DeskPrefs.trackpad(this, device, mode)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        root = FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }
        surface = SurfaceView(this)
        root.addView(surface, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER))
        keyInput = KeyInput(this)
        root.addView(keyInput, FrameLayout.LayoutParams(1, 1))
        buildBar()
        setContentView(root)
        immersive()
        // Клавиатура: сдвигаем низ кадра над ней (полноэкранный режим не умеет adjustResize).
        root.setOnApplyWindowInsetsListener { _, ins ->
            val ime = if (Build.VERSION.SDK_INT >= 30) ins.getInsets(WindowInsets.Type.ime()).bottom else 0
            if (ime != imeBottom) { imeBottom = ime; fitVideo() }
            ins
        }
        surface.holder.addCallback(this)
        // Режим фиксируется на весь жест: переключение посреди касания не оставит кнопку нажатой.
        surface.setOnTouchListener { _, e ->
            if (e.actionMasked == MotionEvent.ACTION_DOWN) gesturePad = trackpad
            if (gesturePad) pad(e) else touch(e)
            true
        }
        showBar()
    }

    private fun immersive() {
        if (Build.VERSION.SDK_INT >= 30) {
            window.setDecorFitsSystemWindows(false)
            window.insetsController?.let {
                it.hide(WindowInsets.Type.systemBars())
                it.systemBarsBehavior = WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
            }
        } else {
            @Suppress("DEPRECATION")
            window.decorView.systemUiVisibility = View.SYSTEM_UI_FLAG_FULLSCREEN or View.SYSTEM_UI_FLAG_HIDE_NAVIGATION or View.SYSTEM_UI_FLAG_IMMERSIVE_STICKY
        }
    }

    // ───── панель ─────

    private fun pill(text: String, onClick: () -> Unit) = TextView(this).apply {
        this.text = text
        setTextColor(Color.WHITE)
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
        val p = dp(12f).toInt(); setPadding(p, dp(8f).toInt(), p, dp(8f).toInt())
        setOnClickListener { onClick(); showBar() }
    }

    private fun buildBar() {
        bar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            background = GradientDrawable().apply { setColor(0xCC202124.toInt()); cornerRadius = dp(22f) }
            setPadding(dp(6f).toInt(), 0, dp(6f).toInt(), 0)
        }
        bar.addView(pill("✕  Выход") { exit() })
        bar.addView(pill("⌨  Клавиатура") { toggleKeyboard() })
        modeBtn = pill("") { setTrackpad(!trackpad) }
        bar.addView(modeBtn)
        bar.addView(pill("⚙  Настройки") { settings() })
        root.addView(bar, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT,
            Gravity.TOP or Gravity.CENTER_HORIZONTAL).apply { topMargin = dp(10f).toInt() })
        // Ручка видна всегда: панель прячется, а выйти можно в любой момент.
        handle = TextView(this).apply {
            text = "▾ Мостик"
            setTextColor(Color.WHITE)
            alpha = 0.6f
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 13f)
            background = GradientDrawable().apply { setColor(0x99202124.toInt()); cornerRadius = dp(12f) }
            val p = dp(10f).toInt(); setPadding(p, dp(4f).toInt(), p, dp(4f).toInt())
            setOnClickListener { showBar() }
        }
        root.addView(handle, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT,
            Gravity.TOP or Gravity.CENTER_HORIZONTAL).apply { topMargin = dp(2f).toInt() })
        updateModeButton()
    }

    private val hideBar = Runnable { bar.visibility = View.GONE; handle.visibility = View.VISIBLE }
    private fun showBar() {
        bar.visibility = View.VISIBLE
        handle.visibility = View.GONE
        ui.removeCallbacks(hideBar)
        ui.postDelayed(hideBar, 4000)
    }

    private fun updateModeButton() { modeBtn.text = if (trackpad) "🖱  Трекпад" else "👆  Касание" }

    private fun setTrackpad(v: Boolean) {
        trackpad = v
        DeskPrefs.setTrackpad(this, device, mode, v)
        updateModeButton()
        Toast.makeText(this, if (v) "Трекпад: палец двигает курсор, касание — клик, два пальца — прокрутка и правый клик"
            else "Касание: палец работает как на сенсорном экране", Toast.LENGTH_SHORT).show()
    }

    private fun settings() {
        val box = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL; val p = dp(20f).toInt(); setPadding(p, p / 2, p, 0) }
        fun group(title: String, items: List<String>, selected: Int, onPick: (Int) -> Unit) {
            box.addView(TextView(this).apply { text = title; setTextSize(TypedValue.COMPLEX_UNIT_SP, 15f); setPadding(0, dp(10f).toInt(), 0, 0) })
            val g = RadioGroup(this).apply { orientation = RadioGroup.HORIZONTAL }
            items.forEachIndexed { i, t -> g.addView(RadioButton(this).apply { id = i + 1; text = t }) }
            g.check(selected + 1)
            g.setOnCheckedChangeListener { _, id -> onPick(id - 1) }
            box.addView(g)
        }
        var restart = false
        if (mode == 0) group("Размер второго экрана", DeskPrefs.SIZES.map { it.first }, DeskPrefs.size(this, device)) { DeskPrefs.set(this, "desk_size", device, it); restart = true }
        group("Качество", DeskPrefs.QUALITY.map { it.first }, DeskPrefs.quality(this, device)) { DeskPrefs.set(this, "desk_q", device, it); restart = true }
        group("Частота кадров", DeskPrefs.FPS.map { it.first }, DeskPrefs.fps(this, device)) { DeskPrefs.set(this, "desk_fps", device, it); restart = true }
        group("Ввод в этом режиме", listOf("Касание", "Трекпад"), if (trackpad) 1 else 0) { setTrackpad(it == 1) }
        AlertDialog.Builder(this).setTitle("Экран компьютера").setView(box)
            .setPositiveButton("Готово") { _, _ -> if (restart) restartStream() }
            .setOnDismissListener { immersive() }
            .show()
    }

    // ───── видео ─────

    private fun requestSize(): Pair<Int, Int> {
        val m = resources.displayMetrics
        var w = maxOf(m.widthPixels, root.width, m.heightPixels)
        var h = minOf(maxOf(m.heightPixels, root.height), maxOf(m.widthPixels, root.width))
        if (mode == 0) {
            val k = DeskPrefs.SIZES[DeskPrefs.size(this, device)].second
            w = (w * k).toInt(); h = (h * k).toInt()
        }
        return (w and 7.inv()) to (h and 7.inv())
    }

    override fun surfaceCreated(h: SurfaceHolder) {
        val (w, hh) = requestSize()
        reqW = w; reqH = hh
        running = true
        val g = ++gen
        decoder = Thread({ decode(h, g) }, "mostik-decoder").apply { start() }
        if (!startStream()) {
            Toast.makeText(this, "Компьютер не на связи", Toast.LENGTH_SHORT).show()
            finish()
        }
    }

    private fun startStream(): Boolean {
        val kbps = DeskPrefs.QUALITY[DeskPrefs.quality(this, device)].second
        val fps = DeskPrefs.FPS[DeskPrefs.fps(this, device)].second
        val ok = Core.node?.deskStart(device, mode.toUByte(), reqW.toUInt(), reqH.toUInt(), fps.toUInt(), kbps.toUInt(), sink) == true
        if (ok && mode == 0) DeskPrefs.markRestore(this, device)
        return ok
    }

    /** Новые размер/качество: перезапуск сеанса и декодера. */
    private fun restartStream() {
        stopDecoder()
        Core.node?.deskStop(device)
        frames.clear()
        val (w, h) = requestSize()
        reqW = w; reqH = h
        running = true
        val g = ++gen
        decoder = Thread({ decode(surface.holder, g) }, "mostik-decoder").apply { start() }
        ui.postDelayed({ if (!startStream()) finish() }, 400)
    }

    override fun surfaceChanged(h: SurfaceHolder, f: Int, w: Int, hh: Int) {}
    override fun surfaceDestroyed(h: SurfaceHolder) = stopAll()

    /** Ступени настроек: 0 — ключи низкой задержки производителя, 1 — стандартный KEY_LOW_LATENCY,
     *  2 — только приоритет реального времени, 3 — ничего. Декодеры отвергают незнакомое по-разному. */
    private fun lowLatency(fmt: MediaFormat, level: Int, name: String) {
        when (level) {
            0 -> when {
                name.startsWith("OMX.hisi") || name.startsWith("c2.hisi") -> {
                    fmt.setInteger("vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-req", 1)
                    fmt.setInteger("vendor.hisi-ext-low-latency-video-dec.video-scene-for-low-latency-rdy", -1)
                }
                name.startsWith("OMX.qcom") || name.startsWith("c2.qti") -> fmt.setInteger("vendor.qti-ext-dec-low-latency.enable", 1)
                name.startsWith("OMX.Exynos") || name.startsWith("c2.exynos") -> fmt.setInteger("vendor.rtc-ext-dec-low-latency.enable", 1)
            }
            1 -> if (Build.VERSION.SDK_INT >= 30) fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
        }
        if (level <= 2) fmt.setInteger(MediaFormat.KEY_PRIORITY, 0)
    }

    private fun decode(h: SurfaceHolder, my: Int) {
        fun alive() = running && gen == my
        var codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        val queued = ConcurrentHashMap<Long, Long>()
        var drain: Thread? = null
        try {
            // Не все декодеры принимают все параметры: от полного набора к простому.
            for (level in 0..3) {
                val fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, reqW, reqH)
                lowLatency(fmt, level, codec.name)
                try {
                    codec.configure(fmt, h.surface, null, 0)
                    Log.i(TAG, "декодер ${codec.name}, уровень настроек $level")
                    break
                } catch (e: MediaCodec.CodecException) {
                    if (level == 3) throw e
                    codec.release()
                    codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
                }
            }
            codec.start()
            val c = codec
            // Готовые кадры забираем отдельным потоком сразу, не дожидаясь следующего входного кадра.
            drain = Thread({
                val info = MediaCodec.BufferInfo()
                var sum = 0L; var n = 0; var last = SystemClock.elapsedRealtime()
                while (alive()) {
                    val o = try { c.dequeueOutputBuffer(info, 10_000) } catch (e: IllegalStateException) { break }
                    when {
                        o >= 0 -> {
                            queued.remove(info.presentationTimeUs)?.let { sum += SystemClock.elapsedRealtime() - it; n++ }
                            c.releaseOutputBuffer(o, true)
                        }
                        o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> onVideoSize(c.outputFormat)
                    }
                    val now = SystemClock.elapsedRealtime()
                    if (now - last > 3000 && n > 0) {
                        Log.i(TAG, "задержка декодера ${sum / n} мс, кадров $n за ${(now - last) / 1000} с")
                        sum = 0; n = 0; last = now
                    }
                }
            }, "mostik-render").apply { start() }
            while (alive()) {
                val (data, pts) = frames.poll(50, TimeUnit.MILLISECONDS) ?: continue
                val i = codec.dequeueInputBuffer(20_000)
                if (i >= 0) {
                    codec.getInputBuffer(i)!!.apply { clear(); put(data) }
                    queued[pts] = SystemClock.elapsedRealtime()
                    codec.queueInputBuffer(i, 0, data.size, pts, 0)
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "декодер", e)
            runOnUiThread { if (!isFinishing && alive()) { Toast.makeText(this, "Ошибка видео: ${e.message}", Toast.LENGTH_LONG).show(); finish() } }
        } finally {
            if (gen == my) running = false
            drain?.join(300)
            runCatching { codec.stop() }
            codec.release()
        }
    }

    private fun onVideoSize(f: MediaFormat) {
        videoW = if (f.containsKey("crop-right")) f.getInteger("crop-right") - f.getInteger("crop-left") + 1 else f.getInteger(MediaFormat.KEY_WIDTH)
        videoH = if (f.containsKey("crop-bottom")) f.getInteger("crop-bottom") - f.getInteger("crop-top") + 1 else f.getInteger(MediaFormat.KEY_HEIGHT)
        runOnUiThread { fitVideo() }
    }

    /** Вписать кадр в свободную часть экрана (над клавиатурой), сохраняя пропорции. */
    private fun fitVideo() {
        val w = videoW.takeIf { it > 0 } ?: reqW
        val h = videoH.takeIf { it > 0 } ?: reqH
        val rw = root.width.toFloat(); val rh = (root.height - imeBottom).toFloat()
        if (rw <= 0 || rh <= 0 || w <= 0 || h <= 0) return
        val k = minOf(rw / w, rh / h)
        surface.layoutParams = FrameLayout.LayoutParams((w * k).toInt(), (h * k).toInt(), Gravity.TOP or Gravity.CENTER_HORIZONTAL).apply {
            topMargin = ((rh - h * k) / 2).toInt().coerceAtLeast(0)
        }
    }

    // ───── ввод: касание ─────

    private fun touch(e: MotionEvent) {
        val node = Core.node ?: return
        val w = surface.width.toFloat().coerceAtLeast(1f)
        val h = surface.height.toFloat().coerceAtLeast(1f)
        fun send(i: Int, phase: Int) =
            node.deskTouch(device, e.getPointerId(i).toUInt(), phase.toUByte(), (e.getX(i) / w).coerceIn(0f, 1f), (e.getY(i) / h).coerceIn(0f, 1f))
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN, MotionEvent.ACTION_POINTER_DOWN -> send(e.actionIndex, 0)
            MotionEvent.ACTION_MOVE -> for (i in 0 until e.pointerCount) send(i, 1)
            MotionEvent.ACTION_UP, MotionEvent.ACTION_POINTER_UP, MotionEvent.ACTION_CANCEL -> send(e.actionIndex, 2)
        }
    }

    // ───── ввод: трекпад ─────

    private var lastX = 0f
    private var lastY = 0f
    private var downAt = 0L
    private var moved = 0f
    private var maxPointers = 0
    private var lastTapUp = 0L
    private var dragging = false
    private var scrollAcc = 0f

    /** Как тачпад ноутбука: сдвиг курсора, касание — клик, двойное касание с удержанием — перетаскивание,
     *  два пальца — прокрутка, касание двумя пальцами — правый клик. */
    private fun pad(e: MotionEvent) {
        val node = Core.node ?: return
        // Пиксели планшета → пиксели ПК, с ускорением на быстрых движениях.
        val scale = (videoW.takeIf { it > 0 } ?: reqW).toFloat() / surface.width.coerceAtLeast(1)
        when (e.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                lastX = e.x; lastY = e.y; downAt = SystemClock.uptimeMillis(); moved = 0f; maxPointers = 1
                if (downAt - lastTapUp < 280) { dragging = true; node.deskButton(device, 0u, true) }
            }
            MotionEvent.ACTION_POINTER_DOWN -> {
                maxPointers = maxOf(maxPointers, e.pointerCount)
                lastX = avgX(e); lastY = avgY(e); scrollAcc = 0f
            }
            MotionEvent.ACTION_MOVE -> {
                val x = if (e.pointerCount > 1) avgX(e) else e.x
                val y = if (e.pointerCount > 1) avgY(e) else e.y
                val dx = x - lastX; val dy = y - lastY
                lastX = x; lastY = y
                moved += hypot(dx, dy)
                if (e.pointerCount >= 2) {
                    node.deskScroll(device, -dx * 0.6f, -dy * 0.6f)
                } else {
                    val speed = hypot(dx, dy)
                    val accel = 1f + (speed / 25f).coerceAtMost(1.5f)
                    node.deskPointer(device, dx * scale * accel, dy * scale * accel)
                }
            }
            MotionEvent.ACTION_POINTER_UP -> { lastX = avgX(e, e.actionIndex); lastY = avgY(e, e.actionIndex) }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                val now = SystemClock.uptimeMillis()
                val tap = now - downAt < 220 && moved < dp(12f)
                when {
                    dragging -> { node.deskButton(device, 0u, false); dragging = false; lastTapUp = 0 }
                    tap && maxPointers >= 2 -> { click(1); lastTapUp = 0 }
                    tap -> { click(0); lastTapUp = now }
                    else -> lastTapUp = 0
                }
            }
        }
    }

    private fun click(button: Int) {
        Core.node?.let { it.deskButton(device, button.toUByte(), true); it.deskButton(device, button.toUByte(), false) }
    }

    private fun avgX(e: MotionEvent, skip: Int = -1): Float {
        var s = 0f; var n = 0
        for (i in 0 until e.pointerCount) if (i != skip) { s += e.getX(i); n++ }
        return if (n > 0) s / n else e.x
    }
    private fun avgY(e: MotionEvent, skip: Int = -1): Float {
        var s = 0f; var n = 0
        for (i in 0 until e.pointerCount) if (i != skip) { s += e.getY(i); n++ }
        return if (n > 0) s / n else e.y
    }

    // ───── клавиатура ─────

    private fun key(keysym: Int) {
        Core.node?.let { it.deskKey(device, keysym.toUInt(), true); it.deskKey(device, keysym.toUInt(), false) }
    }

    /** Символ → keysym X11: латиница как есть, остальное Unicode (0x01000000 + код). */
    private fun typeText(t: CharSequence) {
        t.codePoints().forEach { cp ->
            when (cp) {
                '\n'.code -> key(0xff0d)
                '\t'.code -> key(0xff09)
                else -> key(if (cp in 0x20..0x7e) cp else 0x01000000 or cp)
            }
        }
    }

    private fun special(code: Int): Int? = when (code) {
        KeyEvent.KEYCODE_ENTER, KeyEvent.KEYCODE_NUMPAD_ENTER -> 0xff0d
        KeyEvent.KEYCODE_DEL -> 0xff08
        KeyEvent.KEYCODE_FORWARD_DEL -> 0xffff
        KeyEvent.KEYCODE_TAB -> 0xff09
        KeyEvent.KEYCODE_ESCAPE -> 0xff1b
        KeyEvent.KEYCODE_DPAD_LEFT -> 0xff51
        KeyEvent.KEYCODE_DPAD_UP -> 0xff52
        KeyEvent.KEYCODE_DPAD_RIGHT -> 0xff53
        KeyEvent.KEYCODE_DPAD_DOWN -> 0xff54
        KeyEvent.KEYCODE_MOVE_HOME -> 0xff50
        KeyEvent.KEYCODE_MOVE_END -> 0xff57
        KeyEvent.KEYCODE_PAGE_UP -> 0xff55
        KeyEvent.KEYCODE_PAGE_DOWN -> 0xff56
        KeyEvent.KEYCODE_CTRL_LEFT -> 0xffe3
        KeyEvent.KEYCODE_CTRL_RIGHT -> 0xffe4
        KeyEvent.KEYCODE_SHIFT_LEFT -> 0xffe1
        KeyEvent.KEYCODE_SHIFT_RIGHT -> 0xffe2
        KeyEvent.KEYCODE_ALT_LEFT -> 0xffe9
        KeyEvent.KEYCODE_ALT_RIGHT -> 0xffea
        KeyEvent.KEYCODE_META_LEFT -> 0xffeb
        KeyEvent.KEYCODE_META_RIGHT -> 0xffec
        else -> null
    }

    /** Внешняя клавиатура планшета: все клавиши на ПК, включая сочетания. «Назад» — выход. */
    override fun dispatchKeyEvent(e: KeyEvent): Boolean {
        if (e.keyCode == KeyEvent.KEYCODE_BACK) {
            if (e.action == KeyEvent.ACTION_UP) exit()
            return true
        }
        val node = Core.node ?: return super.dispatchKeyEvent(e)
        val down = e.action == KeyEvent.ACTION_DOWN
        val shortcut = (e.metaState and (KeyEvent.META_CTRL_ON or KeyEvent.META_META_ON or KeyEvent.META_ALT_LEFT_ON)) != 0
        val meta = if (toMac && !shortcut) e.metaState and (KeyEvent.META_SHIFT_MASK or KeyEvent.META_CAPS_LOCK_ON or KeyEvent.META_ALT_RIGHT_ON) else 0
        val base = e.getUnicodeChar(meta).takeIf { it > 0 && (it and KeyCharacterMap.COMBINING_ACCENT) == 0 }?.let { if (it in 0x20..0x7e) it else 0x01000000 or it }
        // Отпускаем тот же символ, что нажали (Shift могли отпустить раньше буквы).
        val sym = if (down) special(e.keyCode) ?: base else pressed.remove(e.keyCode) ?: special(e.keyCode) ?: base
        if (sym != null && e.action != KeyEvent.ACTION_MULTIPLE) {
            if (down) pressed[e.keyCode] = sym
            node.deskKey(device, sym.toUInt(), down)
            return true
        }
        return super.dispatchKeyEvent(e)
    }

    private var keyboardShown = false
    private fun toggleKeyboard() {
        val imm = getSystemService(InputMethodManager::class.java)
        keyboardShown = !keyboardShown
        if (keyboardShown) { keyInput.requestFocus(); imm.showSoftInput(keyInput, 0) } else imm.hideSoftInputFromWindow(keyInput.windowToken, 0)
    }

    /** Невидимое поле ввода для экранной клавиатуры: набранное сразу уходит на ПК. */
    private inner class KeyInput(c: Context) : View(c) {
        init { isFocusable = true; isFocusableInTouchMode = true }
        override fun onCheckIsTextEditor() = true
        override fun onCreateInputConnection(out: EditorInfo): InputConnection {
            out.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            out.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_FULLSCREEN or EditorInfo.IME_ACTION_NONE
            return object : BaseInputConnection(this, false) {
                override fun commitText(text: CharSequence, pos: Int): Boolean { typeText(text); return true }
                override fun deleteSurroundingText(before: Int, after: Int): Boolean {
                    repeat(before) { key(0xff08) }; repeat(after) { key(0xffff) }; return true
                }
                override fun sendKeyEvent(e: KeyEvent): Boolean {
                    if (e.action == KeyEvent.ACTION_DOWN) special(e.keyCode)?.let { key(it) } ?: e.unicodeChar.takeIf { it > 0 }?.let { typeText(String(Character.toChars(it))) }
                    return true
                }
                override fun performEditorAction(action: Int): Boolean { key(0xff0d); return true }
            }
        }
    }

    // ───── завершение ─────

    private fun stopDecoder() {
        running = false
        decoder?.join(800)
        decoder = null
    }

    private fun stopAll() {
        if (decoder == null && !running) return
        Core.node?.deskStop(device)
        stopDecoder()
    }

    override fun onStop() {
        super.onStop()
        // Ушли из режима — монитор на ПК убирается, окна GNOME вернёт на основной экран.
        // Погас или заблокирован экран — вернём второй экран после разблокировки; ушли в другое приложение — нет.
        if (mode == 0 && !userExit) {
            val away = !getSystemService(android.os.PowerManager::class.java).isInteractive ||
                getSystemService(android.app.KeyguardManager::class.java).isKeyguardLocked
            if (away) DeskPrefs.markRestore(this, device) else DeskPrefs.clearRestore(this, device)
        }
        stopAll()
        finish()
    }

    override fun onDestroy() {
        showing = false
        super.onDestroy()
    }
}
