package dev.mostik

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * «Не беспокоить» вместе с компьютером (протокол mostik/13), только с теми, у кого включено
 * «„Не беспокоить“ вместе с …» (по умолчанию выключено). Включать режим можно с доступом к нему —
 * у «Мостика» он есть вместе с доступом к уведомлениям. Состояние рассылается при каждой смене, в том числе
 * той, что попросил компьютер: ядро запоминает его для повтора при подключении, другие компьютеры узнают,
 * а попросивший уже в этом состоянии и ничего не делает. Главный поток.
 */
object DndShare {
    private fun nm(c: Context) = c.getSystemService(NotificationManager::class.java)
    private fun targets(c: Context) = Core.state.value.devices.filter { it.paired && c.allowed(it.id, "dnd") }.map { it.id }
    fun isOn(c: Context) = nm(c)?.currentInterruptionFilter.let { it != null && it != NotificationManager.INTERRUPTION_FILTER_ALL && it != NotificationManager.INTERRUPTION_FILTER_UNKNOWN }

    /** Сообщить текущий режим (запуск службы, переключатель). И с пустым списком: выключенный больше его не получит. */
    fun publish(c: Context) {
        Core.node?.setDnd(targets(c), isOn(c))
    }

    /** Режим сменился на телефоне (сам или по просьбе компьютера). */
    val changed = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) = publish(c)
    }

    /** Компьютер включил или выключил «Не беспокоить». */
    fun remote(c: Context, id: String, on: Boolean) {
        val nm = nm(c) ?: return
        if (!c.allowed(id, "dnd") || !nm.isNotificationPolicyAccessGranted || isOn(c) == on) return
        runCatching {
            nm.setInterruptionFilter(if (on) NotificationManager.INTERRUPTION_FILTER_PRIORITY else NotificationManager.INTERRUPTION_FILTER_ALL)
        }
        // Android 15+ снимает только свой режим: если «Не беспокоить» держит другое правило, сообщаем, как есть на деле.
        if (isOn(c) != on) publish(c)
    }
}
