package dev.mostik

import android.Manifest
import android.content.*
import android.content.pm.PackageManager
import android.net.Uri
import android.os.*
import android.provider.Settings
import android.text.format.Formatter
import androidx.activity.ComponentActivity
import androidx.activity.compose.*
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts.*
import androidx.compose.foundation.*
import androidx.compose.foundation.gestures.detectDragGesturesAfterLongPress
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInWindow
import androidx.compose.ui.platform.LocalView
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.shape.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.*
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.*
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.*
import kotlinx.coroutines.launch
import uniffi.mostik_core.Device
import uniffi.mostik_core.StateInfo

class MainActivity : ComponentActivity() {
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        LinkService.start(this)
        enableEdgeToEdge()
        setContent { MostikTheme { Home() } }
        openTab(intent)
    }
    override fun onNewIntent(intent: Intent) { super.onNewIntent(intent); openTab(intent) }
    private fun openTab(i: Intent?) { i?.getIntExtra("tab", -1)?.takeIf { it >= 0 }?.let { requestedTab.value = it } }
    override fun onResume() { super.onResume(); Core.node?.refresh() }
}

/** Tab asked for by a notification («Файлы» = 2). */
internal val requestedTab = kotlinx.coroutines.flow.MutableStateFlow<Int?>(null)

@Composable fun MostikTheme(content: @Composable () -> Unit) {
    val colors = if (isSystemInDarkTheme()) darkColorScheme(
        secondaryContainer = Color(0xFF174D47), onSecondaryContainer = Color(0xFFACF4E7),
        primary = Color(0xFF74DFCD), onPrimary = Color(0xFF00382F), primaryContainer = Color(0xFF174D47),
        onPrimaryContainer = Color(0xFFACF4E7), background = Color(0xFF10191D), surface = Color(0xFF182328),
        surfaceVariant = Color(0xFF27363B), onSurfaceVariant = Color(0xFFB6C7CC)
    ) else lightColorScheme(
        secondaryContainer = Color(0xFFCEEFE8), onSecondaryContainer = Color(0xFF004E46),
        primary = Color(0xFF006C62), onPrimary = Color.White, primaryContainer = Color(0xFFCEEFE8),
        onPrimaryContainer = Color(0xFF004E46), background = Color(0xFFF2F5F6), surface = Color.White,
        surfaceVariant = Color(0xFFE5ECEF), onSurfaceVariant = Color(0xFF51636B), onSurface = Color(0xFF152C35)
    )
    MaterialTheme(colorScheme = colors) { Surface(Modifier.fillMaxSize(), color = colors.background, content = content) }
}

@Composable fun Panel(content: @Composable ColumnScope.() -> Unit) {
    Surface(Modifier.fillMaxWidth(), shape = RoundedCornerShape(22.dp)) {
        Column(Modifier.padding(18.dp), verticalArrangement = Arrangement.spacedBy(10.dp), content = content)
    }
}
@Composable fun Muted(value: String) = Text(value, color = MaterialTheme.colorScheme.onSurfaceVariant, fontSize = 14.sp, lineHeight = 20.sp)
@Composable fun Heading(value: String) = Text(value, fontSize = 19.sp, fontWeight = FontWeight.SemiBold)
@Composable fun DeviceTitle(d: Device) {
    Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(12.dp)) {
        Surface(shape = RoundedCornerShape(15.dp), color = MaterialTheme.colorScheme.primaryContainer) {
            Box(Modifier.size(48.dp), contentAlignment = Alignment.Center) {
                Text(d.name.take(1).uppercase(), fontWeight = FontWeight.Bold, fontSize = 22.sp)
            }
        }
        Column(Modifier.weight(1f)) {
            Text((if (d.favorite) "★ " else "") + d.name, fontSize = 18.sp, fontWeight = FontWeight.SemiBold, maxLines = 2, overflow = TextOverflow.Ellipsis)
            Muted(listOf(d.model, d.id.take(6)).filter { it.isNotBlank() }.joinToString(" · "))
        }
        if (d.connected) Box(Modifier.size(10.dp).background(Color(0xFF1CB095), CircleShape))
    }
}

