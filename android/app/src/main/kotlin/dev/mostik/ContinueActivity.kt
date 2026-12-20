package dev.mostik

import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Color as AColor
import android.graphics.pdf.PdfRenderer
import android.os.Bundle
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.provider.DocumentsContract
import android.util.LruCache
import android.widget.MediaController
import android.widget.VideoView
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.viewinterop.AndroidView
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.asCoroutineDispatcher
import kotlinx.coroutines.withContext
import java.io.File
import java.util.concurrent.Executors

/**
 * «Продолжить с ПК»: PDF со страницы, видео и звук с секунды. Файл читается по разовому доступу
 * только к нему. Кнопка «На ПК» возвращает его обратно с новой позиции.
 */
class ContinueActivity : ComponentActivity() {
    companion object {
        const val PDF = 1
        const val VIDEO = 2
        const val AUDIO = 3

        fun intent(c: Context, fp: String, kind: Int, token: String, name: String, position: Long, playing: Boolean) =
            Intent(c, ContinueActivity::class.java)
                .putExtra("fp", fp).putExtra("kind", kind).putExtra("token", token).putExtra("name", name)
                .putExtra("position", position).putExtra("playing", playing)
                .putExtra("at", SystemClock.elapsedRealtime())
                .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
    }

    private val fp by lazy { intent.getStringExtra("fp").orEmpty() }
    private val token by lazy { intent.getStringExtra("token").orEmpty() }
    private val kind by lazy { intent.getIntExtra("kind", 0) }
    private val path get() = "/.mostik-continue/$token"

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        enableEdgeToEdge()
        val node = Core.node
        if (node == null || fp.isEmpty() || token.isEmpty()) { toast("Мостик не на связи"); finish(); return }
        getSystemService(NotificationManager::class.java).cancel(9)
        // ПК поставит видео на паузу: смотрим здесь.
        runCatching { node.continueTaken(fp, token) }
        val name = intent.getStringExtra("name").orEmpty()
        val playing = intent.getBooleanExtra("playing", false)
        var position = intent.getLongExtra("position", 0)
        if (playing && kind != PDF) position += SystemClock.elapsedRealtime() - intent.getLongExtra("at", SystemClock.elapsedRealtime())
        setContent {
            MostikTheme {
                when (kind) {
                    PDF -> PdfScreen(name, position.toInt())
                    VIDEO, AUDIO -> PlayerScreen(name, position.toInt(), playing)
                    else -> finish()
                }
            }
        }
    }

    private fun back(position: Long, playing: Boolean) {
        val ok = runCatching { Core.node?.continueBack(fp, kind.toUByte(), token, position.toULong(), playing) == true }.getOrDefault(false)
        toast(if (ok) "Открыто на «${Core.device(fp)?.name ?: "ПК"}»" else "ПК не на связи")
        if (ok) finish()
    }

    @Composable private fun Bar(title: String, info: String, onBack: () -> Unit) {
        Row(Modifier.fillMaxWidth().background(MaterialTheme.colorScheme.surface).statusBarsPadding().padding(horizontal = 12.dp, vertical = 6.dp),
            verticalAlignment = Alignment.CenterVertically) {
            TextButton({ finish() }) { Text("Закрыть") }
            Column(Modifier.weight(1f).padding(horizontal = 8.dp)) {
                Text(title, maxLines = 1, overflow = TextOverflow.Ellipsis)
                if (info.isNotEmpty()) Muted(info)
            }
            Button(onBack) { Text("На ${Core.device(fp)?.name ?: "ПК"}") }
        }
    }

    // ───── PDF ─────

    /** PDF целиком в кэш (обычно мегабайты): страницы листаются без задержек сети. */
    private suspend fun download(): File = withContext(Dispatchers.IO) {
        val dir = File(cacheDir, "continue").apply { mkdirs() }
        dir.listFiles()?.filter { it.name != "$token.pdf" }?.forEach { it.delete() }
        val out = File(dir, "$token.pdf")
        val node = Core.node ?: error("Мостик не на связи")
        val h = node.fsOpen(fp, path)
        try {
            val size = node.fsSize(h).toLong()
            if (out.length() != size) {
                val tmp = File(dir, "$token.part")
                tmp.outputStream().use { o ->
                    var at = 0L
                    while (at < size) {
                        val b = node.fsReadAt(h, at.toULong(), (4 shl 20).toUInt())
                        if (b.isEmpty()) break
                        o.write(b); at += b.size
                    }
                }
                check(tmp.length() == size) { "Файл получен не полностью" }
                tmp.renameTo(out)
            }
        } finally { node.fsClose(h) }
        out
    }

    @Composable private fun PdfScreen(name: String, start: Int) {
        var renderer by remember { mutableStateOf<PdfRenderer?>(null) }
        var sizes by remember { mutableStateOf<List<Pair<Int, Int>>>(emptyList()) }
        var error by remember { mutableStateOf<String?>(null) }
        val worker = remember { Executors.newSingleThreadExecutor().asCoroutineDispatcher() }
        val cache = remember { LruCache<Int, Bitmap>(12) }
        LaunchedEffect(Unit) {
            runCatching {
                val file = download()
                withContext(worker) {
                    val r = PdfRenderer(ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_ONLY))
                    sizes = List(r.pageCount) { i -> r.openPage(i).use { it.width to it.height } }
                    renderer = r
                }
            }.onFailure { error = it.message ?: "Не удалось открыть" }
        }
        DisposableEffect(Unit) { onDispose { renderer?.close(); worker.close() } }
        val list = rememberLazyListState()
        LaunchedEffect(sizes) { if (sizes.isNotEmpty()) list.scrollToItem(start.coerceIn(0, sizes.size - 1)) }
        val page = list.firstVisibleItemIndex
        Column(Modifier.fillMaxSize().background(Color(0xFF3A3F44))) {
            Bar(name, if (sizes.isEmpty()) "" else "Страница ${page + 1} из ${sizes.size}") { back(page.toLong(), false) }
            when {
                error != null -> Box(Modifier.fillMaxSize(), Alignment.Center) { Text(error!!, color = Color.White) }
                sizes.isEmpty() -> Box(Modifier.fillMaxSize(), Alignment.Center) {
                    Column(horizontalAlignment = Alignment.CenterHorizontally) {
                        CircularProgressIndicator(); Spacer(Modifier.height(12.dp)); Text("Открываю с ПК…", color = Color.White)
                    }
                }
                else -> BoxWithConstraints(Modifier.fillMaxSize()) {
                    val widthPx = constraints.maxWidth
                    LazyColumn(state = list, modifier = Modifier.fillMaxSize(), contentPadding = PaddingValues(12.dp),
                        verticalArrangement = Arrangement.spacedBy(12.dp)) {
                        itemsIndexed(sizes) { i, (w, h) ->
                            var bmp by remember(i) { mutableStateOf(cache.get(i)) }
                            LaunchedEffect(i, widthPx) {
                                if (bmp == null) bmp = withContext(worker) {
                                    val r = renderer ?: return@withContext null
                                    val bw = widthPx.coerceAtMost(2400)
                                    val b = Bitmap.createBitmap(bw, (bw.toLong() * h / w).toInt().coerceAtLeast(1), Bitmap.Config.ARGB_8888)
                                    b.eraseColor(AColor.WHITE)
                                    r.openPage(i).use { it.render(b, null, null, PdfRenderer.Page.RENDER_MODE_FOR_DISPLAY) }
                                    cache.put(i, b); b
                                }
                            }
                            Box(Modifier.fillMaxWidth().aspectRatio(w.toFloat() / h).background(Color.White)) {
                                bmp?.let { Image(it.asImageBitmap(), "Страница ${i + 1}", Modifier.fillMaxSize()) }
                            }
                        }
                    }
                }
            }
        }
    }

    // ───── видео и звук ─────

    @Composable private fun PlayerScreen(name: String, start: Int, autoplay: Boolean) {
        val uri = remember { DocumentsContract.buildDocumentUri(MostikDocuments.AUTHORITY, "$fp:$path") }
        var view by remember { mutableStateOf<VideoView?>(null) }
        var time by remember { mutableStateOf("") }
        LaunchedEffect(view) {
            while (true) {
                view?.let { time = clock(it.currentPosition.toLong()) + " / " + clock(it.duration.toLong().coerceAtLeast(0)) }
                kotlinx.coroutines.delay(500)
            }
        }
        Column(Modifier.fillMaxSize().background(Color.Black)) {
            Bar(name, time) {
                val v = view ?: return@Bar
                val playing = v.isPlaying
                v.pause()
                back(v.currentPosition.toLong(), playing)
            }
            AndroidView({ c ->
                VideoView(c).apply {
                    val controls = MediaController(c)
                    controls.setAnchorView(this)
                    setMediaController(controls)
                    setOnPreparedListener { seekTo(start); if (autoplay) start() else controls.show(0) }
                    setOnErrorListener { _, _, _ -> toast("Этот формат не воспроизводится на устройстве"); true }
                    setVideoURI(uri)
                    view = this
                }
            }, Modifier.fillMaxSize().navigationBarsPadding())
        }
        DisposableEffect(Unit) { onDispose { view?.stopPlayback() } }
    }
}

/** 754000 мс → «12:34», с часами — «1:02:03». */
fun clock(ms: Long): String {
    val s = ms / 1000
    return if (s >= 3600) "%d:%02d:%02d".format(s / 3600, s / 60 % 60, s % 60) else "%d:%02d".format(s / 60, s % 60)
}
