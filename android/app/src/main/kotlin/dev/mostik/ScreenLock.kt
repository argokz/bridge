package dev.mostik

import android.accessibilityservice.AccessibilityServiceInfo
import android.accessibilityservice.GestureDescription
import android.app.Activity
import android.app.KeyguardManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.graphics.Path
import android.graphics.Rect
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.util.Log
import android.view.WindowManager
import android.view.accessibility.AccessibilityNodeInfo as Node

/**
 * Блокировка устройства, пока его экран открыт на компьютере (протокол mostik/17). Компьютер видит, что экран погас
 * или заблокирован, и может его открыть: устройство просыпается, показывает обычный ввод кода Android, а служба
 * «Мостик · управление» вводит туда код, набранный человеком на компьютере. Код нигде не хранится и не пишется
 * в журнал; проверяет его сам Android, со всеми своими задержками после ошибок. Нужно отдельное разрешение
 * «Разблокировка с компьютера» (по умолчанию выключено). Главный поток.
 */
class ScreenLock(private val s: ScreenService) {
    companion object {
        const val OPEN = 0
        const val LOCKED = 1
        const val ASLEEP = 2
        private const val UNKNOWN = 0
        private const val PIN = 1
        private const val PASSWORD = 2
        private const val PATTERN = 3
        private val SYSTEM = setOf("com.android.systemui", "com.android.keyguard")
        private const val TICK_MS = 150L
        /// Сколько ждать поле ввода кода и ответа на код.
        private const val FIND_MS = 6000L
        private const val CHECK_MS = 3000L
        /// Сколько экран не гаснет после последнего действия с компьютера и как часто это продлевать.
        private const val AWAKE_MS = 10 * 60_000L
        private const val EXTEND_MS = 30_000L
    }
    private val main = Handler(Looper.getMainLooper())
    private val lock = s.getSystemService(KeyguardManager::class.java)
    private val power = s.getSystemService(PowerManager::class.java)
    /// Что компьютер уже знает.
    private var told: Triple<Int, Int, String>? = null
    private var kind = UNKNOWN
    /// Идёт разблокировка: ответ придёт в её конце.
    private var job: Runnable? = null
    private var flags: Int? = null
    private var closed = false
    @Suppress("DEPRECATION")
    private val awake = power.newWakeLock(PowerManager.SCREEN_DIM_WAKE_LOCK, "mostik:screen").apply { setReferenceCounted(false) }
    private var extended = 0L
    private val wifi = run {
        val m = s.applicationContext.getSystemService(WifiManager::class.java)
        // Обычный Wi‑Fi дремлет между кадрами — отсюда рывки и задержка нажатий.
        @Suppress("DEPRECATION")
        val modes = if (Build.VERSION.SDK_INT >= 29) listOf(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, WifiManager.WIFI_MODE_FULL_HIGH_PERF)
        else listOf(WifiManager.WIFI_MODE_FULL_HIGH_PERF)
        modes.mapNotNull { mode -> runCatching { m.createWifiLock(mode, "mostik:screen").apply { setReferenceCounted(false); acquire() } }.getOrNull() }
    }
    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(c: Context?, i: Intent?) = changed()
    }

    init {
        // Все три — системные: чужая программа их не пришлёт.
        s.registerReceiver(receiver, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_SCREEN_ON)
            addAction(Intent.ACTION_USER_PRESENT)
        })
        used()
        changed()
    }

    private fun state() = if (!power.isInteractive) ASLEEP else if (lock.isKeyguardLocked) LOCKED else OPEN

    /** Человек работает с экраном с компьютера: не гасить. Заблокированный экран этим не держим. */
    fun used() {
        val now = SystemClock.elapsedRealtime()
        if (closed || (extended != 0L && now - extended < EXTEND_MS) || state() != OPEN) return
        extended = now
        runCatching { awake.acquire(AWAKE_MS) }
    }

    /** Экран погас, проснулся или открыт — или нажатие не прошло, потому что он заблокирован. */
    fun changed() {
        if (closed) return
        val now = state()
        if (now != OPEN) {
            extended = 0
            runCatching { if (awake.isHeld) awake.release() }
        }
        if (now == OPEN) kind = UNKNOWN
        if (job == null) tell(now, if (now == OPEN) "" else refusal().orEmpty()) else if (now == OPEN) end("")
    }

    private fun tell(state: Int, reason: String) {
        val t = Triple(state, kind, reason)
        if (t == told) return
        told = t
        val id = s.request?.id ?: return
        Core.node?.deskLock(id, state.toUByte(), kind.toUByte(), reason)
    }

    /** Почему с этого компьютера не открыть. */
    private fun refusal(): String? {
        val id = s.request?.id ?: return "Показ уже закончен"
        val name = s.request?.name.orEmpty()
        return when {
            !s.allowed(id, "unlock") -> "Чтобы открывать устройство отсюда, включите на нём: «Мостик» → карточка «$name» → «Разблокировка с компьютера»"
            EdgeInput.current.value == null -> "На устройстве выключена служба «Мостик · управление» (специальные возможности Android)"
            !s.allowed(id, "edge") -> "На устройстве выключена «Общая мышь и клавиатура» для этого компьютера"
            else -> null
        }
    }

    /** secret пуст — разбудить и показать ввод кода; иначе ввести его. */
    fun unlock(secret: String) {
        if (closed) return
        if (state() == OPEN) { told = null; return tell(OPEN, "") }
        refusal()?.let { told = null; return tell(state(), it) }
        // Прежняя попытка ещё идёт: второй код поверх неё смешал бы цифры.
        if (job != null) return
        val e = EdgeInput.current.value ?: return
        look(e, true)
        // Ввод кода уже на экране (вторая попытка): открывать его заново — потерять первые цифры.
        var seen = if (power.isInteractive && find(e) != null) 1 else 0
        if (seen == 0) runCatching { e.startActivity(Intent(e, UnlockActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TASK)) }
            .onFailure { Log.w(LinkService.TAG, "разблокировка", it) }
        val from = SystemClock.elapsedRealtime()
        var swiped = false
        later(object : Runnable {
            override fun run() {
                val passed = SystemClock.elapsedRealtime() - from
                val field = if (power.isInteractive) find(e) else null
                when {
                    state() == OPEN -> end("")
                    // Поле ещё выезжает на экран: нажатия в этот момент теряются.
                    field != null && seen++ == 0 -> later(this)
                    field != null -> {
                        kind = field.kind
                        if (secret.isEmpty()) end("") else enter(e, field, secret)
                    }
                    passed > FIND_MS -> end("Устройство не показало ввод кода. Разблокируйте его рукой")
                    else -> {
                        // Не каждая прошивка сама открывает ввод кода: тогда — как рукой, снизу вверх.
                        if (!swiped && passed > FIND_MS / 3 && power.isInteractive) {
                            swiped = true
                            val (w, h) = s.screenSize()
                            e.swipe(w / 2, h * 8 / 10, w / 2, h * 2 / 10, 200)
                        }
                        later(this)
                    }
                }
            }
        })
    }

    private fun later(r: Runnable, ms: Long = TICK_MS) {
        job?.let(main::removeCallbacks)
        job = r
        main.postDelayed(r, ms)
    }

    private fun end(reason: String) {
        job?.let(main::removeCallbacks)
        job = null
        EdgeInput.current.value?.let { look(it, false) }
        val now = state()
        if (now == OPEN) kind = UNKNOWN
        told = null
        tell(now, if (now == OPEN) "" else reason)
        if (now == OPEN) { UnlockActivity.current?.finish(); used() }
    }

    /** Окна и имена полей службе нужны только на время ввода кода. */
    private fun look(e: EdgeInput, on: Boolean) {
        val more = AccessibilityServiceInfo.FLAG_RETRIEVE_INTERACTIVE_WINDOWS or AccessibilityServiceInfo.FLAG_REPORT_VIEW_IDS
        runCatching {
            val info = e.serviceInfo ?: return
            if (on) { if (flags == null) flags = info.flags; info.flags = info.flags or more }
            else { info.flags = flags ?: return; flags = null }
            e.serviceInfo = info
        }
    }

    private class Field(val kind: Int, val node: Node?, val digits: Map<Char, Node>, val enter: Node?)

    /** Ввод кода на экране блокировки. Только окна самого Android: в чужое окно код не попадёт. */
    private fun find(e: EdgeInput): Field? {
        val roots = runCatching { e.windows.mapNotNull { it.root } }.getOrNull().orEmpty().ifEmpty { listOfNotNull(e.rootInActiveWindow) }
        val digits = HashMap<Char, Node>()
        var enter: Node? = null
        var text: Node? = null
        var pattern: Node? = null
        var left = 1500
        fun walk(n: Node, depth: Int) {
            if (left-- <= 0 || depth > 40) return
            val id = n.viewIdResourceName?.substringAfterLast('/').orEmpty()
            if (n.isVisibleToUser) {
                val label = (n.contentDescription ?: n.text)?.toString()?.trim().orEmpty()
                val digit = label.singleOrNull()?.takeIf { it in '0'..'9' }
                    ?: Regex("(?:key|digit|num)_?([0-9])").matchEntire(id)?.groupValues?.get(1)?.single()
                if (digit != null && !n.isPassword) press(n)?.let { digits.putIfAbsent(digit, it) }
                if (id == "key_enter") enter = n
                if (n.isPassword && n.isEditable) text = n
                if (id.contains("lockPattern", true) || n.className?.contains("PatternView") == true) pattern = n
            }
            for (i in 0 until n.childCount) n.getChild(i)?.let { walk(it, depth + 1) }
        }
        roots.filter { it.packageName?.toString() in SYSTEM }.forEach { walk(it, 0) }
        return when {
            digits.size == 10 -> Field(PIN, null, digits, enter)
            pattern != null -> Field(PATTERN, pattern, emptyMap(), null)
            text != null -> Field(PASSWORD, text, emptyMap(), enter)
            else -> null
        }
    }

    /** Цифра бывает подписью внутри кнопки: нажимать нужно саму кнопку. */
    private fun press(n: Node): Node? {
        var at: Node? = n
        repeat(3) {
            val v = at ?: return null
            if (v.isClickable) return v
            at = v.parent
        }
        return null
    }

    private fun enter(e: EdgeInput, f: Field, secret: String) {
        fun digitsOnly(range: CharRange) = secret.all { it in range }
        when (f.kind) {
            PIN -> {
                if (!digitsOnly('0'..'9')) return end("На устройстве код из цифр")
                val left = ArrayDeque(secret.toList())
                later(object : Runnable {
                    override fun run() {
                        val c = left.removeFirstOrNull()
                        // Экран погас или открылся на полпути (код без «Ввода»): дальше нажимать нечего.
                        if (c == null || state() != OPEN && !power.isInteractive || state() == OPEN) {
                            if (c == null && state() == LOCKED) f.enter?.let { tap(e, it) }
                            return check()
                        }
                        val key = f.digits[c]
                        if (key == null || !tap(e, key)) return end("Не получилось нажать цифры на устройстве")
                        later(this, 60)
                    }
                }, 1)
            }
            PASSWORD -> {
                val n = f.node ?: return end("Устройство не показало ввод кода")
                val typed = n.performAction(Node.ACTION_SET_TEXT, Bundle().apply { putCharSequence(Node.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, secret) })
                if (!typed) return end("Устройство не приняло пароль с компьютера")
                later({
                    val sent = Build.VERSION.SDK_INT >= 30 && n.performAction(Node.AccessibilityAction.ACTION_IME_ENTER.id)
                    if (!sent && f.enter?.let { tap(e, it) } != true) end("Пароль введён: нажмите «Ввод» на устройстве") else check()
                }, 120)
            }
            else -> {
                val b = Rect().also { f.node?.getBoundsInScreen(it) }
                if (secret.length !in 2..9 || !digitsOnly('1'..'9') || secret.toSet().size != secret.length) return end("Узор — не меньше двух разных точек")
                if (b.width() < 9 || b.height() < 9) return end("Устройство не показало узор")
                // Точки стоят в квадрате посередине поля.
                val side = minOf(b.width(), b.height()) / 3f
                val left = b.exactCenterX() - side
                val top = b.exactCenterY() - side
                val path = Path()
                secret.forEachIndexed { i, c ->
                    val at = c - '1'
                    val x = left + side * (at % 3)
                    val y = top + side * (at / 3)
                    if (i == 0) path.moveTo(x, y) else path.lineTo(x, y)
                }
                val g = GestureDescription.Builder().addStroke(GestureDescription.StrokeDescription(path, 0, 120L * secret.length)).build()
                if (!e.dispatchGesture(g, null, null)) return end("Не получилось нарисовать узор на устройстве")
                check(120L * secret.length)
            }
        }
    }

    private fun tap(e: EdgeInput, n: Node): Boolean {
        if (n.performAction(Node.ACTION_CLICK)) return true
        val b = Rect().also { n.getBoundsInScreen(it) }
        if (b.isEmpty) return false
        val path = Path().apply { moveTo(b.exactCenterX(), b.exactCenterY()) }
        return e.dispatchGesture(GestureDescription.Builder().addStroke(GestureDescription.StrokeDescription(path, 0, 40)).build(), null, null)
    }

    /** Код введён: ждём, что решит Android. */
    private fun check(after: Long = 0) {
        val until = SystemClock.elapsedRealtime() + after + CHECK_MS
        later(object : Runnable {
            override fun run() {
                if (state() == OPEN) end("")
                else if (SystemClock.elapsedRealtime() > until) end("Не открылось: код не подошёл, или Android просит подождать после ошибок")
                else later(this)
            }
        })
    }

    fun close() {
        if (closed) return
        closed = true
        job?.let(main::removeCallbacks)
        job = null
        EdgeInput.current.value?.let { look(it, false) }
        UnlockActivity.current?.finish()
        runCatching { s.unregisterReceiver(receiver) }
        runCatching { if (awake.isHeld) awake.release() }
        wifi.forEach { w -> runCatching { if (w.isHeld) w.release() } }
    }
}

/** Прозрачное окно поверх блокировки: будит экран и просит Android показать ввод кода. Само ничего не открывает. */
class UnlockActivity : Activity() {
    companion object {
        var current: UnlockActivity? = null
            private set
    }
    private var asked = false
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        current?.takeIf { it !== this }?.finish()
        current = this
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(true)
            setTurnScreenOn(true)
        } else {
            @Suppress("DEPRECATION")
            window.addFlags(WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON)
        }
        // Показ закончился, пока окно открывалось.
        if (ScreenService.current == null) finish()
    }
    override fun onResume() {
        super.onResume()
        if (asked || isFinishing) return
        asked = true
        val k = getSystemService(KeyguardManager::class.java)
        if (!k.isKeyguardLocked) return finish()
        k.requestDismissKeyguard(this, object : KeyguardManager.KeyguardDismissCallback() {
            override fun onDismissSucceeded() { ScreenService.current?.lockChanged(); finish() }
            override fun onDismissCancelled() = finish()
            override fun onDismissError() = finish()
        })
    }
    override fun onDestroy() {
        if (current === this) current = null
        super.onDestroy()
    }
}
