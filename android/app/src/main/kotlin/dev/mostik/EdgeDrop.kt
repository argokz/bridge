package dev.mostik

import android.app.Activity
import android.content.Intent
import android.graphics.Color
import android.graphics.PixelFormat
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Parcel
import android.util.Log
import android.view.DragEvent
import android.view.Gravity
import android.view.ViewGroup
import android.view.WindowManager
import android.widget.TextView
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch

/**
 * Drop strip on the screen edge that faces the PC, above every app.
 * Idle it is a 1 px untouchable sliver: system drag-started events reach every visible window,
 * so it can grow into a target only while something is being dragged.
 */
internal class EdgeDrop(private val s: EdgeInput, private val id: String, side: Char) {
    private val wm = s.getSystemService(WindowManager::class.java)
    private val density = s.resources.displayMetrics.density
    private val vertical = side == 'R' || side == 'L'
    private val name = Core.device(id)?.name ?: "ПК"
    private val arrow = when (side) { 'R' -> "←"; 'L' -> "→"; 'T' -> "↓"; else -> "↑" }
    private val idle = arrow + "\n" + name
    private val view = TextView(s).apply {
        gravity = Gravity.CENTER
        setTextColor(Color.WHITE)
        textSize = 15f
        setPadding((6 * density).toInt(), 0, (6 * density).toInt(), 0)
        setBackgroundColor(Color.TRANSPARENT)
    }
    private val params = WindowManager.LayoutParams(
        if (vertical) 1 else ViewGroup.LayoutParams.MATCH_PARENT,
        if (vertical) ViewGroup.LayoutParams.MATCH_PARENT else 1,
        WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
        FLAGS or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE,
        PixelFormat.TRANSLUCENT,
    ).apply {
        // Tablet on the PC's right ('R') means the PC is past the tablet's left edge.
        gravity = when (side) {
            'R' -> Gravity.LEFT or Gravity.TOP
            'L' -> Gravity.RIGHT or Gravity.TOP
            'T' -> Gravity.BOTTOM or Gravity.LEFT
            else -> Gravity.TOP or Gravity.LEFT
        }
        title = "Mostik Drop"
        if (Build.VERSION.SDK_INT >= 30) setFitInsetsTypes(0)
    }
    private var shown = false

    init {
        view.setOnDragListener { _, e ->
            when (e.action) {
                DragEvent.ACTION_DRAG_STARTED -> {
                    val d = e.clipDescription
                    val files = d != null && (0 until d.mimeTypeCount).any { d.getMimeType(it) != "text/plain" }
                    Log.i(TAG, "drag started · files=$files")
                    if (files) open(true)
                    files
                }
                DragEvent.ACTION_DRAG_ENTERED -> { highlight(true); true }
                DragEvent.ACTION_DRAG_EXITED -> { highlight(false); true }
                DragEvent.ACTION_DROP -> drop(e)
                DragEvent.ACTION_DRAG_ENDED -> { open(false); true }
                else -> true
            }
        }
        runCatching { wm.addView(view, params); shown = true }.onFailure { Log.w(TAG, "strip", it) }
    }

    private fun open(on: Boolean) {
        if (!shown) return
        val size = if (on) (78 * density).toInt() else 1
        if (vertical) params.width = size else params.height = size
        params.flags = if (on) FLAGS else FLAGS or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE
        view.text = if (on) idle else ""
        view.setBackgroundColor(if (on) 0xdd00766a.toInt() else Color.TRANSPARENT)
        runCatching { wm.updateViewLayout(view, params) }
    }

    private fun highlight(on: Boolean) {
        view.text = if (on) "$arrow\nОтпустите\n$name" else idle
        view.setBackgroundColor(if (on) 0xff00a896.toInt() else 0xdd00766a.toInt())
    }

    private fun drop(e: DragEvent): Boolean {
        val clip = e.clipData ?: return false
        val uris = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }.filter { it.scheme == "content" }
        Log.i(TAG, "drop · ${uris.size} uri")
        if (uris.isEmpty()) { s.toast("Приложение не передало файл. Используйте «Поделиться → Мостик»."); return false }
        // The framework recycles the event after dispatch; a parcel copy keeps its permission token.
        val p = Parcel.obtain()
        val copy = try {
            e.writeToParcel(p, 0); p.setDataPosition(0); DragEvent.CREATOR.createFromParcel(p)
        } finally { p.recycle() }
        DropActivity.pending = DropActivity.Pending(id, copy, uris)
        s.startActivity(Intent(s, DropActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_NO_ANIMATION))
        return true
    }

    fun close() {
        if (shown) runCatching { wm.removeViewImmediate(view) }
        shown = false
    }

    private companion object {
        const val TAG = "MostikDrop"
        const val FLAGS = WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS
    }
}

/** Invisible: read access to dropped content is granted only to an activity. */
class DropActivity : Activity() {
    internal data class Pending(val id: String, val event: DragEvent, val uris: List<Uri>)
    companion object { @Volatile internal var pending: Pending? = null }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        // Touches pass through to the app underneath while the copy runs.
        window.addFlags(WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE)
        val job = pending.also { pending = null } ?: return finish()
        val grant = runCatching { requestDragAndDropPermissions(job.event) }
            .onFailure { Log.w("MostikDrop", "grant", it) }.getOrNull()
        // The grant lives as long as this activity: Core.send copies the files into the durable queue first.
        CoroutineScope(SupervisorJob() + Dispatchers.Main).launch {
            try { Core.send(applicationContext, job.id, job.uris, null) } finally {
                grant?.release()
                finish()
                overridePendingTransition(0, 0)
            }
        }
    }
}
