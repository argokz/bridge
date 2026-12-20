package dev.mostik

import android.content.Context
import android.database.Cursor
import android.database.MatrixCursor
import android.os.CancellationSignal
import android.os.Handler
import android.os.HandlerThread
import android.os.ParcelFileDescriptor
import android.os.ProxyFileDescriptorCallback
import android.os.storage.StorageManager
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.provider.DocumentsContract.Root
import android.provider.DocumentsProvider
import android.system.ErrnoException
import android.system.OsConstants
import android.webkit.MimeTypeMap
import java.io.File
import java.io.FileNotFoundException
import uniffi.mostik_core.Entry as FsEntry

/**
 * Папки ПК в «Файлах» Android и в окне «Открыть файл» любого приложения.
 * Документ: «<id устройства>:<путь>». Файлы читаются по сети с перемоткой, без копирования целиком;
 * запись идёт во временную копию и уходит на ПК при закрытии.
 */
class MostikDocuments : DocumentsProvider() {
    companion object {
        const val AUTHORITY = "dev.mostik.documents"
        private val ROOTS = arrayOf(Root.COLUMN_ROOT_ID, Root.COLUMN_TITLE, Root.COLUMN_SUMMARY,
            Root.COLUMN_DOCUMENT_ID, Root.COLUMN_ICON, Root.COLUMN_FLAGS)
        private val DOCS = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_DISPLAY_NAME, Document.COLUMN_MIME_TYPE,
            Document.COLUMN_SIZE, Document.COLUMN_LAST_MODIFIED, Document.COLUMN_FLAGS)