@Composable fun PairDialog(s: StateInfo) {
    val token = s.requestId ?: return
    var waiting by remember(token) { mutableStateOf(false) }
    AlertDialog(onDismissRequest = { Core.node?.pairRespond(token, false) },
        title = { Text("Подключить «${s.pairingName}»?") },
        text = { Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
            Text(s.pairingCode.orEmpty().chunked(3).joinToString(" "), fontSize = 36.sp, letterSpacing = 3.sp, fontWeight = FontWeight.Bold)
            Text(if (waiting) "Ждём подтверждения на втором устройстве…" else "Сравните код на обоих экранах. Подтвердите только при полном совпадении.")
        } },
        confirmButton = { Button(enabled = !waiting, onClick = { waiting = Core.node?.pairRespond(token, true) == true }) { Text("Совпадает") } },
        dismissButton = { TextButton(onClick = { Core.node?.pairRespond(token, false) }) { Text("Отмена") } })
}

@Composable private fun Home() {
    val c = LocalContext.current
    val s by Core.state.collectAsStateWithLifecycle()
    val transfers by Core.transfers.collectAsStateWithLifecycle()
    val error by Core.error.collectAsStateWithLifecycle()
    var tab by rememberSaveable { mutableIntStateOf(0) }
    val requested by requestedTab.collectAsStateWithLifecycle()
    LaunchedEffect(requested) { requested?.let { tab = it; requestedTab.value = null } }
    var target by rememberSaveable { mutableStateOf("") }
    var forget by remember { mutableStateOf<Device?>(null) }
    val scope = rememberCoroutineScope()
    val picker = rememberLauncherForActivityResult(OpenMultipleDocuments()) { list ->
        val id = target
        if (list.isNotEmpty()) scope.launch { Core.send(c, id, list.distinct(), null) }
    }
    val permission = rememberLauncherForActivityResult(RequestPermission()) {}
    LaunchedEffect(Unit) {
        if (Build.VERSION.SDK_INT >= 33 && c.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED &&
            !c.prefs().getBoolean("requested", false)) {
            c.prefs().edit().putBoolean("requested", true).apply()
            permission.launch(Manifest.permission.POST_NOTIFICATIONS)
        }
    }
    val paired = s.devices.filter { it.paired }
    val count = paired.count { it.connected }
    Column(Modifier.fillMaxSize().safeDrawingPadding(), horizontalAlignment = Alignment.CenterHorizontally) {
        Column(Modifier.widthIn(max = 760.dp).fillMaxWidth().weight(1f).padding(horizontal = 18.dp)) {
            Row(Modifier.fillMaxWidth().padding(vertical = 14.dp), verticalAlignment = Alignment.CenterVertically) {
                Text("Мостик", fontSize = 30.sp, fontWeight = FontWeight.Bold, modifier = Modifier.weight(1f))
                if (s.searching) CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                TextButton(onClick = { if (Core.node == null) LinkService.start(c) else Core.node?.refresh() }) { Text("Обновить") }
            }
            key(tab) {
                Column(Modifier.fillMaxWidth().verticalScroll(rememberScrollState()), verticalArrangement = Arrangement.spacedBy(14.dp)) {
                    if (error.isNotEmpty()) Surface(shape = RoundedCornerShape(16.dp), color = MaterialTheme.colorScheme.errorContainer) {
                        Row(Modifier.padding(12.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text(error, Modifier.weight(1f)); TextButton(onClick = { Core.error.value = "" }) { Text("Закрыть") }
                        }
                    }
                    if (transfers.isNotEmpty()) Panel {
                        Heading("Передачи · ${transfers.size}")
                        transfers.values.forEach { t ->
                            Text("${if (t.incoming) "↓" else "↑"} ${t.name}", maxLines = 2, overflow = TextOverflow.Ellipsis)
                            LinearProgressIndicator(progress = { if (t.total > 0) t.done.toFloat() / t.total else 0f }, modifier = Modifier.fillMaxWidth())
                            Muted("${t.device} · ${Formatter.formatShortFileSize(c,t.done)} из ${Formatter.formatShortFileSize(c,t.total)}")
                        }
                    }
                    when (tab) {
                        0 -> {
                            Surface(Modifier.fillMaxWidth(), color = Color(0xFF103C40), shape = RoundedCornerShape(24.dp)) {
                                Column(Modifier.padding(22.dp), verticalArrangement = Arrangement.spacedBy(8.dp)) {
                                    Text("ЛОКАЛЬНАЯ СЕТЬ", color = Color(0xFF8FE6D4), fontSize = 12.sp, letterSpacing = 1.6.sp, fontWeight = FontWeight.Bold)
                                    Text(if (count == 0) "Нет подключений" else "На связи · $count из ${paired.size}", fontSize = 25.sp, fontWeight = FontWeight.SemiBold, color = Color.White)
                                    Text(if (count == 0) "Откройте Мостик на обоих устройствах в одной сети Wi-Fi и нажмите «Обновить»." else "Файлы передаются напрямую по защищённому соединению.", color = Color(0xFFD2E8E7), fontSize = 14.sp, lineHeight = 20.sp)
                                }
                            }
                            paired.forEach { d -> key(d.id) {
                                var more by rememberSaveable { mutableStateOf(false) }
                                // Переключатели ниже и карточка «Включить» меняют одно и то же: обновляем друг друга.
                                var toggled by remember { mutableStateOf(0) }
                                var enabled by remember { mutableStateOf(0) }
                                Panel {
                                    DeviceTitle(d)
                                    Muted(if (!d.connected) "Не в сети · подключится автоматически" else
                                        "${d.addr} · ${d.rttMs} мс" + if (d.battery >= 0) " · ${d.battery}%${if (d.charging) " ⚡" else ""}" else "")
                                    if (d.connected) {
                                        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                            Button({ target = d.id; picker.launch(arrayOf("*/*")) }, Modifier.weight(1f)) { Text("Файлы") }
                                            FilledTonalButton({
                                                val image = c.clipImage()
                                                val text = if (image == null) c.clipText() ?: return@FilledTonalButton else ""
                                                scope.launch {
                                                    val ok = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
                                                        if (image != null) Core.node?.sendClipImage(d.id, image.first, image.second) == true
                                                        else Core.node?.sendClip(d.id, text) == true
                                                    }
                                                    c.toast(if (ok) "Буфер → ${d.name}" else "Не удалось отправить текст")
                                                }
                                            }, Modifier.weight(1f)) { Text("Буфер →") }
                                        }
                                    }
                                    // Экран компьютера: ПК с Linux (GNOME) или Mac, пока на связи.
                                    if (d.connected && (d.model == "Linux" || d.model == "macOS")) Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                                        OutlinedButton({ DeskActivity.start(c, d.id, 0) }, Modifier.weight(1f)) { Text("Второй экран") }
                                        OutlinedButton({ DeskActivity.start(c, d.id, 1) }, Modifier.weight(1f)) { Text(if (d.model == "macOS") "Управлять Mac" else "Управлять ПК") }
                                    }
                                    if (d.connected && d.scan) OutlinedButton({ c.startActivity(ScanActivity.intent(c, d.id)) }, Modifier.fillMaxWidth()) {
                                        Text("Отсканировать документ на «${d.name}»")
                                    }
                                    if (d.model == "Linux" || d.model == "macOS") EdgeControl(d)
                                    if (d.model == "Linux" || d.model == "macOS") NoticeSetup(d, toggled) { enabled++ }
                                    AutoClipRow(d)
                                    PcFolders(d)
                                    FilesRow(d)
                                    Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween) {
                                        TextButton({ more = !more }) { Text(if (more) "Свернуть" else "Папка и доступ") }
                                        TextButton({ scope.launch(kotlinx.coroutines.Dispatchers.IO) {
                                            if (Core.node?.setFavorite(d.id, !d.favorite) != true) Core.error.value = "Не удалось изменить избранное"
                                        } }) { Text(if (d.favorite) "★ В избранном" else "☆ В избранное") }
                                    }
                                    if (more) {
                                        Folder(d.id)
                                        Toggle("Принимать текст в буфер", "clip:${d.id}", true)
                                        Toggle("Предлагать продолжить с «${d.name}»", "handoff:${d.id}", true) {
                                            if (!c.prefs().getBoolean("handoff:${d.id}", true)) c.getSystemService(android.app.NotificationManager::class.java).cancel(8)
                                        }
                                        key(enabled) { Toggle("Передавать уведомления", "notices:${d.id}", false) { NotifService.snapshot(); toggled++ } }
                                        Toggle("Музыка в «Сейчас играет» на «${d.name}»", "media:${d.id}", true) { MediaShare.changed(d.id) }
                                        key(enabled) { Toggle("Звонки на «${d.name}»: кто звонит, отклонить, ответить", "calls:${d.id}", false) { NotifService.callsChanged(d.id); NotifService.snapshot(); toggled++ } }
                                        Toggle("«Не беспокоить» вместе с «${d.name}»", "dnd:${d.id}", false) { DndShare.publish(c) }
                                        Toggle("Показывать экран на «${d.name}» (каждый раз с вопросом)", "screen:${d.id}", true) {
                                            if (!c.allowed(d.id, "screen")) ScreenShare.revoked(c, d.id)
                                        }
                                        Toggle("Разблокировка с компьютера: пока экран открыт на «${d.name}», код можно набрать там", "unlock:${d.id}", false) {
                                            ScreenService.current?.lockChanged()
                                        }
                                        Toggle("Разрешить звуковой поиск", "ring:${d.id}", false)
                                        SmartFolders(d)
                                        if (d.connected) TextButton({ Core.node?.requestClip(d.id) }) { Text("Запросить буфер") }
                                        TextButton({ forget = d }) { Text("Забыть устройство", color = MaterialTheme.colorScheme.error) }
                                    }
                                }
                            } }
                            val found = s.devices.filterNot { it.paired }
                            if (found.isNotEmpty()) Heading("Рядом")
                            found.forEach { d -> Panel {
                                DeviceTitle(d)
                                Button({ if (Core.node?.pairRequest(d.id) != true) c.toast("Обновите список и повторите") }) { Text("Подключить") }
                            } }
                        }
                        1 -> ShelfPage(paired) { target = it; picker.launch(arrayOf("*/*")) }
                        2 -> Inbox()
                        else -> SettingsPage()
                    }
                    Spacer(Modifier.height(12.dp))
                }
            }
        }
        Surface(shadowElevation = 3.dp) {
            Row(Modifier.fillMaxWidth().padding(8.dp), horizontalArrangement = Arrangement.SpaceEvenly) {
                listOf("Устройства","Полка","Файлы","Настройки").forEachIndexed { i, title ->
                    Surface(onClick = { tab = i }, shape = RoundedCornerShape(14.dp),
                        color = if (tab == i) MaterialTheme.colorScheme.primaryContainer else Color.Transparent) {
                        Text(title, Modifier.padding(horizontal = 6.dp, vertical = 14.dp), fontSize = 14.sp, fontWeight = FontWeight.SemiBold)
                    }
                }
            }
        }
    }
    PairDialog(s)
    forget?.let { d -> AlertDialog(onDismissRequest = { forget = null }, title = { Text("Забыть «${d.name}»?") },
        text = { Text("Очередь отправки будет отменена. Полученные файлы останутся на месте.") },
        confirmButton = { TextButton({
            if (Core.node?.unpair(d.id) == true) {
                Storage.choose(c, d.id, null)
                c.prefs().edit().apply {
                    listOf("notices","calls","noticeSetup","phoneSetup","clip","ring","handoff","edge","unlock").forEach { remove("$it:${d.id}") }
                AutoSync.forget(c, d.id)
                }.apply()
            }
            forget = null
        }) { Text("Забыть") } }, dismissButton = { TextButton({ forget = null }) { Text("Отмена") } }) }
}

