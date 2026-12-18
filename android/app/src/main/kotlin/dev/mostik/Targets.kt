package dev.mostik

import android.content.*
import android.net.Uri
import android.content.pm.ShortcutInfo
import android.content.pm.ShortcutManager
import android.graphics.drawable.Icon
import android.os.Build
import uniffi.mostik_core.StateInfo

object Targets {
    private var last: List<Pair<String,String>>? = null
    @Synchronized fun publish(c: Context, state: StateInfo) {
        if (Build.VERSION.SDK_INT < 29) return
        runCatching {
            val manager = c.getSystemService(ShortcutManager::class.java)
            val peers = state.devices.filter { it.paired }.sortedWith(
                compareByDescending<uniffi.mostik_core.Device> { it.favorite }.thenBy { it.name }.thenBy { it.id }
            ).take(manager.maxShortcutCountPerActivity)
            val keys = peers.map { it.id to (if (it.favorite) "★ " else "") + it.label() }
            if (last == keys) return
            val stale = manager.dynamicShortcuts.map { it.id } - peers.map { it.id }.toSet()
            if (stale.isNotEmpty()) {
                manager.removeDynamicShortcuts(stale)
                if (Build.VERSION.SDK_INT >= 30) manager.removeLongLivedShortcuts(stale)
            }
            val targets = keys.mapIndexed { rank, (id,label) ->
                ShortcutInfo.Builder(c, id).setShortLabel(label).setLongLabel("Буфер → $label")
                    .setCategories(setOf("dev.mostik.SEND"))
                    .setIcon(Icon.createWithResource(c, R.drawable.ic))
                    .setRank(rank).setLongLived(true)
                    .setIntent(Intent(c, ShareActivity::class.java).setAction(ShareActivity.CLIP).putExtra("target",id))
                    .build()
            }
            if (manager.setDynamicShortcuts(targets)) last = keys
        }.onFailure { android.util.Log.w("Mostik","Direct Share недоступен",it) }
    }
}

/** Картинка из буфера (PNG/JPEG/WebP/GIF до 12 МБ) или null. Уважает пометку «конфиденциально». */
fun Context.clipImage(): Pair<String, ByteArray>? = runCatching {
    val clip = getSystemService(ClipboardManager::class.java).primaryClip ?: return null
    if (clip.description?.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true) return null
    val uri = clip.takeIf { it.itemCount > 0 }?.getItemAt(0)?.uri ?: return null
    val type = contentResolver.getType(uri) ?: clip.description?.getMimeType(0) ?: return null
    if (type !in listOf("image/png", "image/jpeg", "image/webp", "image/gif")) return null
    val data = contentResolver.openInputStream(uri)?.use { s ->
        val buf = java.io.ByteArrayOutputStream()
        val chunk = ByteArray(64 * 1024)
        while (true) {
            val n = s.read(chunk); if (n < 0) break
            buf.write(chunk, 0, n)
            if (buf.size() > 12 * 1024 * 1024) return null
        }
        buf.toByteArray()
    } ?: return null
    type to data
}.getOrNull()

/** content:// для картинки из истории буфера (файл в files/core/clips). */
fun Context.clipImageUri(path: String): Uri =
    androidx.core.content.FileProvider.getUriForFile(this, "dev.mostik.files", java.io.File(path))

fun Context.clipText(): String? {
    val clip = getSystemService(ClipboardManager::class.java).primaryClip
    if (clip?.description?.extras?.getBoolean("android.content.extra.IS_SENSITIVE",false) == true) {
        toast("Приложение пометило этот текст как конфиденциальный")
        return null
    }
    val value = clip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.text?.toString()
    if (value.isNullOrBlank()) { toast("В буфере нет текста"); return null }
    return value
}
