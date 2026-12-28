package dev.mostik

import android.app.Notification
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.os.Build
import android.service.notification.StatusBarNotification
import android.telephony.TelephonyManager

/**
 * Звонки на компьютере (протокол mostik/13). Звонок узнаём по постоянному уведомлению «звонилки» (категория
 * «звонок»), поэтому разрешения на журнал вызовов не нужны. «Отклонить» и «Ответить» с компьютера нажимают
 * действия этого уведомления: на Android 12+ — те, что звонилка сама отметила как «отклонить», «положить трубку»,
 * «ответить»; раньше — кнопку с точным названием. Не нашли нужную — не нажимаем ничего (не ответим вместо отказа).
 * Уходит только на компьютеры с включённым «Звонки на компьютере» (по умолчанию выключено). Главный поток.
 */
object CallShare {
    private const val IDLE: UByte = 0u
    private const val RINGING: UByte = 1u
    private const val OFFHOOK: UByte = 2u
    private data class Call(val state: UByte, val number: String, val name: String)
    /// Все идущие звонки (WhatsApp и обычный, ожидающий вызов): уведомление → звонок.
    private val calls = linkedMapOf<String, Call>()
    private var sent: Call? = null
    /// Состояние обычного звонка от системы (с разрешением «Телефон»): запас, если уведомления звонилки не узнали.
    private var phone: UByte = IDLE
    private val dialers = setOf("com.android.incallui", "com.android.server.telecom", "com.android.dialer", "com.android.phone",
        "com.android.contacts", "com.huawei.contacts", "com.google.android.dialer", "com.samsung.android.incallui")

    private val answerWords = listOf("ответ", "принять", "answer", "accept", "жауап", "відповісти", "annehmen", "répondre", "contestar", "rispondi")
    private val rejectWords = listOf("отклон", "сброс", "заверш", "decline", "reject", "hang up", "end call", "қабылдама", "аяқта",
        "відхил", "заверши", "ablehnen", "auflegen", "refuser", "raccrocher", "rechazar", "colgar", "rifiuta", "riaggancia")

    private fun targets(s: NotifService) = Core.state.value.devices.filter { it.paired && s.allowed(it.id, "calls") }.map { it.id }

    /** Постоянное уведомление звонка. Пропущенный вызов (смахивается, своя категория) — не звонок. */
    private fun isCall(sbn: StatusBarNotification): Boolean {
        val n = sbn.notification
        val ongoing = !sbn.isClearable || (n.flags and (Notification.FLAG_ONGOING_EVENT or Notification.FLAG_FOREGROUND_SERVICE)) != 0
        if (!ongoing) return false
        if (n.category == Notification.CATEGORY_CALL) return true
        // Звонилка некоторых прошивок не ставит категорию: узнаём по её кнопкам.
        return sbn.packageName in dialers && n.actions.orEmpty().any { a -> (answerWords + rejectWords).any { title(a).contains(it) } }
    }

    /** Пропущенный вызов: уходит и туда, где включены только звонки. */
    fun isMissed(sbn: StatusBarNotification): Boolean {
        val n = sbn.notification
        if (n.category == "missed_call") return true
        if (isCall(sbn)) return false
        if (n.category == Notification.CATEGORY_CALL) return true
        val title = n.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString()?.lowercase().orEmpty()
        val text = n.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString()?.lowercase().orEmpty()
        return sbn.packageName in dialers && listOf("пропущ", "missed").any { title.contains(it) || text.contains(it) }
    }