@Composable private fun Folder(id: String = "") {
    val c = LocalContext.current
    var title by remember(id) { mutableStateOf(Storage.title(c, id)) }
    var custom by remember(id) { mutableStateOf(c.prefs().contains("tree:$id")) }
    val picker = rememberLauncherForActivityResult(OpenDocumentTree()) { uri ->
        if (uri != null) runCatching {
            c.contentResolver.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION)
            Storage.choose(c, id, uri)
            custom = true; title = Storage.title(c, id)
        }.onFailure { c.toast("Нет доступа к папке. Выберите другую.") }
    }
    Text(if (id.isEmpty()) "Куда сохранять файлы" else "Папка для этого устройства", fontWeight = FontWeight.SemiBold)
    Muted("$title / " + if (id.isEmpty()) "имя устройства · ID" else Core.device(id)?.folder.orEmpty().substringAfterLast('/'))
    Row {
        TextButton({ picker.launch(null) }) { Text("Выбрать папку") }
        if (custom) TextButton({
            Storage.choose(c, id, null)
            title = Storage.title(c, id); custom = false
        }) { Text("Сбросить") }
    }
}
@Composable internal fun Toggle(title: String, key: String, default: Boolean, onChange: () -> Unit = {}) {
    val c = LocalContext.current
    var checked by remember(key) { mutableStateOf(c.prefs().getBoolean(key, default)) }
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text(title, Modifier.weight(1f))
        Switch(checked, { checked = it; c.prefs().edit().putBoolean(key,it).apply(); onChange() })
    }
}
@Composable private fun Inbox() {
    val c = LocalContext.current
    val list by Core.history.collectAsStateWithLifecycle()
    val edge by edgePeer.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    val root = LocalView.current.rootView
    val direction = when (edge?.side) { 'R' -> "влево ←"; 'L' -> "вправо →"; 'T' -> "вниз ↓"; else -> "вверх ↑" }
    if (edge != null) Muted("Нажмите и удерживайте имя файла, затем перетащите его к краю экрана " + direction + " для отправки на " + Core.device(edge!!.id)?.name.orEmpty())
    Panel { Folder() }
    FileDrops()
    Heading("Последние файлы")
    if (list.isEmpty()) Muted("Здесь появятся полученные файлы. У каждого отправителя своя подпапка.")
    list.forEach { r -> key(r.uri) { Panel {
        var origin by remember(r.uri) { mutableStateOf(androidx.compose.ui.geometry.Offset.Zero) }
        var dragging by remember(r.uri, edge) { mutableStateOf(false) }
        var ready by remember(r.uri, edge) { mutableStateOf(false) }
        val peer = edge
        val drag = if (peer == null) Modifier else Modifier.onGloballyPositioned { origin = it.positionInWindow() }
            .pointerInput(peer,r.uri) {
                val margin = 56.dp.toPx()
                detectDragGesturesAfterLongPress(
                    onDragStart = { dragging = true; ready = false },
                    onDragCancel = { dragging = false; ready = false },
                    onDragEnd = {
                        if (ready && edgePeer.value == peer) scope.launch { Core.send(c,peer.id,listOf(Uri.parse(r.uri)),null) }
                        dragging = false; ready = false
                    }
                ) { change, _ ->
                    val pos = origin + change.position
                    ready = when(peer.side) {
                        'R' -> pos.x < margin
                        'L' -> pos.x > root.width - margin
                        'T' -> pos.y > root.height - margin
                        else -> pos.y < margin
                    }
                    change.consume()
                }
            }
        Text(if (ready) "Отпустите для отправки" else if (dragging) "К краю " + direction else r.name,
            modifier = drag.fillMaxWidth().background(if (dragging) MaterialTheme.colorScheme.primaryContainer else Color.Transparent).padding(vertical=8.dp),
            fontWeight = FontWeight.SemiBold)
        Muted("От ${r.device} · ${android.text.format.DateFormat.format("dd.MM HH:mm", r.time)}")
        Muted(r.where)
        val uri = Uri.parse(r.uri)
        Row {
            TextButton({ runCatching { c.startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(uri, mime(r.name)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)) }
                .onFailure { c.toast("Нет подходящей программы или файл перемещён") } }) { Text("Открыть") }
            TextButton({ runCatching {
                val send = Intent(Intent.ACTION_SEND).setType(mime(r.name)).putExtra(Intent.EXTRA_STREAM,uri)
                    .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                c.startActivity(Intent.createChooser(send, "Переслать"))
            }.onFailure { c.toast("Файл недоступен") } }) { Text("Переслать") }
        }
        ExportFile(r)
    } } }
    if (list.isNotEmpty()) TextButton({ Core.rememberFile(c, null) }) { Text("Очистить историю без удаления файлов") }
}
/** Дан ли доступ к уведомлениям (способ, который есть и на Android 8.0). */
private fun Context.noticeAccess() = packageName in androidx.core.app.NotificationManagerCompat.getEnabledListenerPackages(this)

