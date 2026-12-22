package dev.mostik

import android.app.Application
import android.content.*
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract as Docs
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.system.Os
import android.system.OsConstants
import android.webkit.MimeTypeMap
import android.widget.Toast
import androidx.core.content.FileProvider
import java.io.File
import kotlinx.coroutines.*
import kotlinx.coroutines.flow.MutableStateFlow
import org.json.JSONArray
import org.json.JSONObject
import uniffi.mostik_core.*

class App : Application() {
    override fun onCreate() {
        super.onCreate()
        Core.restore(this)
    }
}

data class Transfer(val device: String, val name: String, val done: Long, val total: Long, val incoming: Boolean)
data class Receipt(val name: String, val device: String, val where: String, val uri: String, val time: Long)
fun Context.prefs() = getSharedPreferences("mostik", Context.MODE_PRIVATE)
fun Context.toast(text: String) = Toast.makeText(this, text, Toast.LENGTH_LONG).show()
fun Device.label() = "$name · ${id.take(6)}"
/** Разрешения для устройства: буфер, «Продолжить с …» музыка в «Сейчас играет» и показ экрана (каждый раз с вопросом) включены по умолчанию, остальное — по желанию. */
fun Context.allowed(id: String, feature: String) = prefs().getBoolean("$feature:$id", feature == "clip" || feature == "handoff" || feature == "media" || feature == "screen")
fun mime(name: String) = MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase()) ?: "application/octet-stream"

object Core {
    @Volatile var node: Node? = null
    val state = MutableStateFlow(StateInfo(emptyList(), null, null, null, false, ""))
    val shelf = MutableStateFlow("")
    val transfers = MutableStateFlow<Map<ULong, Transfer>>(emptyMap())
    val history = MutableStateFlow<List<Receipt>>(emptyList())
    val error = MutableStateFlow("")
    val apps = MutableStateFlow<Set<String>>(emptySet())
    val online get() = state.value.devices.filter { it.connected }
    fun device(id: String) = state.value.devices.find { it.id == id }
    fun restore(c: Context) {
        apps.value = c.prefs().getStringSet("apps", emptySet()).orEmpty().toSet()
        runCatching {
            val list = JSONArray(c.prefs().getString("history", "[]"))
            history.value = List(list.length()) {
                val r = list.getJSONObject(it)
                Receipt(r.getString("name"), r.getString("device"), r.getString("where"), r.getString("uri"), r.getLong("time"))
            }
        }
    }
    @Synchronized fun rememberFile(c: Context, receipt: Receipt?) {
        val items = if (receipt == null) emptyList() else (listOf(receipt) + history.value).take(40)
        history.value = items
        val arr = JSONArray()
        items.forEach { arr.put(JSONObject().put("name", it.name).put("device", it.device)
            .put("where", it.where).put("uri", it.uri).put("time", it.time)) }
        c.prefs().edit().putString("history", arr.toString()).apply()
    }

    // Keep access to outgoing documents only while referenced by a shelf card or a live transfer.
    fun refreshShelf(c: Context, n: Node) {
        val raw = n.shelfJson()
        shelf.value = raw
        if (transfers.value.isNotEmpty()) return
        val items = JSONObject(raw).getJSONArray("items")
        val keep = (0 until items.length()).map { items.getJSONObject(it).optString("path") }.toSet()
        val cr = c.contentResolver
        val folders = c.prefs().all.filterKeys { it.startsWith("tree:") }.values
        cr.persistedUriPermissions.filter { !it.isWritePermission && it.uri.toString() !in keep && it.uri.toString() !in folders }
            .forEach { runCatching { cr.releasePersistableUriPermission(it.uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) } }
    }

    // Потоки облачных провайдеров и виртуальные документы не поддерживают pread.
    fun sendUri(c: Context, id: String, uri: Uri): Boolean = runCatching {
        val n = node ?: return false
        if (uri.scheme != "content" || device(id)?.paired != true) return false
        val cr = c.contentResolver
        // Only document providers offering a persistent grant support reopening after restart.
        runCatching { cr.takePersistableUriPermission(uri, Intent.FLAG_GRANT_READ_URI_PERMISSION) }
        val name = runCatching { cr.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) it.getString(0) else null
        } }.getOrNull() ?: "file"
        val pfd = runCatching { cr.openFileDescriptor(uri, "r") }.getOrNull()
        pfd?.use {
            val stat = Os.fstat(it.fileDescriptor)
            if (OsConstants.S_ISREG(stat.st_mode) && stat.st_size > 0L) {
                return n.sendFileFd(id, it.detachFd(), name, uri.toString()) != 0uL
            }
            return android.os.ParcelFileDescriptor.AutoCloseInputStream(it).use { stream -> stage(c, n, id, name, uri, stream) }
        }
        cr.openInputStream(uri)?.use { stage(c, n, id, name, uri, it) } ?: false
    }.onFailure { android.util.Log.w("Mostik", "Не удалось открыть документ", it) }.getOrDefault(false)

    private fun stage(c: Context, n: Node, id: String, name: String, uri: Uri, stream: java.io.InputStream): Boolean {
        val f = File.createTempFile("out-", ".tmp", c.cacheDir)
        try {
            f.outputStream().use { stream.copyTo(it) }
            return android.os.ParcelFileDescriptor.open(f, android.os.ParcelFileDescriptor.MODE_READ_ONLY).use {
                n.sendFileFd(id, it.detachFd(), name, uri.toString()) != 0uL
            }
        } finally { f.delete() }
    }

    suspend fun send(c: Context, id: String, uris: List<Uri>, text: String?) = withContext(Dispatchers.IO) {
        val total = uris.size + if (text.isNullOrBlank()) 0 else 1
        var ok = uris.count { sendUri(c, id, it) }
        if (!text.isNullOrBlank()) {
            val value = text.trim()
            val sent = if (Regex("https?://\\S+").matches(value)) node?.sendUrl(id, value) else node?.sendClip(id, text)
            if (sent == true) ok++
        }
        withContext(Dispatchers.Main) {
            c.toast(when {
                total == 0 -> "Нет доступного текста или файла"
                ok == 0 -> "Не удалось отправить. Проверьте связь и доступ к файлу"
                ok < total -> "Принято к отправке $ok из $total. Остальные объекты недоступны"
                else -> if (device(id)?.connected != true) "В очереди → ${device(id)?.name.orEmpty()} · $ok" else "Отправляю → ${device(id)?.name.orEmpty()} · $ok"
            })
        }
        ok == total && total > 0
    }
}

