package dev.mostik

import android.app.Notification
import android.app.RemoteInput
import android.content.Intent
import android.content.IntentFilter
import android.os.Bundle
import android.service.notification.NotificationListenerService
import android.service.notification.StatusBarNotification
import android.telephony.TelephonyManager
import kotlinx.coroutines.*
import uniffi.mostik_core.NotifAction
import uniffi.mostik_core.NotifData

class NotifService : NotificationListenerService() {
    companion object {
        @Volatile private var inst: NotifService? = null
        val connected get() = inst != null
        fun snapshot() { inst?.let { s -> s.scope.launch { s.sync(); MediaShare.refresh() } } }
        /** С компьютера id: только то, что ему самому разрешено видеть. */
        fun dismiss(id: String, key: String) { inst?.let { s -> s.scope.launch { if (s.find(id, key) != null) s.cancelNotification(key) } } }
        fun action(id: String, key: String, i: Int) { inst?.perform(id, key, i, null) }
        fun reply(id: String, key: String, i: Int, text: String) { inst?.perform(id, key, i, text) }
        /** Звонок: ответ с компьютера и смена переключателя «Звонки на компьютере». */
        fun call(action: Int) { inst?.let { s -> s.scope.launch { CallShare.control(s, action) } } }
        fun callsChanged(id: String) { inst?.let { s -> s.scope.launch { CallShare.changed(s, id) } } }
    }
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
    private val pending = mutableMapOf<String, Job>()
    private val sent = mutableMapOf<String, MutableMap<String, Int>>()

    // Доступ к уведомлениям даёт и доступ к плеерам: «Сейчас играет» для компьютера (MediaShare).
    override fun onListenerConnected() {
        inst = this; sync(); MediaShare.start(this); CallShare.resync(this)
        if (!watching) watching = runCatching { registerReceiver(CallShare.phoneState, IntentFilter(TelephonyManager.ACTION_PHONE_STATE_CHANGED)) }.isSuccess
    }
    override fun onListenerDisconnected() { inst = null; unwatch(); MediaShare.stop(); CallShare.reset(this) }
    override fun onDestroy() { if (inst === this) inst = null; unwatch(); MediaShare.stop(); scope.cancel(); super.onDestroy() }
    private var watching = false
    private fun unwatch() {
        if (watching) runCatching { unregisterReceiver(CallShare.phoneState) }
        watching = false
    }
    /** Кому можно это уведомление: где включены уведомления, а пропущенный вызов — и где включены только звонки. */
    private fun permitted(id: String, sbn: StatusBarNotification) =
        allowed(id, "notices") || (allowed(id, "calls") && CallShare.isMissed(sbn))

    private fun find(id: String, key: String) = runCatching { getActiveNotifications(arrayOf(key)).firstOrNull() }.getOrNull()
        ?.takeIf { toData(it) != null && permitted(id, it) }
    private fun perform(id: String, key: String, i: Int, text: String?) {
        scope.launch {
            val a = find(id, key)?.notification?.actions?.getOrNull(i) ?: return@launch
            runCatching {
                if (text == null) a.actionIntent.send() else {
                    val inputs = a.remoteInputs ?: return@launch
                    val intent = Intent()
                    RemoteInput.addResultsToIntent(inputs, intent, Bundle().apply { inputs.forEach { putCharSequence(it.resultKey, text) } })
                    a.actionIntent.send(this@NotifService, 0, intent)
                }
            }
        }
    }
    override fun onNotificationPosted(sbn: StatusBarNotification) {
        CallShare.posted(this, sbn)
        pending.remove(sbn.key)?.cancel()
        val pkg = sbn.packageName
        if (pkg != packageName && pkg !in Core.apps.value && pkg !in setOf("android", "com.android.systemui")) {
            Core.apps.value = Core.apps.value + pkg
            prefs().edit().putStringSet("apps", Core.apps.value).apply()
        }
        if (toData(sbn) == null) { remove(sbn.key); return }
        pending[sbn.key] = scope.launch {
            delay(250)
            pending.remove(sbn.key)
            val n = toData(sbn) ?: return@launch
            Core.online.filter { permitted(it.id, sbn) }.forEach { d ->
                val cache = sent.getOrPut(d.id) { mutableMapOf() }
                if (cache[n.key] != n.hashCode() && Core.node?.notifPost(d.id, n) == true) cache[n.key] = n.hashCode()
            }
        }
    }
    private fun remove(key: String) {
        pending.remove(key)?.cancel()
        sent.forEach { (id, cache) -> if (cache.remove(key) != null) Core.node?.notifRemove(id, key) }
    }
    override fun onNotificationRemoved(sbn: StatusBarNotification) {
        CallShare.removed(this, sbn)
        remove(sbn.key)
    }
    private fun sync() {
        val node = Core.node ?: return
        val active = runCatching { activeNotifications }.getOrNull() ?: return
        val packages = active.map { it.packageName }.filterNot { it in setOf(packageName, "android", "com.android.systemui") }
        Core.apps.value = Core.apps.value + packages
        prefs().edit().putStringSet("apps", Core.apps.value).apply()
        val data = active.mapNotNull { s -> toData(s)?.let { s to it } }
        sent.clear()
        Core.online.forEach { d ->
            val permitted = data.filter { permitted(d.id, it.first) }.map { it.second }
            val cache = mutableMapOf<String, Int>()
            sent[d.id] = cache
            node.notifSync(d.id, permitted.map { it.key })
            permitted.forEach { if (node.notifPost(d.id, it)) cache[it.key] = it.hashCode() }
        }
    }
    private fun toData(sbn: StatusBarNotification): NotifData? {
        val pkg = sbn.packageName
        val n = sbn.notification
        if (pkg == packageName || pkg == "android" || pkg == "com.android.systemui" || prefs().getBoolean("block:$pkg", false)) return null
        if (!sbn.isClearable || n.visibility == Notification.VISIBILITY_SECRET ||
            n.flags and (Notification.FLAG_ONGOING_EVENT or Notification.FLAG_GROUP_SUMMARY) != 0) return null
        if (n.category == Notification.CATEGORY_PROGRESS || n.category == Notification.CATEGORY_TRANSPORT) return null
        val title = n.extras.getCharSequence(Notification.EXTRA_TITLE)?.toString().orEmpty()
        val text = (n.extras.getCharSequence(Notification.EXTRA_BIG_TEXT) ?: n.extras.getCharSequence(Notification.EXTRA_TEXT))?.toString().orEmpty()
        if (title.isBlank() && text.isBlank()) return null
        val app = runCatching { packageManager.getApplicationLabel(packageManager.getApplicationInfo(pkg, 0)).toString() }.getOrDefault(pkg)
        val actions = n.actions?.map { NotifAction(it.title.toString(), !it.remoteInputs.isNullOrEmpty()) }.orEmpty()
        val version = runCatching { packageManager.getPackageInfo(pkg, 0).versionName }.getOrNull()
        return NotifData(sbn.key, pkg, app, title.take(512), text.take(8192), actions, "$pkg@$version", null)
    }
}