@Composable private fun SettingsPage() {
    val c = LocalContext.current
    var granted by remember { mutableStateOf(false) }
    var battery by remember { mutableStateOf(false) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
        granted = c.noticeAccess()
        battery = c.getSystemService(PowerManager::class.java).isIgnoringBatteryOptimizations(c.packageName)
    }
    Panel { Folder() }
    Panel { HistoryControl() }
    Panel {
        Heading("Приватность")
        Muted("Разрешите пересылку в карточке нужного устройства. Скрытые уведомления не пересылаются. Буфер отправляется по вашему действию.")
        TextButton({ c.startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)) }) {
            Text(if (granted) "Доступ к уведомлениям включён" else "Разрешить доступ к уведомлениям")
        }
        val apps by Core.apps.collectAsStateWithLifecycle()
        TextButton({ c.startActivity(Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).putExtra(Settings.EXTRA_APP_PACKAGE, c.packageName)) }) {
            Text("Уведомления самого Мостика")
        }
        if (apps.isNotEmpty()) {
            var expanded by remember { mutableStateOf(false) }
            TextButton({ expanded = !expanded }) { Text("Исключить приложения · ${apps.size}") }
            if (expanded) apps.sorted().forEach { pkg ->
                val name = remember(pkg) { runCatching { c.packageManager.getApplicationLabel(c.packageManager.getApplicationInfo(pkg,0)).toString() }.getOrDefault(pkg) }
                Toggle(name, "block:$pkg", false) { NotifService.snapshot() }
            }
        }
    }
    Panel {
        Heading("Фоновая работа")
        Muted(if (battery) "Ограничения батареи сняты." else "Если связь пропадает при выключенном экране, разрешите работу в фоне.")
        if (!battery) TextButton({ runCatching { c.startActivity(Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, Uri.parse("package:${c.packageName}"))) }
            .onFailure { c.startActivity(Intent(Settings.ACTION_BATTERY_SAVER_SETTINGS)) } }) { Text("Настроить батарею") }
        Muted("Huawei · Батарея → Запуск приложений → Мостик. Включите ручное управление и разрешите работу в фоне.")
    }
    Muted("Мостик ${c.packageManager.getPackageInfo(c.packageName, 0).versionName} · QUIC / TLS 1.3")
}

