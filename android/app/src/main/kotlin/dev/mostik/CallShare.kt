package dev.mostik

import android.app.Notification
import android.os.Build
import android.service.notification.StatusBarNotification

/**
 * Звонки на компьютере (протокол mostik/13). Звонок узнаём по уведомлению «звонилки» (категория «звонок»),
 * поэтому не нужны разрешения на журнал вызовов или состояние телефона. «Отклонить» и «Ответить» с компьютера
 * нажимают кнопки этого же уведомления. Уходит только на компьютеры с включённым «Звонки на компьютере»
 * (по умолчанию выключено). Только главный поток (NotifService).
 */
object CallShare {
    private const val IDLE: UByte = 0u
    private const val RINGING: UByte = 1u
    private const val OFFHOOK: UByte = 2u
    /// Уведомление идущего звонка и что о нём отправили.
    private var key: String? = null
    private var sent: Triple<UByte, String, String>? = null

    private fun targets(s: NotifService) = Core.state.value.devices.filter { it.paired && s.allowed(it.id, "calls") }.map { it.id }

    fun isCall(sbn: StatusBarNotification) = sbn.notification.category == Notification.CATEGORY_CALL

    fun posted(s: NotifService, sbn: StatusBarNotification) {
        if (!isCall(sbn)) return
        val n = sbn.notification
        val e = n.extras
        val state = if (Build.VERSION.SDK_INT >= 31 && e.containsKey(Notification.EXTRA_CALL_TYPE)) {
            when (e.getInt(Notification.EXTRA_CALL_TYPE)) {
                Notification.CallStyle.CALL_TYPE_INCOMING, Notification.CallStyle.CALL_TYPE_SCREENING -> RINGING
                else -> OFFHOOK
            }
        } else if ((n.actions?.size ?: 0) >= 2 || n.fullScreenIntent != null) RINGING else OFFHOOK
        val person = if (Build.VERSION.SDK_INT >= 31) {
            @Suppress("DEPRECATION")
            (e.getParcelable(Notification.EXTRA_CALL_PERSON) as? android.app.Person)?.name?.toString()
        } else null
        val title = person ?: e.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        // Заголовок — номер (неизвестный абонент) или имя из контактов.
        val digits = title.filter { it.isDigit() || it == '+' }
        val number = if (digits.length >= 3 && digits.length * 2 >= title.count { !it.isWhitespace() }) title else ""
        val name = if (number.isEmpty()) title else ""
        key = sbn.key
        val now = Triple(state, number, name)
        if (now == sent) return
        sent = now
        Core.node?.callUpdate(targets(s), state, number, name)
    }

    fun removed(s: NotifService, sbn: StatusBarNotification) {
        if (sbn.key != key) return
        key = null
        sent = null
        Core.node?.callUpdate(targets(s), IDLE, "", "")
    }

    /** Переключатель устройства: выключили — у него звонка больше нет. */
    fun changed(s: NotifService, id: String) {
        if (!s.allowed(id, "calls") && key != null) Core.node?.callUpdate(listOf(id), IDLE, "", "")
        sent?.let { (state, number, name) -> Core.node?.callUpdate(targets(s), state, number, name) }
    }

    /** С компьютера (msg::call): 0 — отклонить или завершить, 2 — ответить; 1 (заглушить) — без доступа к звонилке нет. */
    fun control(s: NotifService, action: Int) {
        val k = key ?: return
        val n = runCatching { s.getActiveNotifications(arrayOf(k)).firstOrNull() }.getOrNull()?.notification ?: return
        val actions = n.actions ?: return
        if (actions.isEmpty()) return
        fun find(words: List<String>) = actions.firstOrNull { a -> words.any { a.title?.toString()?.lowercase()?.contains(it) == true } }
        val chosen = when (action) {
            0 -> find(listOf("отклон", "сброс", "decline", "reject", "dismiss", "заверш", "hang", "end")) ?: actions.first()
            2 -> find(listOf("ответ", "принять", "answer", "accept")) ?: actions.last()
            else -> return
        }
        runCatching { chosen.actionIntent.send() }
    }
}
