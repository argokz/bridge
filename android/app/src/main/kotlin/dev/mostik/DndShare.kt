package dev.mostik

import android.app.NotificationManager
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * «Не беспокоить» вместе с компьютером (протокол mostik/13), только с теми, у кого включено
 * «„Не беспокоить“ вместе с …» (по умолчанию выключено). Включать режим можно с доступом к нему —
 * у «Мостика» он есть вместе с доступом к уведомлениям. Главный поток.
 */
object DndShare {
    /// Режим, который поставили по просьбе компьютера: его смену обратно не рассылаем.
    private var expect: Boolean? = null

    private fun nm(c: Context) = c.getSystemService(NotificationManager::class.java)
    private fun targets(c: Context) = Core.state.value.devices.filter { it.paired && c.allowed(it.id, "dnd") }.map { it.id }
    fun isOn(c: Context) = nm(c)?.currentInterruptionFilter.let { it != null && it != NotificationManager.INTERRUPTION_FILTER_ALL && it != NotificationManager.INTERRUPTION_FILTER_UNKNOWN }

    /** Сообщить текущий режим (запуск службы, включили переключатель). */
    fun publish(c: Context) {
        val to = targets(c)
        if (to.isNotEmpty()) Core.node?.setDnd(to, isOn(c))
    }

    /** Режим сменили на телефоне. */
    val changed = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            val on = isOn(c)
            if (expect == on) { expect = null; return }
            expect = null
            Core.node?.setDnd(targets(c), on)
        }
    }

    /** Компьютер включил или выключил «Не беспокоить». */
    fun remote(c: Context, id: String, on: Boolean) {
        val nm = nm(c) ?: return
        if (!c.allowed(id, "dnd") || !nm.isNotificationPolicyAccessGranted || isOn(c) == on) return
        expect = on
        runCatching {
            nm.setInterruptionFilter(if (on) NotificationManager.INTERRUPTION_FILTER_PRIORITY else NotificationManager.INTERRUPTION_FILTER_ALL)
        }.onFailure { expect = null }
    }
}