/** Звонки, пропущенные и сообщения на компьютере одной кнопкой: без неё переключатели легко не заметить. */
@Composable private fun NoticeSetup(d: Device, toggled: Int, onEnabled: () -> Unit) {
    val c = LocalContext.current
    fun phoneAllowed() = c.checkSelfPermission(android.Manifest.permission.READ_PHONE_STATE) == PackageManager.PERMISSION_GRANTED
    var granted by remember { mutableStateOf(c.noticeAccess()) }
    var phoneOk by remember { mutableStateOf(phoneAllowed()) }
    var phoneHidden by remember(d.id) { mutableStateOf(c.prefs().getBoolean("phoneSetup:${d.id}", false)) }
    var on by remember(d.id, toggled) { mutableStateOf(c.allowed(d.id, "notices") && c.allowed(d.id, "calls")) }
    var hidden by remember(d.id) { mutableStateOf(c.prefs().getBoolean("noticeSetup:${d.id}", false)) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
        granted = c.noticeAccess()
        phoneOk = phoneAllowed()
        on = c.allowed(d.id, "notices") && c.allowed(d.id, "calls")
    }
    fun openAccess() { runCatching { c.startActivity(Intent(Settings.ACTION_NOTIFICATION_LISTENER_SETTINGS)) } }
    // Без разрешения «Телефон» звонки узнаются только по уведомлению звонилки: отказ не мешает остальному.
    val phone = rememberLauncherForActivityResult(RequestPermission()) { ok ->
        phoneOk = ok
        if (!c.noticeAccess()) openAccess()
        // Android больше не показывает вопрос: остаётся страница приложения в настройках.
        else if (!ok && (c as? android.app.Activity)?.shouldShowRequestPermissionRationale(android.Manifest.permission.READ_PHONE_STATE) == false) runCatching {
            c.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, Uri.parse("package:${c.packageName}")))
        }
    }
    val wanted = c.allowed(d.id, "notices") || c.allowed(d.id, "calls")
    if (wanted && !granted) {
        Muted("Звонки и сообщения не уходят на «${d.name}»: у Мостика нет доступа к уведомлениям.")
        OutlinedButton({ openAccess() }, Modifier.fillMaxWidth()) { Text("Разрешить доступ") }
    } else if (!on && !hidden) {
        Muted("Звонки, пропущенные вызовы и сообщения из мессенджеров могут появляться на «${d.name}». Лишние программы исключаются в «Настройках».")
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            Button({
                c.prefs().edit().putBoolean("notices:${d.id}", true).putBoolean("calls:${d.id}", true).apply()
                on = true
                onEnabled()
                NotifService.callsChanged(d.id)
                NotifService.snapshot()
                phone.launch(android.Manifest.permission.READ_PHONE_STATE)
            }, Modifier.weight(1f)) { Text("Включить") }
            TextButton({ c.prefs().edit().putBoolean("noticeSetup:${d.id}", true).apply(); hidden = true }) { Text("Не нужно") }
        }
    } else if (granted && !phoneOk && !phoneHidden && c.allowed(d.id, "calls")) {
        Muted("С разрешением «Телефон» «${d.name}» узнает о звонке, даже если уведомление звонилки не распознано.")
        Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
            OutlinedButton({ phone.launch(android.Manifest.permission.READ_PHONE_STATE) }, Modifier.weight(1f)) { Text("Разрешить") }
            TextButton({ c.prefs().edit().putBoolean("phoneSetup:${d.id}", true).apply(); phoneHidden = true }) { Text("Не нужно") }
        }
    }
}

