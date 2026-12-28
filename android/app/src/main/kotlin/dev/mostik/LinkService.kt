package dev.mostik

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.BroadcastReceiver
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.graphics.Bitmap
import android.graphics.Canvas
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.Ringtone
import android.media.RingtoneManager
import android.net.ConnectivityManager
import android.net.Network
import android.net.Uri
import android.os.BatteryManager
import android.os.Build
import android.os.IBinder
import android.provider.Settings
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.os.Environment
import android.util.Log
import java.io.ByteArrayOutputStream
import java.io.File
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import uniffi.mostik_core.Config
import uniffi.mostik_core.Event
import uniffi.mostik_core.Events
import uniffi.mostik_core.Node
import uniffi.mostik_core.StateInfo

/** Фоновый сервис: владеет ядром, разбирает события в одной корутине, работает с системой. */
class LinkService : Service() {
    companion object {
        const val TAG = "Mostik"
        private const val CH_LINK = "link"
        internal const val CH_ALERT = "alert"
        private const val CH_FILES = "files"
        private const val CH_RECEIVED = "files_received"
        private const val ACT_STOP_RING = "dev.mostik.STOP_RING"
        private const val ACT_SOUND_BACK = "dev.mostik.SOUND_BACK"
        internal const val CH_SOUND = "pc_sound"
        private const val CH_PC_NOTIF = "pc_notifs"
        /** Уведомления ПК: id один, различаются тегом «pc:<устройство>:<ключ>». */
        private const val PC_NOTIF_ID = 20
        fun start(c: Context) = c.startForegroundService(Intent(c, LinkService::class.java))

    }

    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Default)
    private val events = Channel<Pair<String,Event>>(256)
    private lateinit var node: Node
    private lateinit var nm: NotificationManager
    private val edgeCursor by lazy { EdgeSession(this) }
    private var prev: StateInfo = Core.state.value
    private var ringtone: Ringtone? = null
    private var ringStop: Job? = null
    private var oldAlarmVol = -1
    private var fileNotif = 100
    private var level = -2
    private var charging = false
    private var mediaObserver: android.database.ContentObserver? = null
    private lateinit var netCb: ConnectivityManager.NetworkCallback

    override fun onBind(i: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        nm = getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel(CH_LINK, "Состояние связи", NotificationManager.IMPORTANCE_MIN))
        nm.createNotificationChannel(NotificationChannel(CH_ALERT, "Поиск телефона, ссылки, сопряжение", NotificationManager.IMPORTANCE_HIGH))
        nm.createNotificationChannel(NotificationChannel(CH_FILES, "Файлы", NotificationManager.IMPORTANCE_LOW))
        // Received files pop up as a banner (no sound) with «Открыть» / «Показать в папке».
        nm.createNotificationChannel(NotificationChannel(CH_RECEIVED, "Принятые файлы", NotificationManager.IMPORTANCE_HIGH).apply {
            setSound(null, null); enableVibration(false)
        })
        // Короткий баннер без звука и вибрации: заметно, но не навязчиво.
        nm.createNotificationChannel(NotificationChannel(CH_SOUND, "Звук компьютера", NotificationManager.IMPORTANCE_LOW))
        nm.createNotificationChannel(NotificationChannel(CH_PC_NOTIF, "Уведомления компьютера", NotificationManager.IMPORTANCE_HIGH).apply {
            description = "Когда вы отошли от компьютера и пользуетесь этим устройством"
        })
        runCatching { nm.deleteNotificationChannel("handoff") }
        nm.createNotificationChannel(NotificationChannel("handoff_banner", "Продолжить с компьютера", NotificationManager.IMPORTANCE_HIGH).apply {
            setSound(null, null)
            enableVibration(false)
        })
        if (Build.VERSION.SDK_INT >= 29) {
            startForeground(1, ongoing("Запуск…"), ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
        } else {
            startForeground(1, ongoing("Запуск…"))
        }

        val cfg = Config(
            name = deviceName(),
            model = "${Build.MANUFACTURER} ${Build.MODEL}",
            dataDir = File(filesDir, "core").path,
            downloadDir = File(filesDir, "incoming").path,
            cacheDir = File(cacheDir, "core").path,
            fixedAddr = null,
            albumDir = null,
        )
        node = runCatching { Node.client(cfg, object : Events {
            override fun onEvent(source: String, e: Event) {
                if (events.trySend(source to e).isFailure && e !is Event.FileProgress) {
                    Core.error.value = "Слишком много событий. Обновите список устройств."
                }
            }
        }) }.getOrElse {
            Core.error.value = "Не удалось запустить Мостик · ${it.message}"
            stopSelf()
            return
        }
        Core.node = node
        reportActive()
        DeviceFiles.apply(this)
        AutoClip.watch(this, scope)
        scope.launch {
            for ((id, e) in events) runCatching { handle(id, e) }.onFailure {
                Log.w(TAG, "Ошибка обработки ${e.javaClass.simpleName}", it)
                Core.error.value = it.message ?: "Ошибка обмена"
            }
        }
        events.trySend("" to Event.State(node.state()))
        events.trySend("" to Event.ShelfChanged)

        registerReceiver(battery, IntentFilter(Intent.ACTION_BATTERY_CHANGED))
        // «Не беспокоить» на телефоне сменили — сообщить компьютерам, с которыми он синхронизируется.
        registerReceiver(DndShare.changed, IntentFilter(android.app.NotificationManager.ACTION_INTERRUPTION_FILTER_CHANGED))
        DndShare.publish(this)
        mediaObserver = AutoSync.observer(this, scope)
        runCatching { contentResolver.registerContentObserver(android.provider.MediaStore.Files.getContentUri("external"), true, mediaObserver!!) }
        registerReceiver(wakeUp, IntentFilter(Intent.ACTION_SCREEN_ON).apply {
            addAction(Intent.ACTION_USER_PRESENT)
            addAction(Intent.ACTION_SCREEN_OFF)
        })
        netCb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(n: Network) = node.networkChanged()
        }
        getSystemService(ConnectivityManager::class.java).registerDefaultNetworkCallback(netCb)
        // После обновления приложения Android может не переподключить слушатель уведомлений сам.
        rebindNotices()
    }

    private fun rebindNotices() {
        if (NotifService.connected) return
        runCatching {
            android.service.notification.NotificationListenerService.requestRebind(
                android.content.ComponentName(this, NotifService::class.java))
        }
    }

    override fun onStartCommand(i: Intent?, flags: Int, id: Int): Int {
        if (i?.action == ACT_STOP_RING) stopRing()
        if (i?.action == ACT_SOUND_BACK) sound?.let { s -> runCatching { node.audioStop(s.fp) }; stopSound() }
        return START_STICKY
    }

    override fun onDestroy() {
        runCatching { unregisterReceiver(battery); unregisterReceiver(wakeUp); unregisterReceiver(DndShare.changed) }
        mediaObserver?.let { runCatching { contentResolver.unregisterContentObserver(it) } }
        runCatching { getSystemService(ConnectivityManager::class.java).unregisterNetworkCallback(netCb) }
        stopRing()
        stopSound()
        edgeCursor.close()
        ScreenShare.online(this, emptySet())
        Core.node = null
        AutoSync.reset()
        if (::node.isInitialized) node.shutdown()
        events.close()
        Core.state.value = StateInfo(emptyList(), null, null, null, false, "")
        Core.transfers.value = emptyMap()
        scope.cancel()
        super.onDestroy()
    }

    // ───── события ядра ─────

    private suspend fun handle(id: String, e: Event) {
        val sender = Core.device(id)?.label() ?: id.take(10)
        val notices = allowed(id, "notices")
        when (e) {
            is Event.Edge -> withContext(Dispatchers.Main) { edgeCursor.receive(id,e.packet) }
            is Event.FsChanged -> DeviceFiles.changed(this, e.path)
            is Event.ShelfChanged -> Core.refreshShelf(this, node)
            is Event.State -> onState(node.state())
            is Event.Error -> Core.error.value = e.message
            is Event.Clip -> if (allowed(id, "clip") && Core.device(id)?.paired == true) {
                node.rememberItem(id, e.text, "", true)
                withContext(Dispatchers.Main) {
                    AutoClip.ownSetAt = android.os.SystemClock.uptimeMillis()
                    getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Мостик · $sender", e.text))
                }
            }
            is Event.ClipImage -> if (allowed(id, "clip") && Core.device(id)?.paired == true) {
                val uri = clipImageUri(e.path)
                withContext(Dispatchers.Main) {
                    AutoClip.ownSetAt = android.os.SystemClock.uptimeMillis()
                    getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newUri(contentResolver, "Мостик · $sender", uri))
                }
            }
            is Event.ClipReq -> if (allowed(id, "clip")) {
                val action = Intent(this, ShareActivity::class.java).setAction(ShareActivity.CLIP).putExtra("target", id)
                val open = PendingIntent.getActivity(this, id.hashCode(), action, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
                nm.notify(7, Notification.Builder(this, CH_ALERT).setSmallIcon(R.drawable.ic)
                    .setContentTitle("$sender запрашивает буфер").setContentText("Нажмите, чтобы выбрать получателя и отправить")
                    .setContentIntent(open).setAutoCancel(true).build())
            }
            is Event.Ring -> if (allowed(id, "ring")) withContext(Dispatchers.Main) { ring() }
            is Event.Url -> openUrl(sender, e.url)
            is Event.Activity -> if (allowed(id, "handoff") || e.url.isEmpty()) handoff(sender, e.url, e.title)
            is Event.Continue -> if (!e.back && e.token != ContinueActivity.showing &&
                (allowed(id, "handoff") || e.kind.toInt() == 0)) offerContinue(id, sender, e)
            is Event.ContinueTaken -> {}
            is Event.Dnd -> if (Core.device(id)?.paired == true) withContext(Dispatchers.Main) { DndShare.remote(this@LinkService, id, e.on) }
            // «Отклонить» или «Ответить» с компьютера — только если звонки ему разрешены.
            is Event.CallControl -> if (Core.device(id)?.paired == true && allowed(id, "calls")) NotifService.call(e.action.toInt())
            // Кнопки и медиаклавиши компьютера → плеер телефона (только от сопряжённого).
            is Event.MediaControl -> if (Core.device(id)?.paired == true && allowed(id, "media")) withContext(Dispatchers.Main) {
                MediaShare.control(e.action.toInt(), e.positionMs.toLong())
            }
            // Экран этого устройства на компьютере (режим 2): вопрос пользователю, показ, ввод с компьютера.
            is Event.DeskRequest -> if (e.mode.toInt() == 2 && Core.device(id)?.paired == true) withContext(Dispatchers.Main) {
                ScreenShare.request(this@LinkService, ScreenShare.Request(id, Core.device(id)?.name ?: sender,
                    e.width.toInt(), e.height.toInt(), e.fps.toInt(), e.kbps.toInt()))
            }
            is Event.DeskStopped -> withContext(Dispatchers.Main) { ScreenShare.stopped(this@LinkService, id) }
            is Event.DeskSound -> withContext(Dispatchers.Main) { ScreenShare.sound(id, e.on) }
            is Event.DeskQuality -> withContext(Dispatchers.Main) {
                ScreenShare.quality(id, e.width.toInt(), e.height.toInt(), e.fps.toInt(), e.kbps.toInt())
            }
            is Event.DeskTurn -> withContext(Dispatchers.Main) {
                ScreenService.current?.takeIf { it.request?.id == id }?.turn(e.turn.toInt())
            }
            is Event.DeskUnlock -> withContext(Dispatchers.Main) {
                ScreenService.current?.takeIf { it.request?.id == id }?.unlock(e.secret)
            }
            is Event.DeskTouch -> withContext(Dispatchers.Main) {
                ScreenService.current?.takeIf { it.request?.id == id && e.slot.toInt() == 0 }?.touch(e.phase.toInt(), e.x, e.y)
            }
            is Event.DeskKey -> withContext(Dispatchers.Main) {
                ScreenService.current?.takeIf { it.request?.id == id }?.key(e.keysym.toLong(), e.down)
            }
            is Event.AudioStart -> playSound(id, sender, e.rate.toInt(), e.channels.toInt())
            is Event.AudioStopped -> if (sound?.fp == id) stopSound()
            is Event.ScanRequest -> {
                val open = PendingIntent.getActivity(this, 11, ScanActivity.intent(this, id), PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
                nm.notify(11, Notification.Builder(this, CH_ALERT).setSmallIcon(R.drawable.ic)
                    .setContentTitle("«$sender» просит отсканировать документ")
                    .setContentText("Нажмите, чтобы снять страницы. PDF сам откроется на компьютере")
                    .setContentIntent(open).setAutoCancel(true).setTimeoutAfter(15 * 60 * 1000L).build())
            }
            // Уведомления программ ПК, пока вы за этим устройством.
            is Event.Notif -> if (Core.device(id)?.paired == true) pcNotif(id, sender, e.n)
            is Event.NotifRm -> nm.cancel("pc:$id:${e.key}", PC_NOTIF_ID)
            is Event.NotifSync -> pcNotifSync(id, e.keys)
            is Event.NotifAction -> NotifService.action(id, e.key, e.index.toInt())
            is Event.NotifReply -> NotifService.reply(id, e.key, e.index.toInt(), e.text)
            is Event.NotifDismiss -> NotifService.dismiss(id, e.key)
            is Event.NeedIcon -> if (notices || allowed(id, "calls")) iconPng(e.id.substringBefore('@'))?.let { node.sendIcon(id, e.id, it) }
            is Event.FileProgress -> {
                Core.transfers.value = Core.transfers.value + (e.id to Transfer(sender, e.name, e.done.toLong(), e.total.toLong(), e.incoming))
                progressNotif()
            }
            is Event.FileDone -> {
                Core.transfers.value = Core.transfers.value - e.id
                progressNotif()
                // Успешные передачи умных папок проходят тихо: без уведомления на каждый снимок и без записи на полку.
                if (!e.incoming && AutoSync.onDone(this, scope, e.id, e.ok) && e.ok) return
                fileDone(id, sender, e)
            }
            else -> {}
        }
    }

    private fun onState(s: StateInfo) {
        Core.state.value = s
        MostikDocuments.notifyRoots(this)
        Targets.publish(this, s)
        val connected = s.devices.filter { it.connected }
        val text = when {
            s.pairingCode != null -> "Подтвердите сопряжение в приложении"
            connected.isNotEmpty() -> "На связи · " + connected.joinToString { it.name }
            s.searching -> "Поиск в локальной сети…"
            else -> "Ожидание подключения"
        }
        nm.notify(1, ongoing(text))
        val ids = connected.map { it.id }.toSet()
        scope.launch(Dispatchers.Main) { ScreenShare.online(this@LinkService, ids) }
        if (connected.any { d -> prev.devices.none { it.id == d.id && it.connected } }) {
            level = -2
            registerReceiver(null, IntentFilter(Intent.ACTION_BATTERY_CHANGED))?.let { battery.onReceive(this, it) }
            NotifService.snapshot()
            AutoSync.kick(this, scope)
        }
        if (s.requestId != null && s.requestId != prev.requestId) pairingAlert(s)
        if (s.pairingCode == null) nm.cancel(6)
        prev = s
    }

    private fun pairingAlert(s: StateInfo) {
        val open = PendingIntent.getActivity(this, 6, Intent(this, MainActivity::class.java)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE)
        nm.notify(6, Notification.Builder(this, CH_ALERT).setSmallIcon(R.drawable.ic)
            .setContentTitle("Сопряжение с «${s.pairingName}»").setContentText("Код ${s.pairingCode} — откройте, чтобы подтвердить")
            .setContentIntent(open).setAutoCancel(true).build())
    }

    private fun ongoing(text: String): Notification {
        val open = PendingIntent.getActivity(this, 0, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        val clip = PendingIntent.getActivity(this, 1,
            Intent(this, ShareActivity::class.java).setAction(ShareActivity.CLIP), PendingIntent.FLAG_IMMUTABLE)
        return Notification.Builder(this, CH_LINK).setSmallIcon(R.drawable.ic).setContentTitle("Мостик")
            .setContentText(text).setOngoing(true).setShowWhen(false).setContentIntent(open)
            .addAction(Notification.Action.Builder(null, "Поделиться буфером", clip).build()).build()
    }

    // ───── батарея, пробуждение ─────

    private val battery = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            val scale = i.getIntExtra(BatteryManager.EXTRA_SCALE, 100).coerceAtLeast(1)
            val l = i.getIntExtra(BatteryManager.EXTRA_LEVEL, -1) * 100 / scale
            val ch = i.getIntExtra(BatteryManager.EXTRA_PLUGGED, 0) != 0
            if (l == level && ch == charging) return
            level = l
            if (ch && !charging) AutoSync.kick(this@LinkService, scope)
            charging = ch
            AutoSync.charging = ch
            Core.online.forEach { Core.node?.battery(it.id, l, ch) }
        }
    }

    private val wakeUp = object : BroadcastReceiver() {
        override fun onReceive(c: Context, i: Intent) {
            if (i.action != Intent.ACTION_SCREEN_OFF) { node.wake(); rebindNotices() }
            reportActive()
            if (here()) showOffers()
        }
    }

    /** За устройством работают: экран включён и разблокирован. Соседи (ПК) решают, куда слать уведомления. */
    private fun reportActive() { node.setActive(here()) }

    private fun here() = getSystemService(android.os.PowerManager::class.java).isInteractive &&
        !getSystemService(android.app.KeyguardManager::class.java).isKeyguardLocked

    // ───── «Продолжить с …»: баннер, когда за устройством кто-то есть ─────

    /** Предложение: что показано, когда пришло и видел ли его человек баннером. */
    private class Offered(val key: String, val n: Notification, val at: Long, val seen: Boolean)
    private val offered = mutableMapOf<Int, Offered>()
    private var bannerAt = 0L

    /** Android показывает баннер только у нового уведомления, поэтому для новой страницы прежнее сначала снимаем. */
    private fun offer(id: Int, key: String, n: Notification) = synchronized(offered) {
        val now = android.os.SystemClock.elapsedRealtime()
        val was = offered[id]
        val same = was?.key == key
        // Смахнули или уже открыли — новая страница или секунда того же не возвращает предложение. Первые две
        // секунды не проверяем: Android показывает уведомление не мгновенно.
        if (was != null && same && now - was.at in 2_000L..30 * 60 * 1000L) {
            val list = runCatching { nm.activeNotifications }.getOrNull()
            if (list != null && list.none { it.id == id }) {
                // Отсчёт — от последнего повтора: идущее видео не вернётся, пока его не сменят.
                offered[id] = Offered(key, n, now, true)
                return@synchronized
            }
        }
        val fresh = !same && here() && now - bannerAt > 60_000
        if (fresh) { nm.cancel(id); bannerAt = now }
        nm.notify(id, n)
        offered[id] = Offered(key, n, now, fresh || (same && was?.seen == true))
    }

    private fun dropOffer(id: Int) = synchronized(offered) {
        offered.remove(id)
        nm.cancel(id)
    }

    /** Устройство взяли в руки: предложение, которое пришло при погашенном экране, — баннером. Смахнутое не возвращаем. */
    private fun showOffers() = synchronized(offered) {
        val now = android.os.SystemClock.elapsedRealtime()
        val shown = runCatching { nm.activeNotifications }.getOrNull().orEmpty().map { it.id }
        offered.entries.filter { !it.value.seen && it.key in shown && now - it.value.at < 15 * 60 * 1000L }.forEach { e ->
            nm.cancel(e.key)
            nm.notify(e.key, e.value.n)
            bannerAt = now
            e.setValue(Offered(e.value.key, e.value.n, e.value.at, true))
        }
    }

    /** Уведомление программы ПК: вы отошли от ПК и сейчас за этим устройством. */
    private fun pcNotif(id: String, sender: String, n: uniffi.mostik_core.NotifData) {
        val open = PendingIntent.getActivity(this, 20, Intent(this, MainActivity::class.java), PendingIntent.FLAG_IMMUTABLE)
        nm.notify("pc:$id:${n.key}", PC_NOTIF_ID, Notification.Builder(this, CH_PC_NOTIF).setSmallIcon(R.drawable.ic)
            .setContentTitle(n.title.ifBlank { n.app })
            .setContentText(n.text)
            .setStyle(Notification.BigTextStyle().bigText(n.text))
            .setSubText("${n.app} · $sender")
            .setContentIntent(open).setAutoCancel(true).build())
    }

    /** Убрать уведомления ПК, которых там больше нет (keep — оставить эти ключи). */
    private fun pcNotifSync(id: String, keep: List<String>) {
        val prefix = "pc:$id:"
        runCatching { nm.activeNotifications }.getOrNull().orEmpty()
            .filter { it.id == PC_NOTIF_ID && it.tag?.startsWith(prefix) == true && it.tag.removePrefix(prefix) !in keep }
            .forEach { nm.cancel(it.tag, PC_NOTIF_ID) }
    }

    // ───── найти телефон, ссылки ─────

    private fun ring() {
        if (ringtone?.isPlaying == true) return
        val am = getSystemService(AudioManager::class.java)
        oldAlarmVol = am.getStreamVolume(AudioManager.STREAM_ALARM)
        am.setStreamVolume(AudioManager.STREAM_ALARM, am.getStreamMaxVolume(AudioManager.STREAM_ALARM), 0)
        val uri = RingtoneManager.getDefaultUri(RingtoneManager.TYPE_ALARM) ?: RingtoneManager.getDefaultUri(RingtoneManager.TYPE_RINGTONE)
        ringtone = RingtoneManager.getRingtone(this, uri)?.apply {
            audioAttributes = AudioAttributes.Builder().setUsage(AudioAttributes.USAGE_ALARM).build()
            if (Build.VERSION.SDK_INT >= 28) isLooping = true
            play()
        }
        val stop = PendingIntent.getService(this, 2, Intent(this, LinkService::class.java).setAction(ACT_STOP_RING), PendingIntent.FLAG_IMMUTABLE)
        nm.notify(3, Notification.Builder(this, CH_ALERT).setSmallIcon(R.drawable.ic)
            .setContentTitle("Поиск устройства").setContentText("Нажмите, чтобы выключить звук")
            .setContentIntent(stop).setDeleteIntent(stop).setAutoCancel(true)
            .addAction(Notification.Action.Builder(null, "Нашёл", stop).build()).build())
        ringStop?.cancel()
        ringStop = scope.launch { delay(30_000); withContext(Dispatchers.Main) { stopRing() } }
    }

    private fun stopRing() {
        ringStop?.cancel()
        ringtone?.stop()
        ringtone = null
        if (oldAlarmVol >= 0) {
            getSystemService(AudioManager::class.java).setStreamVolume(AudioManager.STREAM_ALARM, oldAlarmVol, 0)
            oldAlarmVol = -1
        }
        nm.cancel(3)
    }

    /** Handoff: тихое предложение открыть то же, что открыто на ПК. Само исчезает через 15 минут. */
    private fun handoff(sender: String, url: String, title: String) {
        if (url.isEmpty()) { dropOffer(8); return }
        val host = runCatching { Uri.parse(url).host }.getOrNull().orEmpty().removePrefix("www.")
        val text = title.ifBlank { host }
        // Та же страница ещё раз (компьютер переподключился): открытое или смахнутое не возвращаем. Новый заголовок — обновим тихо.
        val again = synchronized(offered) { offered[8]?.let { it.key == url && it.n.extras.getCharSequence(Notification.EXTRA_TEXT)?.toString() == text && android.os.SystemClock.elapsedRealtime() - it.at < 15 * 60 * 1000L } == true }
        if (again) return
        val view = Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        offer(8, url, Notification.Builder(this, "handoff_banner").setSmallIcon(R.drawable.ic)
            .setContentTitle("Продолжить с «$sender»")
            .setContentText(text)
            .setSubText(host)
            .setAutoCancel(true).setOnlyAlertOnce(true).setShowWhen(false)
            .setTimeoutAfter(15 * 60 * 1000L)
            .setContentIntent(PendingIntent.getActivity(this, 8, view, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)).build())
    }

    /** «Продолжить с ПК»: PDF со страницы, видео с секунды. Обновляется тихо, пока на ПК листают. */
    private fun offerContinue(id: String, sender: String, e: Event.Continue) {
        val kind = e.kind.toInt()
        if (kind == 0) { dropOffer(9); return }
        val name = e.name.ifBlank { e.title }
        val where = when (kind) {
            ContinueActivity.PDF -> "стр. ${e.position.toLong() + 1}"
            else -> clock(e.position.toLong()) + if (e.playing) " · идёт" else " · пауза"
        }
        val open = ContinueActivity.intent(this, id, kind, e.token, name, e.position.toLong(), e.playing)
        offer(9, "$id/$kind/$name", Notification.Builder(this, "handoff_banner").setSmallIcon(R.drawable.ic)
            .setContentTitle("Продолжить с «$sender»")
            .setContentText("$name · $where")
            .setAutoCancel(true).setOnlyAlertOnce(true).setShowWhen(false)
            .setTimeoutAfter(30 * 60 * 1000L)
            .setContentIntent(PendingIntent.getActivity(this, 9, open, PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT)).build())
    }

    // ───── звук ПК ─────

    @Volatile private var sound: PcSound? = null

    /** ПК шлёт свой звук: играем его здесь, пока не вернут на ПК (кнопкой здесь или там). */
    private fun playSound(id: String, sender: String, rate: Int, channels: Int) {
        stopSound()
        val s = runCatching { PcSound(id, rate, channels) { if (sound?.fp == id) stopSound() } }.getOrNull()
        if (s == null || !node.audioPlay(id, s)) {
            s?.release()
            runCatching { node.audioStop(id) }
            return
        }
        sound = s
        val back = PendingIntent.getService(this, 10, Intent(this, LinkService::class.java).setAction(ACT_SOUND_BACK), PendingIntent.FLAG_IMMUTABLE)
        nm.notify(10, Notification.Builder(this, CH_SOUND).setSmallIcon(R.drawable.ic)
            .setContentTitle("Звук с «$sender»")
            .setContentText("Колонки компьютера молчат · звук играет здесь")
            .setOngoing(true).setShowWhen(false)
            .addAction(Notification.Action.Builder(null, "Вернуть на компьютер", back).build())
            .build())
    }

    private fun stopSound() {
        sound?.release()
        sound = null
        nm.cancel(10)
    }

    private fun openUrl(sender: String, url: String) {
        val v = Intent(Intent.ACTION_VIEW, Uri.parse(url)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        nm.notify(fileNotif++, Notification.Builder(this, CH_ALERT).setSmallIcon(R.drawable.ic)
            .setContentTitle("Ссылка · $sender").setContentText(url).setAutoCancel(true)
            .setContentIntent(PendingIntent.getActivity(this, 4, v, PendingIntent.FLAG_IMMUTABLE)).build())
    }

    private fun progressNotif() {
        val t = Core.transfers.value.values
        if (t.isEmpty()) { nm.cancel(5); return }
        val done = t.sumOf { it.done }
        val total = t.sumOf { it.total }.coerceAtLeast(1)
        val title = if (t.any { it.incoming }) "Получение файлов" else "Отправка файлов"
        nm.notify(5, Notification.Builder(this, CH_FILES).setSmallIcon(R.drawable.ic).setOngoing(true)
            .setContentTitle(title).setContentText(t.joinToString { "${it.device} · ${it.name}" })
            .setProgress(1000, (done * 1000 / total).toInt(), false).setOnlyAlertOnce(true).build())
    }

    private fun fileDone(id: String, sender: String, e: Event.FileDone) {
        val notificationId = fileNotif++
        if (e.ok && !e.incoming) e.path?.let { node.rememberItem(id, e.name, it, false) }
        if (!e.ok || !e.incoming) {
            val title = if (e.ok) "Отправлено · $sender" else "Не передано · $sender"
            val text = listOfNotNull(e.name, e.error).joinToString(" · ")
            nm.notify(notificationId, Notification.Builder(this, CH_FILES).setSmallIcon(R.drawable.ic)
                .setContentTitle(title).setContentText(text).setAutoCancel(true).build())
            if (!e.ok) Core.error.value = "$title · $text"
            return
        }
        val path = e.path ?: return
        scope.launch(Dispatchers.IO) {
            runCatching {
                val r = Storage.save(this@LinkService, id, sender, File(path))
                Core.rememberFile(this@LinkService, r)
                node.rememberItem(id, r.name, r.uri, true)
                val view = Intent(Intent.ACTION_VIEW).setDataAndType(Uri.parse(r.uri), mime(r.name))
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                val open = PendingIntent.getActivity(this@LinkService, notificationId * 2, Intent.createChooser(view, r.name)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK), PendingIntent.FLAG_IMMUTABLE)
                val folder = PendingIntent.getActivity(this@LinkService, notificationId * 2 + 1,
                    folderIntent(r.uri, File(path).parentFile?.name.orEmpty()), PendingIntent.FLAG_IMMUTABLE)
                val icon = android.graphics.drawable.Icon.createWithResource(this@LinkService, R.drawable.ic)
                nm.notify(notificationId, Notification.Builder(this@LinkService, CH_RECEIVED).setSmallIcon(R.drawable.ic)
                    .setContentTitle("Получен файл · $sender").setContentText(r.name)
                    .setStyle(Notification.BigTextStyle().bigText("${r.name}\n${r.where}")).setAutoCancel(true)
                    .setContentIntent(open)
                    .addAction(Notification.Action.Builder(icon, "Открыть", open).build())
                    .addAction(Notification.Action.Builder(icon, "Показать в папке", folder).build()).build())
            }.onFailure { Core.error.value = "Файл получен, но недоступен · ${it.message}" }
        }
    }

    /** Folder of a received file in the system file manager, or the app's «Файлы» list as a fallback. */
    private fun folderIntent(uri: String, folder: String): Intent {
        val u = Uri.parse(uri)
        val docs = "com.android.externalstorage.documents"
        val dir = when {
            u.authority == docs && DocumentsContract.isDocumentUri(this, u) ->
                DocumentsContract.getDocumentId(u).substringBeforeLast('/', "").takeIf { it.isNotEmpty() }
            u.authority == MediaStore.AUTHORITY && folder.isNotEmpty() ->
                "primary:${Environment.DIRECTORY_DOWNLOADS}/Мостик/$folder"
            else -> null
        }
        val app = Intent(this, MainActivity::class.java).putExtra("tab", 2).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        if (dir == null) return app
        val view = Intent(Intent.ACTION_VIEW).setDataAndType(DocumentsContract.buildDocumentUri(docs, dir), DocumentsContract.Document.MIME_TYPE_DIR)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return if (view.resolveActivity(packageManager) != null) view else app
    }

    private fun deviceName(): String =
        Settings.Global.getString(contentResolver, Settings.Global.DEVICE_NAME)?.takeIf { it.isNotBlank() } ?: Build.MODEL

    private fun iconPng(pkg: String): ByteArray? = runCatching {
        val d = packageManager.getApplicationIcon(pkg)
        val b = Bitmap.createBitmap(96, 96, Bitmap.Config.ARGB_8888)
        d.setBounds(0, 0, 96, 96)
        d.draw(Canvas(b))
        ByteArrayOutputStream().also { b.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
    }.getOrNull()
}
