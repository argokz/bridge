package dev.mostik

import android.app.KeyguardManager
import android.content.Context
import android.content.Intent
import android.graphics.*
import android.os.*
import android.provider.Settings
import android.view.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.platform.LocalContext
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import kotlinx.coroutines.flow.MutableStateFlow
import uniffi.mostik_core.Device
import java.util.concurrent.atomic.AtomicReference

internal data class EdgePeer(val id: String, val side: Char)
internal val edgePeer = MutableStateFlow<EdgePeer?>(null)

@Composable internal fun EdgeControl(d: Device) {
    val c = LocalContext.current
    val peer by edgePeer.collectAsStateWithLifecycle()
    val input by EdgeInput.current.collectAsStateWithLifecycle()
    Toggle("Общая мышь и клавиатура", "edge:" + d.id, false) {
        if (!c.allowed(d.id, "edge")) ScreenService.current?.takeIf { it.request?.id == d.id }?.turnRevoked()
        ScreenService.current?.lockChanged()
    }
    if (input == null) {
        Muted("Управление без отладки. Служба специальных возможностей выполняет жесты и изменяет текст активного поля. Включайте её только для доверенного ПК. Пароли не поддерживаются.")
        TextButton({ runCatching { c.startActivity(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)) }
            .onFailure { c.toast("Откройте специальные возможности в настройках Android") }
        }) { Text("Включить службу «Мостик · управление»") }
    } else if (peer?.id == d.id) Muted("Подключено без отладки · для возврата пересеките край или нажмите Esc.")
    else Muted("Включите переход в настройках ПК. Подключение восстановится автоматически после разблокировки.")
}

internal class EdgeCursor(private val c: EdgeInput) {
    private val main = Handler(Looper.getMainLooper())
    private val wm = c.getSystemService(WindowManager::class.java)
    private val lock = c.getSystemService(KeyguardManager::class.java)
    private val power = c.getSystemService(PowerManager::class.java)
    @Volatile private var stopped = false
    private val latest = AtomicReference<Pair<Int,Int>?>(null)
    private val scale = c.resources.displayMetrics.density
    private val size = (scale * 26).toInt()
    private val cursor = object : View(c) {
        private val path = Path().apply {
            moveTo(2f,2f); lineTo(2f,20f); lineTo(7f,15f); lineTo(11f,23f)
            lineTo(15f,21f); lineTo(11f,13f); lineTo(18f,13f); close()
        }
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
        override fun onDraw(canvas: Canvas) {
            canvas.scale(scale,scale)
            paint.style = Paint.Style.STROKE; paint.strokeWidth = 2.6f; paint.color = Color.BLACK
            canvas.drawPath(path,paint)
            paint.style = Paint.Style.FILL; paint.color = 0xff64ffe0.toInt()
            canvas.drawPath(path,paint)
        }
    }
    private val params = WindowManager.LayoutParams(size,size,
        WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
        PixelFormat.TRANSLUCENT).apply {
        gravity = Gravity.TOP or Gravity.LEFT
        alpha = 0.78f
        title = "Mostik Cursor"
        if (Build.VERSION.SDK_INT >= 30) setFitInsetsTypes(0)
    }
    fun draw(x: Int,y: Int) {
        if (latest.getAndSet(x to y) != null) return
        main.post {
            val point = latest.getAndSet(null) ?: return@post
            if (stopped || point.first < 0 || lock.isKeyguardLocked || !power.isInteractive) {
                hide()
            } else {
                params.x = point.first - (scale*2).toInt()
                params.y = point.second - (scale*2).toInt()
                runCatching {
                    if (cursor.parent == null) wm.addView(cursor,params) else wm.updateViewLayout(cursor,params)
                }.onFailure { hide() }
            }
        }
    }
    private fun hide() {
        if (cursor.parent != null) runCatching { wm.removeViewImmediate(cursor) }
    }
    fun close() { stopped=true; hide() }
}