/** Автобуфер для устройства: флаг хранит ядро (переживает перезапуск, общий для всех платформ). */
@Composable private fun AutoClipRow(d: uniffi.mostik_core.Device) {
    val c = LocalContext.current
    val scope = rememberCoroutineScope()
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text("Автобуфер")
            Muted(if (AutoClip.permitted(c)) "Скопированное здесь сразу появится на «${d.name}». Пароли и коды не уходят."
                  else "Нужно разовое разрешение через adb (см. README): READ_LOGS и окно поверх других.")
        }
        Switch(d.autoclip, { v -> scope.launch(kotlinx.coroutines.Dispatchers.IO) {
            if (Core.node?.setAutoclip(d.id, v) != true) Core.error.value = "Не удалось изменить автобуфер"
        } })
    }
}

/** Умные папки для устройства: какие снимки сами уходят на него. */
@Composable private fun SmartFolders(d: Device) {
    val c = LocalContext.current
    val scope = rememberCoroutineScope()
    var granted by remember { mutableStateOf(AutoSync.permitted(c)) }
    val ask = rememberLauncherForActivityResult(androidx.activity.result.contract.ActivityResultContracts.RequestMultiplePermissions()) {
        granted = AutoSync.permitted(c)
        if (granted) AutoSync.kick(c, scope)
    }
    val sent by AutoSync.sent.collectAsStateWithLifecycle()
    Heading("Умные папки")
    Muted("Новые снимки сразу после съёмки уйдут на «${d.name}», когда оно в этой сети. На ПК — уведомление с превью и вкладка «Фото» (папка «Изображения/Мостик»). Включение действует с этого момента.")
    if (!granted) OutlinedButton({ ask.launch(AutoSync.permissions()) }) { Text("Разрешить доступ к фото") }
    AutoSync.SOURCES.forEach { s ->
        var on by remember(d.id, s.key) { mutableStateOf(AutoSync.enabled(c, s.key, d.id)) }
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text(s.title + " → " + s.album, Modifier.weight(1f))
            Switch(on, { v ->
                on = v
                AutoSync.set(c, s.key, d.id, v)
                if (v && !AutoSync.permitted(c)) ask.launch(AutoSync.permissions()) else if (v) AutoSync.kick(c, scope)
            })
        }
    }
    var charge by remember(d.id) { mutableStateOf(AutoSync.onlyCharging(c, d.id)) }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Text("Только на зарядке", Modifier.weight(1f))
        Switch(charge, { v -> charge = v; AutoSync.setCharging(c, d.id, v); AutoSync.kick(c, scope) })
    }
    if (sent > 0) Muted("Отправлено снимков: $sent")
}
