package dev.mostik

import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.pdf.PdfDocument
import android.media.ExifInterface
import android.net.Uri
import android.os.Bundle
import android.os.ParcelFileDescriptor
import androidx.activity.ComponentActivity
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.Canvas as DrawCanvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.gestures.detectDragGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.rememberScrollState
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalConfiguration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * «Отсканировать»: снимок системной камерой, четыре угла документа (находятся сами, двигаются
 * пальцем), выравнивание перспективы, режим «Документ» — и многостраничный PDF уходит на ПК.
 */
class ScanActivity : ComponentActivity() {
    companion object {
        fun intent(c: Context, fp: String) = Intent(c, ScanActivity::class.java).putExtra("fp", fp)
            .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_CLEAR_TOP)
    }

    private val fp by lazy { intent.getStringExtra("fp").orEmpty() }
    private val dir by lazy { File(cacheDir, "scan").apply { mkdirs() } }

    override fun onCreate(state: Bundle?) {
        super.onCreate(state)
        enableEdgeToEdge()
        getSystemService(android.app.NotificationManager::class.java).cancel(11)
        if (state == null) dir.listFiles()?.forEach { it.delete() }
        setContent { MostikTheme { Scanner() } }
    }

    private class Shot(val file: File, val preview: Bitmap)
    private class Page(val file: File, val thumb: Bitmap)

    @Composable private fun Scanner() {
        val scope = rememberCoroutineScope()
        val pages = remember { mutableStateListOf<Page>() }
        var shot by remember { mutableStateOf<Shot?>(null) }
        var pending by remember { mutableStateOf<File?>(null) }
        var busy by remember { mutableStateOf<String?>(null) }
        val camera = rememberLauncherForActivityResult(ActivityResultContracts.TakePicture()) { ok ->
            val f = pending ?: return@rememberLauncherForActivityResult
            if (!ok || f.length() == 0L) { f.delete(); return@rememberLauncherForActivityResult }
            scope.launch { shot = withContext(Dispatchers.IO) { runCatching { Shot(f, decode(f, 1600)) }.getOrNull() } }
        }
        fun take() {
            val f = File(dir, "shot-${System.currentTimeMillis()}.jpg")
            pending = f
            runCatching { camera.launch(FileProvider.getUriForFile(this, "dev.mostik.files", f)) }
                .onFailure { toast("Нет приложения камеры") }
        }
        LaunchedEffect(Unit) { if (pages.isEmpty() && shot == null) take() }
        val peer = Core.device(fp)?.name ?: "ПК"

        Column(Modifier.fillMaxSize().background(MaterialTheme.colorScheme.background).systemBarsPadding()) {
            val s = shot
            if (s != null) {
                Crop(s, onRetake = { s.file.delete(); shot = null; take() }) { corners, doc ->
                    busy = "Выравниваю страницу…"
                    scope.launch {
                        val page = withContext(Dispatchers.IO) { runCatching { flatten(s.file, corners, doc) }.getOrNull() }
                        s.file.delete()
                        if (page != null) pages += page else toast("Не удалось обработать снимок")
                        shot = null
                        busy = null
                    }
                }
            } else {
                val sendButton = @Composable { m: Modifier ->
                    Button({
                        busy = "Собираю PDF…"
                        scope.launch {
                            val ok = withContext(Dispatchers.IO) { runCatching { send(pages.map { it.file }) }.getOrDefault(false) }
                            busy = null
                            if (ok) { toast("Скан отправлен на «$peer»"); finish() }
                            else toast("Не удалось отправить. Проверьте связь с ПК")
                        }
                    }, m, enabled = pages.isNotEmpty() && busy == null) { Text("Отправить на «$peer»", maxLines = 1, overflow = TextOverflow.Ellipsis) }
                }
                val wide = isWide()
                Row(Modifier.fillMaxWidth().padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                    TextButton({ finish() }) { Text("Отмена", maxLines = 1) }
                    Text("Скан для «$peer» · страниц: ${pages.size}", Modifier.weight(1f).padding(horizontal = 8.dp),
                        style = MaterialTheme.typography.titleMedium)
                    if (wide) sendButton(Modifier.widthIn(max = 320.dp))
                }
                Row(Modifier.fillMaxWidth().weight(1f).horizontalScroll(rememberScrollState()).padding(16.dp),
                    horizontalArrangement = Arrangement.spacedBy(16.dp)) {
                    pages.forEachIndexed { i, p ->
                        Column(horizontalAlignment = Alignment.CenterHorizontally) {
                            // Экран низкий (телефон на боку) — страница сжимается, а не выталкивает «Убрать».
                            Image(p.thumb.asImageBitmap(), "Страница ${i + 1}", Modifier.weight(1f, fill = false).heightIn(max = 420.dp).background(Color.White))
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                Text("${i + 1}")
                                TextButton({ pages.removeAt(i); p.file.delete() }) { Text("Убрать", color = MaterialTheme.colorScheme.error) }
                            }
                        }
                    }
                    OutlinedButton(::take, Modifier.heightIn(max = 420.dp).fillMaxHeight().width(240.dp)) { Text(if (pages.isEmpty()) "Снять страницу" else "Ещё страница") }
                }
                if (!wide) sendButton(Modifier.fillMaxWidth().padding(16.dp))
            }
        }
        busy?.let { text ->
            Box(Modifier.fillMaxSize().background(Color(0x99000000)), Alignment.Center) {
                Column(horizontalAlignment = Alignment.CenterHorizontally) {
                    CircularProgressIndicator(); Spacer(Modifier.height(12.dp)); Text(text, color = Color.White)
                }
            }
        }
    }

    /** Кнопки помещаются в одну строку: планшет или телефон на боку, если шрифт в Android не слишком крупный. */
    @Composable private fun isWide() = LocalConfiguration.current.let { it.screenWidthDp / it.fontScale >= 600 }

    /** Где в области w×h лежит снимок (вписан по центру): доли снимка ↔ точки области. */
    private class Fit(val b: Bitmap, w: Float, h: Float) {
        val scale = minOf(w / b.width, h / b.height)
        private val ox = (w - b.width * scale) / 2
        private val oy = (h - b.height * scale) / 2
        fun toScreen(p: Offset) = Offset(ox + p.x * b.width * scale, oy + p.y * b.height * scale)
        fun moved(p: Offset, by: Offset) = if (scale <= 0f) p else
            Offset((p.x + by.x / (b.width * scale)).coerceIn(0f, 1f), (p.y + by.y / (b.height * scale)).coerceIn(0f, 1f))
    }

    /** Углы документа на снимке: тянуть ближайший к пальцу. Координаты — доли снимка. */
    @Composable private fun ColumnScope.Crop(s: Shot, onRetake: () -> Unit, onDone: (List<Offset>, Boolean) -> Unit) {
        var corners by remember(s) { mutableStateOf(findCorners(s.preview)) }
        var doc by remember { mutableStateOf(true) }
        val hint = "Подвиньте углы к краям листа"
        val retake = @Composable { TextButton(onRetake) { Text("Переснять", maxLines = 1) } }
        val done = @Composable { Button({ onDone(corners, doc) }) { Text("Готово", maxLines = 1) } }
        val chips = @Composable {
            FilterChip(doc, { doc = true }, { Text("Документ", maxLines = 1) })
            Spacer(Modifier.width(8.dp))
            FilterChip(!doc, { doc = false }, { Text("Цвет", maxLines = 1) })
        }
        val wide = isWide()
        if (wide) Row(Modifier.fillMaxWidth().padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
            retake()
            Text(hint, Modifier.weight(1f).padding(horizontal = 8.dp))
            chips()
            Spacer(Modifier.width(16.dp))
            done()
        } else Column(Modifier.fillMaxWidth().padding(16.dp, 16.dp, 16.dp, 0.dp), horizontalAlignment = Alignment.CenterHorizontally) {
            Text(hint)
            Row(verticalAlignment = Alignment.CenterVertically) { chips() }
        }
        Box(Modifier.fillMaxWidth().weight(1f).padding(24.dp)) {
            Image(s.preview.asImageBitmap(), "Снимок", Modifier.fillMaxSize())
            var grabbed by remember { mutableIntStateOf(-1) }
            DrawCanvas(Modifier.fillMaxSize().pointerInput(s) {
                // Размер — самой области в момент касания: снимок и рамка не расходятся при повороте экрана.
                fun fit() = Fit(s.preview, size.width.toFloat(), size.height.toFloat())
                detectDragGestures(
                    onDragStart = { at -> fit().let { f -> grabbed = corners.indices.minBy { (f.toScreen(corners[it]) - at).getDistance() } } },
                    onDragEnd = { grabbed = -1 },
                ) { change, drag ->
                    change.consume()
                    val i = grabbed.takeIf { it >= 0 } ?: return@detectDragGestures
                    corners = corners.toMutableList().also { it[i] = fit().moved(it[i], drag) }
                }
            }) {
                val f = Fit(s.preview, size.width, size.height)
                val pts = corners.map(f::toScreen)
                val path = Path().apply { moveTo(pts[0].x, pts[0].y); pts.drop(1).forEach { lineTo(it.x, it.y) }; close() }
                drawPath(path, Color(0x3300BFA5))
                drawPath(path, Color(0xFF00BFA5), style = Stroke(4f))
                pts.forEachIndexed { i, p -> drawCircle(Color(0xFF00BFA5), if (i == grabbed) 34f else 26f, p); drawCircle(Color.White, 10f, p) }
            }
        }
        if (!wide) Row(Modifier.fillMaxWidth().padding(16.dp, 0.dp, 16.dp, 16.dp), Arrangement.SpaceBetween, Alignment.CenterVertically) {
            retake()
            done()
        }
    }

    // ───── обработка ─────

    /** Снимок с учётом поворота камеры, длинная сторона не больше `limit`. */
    private fun decode(f: File, limit: Int): Bitmap {
        val o = BitmapFactory.Options().apply { inJustDecodeBounds = true }
        BitmapFactory.decodeFile(f.path, o)
        var sample = 1
        while (max(o.outWidth, o.outHeight) / (sample * 2) >= limit) sample *= 2
        val raw = BitmapFactory.decodeFile(f.path, BitmapFactory.Options().apply { inSampleSize = sample })
            ?: error("Снимок не читается")
        val deg = when (ExifInterface(f.path).getAttributeInt(ExifInterface.TAG_ORIENTATION, ExifInterface.ORIENTATION_NORMAL)) {
            ExifInterface.ORIENTATION_ROTATE_90 -> 90f
            ExifInterface.ORIENTATION_ROTATE_180 -> 180f
            ExifInterface.ORIENTATION_ROTATE_270 -> 270f
            else -> 0f
        }
        val turned = if (deg == 0f) raw else Bitmap.createBitmap(raw, 0, 0, raw.width, raw.height, Matrix().apply { postRotate(deg) }, true)
        val k = limit.toFloat() / max(turned.width, turned.height)
        return if (k >= 1f) turned else Bitmap.createScaledBitmap(turned, (turned.width * k).roundToInt(), (turned.height * k).roundToInt(), true)
    }

    /**
     * Углы листа: лист обычно светлее стола. Порог Оцу по яркости уменьшенного снимка,
     * самая большая светлая область, её крайние точки. Не нашлось — отступ 6% от краёв.
     * Порядок: левый верхний, правый верхний, правый нижний, левый нижний.
     */
    private fun findCorners(b: Bitmap): List<Offset> {
        val fallback = listOf(Offset(.06f, .06f), Offset(.94f, .06f), Offset(.94f, .94f), Offset(.06f, .94f))
        return runCatching {
            val k = 160f / max(b.width, b.height)
            val w = max(1, (b.width * k).roundToInt()); val h = max(1, (b.height * k).roundToInt())
            val small = Bitmap.createScaledBitmap(b, w, h, true)
            val px = IntArray(w * h).also { small.getPixels(it, 0, w, 0, 0, w, h) }
            val lum = IntArray(px.size) { val c = px[it]; ((c shr 16 and 255) * 299 + (c shr 8 and 255) * 587 + (c and 255) * 114) / 1000 }
            val hist = IntArray(256).also { hst -> lum.forEach { hst[it]++ } }
            // Оцу: порог, лучше всего делящий яркости на «лист» и «фон».
            val total = lum.size; var sum = 0.0; for (i in 0..255) sum += i * hist[i].toDouble()
            var sumB = 0.0; var wB = 0; var best = 0.0; var t = 128
            for (i in 0..255) {
                wB += hist[i]; if (wB == 0) continue
                val wF = total - wB; if (wF == 0) break
                sumB += i * hist[i].toDouble()
                val between = wB.toDouble() * wF * (sumB / wB - (sum - sumB) / wF).let { it * it }
                if (between > best) { best = between; t = i }
            }
            // Самая большая светлая связная область.
            val label = IntArray(total) { -1 }
            var bestLabel = -1; var bestSize = 0; var n = 0
            val stack = IntArray(total)
            for (start in 0 until total) {
                if (lum[start] <= t || label[start] != -1) continue
                var top = 0; stack[top++] = start; label[start] = n; var size = 0
                while (top > 0) {
                    val p = stack[--top]; size++
                    val x = p % w; val y = p / w
                    for ((dx, dy) in arrayOf(1 to 0, -1 to 0, 0 to 1, 0 to -1)) {
                        val nx = x + dx; val ny = y + dy
                        if (nx < 0 || ny < 0 || nx >= w || ny >= h) continue
                        val q = ny * w + nx
                        if (label[q] == -1 && lum[q] > t) { label[q] = n; stack[top++] = q }
                    }
                }
                if (size > bestSize) { bestSize = size; bestLabel = n }
                n++
            }
            // Лист должен занимать заметную часть кадра, но не весь кадр (иначе фон тоже светлый).
            if (bestSize < total * 0.15 || bestSize > total * 0.97) return fallback
            var tl = 0; var tr = 0; var br = 0; var bl = 0
            var tlv = Int.MAX_VALUE; var trv = Int.MIN_VALUE; var brv = Int.MIN_VALUE; var blv = Int.MAX_VALUE
            for (p in 0 until total) {
                if (label[p] != bestLabel) continue
                val x = p % w; val y = p / w
                if (x + y < tlv) { tlv = x + y; tl = p }
                if (x + y > brv) { brv = x + y; br = p }
                if (x - y > trv) { trv = x - y; tr = p }
                if (x - y < blv) { blv = x - y; bl = p }
            }
            listOf(tl, tr, br, bl).map { Offset((it % w + .5f) / w, (it / w + .5f) / h) }
        }.getOrDefault(fallback)
    }

    /** Выпрямить лист по углам; «Документ» — серый, светлый фон, тёмный текст. */
    private fun flatten(f: File, c: List<Offset>, doc: Boolean): Page {
        val src = decode(f, 3200)
        val pts = c.map { Offset(it.x * src.width, it.y * src.height) }
        val outW = max((pts[1] - pts[0]).getDistance(), (pts[2] - pts[3]).getDistance())
        val outH = max((pts[3] - pts[0]).getDistance(), (pts[2] - pts[1]).getDistance())
        // Ширина страницы ~150 dpi для A4: читается и весит немного.
        val k = 1650f / max(outW, outH)
        val w = max(1, (outW * k).roundToInt()); val h = max(1, (outH * k).roundToInt())
        val out = Bitmap.createBitmap(w, h, Bitmap.Config.ARGB_8888)
        val m = Matrix()
        m.setPolyToPoly(pts.flatMap { listOf(it.x, it.y) }.toFloatArray(), 0,
            floatArrayOf(0f, 0f, w.toFloat(), 0f, w.toFloat(), h.toFloat(), 0f, h.toFloat()), 0, 4)
        val paint = Paint(Paint.FILTER_BITMAP_FLAG or Paint.ANTI_ALIAS_FLAG)
        if (doc) {
            // Серый с усиленным контрастом: бумага уходит в белый, текст темнеет.
            val gray = ColorMatrix().apply { setSaturation(0f) }
            val contrast = 1.7f; val shift = -255f * (contrast - 1f) / 2f + 40f
            gray.postConcat(ColorMatrix(floatArrayOf(
                contrast, 0f, 0f, 0f, shift, 0f, contrast, 0f, 0f, shift, 0f, 0f, contrast, 0f, shift, 0f, 0f, 0f, 1f, 0f)))
            paint.colorFilter = ColorMatrixColorFilter(gray)
        }
        Canvas(out).apply { drawColor(android.graphics.Color.WHITE); drawBitmap(src, m, paint) }
        val file = File(dir, "page-${System.currentTimeMillis()}.jpg")
        file.outputStream().use { out.compress(Bitmap.CompressFormat.JPEG, 85, it) }
        val tk = 600f / max(w, h)
        return Page(file, Bitmap.createScaledBitmap(out, max(1, (w * tk).roundToInt()), max(1, (h * tk).roundToInt()), true))
    }

    /** Страницы → PDF (ширина листа A4, высота по пропорциям) → ПК. */
    private fun send(pages: List<File>): Boolean {
        val node = Core.node ?: return false
        val name = "Скан " + SimpleDateFormat("yyyy-MM-dd HH.mm", Locale.ROOT).format(Date()) + ".pdf"
        val pdf = File(dir, name)
        val doc = PdfDocument()
        try {
            pages.forEachIndexed { i, f ->
                val b = BitmapFactory.decodeFile(f.path) ?: return@forEachIndexed
                val pw = 595; val ph = (595f * b.height / b.width).roundToInt()
                val page = doc.startPage(PdfDocument.PageInfo.Builder(pw, ph, i + 1).create())
                page.canvas.drawBitmap(b, null, android.graphics.Rect(0, 0, pw, ph), Paint(Paint.FILTER_BITMAP_FLAG))
                doc.finishPage(page)
                b.recycle()
            }
            pdf.outputStream().use { doc.writeTo(it) }
        } finally { doc.close() }
        val sent = ParcelFileDescriptor.open(pdf, ParcelFileDescriptor.MODE_READ_ONLY).use {
            node.sendFileFd(fp, it.detachFd(), name, Uri.fromFile(pdf).toString()) != 0uL
        }
        return sent
    }
}
