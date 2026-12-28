package dev.mostik

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.app.KeyguardManager
import android.graphics.Path
import android.os.PowerManager
import android.widget.Toast

/**
 * Мышь и клавиатура компьютера на показанном экране — через службу «Мостик · управление».
 * Палец «живой»: жест отправляется кусками, пока кнопка мыши нажата, поэтому перетаскивание, прокрутка и долгое
 * нажатие видны сразу. Главный поток.
 */
class ScreenInput(private val s: ScreenService) {
    private val lock = s.getSystemService(KeyguardManager::class.java)
    private val power = s.getSystemService(PowerManager::class.java)
    private var stroke: GestureDescription.StrokeDescription? = null
    /// Кусок жеста уже выполняется системой; следующий — после него.
    private var busy = false
    /// Где палец сейчас.
    private var at = 0f to 0f
    /// Что ещё не отправлено: 0 — нажать, 1 — вести, 2 — отпустить. Второй щелчок ждёт конца первого.
    private val queue = ArrayDeque<Triple<Int, Float, Float>>()
    private var ctrl = false
    private var warned = false
    /// Номер касания: ответы системы на брошенный жест не трогают новый.
    private var turn = 0

    private fun service(): EdgeInput? {
        val id = s.request?.id ?: return null
        // Кнопок экрана блокировки мышью не нажать: он открывается только кодом (ScreenLock).
        if (lock.isKeyguardLocked || !power.isInteractive) { s.lockChanged(); return null }
        val e = EdgeInput.current.value
        if (e != null && s.allowed(id, "edge")) return e
        if (!warned) {
            warned = true
            Toast.makeText(s, if (e == null) "Чтобы управлять отсюда с компьютера, включите службу «Мостик · управление»"
                else "Чтобы компьютер управлял экраном, включите для него «Общая мышь и клавиатура»", Toast.LENGTH_LONG).show()
        }
        return null
    }

    fun touch(phase: Int, x: Int, y: Int, w: Int, h: Int) {
        if (phase == 0 && service() == null) return
        if (phase != 0 && stroke == null && queue.isEmpty()) return
        queue.addLast(Triple(phase.coerceIn(0, 2), x.coerceIn(0, w - 1).toFloat(), y.coerceIn(0, h - 1).toFloat()))
        step()
    }

    private fun reset() {
        turn++
        stroke = null
        busy = false
        queue.clear()
    }

    /** Управлять больше нельзя (заблокировали, выключили): поднять палец, если он на экране. */
    private fun lift() {
        val prev = stroke
        if (prev != null) runCatching {
            val end = prev.continueStroke(Path().apply { moveTo(at.first, at.second) }, 0, PART_MS, false)
            EdgeInput.current.value?.dispatchGesture(GestureDescription.Builder().addStroke(end).build(), null, null)
        }
        reset()
    }

    private fun step() {
        if (busy) return
        val prev = stroke
        if (prev == null) {
            while (queue.isNotEmpty() && queue.first().first != 0) queue.removeFirst()
            val down = queue.removeFirstOrNull() ?: return
            at = down.second to down.third
        } else if (queue.isEmpty()) return
        val e = service() ?: return lift()
        val path = Path().apply { moveTo(at.first, at.second) }
        var more = true
        // Всё накопившееся движение — одним куском (палец не отстаёт от мыши), до отпускания включительно.
        while (more && queue.isNotEmpty()) {
            val (phase, x, y) = queue.first()
            // Новое нажатие без отпускания (потерялось): этот палец поднимаем здесь.
            if (phase == 0) { more = false; break }
            queue.removeFirst()
            if (x to y != at) path.lineTo(x, y)
            at = x to y
            if (phase == 2) more = false
        }
        val next = runCatching {
            if (prev == null) GestureDescription.StrokeDescription(path, 0, PART_MS, more) else prev.continueStroke(path, 0, PART_MS, more)
        }.getOrNull() ?: return reset()
        stroke = next
        busy = true
        val mine = turn
        val sent = e.dispatchGesture(GestureDescription.Builder().addStroke(next).build(), object : AccessibilityService.GestureResultCallback() {
            override fun onCompleted(g: GestureDescription?) {
                if (mine != turn) return
                busy = false
                if (!more) stroke = null
                step()
            }
            override fun onCancelled(g: GestureDescription?) { if (mine == turn) reset() }
        }, null)
        if (!sent) reset()
    }

    /** Клавиша X11: символ — в активное поле, служебные — правка текста, «Назад», «Домой», «Недавние». */
    fun key(keysym: Long, down: Boolean) {
        if (keysym == 0xffe3L || keysym == 0xffe4L) { ctrl = down; return }
        if (!down) return
        val e = service() ?: return
        when (keysym) {
            0xff1bL, 0x1008ff26L -> e.performGlobalAction(AccessibilityService.GLOBAL_ACTION_BACK)
            0x1008ff18L -> e.performGlobalAction(AccessibilityService.GLOBAL_ACTION_HOME)
            0x1008ff7fL -> e.performGlobalAction(AccessibilityService.GLOBAL_ACTION_RECENTS)
            0xff08L -> e.key(14, 0, false)
            0xffffL -> e.key(111, 0, false)
            0xff51L -> e.key(105, 0, false)
            0xff53L -> e.key(106, 0, false)
            0xff50L -> e.key(102, 0, false)
            0xff57L -> e.key(107, 0, false)
            0xff0dL -> e.key(28, 0, false)
            else -> {
                val u = if (keysym in 0x20L..0x7eL) keysym.toInt() else if (keysym in 0x01000000L..0x0110ffffL) (keysym - 0x01000000L).toInt() else return
                if (!ctrl) return e.key(0, u, false)
                // ⌘A, ⌘C, ⌘V, ⌘X на компьютере.
                val code = when (u.toChar().lowercaseChar()) { 'a' -> 30; 'c' -> 46; 'v' -> 47; 'x' -> 45; else -> return }
                e.key(code, 0, true)
            }
        }
    }

    fun close() {
        // Не оставить палец прижатым к экрану.
        if (stroke != null) { queue.clear(); queue.addLast(Triple(2, at.first, at.second)); step() }
        ctrl = false
    }

    private companion object {
        /// Кусок жеста: короче — палец ближе к мыши, меньше шага жестов Android (10 мс) — нельзя.
        const val PART_MS = 10L
    }
}
