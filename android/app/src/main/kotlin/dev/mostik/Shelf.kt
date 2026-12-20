package dev.mostik

import android.content.*
import android.net.Uri
import android.os.Build
import android.util.Size
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.layout.ContentScale
import android.text.format.DateFormat
import androidx.compose.foundation.*
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.*
import org.json.JSONObject
import uniffi.mostik_core.Device

suspend fun postNote(id: String, text: String) =
    withContext(Dispatchers.IO) { Core.node?.postNote(id,text) == true }

private fun edit(op: String, id: String = "") {
    CoroutineScope(Dispatchers.IO).launch {
        if (Core.node?.editShelf(op,id) != true) Core.error.value = "Не удалось изменить полку"
    }
}

@Composable fun HistoryControl() {
    val raw by Core.shelf.collectAsStateWithLifecycle()
    val enabled = remember(raw) { raw.isNotBlank() && JSONObject(raw).getBoolean("history") }
    var confirm by remember { mutableStateOf(false) }
    Row(verticalAlignment = Alignment.CenterVertically) {
        Text("История буфера", Modifier.weight(1f), fontWeight = FontWeight.SemiBold)
        Switch(enabled, { if (it) edit("history-on") else confirm = true })
    }
    Muted("Только текст, переданный через Мостик на этом устройстве. До 40 записей за сутки. Закреплённые остаются. Фильтр кодов и паролей может ошибаться.")
    if (confirm) Confirm("Отключить историю и удалить все записи буфера, включая закреплённые?", { confirm = false }) { edit("history-off") }
}
@Composable private fun Confirm(title: String, close: () -> Unit, action: () -> Unit) {
    AlertDialog(onDismissRequest = close, title = { Text(title) },
        text = { Text("Изменения касаются только этого устройства. Сохранённые файлы останутся на месте.") },
        confirmButton = { TextButton({ action(); close() }) { Text("Подтвердить") } },
        dismissButton = { TextButton(close) { Text("Отмена") } })
}

@Composable fun ShelfPage(devices: List<Device>, pick: (String) -> Unit) {
    val c = LocalContext.current
    val scope = rememberCoroutineScope()
    val raw by Core.shelf.collectAsStateWithLifecycle()
    var mode by rememberSaveable { mutableIntStateOf(0) }
    val history = mode == 1
    val timeline = mode == 2
    var search by remember { mutableStateOf("") }
    var draft by remember { mutableStateOf("") }
    var recipient by rememberSaveable { mutableStateOf(devices.firstOrNull { it.connected }?.id ?: devices.firstOrNull()?.id.orEmpty()) }
    val target = devices.find { it.id == recipient }
    var busy by remember { mutableStateOf(false) }
    var clearing by remember { mutableStateOf(false) }
    val items = remember(raw,mode) {
        val a = if (raw.isEmpty()) null else JSONObject(raw).getJSONArray("items")
        List(a?.length() ?: 0) { a!!.getJSONObject(it) }
            .filter { timeline || it.getString("kind") in if (history) listOf("clip", "image") else listOf("text", "link", "file") }
            .sortedByDescending { !timeline && it.getBoolean("pinned") }
    }
    var feed by rememberSaveable { mutableIntStateOf(0) }
    Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(10.dp)) {
        listOf("Общая полка", "История буфера", "Лента").forEachIndexed { index, label ->
            FilterChip(mode == index, { mode = index; search = ""; clearing = false }, { Text(label) })
        }
    }
    if (timeline) {
        Muted("Всё, что прошло между устройствами за сутки: файлы, фото, ссылки, буфер и открытое на других устройствах.")
        Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
            FEEDS.forEachIndexed { n, (label, _) -> FilterChip(feed == n, { feed = n }, { Text(label) }) }
        }
    }
    else if (history) Panel { HistoryControl() }
    else Panel {
        Heading("Добавить на полку")
        if (devices.isEmpty()) Muted("Сначала подключите устройство на вкладке «Устройства».")
        else {
            Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                devices.forEach { d ->
                    FilterChip(target == d, { recipient = d.id }, { Text((if (d.favorite) "★ " else "") + d.label()) })
                }
            }
            OutlinedTextField(draft, { draft = it }, Modifier.fillMaxWidth(), label = { Text("Заметка или ссылка") }, maxLines = 5)
            val valid = draft.toByteArray().size <= 32768
            Muted(when {
                !valid -> "Текст длиннее 32 КБ"
                target == null -> "Выберите получателя"
                !target.connected -> "Доставим заметку при подключении в течение суток"
                !target.shelf -> "Для заметок обновите Мостик на втором устройстве до 0.4"
                else -> "Только для ${target.name} · буфер не изменится"
            })
            Row(Modifier.horizontalScroll(rememberScrollState()), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                Button(enabled = !busy && valid && draft.isNotBlank() && target != null && (!target.connected || target.shelf), onClick = {
                    val id = recipient
                    val value = draft
                    busy = true
                    scope.launch {
                        if (postNote(id,value)) {
                            if (value == draft) draft = ""
                            search = ""
                        } else c.toast("Полка заполнена или устройство недоступно")
                        busy = false
                    }
                }) { Text("Добавить") }
                OutlinedButton({ pick(recipient) }, enabled = target?.connected == true) { Text("Файлы") }
                TextButton({ c.clipText()?.let { draft = it } }) { Text("Вставить") }
            }
        }
    }
    if (!history && !timeline) Muted("Заметки и переданные файлы · до 40 записей за сутки. Закрепите важное. Удаление с полки не затрагивает сами файлы.")
    if (items.isNotEmpty()) {
        OutlinedTextField(search,{search=it},Modifier.fillMaxWidth(),singleLine=true,label={ Text("Поиск по тексту, файлу или устройству") },
            trailingIcon = { if (search.isNotEmpty()) TextButton({search=""}) { Text("Сброс") } })
    }
    val shown = items.filter { i -> !timeline || FEEDS[feed].second(i) }.filter { i ->
        i.getString("text").contains(search,true) || devices.find { it.id == i.getString("peer") }?.label()?.contains(search,true) == true
    }
    if (shown.isEmpty()) Muted(if (items.isEmpty()) "Здесь пока пусто" else "Совпадений нет")
    shown.forEach { i -> key(i.getString("id")) {
        val peer = devices.find { it.id == i.getString("peer") }
        ShelfCard(i, peer)
    } }
    if (!timeline && items.isNotEmpty()) TextButton({ clearing = true }) { Text(if (history) "Очистить историю буфера" else "Очистить незакреплённые") }
    if (clearing) Confirm(if (history) "Удалить всю историю буфера, включая закреплённые?" else "Очистить полку? Закреплённые и очередь останутся.",
        { clearing = false }) { edit(if (history) "clear-history" else "clear") }
}