    /** Звонок по данным системы. Приходит, только если выдано разрешение «Телефон». */
    val phoneState = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            phone = when (i.getStringExtra(TelephonyManager.EXTRA_STATE)) {
                TelephonyManager.EXTRA_STATE_RINGING -> RINGING
                TelephonyManager.EXTRA_STATE_OFFHOOK -> OFFHOOK
                else -> IDLE
            }
            (c as? NotifService)?.let { report(it) }
        }
    }

    private fun title(a: Notification.Action) = a.title?.toString()?.lowercase().orEmpty()

    private fun stateOf(n: Notification): UByte {
        val e = n.extras
        if (Build.VERSION.SDK_INT >= 31 && e.containsKey(Notification.EXTRA_CALL_TYPE)) {
            return when (e.getInt(Notification.EXTRA_CALL_TYPE)) {
                Notification.CallStyle.CALL_TYPE_INCOMING, Notification.CallStyle.CALL_TYPE_SCREENING -> RINGING
                else -> OFFHOOK
            }
        }
        // Без CallStyle: звонит — если есть кнопка «Ответить» или экран входящего; иначе разговор (кнопки громкой связи не в счёт).
        val answer = n.actions.orEmpty().any { a -> answerWords.any { title(a).contains(it) } }
        return if (answer || n.fullScreenIntent != null) RINGING else OFFHOOK
    }

    fun posted(s: NotifService, sbn: StatusBarNotification) {
        if (!isCall(sbn)) {
            // То же уведомление перестало быть звонком («Вызов завершён», пропущенный) — звонка больше нет.
            if (calls.remove(sbn.key) != null) report(s)
            return
        }
        val e = sbn.notification.extras
        val person = if (Build.VERSION.SDK_INT >= 31) {
            @Suppress("DEPRECATION")
            (e.getParcelable(Notification.EXTRA_CALL_PERSON) as? android.app.Person)?.name?.toString()
        } else null
        val title = person ?: e.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        // Заголовок — номер (неизвестный абонент) или имя из контактов.
        val digits = title.filter { it.isDigit() || it == '+' }
        val number = if (digits.length >= 3 && digits.length * 2 >= title.count { !it.isWhitespace() }) title else ""
        calls[sbn.key] = Call(stateOf(sbn.notification), number, if (number.isEmpty()) title else "")
        report(s)
    }

    fun removed(s: NotifService, sbn: StatusBarNotification) {
        if (calls.remove(sbn.key) != null) report(s)
    }

    /** Служба уведомлений подключилась заново: сверить с тем, что на экране сейчас. */
    fun resync(s: NotifService) {
        calls.clear()
        runCatching { s.activeNotifications }.getOrNull()?.filter { isCall(it) }?.forEach { posted(s, it) }
        report(s)
    }

    /** Служба отключилась: что будет со звонком, не узнаем — сообщаем, что его нет. */
    fun reset(s: NotifService) {
        calls.clear()
        phone = IDLE
        report(s)
    }

    /** Что сообщить: звонящий (если есть), иначе идущий разговор, иначе ничего. */
    private fun current(): Call? = calls.values.lastOrNull { it.state == RINGING } ?: calls.values.lastOrNull() ?: when (phone) {
        IDLE -> null
        // Уведомление уже убрали, а звонок ещё идёт: имя и номер не теряем.
        else -> sent?.takeIf { it.state == phone } ?: Call(phone, "", "")
    }

    private fun report(s: NotifService) {
        val now = current() ?: Call(IDLE, "", "")
        if (now == sent || (now.state == IDLE && sent == null)) return
        sent = now.takeIf { it.state != IDLE }
        Core.node?.callUpdate(targets(s), now.state, now.number, now.name)
    }

    /** Переключатель устройства: выключили — у него звонка больше нет; включили — сообщить только ему. */
    fun changed(s: NotifService, id: String) {
        val c = sent
        if (!s.allowed(id, "calls")) {
            Core.node?.callUpdate(listOf(id), IDLE, "", "")
            // Ядро запоминает, кому можно знать об идущем звонке: обновляем этот список без повторного звонка у остальных.
            if (c != null) Core.node?.callUpdate(targets(s), c.state, c.number, c.name)
        } else if (c != null) {
            Core.node?.callUpdate(targets(s), c.state, c.number, c.name)
        }
    }

    /** С компьютера (msg::call): 0 — отклонить или положить трубку, 2 — ответить; 1 (заглушить) не поддерживается. */
    fun control(s: NotifService, action: Int) {
        val ringing = calls.entries.lastOrNull { it.value.state == RINGING }
        val target = when (action) {
            0 -> ringing ?: calls.entries.lastOrNull()
            2 -> ringing
            else -> null
        } ?: return
        val n = runCatching { s.getActiveNotifications(arrayOf(target.key)).firstOrNull() }.getOrNull()?.notification ?: return
        intentFor(n, action)?.let { runCatching { it.send() } }
    }

    private fun intentFor(n: Notification, action: Int): PendingIntent? {
        if (Build.VERSION.SDK_INT >= 31) {
            val e = n.extras
            @Suppress("DEPRECATION")
            val known = if (action == 2) e.getParcelable(Notification.EXTRA_ANSWER_INTENT) as? PendingIntent
            else (e.getParcelable(Notification.EXTRA_DECLINE_INTENT) as? PendingIntent ?: e.getParcelable(Notification.EXTRA_HANG_UP_INTENT) as? PendingIntent)
            if (known != null) return known
        }
        val actions = n.actions.orEmpty()
        // По названию: кнопка, подходящая под оба списка (например «Завершить и ответить»), не годится ни для чего.
        fun matches(a: Notification.Action, words: List<String>) = words.any { title(a).contains(it) }
        return when (action) {
            2 -> actions.firstOrNull { matches(it, answerWords) && !matches(it, rejectWords) }
            else -> actions.firstOrNull { matches(it, rejectWords) && !matches(it, answerWords) }
        }?.actionIntent
    }
}
