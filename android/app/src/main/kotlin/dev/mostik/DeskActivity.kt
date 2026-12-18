package dev.mostik

import android.app.Activity
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.media.MediaCodec
import android.media.MediaFormat
import android.os.Build
import android.os.Bundle
import android.text.InputType
import android.util.Log
import android.view.Gravity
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
import android.widget.TextView
import android.widget.Toast
import java.util.concurrent.ArrayBlockingQueue
import java.util.concurrent.TimeUnit
import uniffi.mostik_core.VideoSink

/**
 * «Экран компьютера»: видео H.264 от ПК на весь экран (аппаратный декодер, минимальная задержка),
 * касания уходят обратно в GNOME как сенсорный ввод, экранная клавиатура — как нажатия клавиш.
 * Режим 0 — второй экран (новый монитор под размер планшета), 1 — основной экран ПК.
 */
class DeskActivity : Activity(), SurfaceHolder.Callback {
    companion object {
        private const val TAG = "MostikDesk"
        fun start(c: Context, device: String, mode: Int) =
            c.startActivity(Intent(c, DeskActivity::class.java).putExtra("device", device).putExtra("mode", mode))
    }

    private lateinit var device: String
    private var mode = 0
    private lateinit var surface: SurfaceView
    private lateinit var root: FrameLayout
    private val frames = ArrayBlockingQueue<Pair<ByteArray, Long>>(30)
    @Volatile private var running = false
    private var decoder: Thread? = null
    private var reqW = 0
    private var reqH = 0
    @Volatile private var videoW = 0
    @Volatile private var videoH = 0