object Storage {
    fun choose(c: Context, id: String, uri: Uri?) {
        val prefs = c.prefs()
        val old = prefs.getString("tree:$id", null)
        prefs.edit().putString("tree:$id", uri?.toString()).apply()
        if (old != null && prefs.all.none { it.key.startsWith("tree:") && it.value == old }) {
            runCatching { c.contentResolver.releasePersistableUriPermission(Uri.parse(old),
                Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_GRANT_WRITE_URI_PERMISSION) }
        }
    }

    fun title(c: Context, id: String = ""): String {
        val tree = c.prefs().getString("tree:$id", null)
        return if (tree != null) runCatching { Docs.getTreeDocumentId(Uri.parse(tree)).substringAfter(':') }.getOrDefault("Выбранная папка")
        else if (id.isNotEmpty()) title(c) else if (Build.VERSION.SDK_INT >= 29) "Загрузки/Мостик" else "Файлы приложения"
    }

    private fun directory(c: Context, tree: Uri, name: String): Uri {
        val cr = c.contentResolver
        val root = Docs.getTreeDocumentId(tree)
        val children = Docs.buildChildDocumentsUriUsingTree(tree, root)
        val col = Docs.Document.COLUMN_DISPLAY_NAME
        cr.query(children, arrayOf(col, Docs.Document.COLUMN_DOCUMENT_ID, Docs.Document.COLUMN_MIME_TYPE), null, null, null)?.use {
            while (it.moveToNext()) if (it.getString(0) == name && it.getString(2) == Docs.Document.MIME_TYPE_DIR)
                return Docs.buildDocumentUriUsingTree(tree, it.getString(1))
        }
        return requireNotNull(Docs.createDocument(cr, Docs.buildDocumentUriUsingTree(tree, root), Docs.Document.MIME_TYPE_DIR, name))
    }

    @Synchronized fun save(c: Context, id: String, sender: String, f: File): Receipt {
        val cr = c.contentResolver
        val folder = requireNotNull(f.parentFile).name
        val tree = c.prefs().getString("tree:$id", null) ?: c.prefs().getString("tree:", null)
        val media = tree == null && Build.VERSION.SDK_INT >= 29
        val saved = runCatching {
            val dest = when {
                tree != null -> Docs.createDocument(cr, directory(c, Uri.parse(tree), folder), mime(f.name), f.name)
                Build.VERSION.SDK_INT >= 29 -> cr.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, ContentValues().apply {
                    put(MediaStore.MediaColumns.DISPLAY_NAME, f.name)
                    put(MediaStore.MediaColumns.MIME_TYPE, mime(f.name))
                    put(MediaStore.MediaColumns.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/Мостик/$folder/")
                    put(MediaStore.MediaColumns.IS_PENDING, 1)
                })
                else -> null
            } ?: error("Папка недоступна")
            try {
                requireNotNull(cr.openOutputStream(dest, "w")).use { out -> f.inputStream().use { it.copyTo(out) } }
                if (media && Build.VERSION.SDK_INT >= 29) check(cr.update(dest, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null) > 0)
            } catch (e: Exception) {
                runCatching { if (tree != null) Docs.deleteDocument(cr, dest) else cr.delete(dest, null, null) }
                throw e
            }
            val actual = runCatching { cr.query(dest, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            } }.getOrNull() ?: f.name
            f.delete()
            Receipt(actual, sender, "${title(c, id)}/$folder", dest.toString(), System.currentTimeMillis())
        }
        return saved.getOrElse {
            val uri = FileProvider.getUriForFile(c, "dev.mostik.files", f)
            if (tree != null || media) Core.error.value = "Не удалось записать в выбранную папку. Файл сохранён в приложении, откройте «Файлы»."
            Receipt(f.name, sender, "Файлы приложения/$folder", uri.toString(), System.currentTimeMillis())
        }
    }
}
