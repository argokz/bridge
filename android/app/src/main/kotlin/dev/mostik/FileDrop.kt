package dev.mostik

import android.app.Activity
import android.content.ClipData
import android.net.Uri
import android.view.DragEvent
import android.view.View
import android.widget.TextView
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts.CreateDocument
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.toArgb
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.*

@Composable internal fun FileDrops() {
    val state by Core.state.collectAsStateWithLifecycle()
    val scope = rememberCoroutineScope()
    val activity = LocalContext.current as? Activity ?: return
    val colors = MaterialTheme.colorScheme
    val devices = state.devices.filter { it.paired }
    if (devices.isEmpty()) return
    Panel {
        Heading("Из другого приложения")
        Muted("Откройте два окна рядом и перетащите файлы на нужное устройство. Можно также использовать «Поделиться → Мостик».")
        devices.forEach { d -> key(d.id) {
            AndroidView(factory = { TextView(it).apply { gravity=android.view.Gravity.CENTER; textSize=16f } },
                modifier=Modifier.fillMaxWidth().height(60.dp), update={ v ->
                    v.text = "↓  " + d.name + " · " + d.id.take(6) + if (d.connected) "" else " · в очередь"
                    v.setTextColor(colors.onPrimaryContainer.toArgb())
                    v.setBackgroundColor(colors.primaryContainer.toArgb())
                    v.setOnDragListener { view,e ->
                        when(e.action) {
                            DragEvent.ACTION_DRAG_STARTED -> return@setOnDragListener e.localState == null
                            DragEvent.ACTION_DRAG_ENTERED -> view.alpha=.55f
                            DragEvent.ACTION_DRAG_EXITED, DragEvent.ACTION_DRAG_ENDED -> view.alpha=1f
                            DragEvent.ACTION_DROP -> {
                                view.alpha=1f
                                val data=e.clipData ?: return@setOnDragListener false
                                val files=(0 until data.itemCount).mapNotNull { data.getItemAt(it).uri }
                                    .filter { it.scheme=="content" }.distinct()
                                if (files.isEmpty()) { activity.toast("Программа не передала доступные файлы"); return@setOnDragListener false }
                                val grant=activity.requestDragAndDropPermissions(e)
                                scope.launch(start=CoroutineStart.UNDISPATCHED) {
                                    try { Core.send(activity,d.id,files,null) } finally { grant?.release() }
                                }
                            }
                        }
                        true
                    }
                })
        } }
    }
}

@Composable internal fun ExportFile(r:Receipt) {
    val c=LocalContext.current
    val view=LocalView.current
    val scope=rememberCoroutineScope()
    val src=Uri.parse(r.uri)
    val save=rememberLauncherForActivityResult(CreateDocument(mime(r.name))) { target ->
        if (target!=null && target!=src) scope.launch {
            val ok=withContext(Dispatchers.IO) {
                runCatching {
                    requireNotNull(c.contentResolver.openInputStream(src)).use { input ->
                        requireNotNull(c.contentResolver.openOutputStream(target,"wt")).use { input.copyTo(it) }
                    }
                }.isSuccess
            }
            c.toast(if (ok) "Копия сохранена" else "Не удалось сохранить копию. Проверьте доступ к папке.")
        }
    }
    TextButton({ save.launch(r.name) }) { Text("Сохранить как…") }
    Text("Удерживайте здесь, чтобы перетащить в другое окно",
        color=MaterialTheme.colorScheme.primary,
        modifier=Modifier.fillMaxWidth().pointerInput(r.uri) {
            detectTapGestures(onLongPress = {
                val shadow=TextView(c).apply {
                    text=r.name.take(32); setBackgroundColor(0xff006c62.toInt()); setTextColor(-1)
                    setPadding(24,16,24,16); measure(0,0); layout(0,0,measuredWidth,measuredHeight)
                }
                val ok=runCatching { view.startDragAndDrop(ClipData.newUri(c.contentResolver,r.name,src),
                    View.DragShadowBuilder(shadow),r.uri,View.DRAG_FLAG_GLOBAL or View.DRAG_FLAG_GLOBAL_URI_READ) }.getOrDefault(false)
                if (!ok) c.toast("Используйте «Переслать» или «Сохранить как»")
            })
        }.padding(vertical=10.dp))
}
