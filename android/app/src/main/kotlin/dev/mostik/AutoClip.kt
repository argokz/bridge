package dev.mostik

import android.Manifest
import android.app.Activity
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

/**
 * Автобуфер телефон → другие устройства (как Universal Clipboard).
 *
 * Android 10+ отдаёт буфер только окну в фокусе или клавиатуре. Но при каждом копировании система
 * пишет в журнал «Denying clipboard access to dev.mostik» для зарегистрированного слушателя.
 * С READ_LOGS (выдаётся один раз через adb) ловим эту строку и на долю секунды открываем
 * невидимое окно, которое читает буфер и отдаёт его ядру. Ядро само решает, кому слать:
 * только устройствам с включённым автобуфером, без паролей/кодов и без эха.
 */
object AutoClip {
    private const val TAG = "MostikClip"
    @Volatile var ownSetAt = 0L
    @Volatile private var lastGrab = 0L

    fun permitted(c: Context) =
        c.checkSelfPermission(Manifest.permission.READ_LOGS) == PackageManager.PERMISSION_GRANTED &&
            Settings.canDrawOverlays(c)

    private fun wanted() = Core.state.value.devices.any { it.autoclip && it.connected }

    /** Текст из буфера → ядру. Уважает пометку «конфиденциально» от приложений (Android 13+). */
    fun offer(c: Context, scope: CoroutineScope) {
        val cm = c.getSystemService(ClipboardManager::class.java)
        val clip = runCatching { cm.primaryClip }.getOrNull() ?: return
        if (clip.description?.extras?.getBoolean("android.content.extra.IS_SENSITIVE", false) == true) return
        val item = clip.takeIf { it.itemCount > 0 }?.getItemAt(0) ?: return
        if (item.text == null && item.uri != null) {
            // Картинку читаем сразу: доступ к uri есть только пока окно в фокусе.
            val image = c.clipImage() ?: return
            scope.launch(Dispatchers.IO) {
                val n = Core.node?.clipImageChanged(image.first, image.second) ?: 0u
                if (n > 0u) Log.i(TAG, "картинка → устройств: $n")
            }
            return
        }
        val text = item.coerceToText(c)?.toString()
        if (text.isNullOrBlank()) return
        scope.launch(Dispatchers.IO) {
            val n = Core.node?.clipChanged(text) ?: 0u
            if (n > 0u) Log.i(TAG, "буфер → устройств: $n")
        }
    }

    /** Наблюдатель: слушатель буфера (работает, когда приложение на экране) + журнал (в фоне). */
    fun watch(s: LinkService, scope: CoroutineScope): Job? {
        val cm = s.getSystemService(ClipboardManager::class.java)
        cm.addPrimaryClipChangedListener {
            if (SystemClock.uptimeMillis() - ownSetAt > 1500 && wanted()) offer(s, scope)
        }
        if (s.checkSelfPermission(Manifest.permission.READ_LOGS) != PackageManager.PERMISSION_GRANTED) return null
        return scope.launch(Dispatchers.IO) {
            var from = "1"
            // Система может закрыть чтение журнала: открываем снова, уже без старых строк.
            while (isActive) { runCatching {
                val p = Runtime.getRuntime().exec(arrayOf("logcat", "-T", from, "-v", "raw", "-s", "ClipboardService:*"))
                try {
                    p.inputStream.bufferedReader().useLines { lines ->
                        for (line in lines) {
                            if (!isActive) break
                            if (!line.contains(s.packageName)) continue
                            val now = SystemClock.uptimeMillis()
                            // Своя вставка из сети, дребезг, никому не нужно, нет права на окно — пропускаем.
                            if (now - ownSetAt < 1500 || now - lastGrab < 600 || !wanted() || !Settings.canDrawOverlays(s)) continue
                            lastGrab = now
                            withContext(Dispatchers.Main) {
                                s.startActivity(Intent(s, ClipGrabActivity::class.java)
                                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION or Intent.FLAG_ACTIVITY_EXCLUDE_FROM_RECENTS))
                            }
                        }
                    }
                } finally {
                    p.destroy()
                }
            }.onFailure { Log.w(TAG, "наблюдатель буфера остановлен", it) }
                from = String.format(java.util.Locale.US, "%.3f", System.currentTimeMillis() / 1000.0)
                delay(30_000)
            }
        }
    }
}

/** Невидимое окно на долю секунды: Android отдаёт буфер только окну в фокусе. */
class ClipGrabActivity : Activity() {
    private var done = false
    override fun onCreate(b: Bundle?) {
        super.onCreate(b)
        @Suppress("DEPRECATION") overridePendingTransition(0, 0)
    }
    override fun onWindowFocusChanged(focus: Boolean) {
        super.onWindowFocusChanged(focus)
        if (!focus || done) return
        done = true
        AutoClip.offer(applicationContext, CoroutineScope(Dispatchers.Default))
        finish()
        @Suppress("DEPRECATION") overridePendingTransition(0, 0)
    }
}