/** Main thread only. The peer id comes from the authenticated QUIC connection. */
internal class EdgeSession(private val c: Context) {
    private val main = Handler(Looper.getMainLooper())
    private val lock = c.getSystemService(KeyguardManager::class.java)
    private val power = c.getSystemService(PowerManager::class.java)
    private var cursor: EdgeCursor? = null
    private var drop: EdgeDrop? = null
    private var input: EdgeInput? = null
    private var token = ""
    private var last = 0L
    private var bounds = Point()
    private var active = false
    private val expiry = object : Runnable {
        override fun run() {
            val peer = edgePeer.value ?: return
            if (!permitted(peer.id) || input !== EdgeInput.current.value || SystemClock.elapsedRealtime()-last > 2100) close()
            else main.postDelayed(this,300)
        }
    }
    private fun permitted(id:String) = refusal(id)==null
    /** Почему этому компьютеру сейчас нельзя: он покажет причину человеку. */
    private fun refusal(id:String): String? {
        val d = Core.device(id)
        return when {
            d==null || !d.paired || !d.connected || (d.model!="Linux" && d.model!="macOS") -> "denied"
            !c.allowed(id,"edge") -> "toggle"
            EdgeInput.current.value==null -> "service"
            lock.isKeyguardLocked || !power.isInteractive -> "locked"
            else -> null
        }
    }
    @Suppress("DEPRECATION")
    fun receive(id:String, packet:String) {
        val a = packet.split(' ')
        val nonce = a.getOrNull(1) ?: return
        if (nonce.length!=16 || !nonce.all { it in "0123456789abcdef" }) return
        val peer = edgePeer.value
        val refused = refusal(id)
        if (peer!=null && peer.id!=id) {
            if (a[0]=="ping") Core.node?.sendEdge(id,"off $nonce ${refused ?: "busy"}")
            return
        }
        if (refused!=null) {
            if (peer!=null) close()
            if (a[0]=="ping") Core.node?.sendEdge(id,"off $nonce $refused")
            return
        }
        val service = EdgeInput.current.value ?: return
        if (a[0]=="ping") {
            val side = a.getOrNull(2)?.singleOrNull() ?: return
            if (side !in "LRTB") return
            val size = Point()
            service.getSystemService(WindowManager::class.java).defaultDisplay.getRealSize(size)
            if (token!=nonce || service!==input || size!=bounds || peer?.side!=side) {
                close()
                token=nonce; bounds=size; input=service; cursor=EdgeCursor(service); drop=EdgeDrop(service,id,side)
                edgePeer.value=EdgePeer(id,side)
                main.postDelayed(expiry,300)
            }
            last=SystemClock.elapsedRealtime()
            Core.node?.sendEdge(id,"ready $nonce ${size.x} ${size.y}")
            return
        }
        if (nonce!=token || service!==input || SystemClock.elapsedRealtime()-last>2100) return
        fun num(i:Int) = a.getOrNull(i)?.toIntOrNull()
        when(a[0]) {
            "bye" -> close()
            "leave" -> { active=false; service.cancel(); service.keyboard(false); cursor?.draw(-1,-1) }
            "enter" -> { active=true; service.keyboard(true) }
            "key" -> if (active) service.key(num(2)?:return,num(3)?:return,num(4)==1)
            else -> {
                if (!active) return
                val x = num(2) ?: return
                val y = num(3) ?: return
                if (x !in 0 until bounds.x || y !in 0 until bounds.y) return
                cursor?.draw(x,y)
                when(a[0]) {
                    "down" -> service.down(x,y)
                    "up" -> service.up(x,y)
                    "back" -> service.performGlobalAction(android.accessibilityservice.AccessibilityService.GLOBAL_ACTION_BACK)
                    "scroll" -> service.swipe(x,y,x,(y+(num(4)?:return).coerceIn(-450,450)).coerceIn(0,bounds.y-1),140)
                }
            }
        }
    }
    fun close() {
        main.removeCallbacks(expiry)
        cursor?.close(); cursor=null; drop?.close(); drop=null
        input?.cancel(); input?.keyboard(false); input=null
        edgePeer.value=null; token=""; active=false
    }
}