    private val sink = object : VideoSink {
        override fun onFrame(data: ByteArray, ptsUs: ULong) {
            // Декодер не успевает — лучше пропустить старое, чем копить задержку (поток всё равно начнётся с опорного).
            if (!frames.offer(data to ptsUs.toLong())) {
                frames.clear()
                frames.offer(data to ptsUs.toLong())
            }
        }
        override fun onEnd(reason: String) {
            runOnUiThread {
                if (!isFinishing) {
                    Toast.makeText(this@DeskActivity, reason, Toast.LENGTH_LONG).show()
                    finish()
                }
            }
        }
    }

    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        device = intent.getStringExtra("device") ?: return finish()
        mode = intent.getIntExtra("mode", 0)
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        root = FrameLayout(this).apply { setBackgroundColor(Color.BLACK) }
        surface = SurfaceView(this)
        root.addView(surface, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER))
        root.addView(KeyInput(this), FrameLayout.LayoutParams(1, 1))
        val kb = TextView(this).apply {
            text = "⌨"
            textSize = 22f
            setTextColor(Color.WHITE)
            alpha = 0.55f
            setPadding(28, 12, 28, 12)
            setOnClickListener { toggleKeyboard() }
        }
        root.addView(kb, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.TOP or Gravity.END))
        setContentView(root)
        immersive()
        surface.holder.addCallback(this)
        surface.setOnTouchListener { _, e -> touch(e); true }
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

    // ───── видео ─────

    override fun surfaceCreated(h: SurfaceHolder) {
        val m = resources.displayMetrics
        var w = maxOf(m.widthPixels, root.width)
        var hh = maxOf(m.heightPixels, root.height)
        // Второй экран: монитор вдвое меньше физического разрешения — крупный интерфейс GNOME и меньше трафика.
        if (mode == 0 && w > 2000) { w /= 2; hh /= 2 }
        reqW = w and 1.inv(); reqH = hh and 1.inv()
        running = true
        decoder = Thread({ decode(h) }, "mostik-decoder").apply { start() }
        if (Core.node?.deskStart(device, mode.toUByte(), reqW.toUInt(), reqH.toUInt(), 60u, sink) != true) {
            Toast.makeText(this, "Компьютер не на связи", Toast.LENGTH_SHORT).show()
            finish()
        }
    }

    override fun surfaceChanged(h: SurfaceHolder, f: Int, w: Int, hh: Int) {}

    override fun surfaceDestroyed(h: SurfaceHolder) {
        stopAll()
    }

    private fun decode(h: SurfaceHolder) {
        var codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
        try {
            // Не все аппаратные декодеры (например, HiSilicon) принимают параметры низкой задержки:
            // пробуем от полного набора к простому.
            for (level in 0..2) {
                val fmt = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_AVC, reqW, reqH)
                if (level == 0 && Build.VERSION.SDK_INT >= 30) fmt.setInteger(MediaFormat.KEY_LOW_LATENCY, 1)
                if (level <= 1) fmt.setInteger(MediaFormat.KEY_PRIORITY, 0)
                try {
                    codec.configure(fmt, h.surface, null, 0)
                    Log.i(TAG, "декодер ${codec.name}, уровень настроек $level")
                    break
                } catch (e: MediaCodec.CodecException) {
                    if (level == 2) throw e
                    codec.release()
                    codec = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_AVC)
                }
            }
            codec.start()
            val info = MediaCodec.BufferInfo()
            while (running) {
                val (data, pts) = frames.poll(50, TimeUnit.MILLISECONDS) ?: continue
                val i = codec.dequeueInputBuffer(20_000)
                if (i >= 0) {
                    codec.getInputBuffer(i)!!.apply { clear(); put(data) }
                    codec.queueInputBuffer(i, 0, data.size, pts, 0)
                }
                // Сразу показываем всё готовое: никакой буферизации ради плавности.
                while (true) {
                    val o = codec.dequeueOutputBuffer(info, 0)
                    if (o >= 0) codec.releaseOutputBuffer(o, true)
                    else if (o == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED) onVideoSize(codec.outputFormat)
                    else break
                }
            }
        } catch (e: Exception) {
            Log.w(TAG, "декодер", e)
            runOnUiThread { if (!isFinishing) { Toast.makeText(this, "Ошибка видео: ${e.message}", Toast.LENGTH_LONG).show(); finish() } }
        } finally {
            runCatching { codec.stop() }
            codec.release()
        }
    }

    /** Основной экран ПК может иметь другие пропорции: вписываем с чёрными полями, касания считаем по кадру. */
    private fun onVideoSize(f: MediaFormat) {
        val w = if (f.containsKey("crop-right")) f.getInteger("crop-right") - f.getInteger("crop-left") + 1 else f.getInteger(MediaFormat.KEY_WIDTH)
        val h = if (f.containsKey("crop-bottom")) f.getInteger("crop-bottom") - f.getInteger("crop-top") + 1 else f.getInteger(MediaFormat.KEY_HEIGHT)
        videoW = w; videoH = h
        runOnUiThread {
            val rw = root.width.toFloat(); val rh = root.height.toFloat()
            if (rw <= 0 || rh <= 0) return@runOnUiThread
            val k = minOf(rw / w, rh / h)
            surface.layoutParams = FrameLayout.LayoutParams((w * k).toInt(), (h * k).toInt(), Gravity.CENTER)
        }
    }

    // ───── ввод ─────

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
        else -> null
    }

    /** Физическая клавиатура планшета (если подключена). Назад — выход. */
    override fun dispatchKeyEvent(e: KeyEvent): Boolean {
        if (e.keyCode == KeyEvent.KEYCODE_BACK) return super.dispatchKeyEvent(e)
        val node = Core.node ?: return super.dispatchKeyEvent(e)
        val down = e.action == KeyEvent.ACTION_DOWN
        val sym = special(e.keyCode) ?: e.unicodeChar.takeIf { it > 0 }?.let { if (it in 0x20..0x7e) it else 0x01000000 or it }
        if (sym != null && e.action != KeyEvent.ACTION_MULTIPLE) {
            node.deskKey(device, sym.toUInt(), down)
            return true
        }
        return super.dispatchKeyEvent(e)
    }

    private var keyboardShown = false
    private fun toggleKeyboard() {
        val v = root.getChildAt(1)
        val imm = getSystemService(InputMethodManager::class.java)
        keyboardShown = !keyboardShown
        if (keyboardShown) { v.requestFocus(); imm.showSoftInput(v, 0) } else imm.hideSoftInputFromWindow(v.windowToken, 0)
    }

    /** Невидимое поле ввода для экранной клавиатуры: весь набранный текст сразу уходит на ПК. */
    private inner class KeyInput(c: Context) : View(c) {
        init { isFocusable = true; isFocusableInTouchMode = true }
        override fun onCheckIsTextEditor() = true
        override fun onCreateInputConnection(out: EditorInfo): InputConnection {
            out.inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_NO_SUGGESTIONS
            out.imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI or EditorInfo.IME_FLAG_NO_FULLSCREEN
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

    private fun stopAll() {
        if (!running) return
        running = false
        Core.node?.deskStop(device)
        decoder?.join(500)
    }

    override fun onStop() {
        super.onStop()
        // Ушли из режима — монитор на ПК убирается, окна GNOME вернёт на основной экран.
        stopAll()
        finish()
    }
}
