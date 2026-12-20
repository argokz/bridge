package dev.mostik

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.Settings
import androidx.compose.foundation.layout.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.compose.LifecycleEventEffect
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import uniffi.mostik_core.Device

/** Память устройства как папка на ПК (Nautilus, Finder). Доступ даётся каждой паре отдельно. */
object DeviceFiles {
    const val OFF: UByte = 0u
    const val READ: UByte = 1u
    const val WRITE: UByte = 2u

    fun permitted(c: Context) = if (Build.VERSION.SDK_INT >= 30) Environment.isExternalStorageManager()
        else c.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) == PackageManager.PERMISSION_GRANTED

    /** Открыть соседям общую память, только если Android разрешил доступ ко всем файлам. */
    fun apply(c: Context) {
        Core.node?.setShareRoot(if (permitted(c)) Environment.getExternalStorageDirectory().absolutePath else "")
    }

    fun request(c: Context) {
        val app = Uri.parse("package:" + c.packageName)
        val intents = if (Build.VERSION.SDK_INT >= 30) listOf(
            Intent(Settings.ACTION_MANAGE_APP_ALL_FILES_ACCESS_PERMISSION, app),
            Intent(Settings.ACTION_MANAGE_ALL_FILES_ACCESS_PERMISSION),
        ) else listOf(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, app))
        intents.firstOrNull { runCatching { c.startActivity(it.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)) }.isSuccess }
            ?: c.toast("Откройте Настройки → Приложения → Мостик → Доступ ко всем файлам")
    }

    /** ПК изменил файл: медиатека (Галерея, «Файлы») должна узнать сразу. */
    fun changed(c: Context, path: String) {
        MediaScannerConnection.scanFile(c, arrayOf(path), null, null)
    }
}

/** Папки ПК, открытые этому устройству: кнопка в системные «Файлы». */
@Composable internal fun PcFolders(d: Device) {
    if (d.remoteFiles == DeviceFiles.OFF || !d.connected) return
    val c = LocalContext.current
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text("Папки «${d.name}»")
            Muted("Также в «Файлах» и в окне «Открыть файл» любого приложения · " +
                if (d.remoteFiles == DeviceFiles.WRITE) "просмотр и изменение" else "только просмотр")
        }
        TextButton({
            // Системные «Файлы» открывают корень источника по ссылке на корень с типом root.
            val root = android.provider.DocumentsContract.buildRootUri(MostikDocuments.AUTHORITY, d.id)
            val uri = android.provider.DocumentsContract.buildDocumentUri(MostikDocuments.AUTHORITY, "${d.id}:/")
            val view = Intent(Intent.ACTION_VIEW).setDataAndType(root, "vnd.android.document/root")
            runCatching { c.startActivity(view) }.onFailure {
                runCatching { c.startActivity(Intent(Intent.ACTION_OPEN_DOCUMENT).addCategory(Intent.CATEGORY_OPENABLE).setType("*/*")
                    .putExtra(android.provider.DocumentsContract.EXTRA_INITIAL_URI, uri)) }
            }
        }) { Text("Открыть") }
    }
}

@Composable internal fun FilesRow(d: Device) {
    val c = LocalContext.current
    val scope = rememberCoroutineScope()
    var granted by remember { mutableStateOf(DeviceFiles.permitted(c)) }
    LifecycleEventEffect(Lifecycle.Event.ON_RESUME) {
        granted = DeviceFiles.permitted(c)
        DeviceFiles.apply(c)
    }
    fun set(mode: UByte) = scope.launch(Dispatchers.IO) {
        if (Core.node?.setFileShare(d.id, mode) != true) Core.error.value = "Не удалось изменить доступ к файлам"
    }
    Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
        Column(Modifier.weight(1f)) {
            Text("Показывать файлы на «${d.name}»")
            Muted(when {
                d.files == DeviceFiles.OFF -> "Память этого устройства откроется папкой в файловом менеджере ПК."
                !granted -> "Нужно разрешение «Доступ ко всем файлам»."
                d.files == DeviceFiles.WRITE -> "ПК может открывать, копировать, изменять и удалять файлы."
                else -> "ПК может открывать и копировать файлы, но не изменять их."
            })
        }
        Switch(d.files != DeviceFiles.OFF, { on ->
            if (on && !granted) DeviceFiles.request(c)
            set(if (on) DeviceFiles.READ else DeviceFiles.OFF)
        })
    }
    if (d.files != DeviceFiles.OFF) {
        if (!granted) TextButton({ DeviceFiles.request(c) }) { Text("Разрешить доступ ко всем файлам") }
        Row(Modifier.fillMaxWidth(), verticalAlignment = Alignment.CenterVertically) {
            Text("Разрешить изменения", Modifier.weight(1f))
            Switch(d.files == DeviceFiles.WRITE, { set(if (it) DeviceFiles.WRITE else DeviceFiles.READ) })
        }
    }
}

