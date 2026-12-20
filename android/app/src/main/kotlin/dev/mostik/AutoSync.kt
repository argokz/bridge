package dev.mostik

import android.Manifest
import android.content.ContentUris
import android.content.Context
import android.content.pm.PackageManager
import android.database.ContentObserver
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.MediaStore
import android.util.Log
import java.util.concurrent.ConcurrentHashMap
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch

/**
 * Умные папки: новые фото/видео с камеры и скриншоты сами уходят на выбранные устройства,
 * когда те на связи (только локальная сеть), при желании — только на зарядке.
 * Получатель кладёт их в альбом («Камера», «Скриншоты») — на ПК это «Изображения/Мостик/<устройство>/<альбом>».
 *
 * Состояние в настройках:
 *  sync:<источник>:<id>     — с какого момента (сек) отправлять; нет ключа — правило выключено;
 *  sync_charge:<id>         — только на зарядке;
 *  synced:<источник>:<id>   — какие снимки уже доставлены (id MediaStore).
 */
object AutoSync {
    private const val TAG = "MostikSync"
    private const val BATCH = 24

    data class Source(val key: String, val album: String, val title: String, val dirs: List<String>)

    val SOURCES = listOf(
        Source("camera", "Камера", "Фото и видео с камеры", listOf("DCIM/Camera/")),
        Source("screenshots", "Скриншоты", "Скриншоты", listOf("Pictures/Screenshots/", "DCIM/Screenshots/", "Pictures/Screenshot/")),
    )

    /** Сколько отправлено в этом запуске (для экрана). */
    val sent = MutableStateFlow(0)
    @Volatile var charging = false
    private val inflight = ConcurrentHashMap<ULong, String>()
    private val pending: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private var job: Job? = null

    fun permissions(): Array<String> =
        if (Build.VERSION.SDK_INT >= 33) arrayOf(Manifest.permission.READ_MEDIA_IMAGES, Manifest.permission.READ_MEDIA_VIDEO)
        else arrayOf(Manifest.permission.READ_EXTERNAL_STORAGE)

    fun permitted(c: Context) = permissions().all { c.checkSelfPermission(it) == PackageManager.PERMISSION_GRANTED }

    fun enabled(c: Context, src: String, id: String) = c.prefs().contains("sync:$src:$id")
    fun onlyCharging(c: Context, id: String) = c.prefs().getBoolean("sync_charge:$id", false)

    fun set(c: Context, src: String, id: String, on: Boolean) {
        val e = c.prefs().edit()
        // Включение отсчитывается от «сейчас»: старые снимки не заливаются лавиной.
        if (on) e.putLong("sync:$src:$id", System.currentTimeMillis() / 1000) else e.remove("sync:$src:$id").remove("synced:$src:$id")
        e.apply()
    }

    fun setCharging(c: Context, id: String, on: Boolean) = c.prefs().edit().putBoolean("sync_charge:$id", on).apply()

    /** Забыть всё про устройство (вызывать при «Забыть устройство»). */
    fun forget(c: Context, id: String) {
        val e = c.prefs().edit().remove("sync_charge:$id")
        SOURCES.forEach { e.remove("sync:${it.key}:$id").remove("synced:${it.key}:$id") }
        e.apply()
    }

    /** Наблюдатель MediaStore: новый снимок → проход через полторы секунды (недописанные отсекает IS_PENDING). */
    fun observer(c: Context, scope: CoroutineScope) = object : ContentObserver(Handler(Looper.getMainLooper())) {
        override fun onChange(selfChange: Boolean) = kick(c, scope, 1500)
    }

    fun kick(c: Context, scope: CoroutineScope, delayMs: Long = 1500) {
        job?.cancel()
        job = scope.launch(Dispatchers.IO) {
            delay(delayMs)
            runCatching { pass(c.applicationContext) }.onFailure { Log.w(TAG, "проход", it) }
        }
    }

    @Synchronized fun reset() {
        job?.cancel()
        inflight.clear()
        pending.clear()
    }