private fun isPhoto(i: JSONObject) = i.getString("kind") == "image" ||
    i.getString("kind") == "file" && mime(i.getString("text")).startsWith("image/")

/** Фильтры «Ленты». */
private val FEEDS: List<Pair<String, (JSONObject) -> Boolean>> = listOf(
    "Все" to { _ -> true },
    "Файлы" to { i -> i.getString("kind") == "file" && !isPhoto(i) },
    "Фото" to { i -> isPhoto(i) },
    "Ссылки" to { i -> i.getString("kind") in listOf("link", "page") },
    "Заметки и буфер" to { i -> i.getString("kind") in listOf("clip", "text") },
    "Открытое" to { i -> i.getString("kind") in listOf("open", "page") },
)

/** Запись «Открыто на ПК»: путь «вид:позиция:токен». */
private data class Opened(val kind: Int, val position: Long, val token: String)
private fun opened(path: String): Opened? = path.split(':', limit = 3).takeIf { it.size == 3 }?.let {
    Opened(it[0].toIntOrNull() ?: return null, it[1].toLongOrNull() ?: 0, it[2])
}

@Composable private fun ShelfCard(i: JSONObject, peer: Device?) {
    val c = LocalContext.current
    val id = i.getString("id")
    val text = i.getString("text")
    val kind = i.getString("kind")
    val image = kind == "image"
    val file = kind == "file" || image
    val page = kind == "page"
    val open = if (kind == "open") opened(i.getString("path")) else null
    val uri = remember(id) { if (image) c.clipImageUri(i.getString("path")) else Uri.parse(if (file || page) i.getString("path") else text) }
    val pending = i.getBoolean("pending")
    val pin = i.getBoolean("pinned")
    var more by remember { mutableStateOf(false) }
    var remove by remember { mutableStateOf(false) }
    Panel {
        val type = when (kind) { "file" -> "Файл"; "link" -> "Ссылка"; "clip" -> "Буфер"; "image" -> "Картинка"
            "page" -> "Страница"; "open" -> "Открыто"; else -> "Заметка" }
        val direction = if (page || kind == "open") "на" else if (i.getBoolean("incoming")) "От" else "Для"
        val date = DateFormat.format("dd.MM HH:mm", i.getLong("time")*1000)
        Muted("${if (pin) "★ " else ""}$type · $date · $direction ${peer?.label().orEmpty()}")
        if (image) {
            val thumb by produceState<android.graphics.Bitmap?>(null, id) {
                value = withContext(Dispatchers.IO) { runCatching { thumbnail(i.getString("path")) }.getOrNull() }
            }
            thumb?.let { Image(it.asImageBitmap(), "Картинка", Modifier.fillMaxWidth().heightIn(max=150.dp), contentScale=ContentScale.Fit) }
        } else if (file && mime(text).startsWith("image/") && Build.VERSION.SDK_INT >= 29) {
            val thumb by produceState<android.graphics.Bitmap?>(null,uri) {
                value = withContext(Dispatchers.IO) {
                    runCatching { c.contentResolver.loadThumbnail(uri,Size(480,280),null) }.getOrNull()
                }
            }
            thumb?.let { Image(it.asImageBitmap(), "Миниатюра", Modifier.fillMaxWidth().heightIn(max=150.dp), contentScale=ContentScale.Fit) }
        }
        Text(text, maxLines = if (more) Int.MAX_VALUE else 4, overflow = TextOverflow.Ellipsis, fontWeight = FontWeight.Medium)
        if (text.length > 60 || text.lines().size > 4) TextButton({ more = !more }) { Text(if (more) "Свернуть" else "Весь текст") }
        if (page) Muted(uri.host.orEmpty().removePrefix("www."))
        open?.let { o -> Muted(if (o.kind == ContinueActivity.PDF) "стр. ${o.position + 1}" else clock(o.position)) }
        if (pending) Muted("Ожидает подтверждения доставки")
        Row(Modifier.horizontalScroll(rememberScrollState())) {
            if (image) TextButton({
                AutoClip.ownSetAt = android.os.SystemClock.uptimeMillis()
                c.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newUri(c.contentResolver, "Мостик", uri))
                c.toast("Картинка скопирована")
            }) { Text("Копировать") }
            open?.let { o -> TextButton({
                if (peer?.connected != true) c.toast("${peer?.label() ?: "Устройство"} не на связи")
                else c.startActivity(ContinueActivity.intent(c, i.getString("peer"), o.kind, o.token, text, o.position, false))
            }) { Text("Продолжить") } }
            if (!file && open == null) TextButton({
                c.getSystemService(ClipboardManager::class.java).setPrimaryClip(ClipData.newPlainText("Мостик", if (page) uri.toString() else text))
                c.toast("Скопировано")
            }) { Text("Копировать") }
            if (file || kind == "link" || page) TextButton({
                runCatching {
                    val view = Intent(Intent.ACTION_VIEW)
                    if (file) view.setDataAndType(uri, if (image) mime(i.getString("path")) else mime(text)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION) else view.data = uri
                    c.startActivity(view)
                }.onFailure { c.toast("Нет доступа к файлу или подходящего приложения") }
            }) { Text("Открыть") }
            if (open == null) TextButton({
                runCatching {
                    val send = Intent(Intent.ACTION_SEND)
                    if (file) send.setType(if (image) mime(i.getString("path")) else mime(text)).putExtra(Intent.EXTRA_STREAM,uri).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    else send.setType("text/plain").putExtra(Intent.EXTRA_TEXT, if (page) uri.toString() else text)
                    c.startActivity(Intent.createChooser(send,"Переслать"))
                }.onFailure { c.toast("Не удалось открыть меню отправки") }
            }) { Text("Переслать") }
            if (!pending) TextButton({ edit("pin",id) }) { Text(if (pin) "Открепить" else "Закрепить") }
            TextButton({ remove = true }) { Text("Убрать",color=MaterialTheme.colorScheme.error) }
        }
    }
    if (remove) Confirm(if (pending) "Прекратить повторную отправку? Сообщение могло уже дойти." else "Убрать запись?",{remove=false}) { edit("remove",id) }
}

/** Уменьшенная копия картинки истории: декодируем с прореживанием, чтобы не тратить память. */
private fun thumbnail(path: String): android.graphics.Bitmap? {
    val o = android.graphics.BitmapFactory.Options().apply { inJustDecodeBounds = true }
    android.graphics.BitmapFactory.decodeFile(path, o)
    var sample = 1
    while (o.outWidth / (sample * 2) >= 480 && o.outHeight / (sample * 2) >= 280) sample *= 2
    return android.graphics.BitmapFactory.decodeFile(path, android.graphics.BitmapFactory.Options().apply { inSampleSize = sample })
}