        /** Список устройств изменился: «Файлы» перечитают корни. */
        fun notifyRoots(c: Context) = runCatching {
            c.contentResolver.notifyChange(DocumentsContract.buildRootsUri(AUTHORITY), null)
        }
    }

    private val ctx get() = context!!

    override fun onCreate() = true

    private fun node() = Core.node ?: run {
        runCatching { LinkService.start(ctx) }
        throw FileNotFoundException("Мостик запускается, повторите через секунду")
    }

    private fun split(docId: String): Pair<String, String> {
        val fp = docId.substringBefore(':')
        val path = docId.substringAfter(':', "/").ifEmpty { "/" }
        return fp to path
    }
    private fun join(path: String, name: String) = if (path == "/") "/$name" else "$path/$name"
    private fun parentOf(path: String) = path.substringBeforeLast('/').ifEmpty { "/" }
    private fun writable(fp: String) = Core.device(fp)?.remoteFiles == DeviceFiles.WRITE

    private fun <T> remote(block: () -> T): T = try { block() } catch (e: Exception) {
        throw FileNotFoundException(e.message ?: "Нет связи с устройством")
    }

    private fun mime(name: String, dir: Boolean) = if (dir) Document.MIME_TYPE_DIR else
        MimeTypeMap.getSingleton().getMimeTypeFromExtension(name.substringAfterLast('.', "").lowercase())
            ?: "application/octet-stream"

    private fun row(c: MatrixCursor, fp: String, path: String, e: FsEntry, title: String = e.name) {
        val write = writable(fp) && path != "/"
        var flags = 0
        if (write) flags = flags or Document.FLAG_SUPPORTS_DELETE or Document.FLAG_SUPPORTS_RENAME
        if (e.dir && writable(fp)) flags = flags or Document.FLAG_DIR_SUPPORTS_CREATE
        if (!e.dir && write) flags = flags or Document.FLAG_SUPPORTS_WRITE
        c.newRow().apply {
            add(Document.COLUMN_DOCUMENT_ID, "$fp:$path")
            add(Document.COLUMN_DISPLAY_NAME, title)
            add(Document.COLUMN_MIME_TYPE, mime(e.name, e.dir))
            add(Document.COLUMN_SIZE, if (e.dir) null else e.size.toLong())
            add(Document.COLUMN_LAST_MODIFIED, e.mtime.toLong().takeIf { it > 0 })
            add(Document.COLUMN_FLAGS, flags)
        }
    }

    override fun queryRoots(projection: Array<out String>?): Cursor {
        val c = MatrixCursor(projection ?: ROOTS)
        if (Core.node == null) runCatching { LinkService.start(ctx) }
        Core.state.value.devices.filter { it.paired && it.connected && it.remoteFiles > 0u }.forEach { d ->
            c.newRow().apply {
                add(Root.COLUMN_ROOT_ID, d.id)
                add(Root.COLUMN_TITLE, d.name)
                add(Root.COLUMN_SUMMARY, "Мостик · " + if (d.remoteFiles == DeviceFiles.WRITE) "просмотр и изменение" else "только просмотр")
                add(Root.COLUMN_DOCUMENT_ID, "${d.id}:/")
                add(Root.COLUMN_ICON, R.drawable.ic)
                add(Root.COLUMN_FLAGS, Root.FLAG_SUPPORTS_IS_CHILD or
                    (if (d.remoteFiles == DeviceFiles.WRITE) Root.FLAG_SUPPORTS_CREATE else 0))
            }
        }
        c.setNotificationUri(ctx.contentResolver, DocumentsContract.buildRootsUri(AUTHORITY))
        return c
    }

    override fun queryDocument(documentId: String, projection: Array<out String>?): Cursor {
        val c = MatrixCursor(projection ?: DOCS)
        val (fp, path) = split(documentId)
        val e = remote { node().fsStat(fp, path) }
        row(c, fp, path, e, if (path == "/") Core.device(fp)?.name ?: "ПК" else path.substringAfterLast('/'))
        return c
    }

    override fun queryChildDocuments(parentDocumentId: String, projection: Array<out String>?, sortOrder: String?): Cursor {
        val c = MatrixCursor(projection ?: DOCS)
        val (fp, path) = split(parentDocumentId)
        remote { node().fsList(fp, path) }.forEach { row(c, fp, join(path, it.name), it) }
        c.setNotificationUri(ctx.contentResolver, DocumentsContract.buildChildDocumentsUri(AUTHORITY, parentDocumentId))
        return c
    }

    override fun isChildDocument(parentDocumentId: String, documentId: String): Boolean {
        val (pf, pp) = split(parentDocumentId)
        val (f, p) = split(documentId)
        return pf == f && (pp == "/" || p.startsWith("$pp/"))
    }

    override fun getDocumentType(documentId: String): String {
        val (fp, path) = split(documentId)
        if (path == "/") return Document.MIME_TYPE_DIR
        return mime(path.substringAfterLast('/'), remote { node().fsStat(fp, path) }.dir)
    }

    override fun openDocument(documentId: String, mode: String, signal: CancellationSignal?): ParcelFileDescriptor {
        val (fp, path) = split(documentId)
        val n = node()
        if (mode == "r") {
            val handle = remote { n.fsOpen(fp, path) }
            val thread = HandlerThread("mostik-file").apply { start() }
            val sm = ctx.getSystemService(StorageManager::class.java)
            return sm.openProxyFileDescriptor(ParcelFileDescriptor.MODE_READ_ONLY, object : ProxyFileDescriptorCallback() {
                override fun onGetSize() = n.fsSize(handle).toLong()
                override fun onRead(offset: Long, size: Int, data: ByteArray): Int {
                    val got = try { n.fsReadAt(handle, offset.toULong(), size.toUInt()) }
                        catch (e: Exception) { throw ErrnoException("read", OsConstants.EIO) }
                    got.copyInto(data)
                    return got.size
                }
                override fun onRelease() {
                    n.fsClose(handle)
                    thread.quitSafely()
                }
            }, Handler(thread.looper))
        }
        if (!writable(fp)) throw FileNotFoundException("Устройство разрешило только просмотр")
        // Запись: временная копия, на ПК — при закрытии. Для «rw» без усечения сначала скачиваем.
        val tmp = File.createTempFile("mostik-", ".part", ctx.cacheDir)
        if ('r' in mode && 't' !in mode) remote {
            val h = n.fsOpen(fp, path)
            try {
                tmp.outputStream().use { out ->
                    var at = 0uL
                    while (true) {
                        val b = n.fsReadAt(h, at, (1 shl 20).toUInt())
                        if (b.isEmpty()) break
                        out.write(b); at += b.size.toULong()
                    }
                }
            } finally { n.fsClose(h) }
        }
        val thread = HandlerThread("mostik-save").apply { start() }
        return ParcelFileDescriptor.open(tmp, ParcelFileDescriptor.parseMode(mode), Handler(thread.looper)) { error ->
            try {
                if (error == null) {
                    val fd = ParcelFileDescriptor.open(tmp, ParcelFileDescriptor.MODE_READ_ONLY).detachFd()
                    runCatching { n.fsUpload(fp, path, fd, false) }
                        .onFailure { Core.error.value = "Не удалось сохранить на ПК: ${it.message}" }
                    ctx.contentResolver.notifyChange(DocumentsContract.buildChildDocumentsUri(AUTHORITY, "$fp:${parentOf(path)}"), null)
                }
            } finally {
                tmp.delete()
                thread.quitSafely()
            }
        }
    }

    override fun createDocument(parentDocumentId: String, mimeType: String, displayName: String): String {
        val (fp, parent) = split(parentDocumentId)
        val n = node()
        val clean = displayName.replace('/', '_').trim().ifEmpty { "Без имени" }
        val base = clean.substringBeforeLast('.', clean)
        val ext = clean.substringAfterLast('.', "").let { if (it.isEmpty() || it == clean) "" else ".$it" }
        val existing = remote { n.fsList(fp, parent) }.map { it.name }.toSet()
        var name = clean
        var k = 1
        while (name in existing) name = "$base ($k)$ext".also { k++ }
        val path = join(parent, name)
        remote {
            if (mimeType == Document.MIME_TYPE_DIR) n.fsMkdir(fp, path)
            else {
                val empty = File.createTempFile("mostik-", ".new", ctx.cacheDir)
                try { n.fsUpload(fp, path, ParcelFileDescriptor.open(empty, ParcelFileDescriptor.MODE_READ_ONLY).detachFd(), true) }
                finally { empty.delete() }
            }
        }
        ctx.contentResolver.notifyChange(DocumentsContract.buildChildDocumentsUri(AUTHORITY, parentDocumentId), null)
        return "$fp:$path"
    }

    override fun deleteDocument(documentId: String) {
        val (fp, path) = split(documentId)
        val n = node()
        fun erase(p: String) {
            if (n.fsStat(fp, p).dir) n.fsList(fp, p).forEach { erase(join(p, it.name)) }
            n.fsRemove(fp, p)
        }
        remote { erase(path) }
        ctx.contentResolver.notifyChange(DocumentsContract.buildChildDocumentsUri(AUTHORITY, "$fp:${parentOf(path)}"), null)
    }

    override fun renameDocument(documentId: String, displayName: String): String {
        val (fp, path) = split(documentId)
        val to = join(parentOf(path), displayName.replace('/', '_'))
        remote { node().fsRename(fp, path, to) }
        ctx.contentResolver.notifyChange(DocumentsContract.buildChildDocumentsUri(AUTHORITY, "$fp:${parentOf(path)}"), null)
        return "$fp:$to"
    }
}
