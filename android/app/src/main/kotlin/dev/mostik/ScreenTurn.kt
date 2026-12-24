package dev.mostik

import android.app.KeyguardManager
import android.content.pm.ActivityInfo
import android.graphics.PixelFormat
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.view.Gravity
import android.view.View
import android.view.WindowManager

/**
 * Поворот экрана по просьбе компьютера, пока он показывается (протокол mostik/16). Невидимое окно службы
 * «Мостик · управление» просит у Android нужную ориентацию; окно убрали — всё как было, настройки не меняются.
 * Разрешения те же, что и у ввода с компьютера. Главный поток.
 */
class ScreenTurn(private val s: ScreenService) {
    private companion object {
        /// За это время Android успевает повернуть экран.
        const val CHECK_MS = 1500L
    }
    private val main = Handler(Looper.getMainLooper())
    private var shown: Pair<WindowManager, View>? = null
    private var check: Runnable? = null
    /// Кому сообщить, что поворот отменён.
    private var failed: ((String) -> Unit)? = null

    /** turn: 0 — как решит устройство, 1 — вертикально, 2 — горизонтально. failed — почему не вышло. */
    fun set(turn: Int, failed: (String) -> Unit) {
        if (turn == 0) return close()
        refusal()?.let { close(); return failed(it) }
        val e = EdgeInput.current.value ?: return
        close()
        val wm = e.getSystemService(WindowManager::class.java)
        val v = View(e)
        val p = WindowManager.LayoutParams(1, 1, WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
            WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE,
            PixelFormat.TRANSLUCENT).apply {
            gravity = Gravity.TOP or Gravity.START
            title = "Mostik Turn"
            screenOrientation = if (turn == 1) ActivityInfo.SCREEN_ORIENTATION_PORTRAIT else ActivityInfo.SCREEN_ORIENTATION_LANDSCAPE
            if (Build.VERSION.SDK_INT >= 30) setFitInsetsTypes(0)
        }
        runCatching { wm.addView(v, p) }.onFailure { return failed("Android не дал повернуть экран: ${it.message}") }
        shown = wm to v
        this.failed = failed
        // Некоторые планшеты такие просьбы не слушают: не оставлять человека гадать.
        check = Runnable {
            check = null
            val (w, h) = s.screenSize()
            if (w != h && (w > h) != (turn == 2)) { close(); failed("Это устройство не даёт поворачивать экран программам") }
        }.also { main.postDelayed(it, CHECK_MS) }
    }

    private fun refusal(): String? {
        val id = s.request?.id ?: return "Показ уже закончен"
        return when {
            s.getSystemService(KeyguardManager::class.java).isKeyguardLocked ||
                !s.getSystemService(PowerManager::class.java).isInteractive -> "Экран устройства погашен или заблокирован"
            EdgeInput.current.value == null -> "На устройстве выключена служба «Мостик · управление» (специальные возможности Android)"
            !s.allowed(id, "edge") -> "На устройстве выключена «Общая мышь и клавиатура» для этого компьютера"
            else -> null
        }
    }

    fun revoked() {
        val tell = failed ?: return
        close()
        tell("На устройстве выключили «Общая мышь и клавиатура» для этого компьютера")
    }

    fun close() {
        failed = null
        check?.let(main::removeCallbacks)
        check = null
        // Службу могли выключить: тогда Android уже убрал окно сам.
        shown?.let { (wm, v) -> runCatching { wm.removeViewImmediate(v) } }
        shown = null
    }
}
