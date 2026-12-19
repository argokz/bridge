package dev.mostik

import android.content.Intent
import android.net.Uri
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.launch

/** Получатель всегда выбирается явно, в том числе при холодном запуске. */
class ShareActivity : ComponentActivity() {
    companion object { const val CLIP = "dev.mostik.CLIP" }
    @Suppress("DEPRECATION")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        if (intent.action !in setOf(CLIP, Intent.ACTION_SEND, Intent.ACTION_SEND_MULTIPLE)) { finish(); return }
        enableEdgeToEdge()
        LinkService.start(this)
        val files = linkedSetOf<Uri>()
        val texts = linkedSetOf<String>()
        if (intent.action != CLIP) runCatching {
            if (intent.action == Intent.ACTION_SEND_MULTIPLE)
                intent.getParcelableArrayListExtra<Uri>(Intent.EXTRA_STREAM)?.let { files.addAll(it) }
            else intent.getParcelableExtra<Uri>(Intent.EXTRA_STREAM)?.let { files.add(it) }
            intent.getCharSequenceExtra(Intent.EXTRA_TEXT)?.toString()?.let { texts.add(it) }
            intent.clipData?.let { data ->
                repeat(data.itemCount) { i ->
                    val item = data.getItemAt(i)
                    item.uri?.let { if (it.scheme in listOf("https","http")) texts.add(it.toString()) else files.add(it) }
                    item.text?.toString()?.let { texts.add(it) }
                }
            }
            if (texts.isEmpty() && files.isEmpty()) intent.getStringExtra(Intent.EXTRA_SUBJECT)?.let { texts.add(it) }
        }.onFailure { toast("Некорректное содержимое"); finish(); return }
        setContent { MostikTheme {
            val state by Core.state.collectAsStateWithLifecycle()
            val scope = rememberCoroutineScope()
            var busy by remember { mutableStateOf(false) }
            val requested = intent.getStringExtra(Intent.EXTRA_SHORTCUT_ID) ?: intent.getStringExtra("target")
            val direct = state.devices.find { it.paired && it.id == requested }
            var chooseOther by remember { mutableStateOf(false) }
            val devices = state.devices.filter { it.paired && (chooseOther || requested == null || it.id == requested) }
            Box(Modifier.fillMaxSize(), contentAlignment = Alignment.TopCenter) {
            Column(Modifier.widthIn(max = 680.dp).fillMaxWidth().safeDrawingPadding().padding(20.dp).verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(16.dp)) {
                Heading(if (requested == null || chooseOther) "Кому отправить?" else "Поделиться напрямую")
                if (requested != null && !chooseOther) {
                    if (direct == null) Muted("Проверяем выбранное устройство. Если оно удалено, выберите другое.")
                    TextButton({ chooseOther = true }) { Text("Другой получатель") }
                }
                Muted(when {
                    intent.action == CLIP -> "Текст из буфера обмена"
                    files.isEmpty() -> texts.joinToString("\n").take(140).ifEmpty { "Нет доступного содержимого" }
                    else -> "Файлов · ${files.size}" + if (texts.isNotEmpty()) " и текст" else ""
                })
                devices.forEach { d ->
                    Panel {
                        DeviceTitle(d)
                        val queue = !d.connected && files.isNotEmpty() && texts.all { it.isBlank() }
                        if (queue) Muted("Копия останется в Мостике до подключения получателя. Понадобится место на устройстве.")
                        else if (!d.connected) Muted(if (files.isEmpty()) "Нет связи · заметку можно оставить на полке" else "Нет связи · дождитесь подключения")
                        else if (files.isNotEmpty()) Muted("После передачи файлы появятся на полке обоих устройств")
                        Button(enabled = !busy && (d.connected || queue), modifier = Modifier.fillMaxWidth(), onClick = {
                            val text = if (intent.action == CLIP) {
                                clipText() ?: return@Button
                            } else texts.joinToString("\n")
                            busy = true
                            scope.launch {
                                val ok = if (intent.action == CLIP) {
                                    val sent = !text.isNullOrBlank() && Core.node?.sendClip(d.id, text) == true
                                    toast(if (sent) "Буфер → ${d.name}" else "Текст недоступен")
                                    sent
                                } else Core.send(this@ShareActivity, d.id, files.toList(), text)
                                busy = false
                                if (ok) {
                                    runCatching { getSystemService(android.content.pm.ShortcutManager::class.java).reportShortcutUsed(d.id) }
                                    finish()
                                }
                            }
                        }) { Text(if (queue) "В очередь" else if (requested == d.id) "Отправить → ${d.name}" else "Отправить") }
                        if (files.isEmpty() && (texts.isNotEmpty() || intent.action == CLIP) && (!d.connected || d.shelf)) {
                            OutlinedButton(enabled = !busy, modifier = Modifier.fillMaxWidth(), onClick = {
                                val note = if (intent.action == CLIP) clipText() ?: return@OutlinedButton else texts.joinToString("\n")
                                busy = true
                                scope.launch {
                                    if (postNote(d.id,note)) { toast("На полке · ${d.name}"); finish() }
                                    else toast("Не удалось добавить. Проверьте размер текста и свободное место на полке")
                                    busy = false
                                }
                            }) { Text("На полку · без замены буфера") }
                        }
                    }
                }
                if (busy) LinearProgressIndicator(Modifier.fillMaxWidth())
                if (devices.isEmpty() && (requested == null || chooseOther)) Muted("Подключите устройство в одной сети Wi-Fi. Выбранные файлы останутся на этом экране.")
                state.devices.filter { !it.paired }.forEach { d ->
                    Panel { DeviceTitle(d); OutlinedButton({ Core.node?.pairRequest(d.id) }) { Text("Подключить") } }
                }
                Row(Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.SpaceBetween, verticalAlignment = Alignment.CenterVertically) {
                    TextButton({ Core.node?.refresh() }) { Text("Обновить") }
                    TextButton({ finish() }) { Text("Закрыть") }
                }
            }
            }
            PairDialog(state)
        } }
    }
}