    private data class Media(val id: Long, val name: String, val video: Boolean)

    @Synchronized private fun pass(c: Context) {
        val node = Core.node ?: return
        if (!permitted(c)) return
        var budget = BATCH - inflight.size
        for (d in Core.state.value.devices.filter { it.paired && it.connected }) {
            if (onlyCharging(c, d.id) && !charging) continue
            for (s in SOURCES) {
                val since = c.prefs().getLong("sync:${s.key}:${d.id}", -1)
                if (since < 0) continue
                val done = c.prefs().getStringSet("synced:${s.key}:${d.id}", emptySet())!!
                if (budget <= 0) return
                query(c, s, since, done, budget) { m ->
                    val tag = "${s.key}:${d.id}:${m.id}"
                    if (!pending.add(tag)) return@query false
                    val uri = ContentUris.withAppendedId(
                        if (m.video) MediaStore.Video.Media.EXTERNAL_CONTENT_URI else MediaStore.Images.Media.EXTERNAL_CONTENT_URI, m.id)
                    val fd = runCatching { c.contentResolver.openFileDescriptor(uri, "r")?.detachFd() }.getOrNull()
                    val transfer = if (fd == null) 0uL else node.sendFileFdAlbum(d.id, fd, m.name, uri.toString(), s.album)
                    if (transfer == 0uL) {
                        pending.remove(tag)
                        return@query false
                    }
                    inflight[transfer] = tag
                    budget--
                    true
                }
            }
        }
    }

    private fun query(c: Context, s: Source, since: Long, done: Set<String>, limit: Int, enqueue: (Media) -> Boolean) {
        val path = if (Build.VERSION.SDK_INT >= 29) MediaStore.MediaColumns.RELATIVE_PATH else MediaStore.MediaColumns.DATA
        val like = s.dirs.joinToString(" OR ") { "$path LIKE ?" }
        val args = s.dirs.map { if (Build.VERSION.SDK_INT >= 29) "$it%" else "%/$it%" }
        val pendingCol = if (Build.VERSION.SDK_INT >= 29) " AND ${MediaStore.MediaColumns.IS_PENDING}=0" else ""
        val sel = "${MediaStore.Files.FileColumns.MEDIA_TYPE} IN (?,?) AND ${MediaStore.MediaColumns.DATE_ADDED} >= ?$pendingCol AND ($like)"
        val selArgs = arrayOf(
            MediaStore.Files.FileColumns.MEDIA_TYPE_IMAGE.toString(),
            MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO.toString(),
            since.toString(),
        ) + args
        c.contentResolver.query(
            MediaStore.Files.getContentUri("external"),
            arrayOf(MediaStore.MediaColumns._ID, MediaStore.MediaColumns.DISPLAY_NAME, MediaStore.Files.FileColumns.MEDIA_TYPE),
            sel, selArgs, "${MediaStore.MediaColumns.DATE_ADDED} ASC, ${MediaStore.MediaColumns._ID} ASC",
        )?.use { cur ->
            fillBatch(limit, done, { if (cur.moveToNext()) cur.getLong(0) else null }) { id ->
                enqueue(Media(id, cur.getString(1) ?: "media", cur.getInt(2) == MediaStore.Files.FileColumns.MEDIA_TYPE_VIDEO))
            }
        }
    }

    /** Итог передачи. true — это была передача умной папки (обычное уведомление не нужно). */
    @Synchronized fun onDone(c: Context, scope: CoroutineScope, transfer: ULong, ok: Boolean): Boolean {
        val tag = inflight.remove(transfer) ?: return false
        pending.remove(tag)
        if (ok) {
            val (src, id, media) = tag.split(":", limit = 3)
            val key = "synced:$src:$id"
            synchronized(this) {
                val set = c.prefs().getStringSet(key, emptySet())!!.toMutableSet()
                set += media
                c.prefs().edit().putStringSet(key, set).apply()
            }
            sent.value++
        }
        if (inflight.isEmpty()) kick(c, scope, if (ok) 500 else 30_000) // следующая пачка
        return true
    }
}
