package local.vdl

import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.provider.MediaStore
import com.yausername.ffmpeg.FFmpeg
import com.yausername.youtubedl_android.YoutubeDL
import com.yausername.youtubedl_android.YoutubeDLRequest
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.io.FileOutputStream
import java.io.InputStream
import java.net.HttpURLConnection
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URL
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToLong

/** 手机本机下载：内置 yt-dlp（Python + ffmpeg + QuickJS），逻辑和 Mac 上的 server.py 一致 */
object Local {
    private const val MOBILE_UA = "Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 " +
            "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1"
    private val FINAL_HOSTS = listOf("xiaohongshu.com", "douyin.com", "iesdouyin.com", "bilibili.com")
    private val SHORT_HOSTS = listOf("v.douyin.com", "xhslink.com", "b23.tv", "bili2233.cn", "vm.tiktok.com", "vt.tiktok.com", "t.co")
    const val FORMAT = "bv*[vcodec^=avc]+ba[ext=m4a]/b[ext=mp4][vcodec^=avc]/bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b"

    @Volatile private var ready = false
    private val infoCache = HashMap<String, Pair<Long, JSONObject>>()

    fun init(ctx: Context) = synchronized(this) {
        if (!ready) {
            YoutubeDL.getInstance().init(ctx)
            FFmpeg.getInstance().init(ctx)
            ready = true
        }
    }

    /** 平台经常改接口：每 3 天更新一次 yt-dlp */
    fun maybeUpdate(ctx: Context) {
        val p = ctx.getSharedPreferences("vdl", Context.MODE_PRIVATE)
        if (System.currentTimeMillis() - p.getLong("ytdlpUpdated", 0) < 3 * 86400_000L) return
        runCatching {
            init(ctx)
            YoutubeDL.getInstance().updateYoutubeDL(ctx, YoutubeDL.UpdateChannel.STABLE)
            p.edit().putLong("ytdlpUpdated", System.currentTimeMillis()).apply()
        }
    }

    // ---------- 链接处理 ----------
    private fun host(u: String) = runCatching { URL(u).host }.getOrDefault("")

    fun resolve(start: String): String {
        var url = start
        repeat(6) {
            val h = host(url)
            if (FINAL_HOSTS.any { h.endsWith(it) } && SHORT_HOSTS.none { h.endsWith(it) }) return url
            val c = runCatching { URL(url).openConnection() as HttpURLConnection }.getOrNull() ?: return url
            try {
                c.instanceFollowRedirects = false
                c.setRequestProperty("User-Agent", "Mozilla/5.0")
                c.connectTimeout = 10000; c.readTimeout = 10000
                val code = c.responseCode
                val loc = c.getHeaderField("Location")
                if (code in listOf(301, 302, 303, 307, 308) && loc != null) url = URL(URL(url), loc).toString() else return url
            } catch (e: Exception) {
                return url
            } finally {
                c.disconnect()
            }
        }
        return url
    }

    fun normalize(u: String): String {
        var url = u.replace(Regex("(bilibili\\.com)/(?:zh-Hans|zh-Hant|en|ja)/"), "$1/")
        Regex("^https?://www\\.xiaohongshu\\.com/discovery/item/([0-9a-f]+)(\\?.*)?$").find(url)?.let {
            url = "https://www.xiaohongshu.com/explore/" + it.groupValues[1] + it.groupValues[2]
        }
        val m = Regex("(?:iesdouyin|douyin)\\.com/(?:share/)?(?:video|note|slides)/(\\d+)").find(url)
            ?: Regex("douyin\\.com/.*[?&](?:modal_id|vid)=(\\d+)").find(url)
        if (m != null) url = "https://www.douyin.com/video/" + m.groupValues[1]
        return url
    }

    private fun isDouyin(u: String) = u.startsWith("https://www.douyin.com/video/")

    // ---------- 抖音：手机分享页 + 匿名 ttwid ----------
    private fun ttwid(): String {
        val c = URL("https://ttwid.bytedance.com/ttwid/union/register/").openConnection() as HttpURLConnection
        try {
            c.requestMethod = "POST"; c.doOutput = true
            c.setRequestProperty("Content-Type", "application/json")
            c.connectTimeout = 10000; c.readTimeout = 15000
            c.outputStream.use {
                it.write(("{\"region\":\"cn\",\"aid\":1768,\"needFid\":false,\"service\":\"www.ixigua.com\"," +
                        "\"migrate_info\":{\"ticket\":\"\",\"source\":\"node\"},\"cbUrlProtocol\":\"https\",\"union\":true}").toByteArray())
            }
            c.responseCode
            return c.headerFields["Set-Cookie"].orEmpty().firstNotNullOfOrNull { Regex("ttwid=([^;]+)").find(it)?.groupValues?.get(1) } ?: ""
        } finally {
            c.disconnect()
        }
    }

    private fun douyinItem(url: String): JSONObject {
        val vid = Regex("/video/(\\d+)").find(url)!!.groupValues[1]
        repeat(2) {
            val c = URL("https://www.iesdouyin.com/share/video/$vid/").openConnection() as HttpURLConnection
            val html = try {
                c.setRequestProperty("User-Agent", MOBILE_UA)
                c.setRequestProperty("Cookie", "ttwid=" + ttwid())
                c.connectTimeout = 10000; c.readTimeout = 20000
                c.inputStream.use { it.readBytes().toString(Charsets.UTF_8) }
            } finally {
                c.disconnect()
            }
            val m = Regex("window\\._ROUTER_DATA\\s*=\\s*(\\{.*?\\})\\s*</script>", RegexOption.DOT_MATCHES_ALL).find(html) ?: return@repeat
            val loader = JSONObject(m.groupValues[1]).optJSONObject("loaderData") ?: return@repeat
            for (k in loader.keys()) {
                val items = loader.optJSONObject(k)?.optJSONObject("videoInfoRes")?.optJSONArray("item_list")
                if (items != null && items.length() > 0) {
                    val item = items.getJSONObject(0)
                    if (item.optJSONArray("images")?.let { it.length() > 0 } == true) throw ApiException("这是抖音图集，不是视频")
                    return item
                }
            }
        }
        throw ApiException("抖音解析失败（作品可能已删除或设为私密）")
    }

    // ---------- 其他平台：yt-dlp ----------
    private fun reachable(netloc: String): Boolean {
        val i = netloc.lastIndexOf(':')
        val (h, p) = if (i > 0 && netloc.substring(i + 1).all { it.isDigit() }) netloc.substring(0, i) to netloc.substring(i + 1).toInt() else netloc to 443
        return runCatching { Socket().use { it.connect(InetSocketAddress(h, p), 4000) }; true }.getOrDefault(false)
    }

    private suspend fun info(ctx: Context, url: String): JSONObject = coroutineScope {
        infoCache[url]?.let { (t, j) -> if (System.currentTimeMillis() - t < 600_000) return@coroutineScope j }
        init(ctx)
        val req = YoutubeDLRequest(url).apply {
            addOption("-J"); addOption("--no-playlist"); addOption("--no-warnings")
            addOption("--socket-timeout", "15")
        }
        val r = YoutubeDL.getInstance().execute(req)
        val j = JSONObject(r.out)
        // B站 PCDN 节点有时连不上，先剔除
        val fmts = j.optJSONArray("formats") ?: JSONArray()
        val hosts = (0 until fmts.length()).mapNotNull { runCatching { URL(fmts.getJSONObject(it).optString("url")).authority }.getOrNull() }.toSet()
        val ok = hosts.map { h -> async(Dispatchers.IO) { h to reachable(h) } }.awaitAll().toMap()
        val good = JSONArray()
        for (i in 0 until fmts.length()) {
            val f = fmts.getJSONObject(i)
            if (ok[runCatching { URL(f.optString("url")).authority }.getOrNull()] == true) good.put(f)
        }
        if (fmts.length() > 0 && good.length() == 0) throw ApiException("视频服务器全部连不上，稍后再试")
        j.put("formats", good)
        infoCache[url] = System.currentTimeMillis() to j
        j
    }

    private fun shortSide(f: JSONObject): Int {
        val w = f.optInt("width", 0); val h = f.optInt("height", 0)
        return if (w > 0 && h > 0) min(w, h) else max(w, h)
    }

    private fun hasVideo(f: JSONObject) = f.optString("vcodec", "none").let { it != "none" && it != "null" && it.isNotEmpty() }
    private fun hasAudio(f: JSONObject) = f.optString("acodec", "none").let { it != "none" && it != "null" && it.isNotEmpty() }

    private fun capFormats(fmts: List<JSONObject>, cap: Int?): List<JSONObject> {
        if (cap == null) return fmts
        val keep = fmts.filter { !hasVideo(it) || shortSide(it) == 0 || shortSide(it) <= cap }
        return if (keep.any { hasVideo(it) }) keep else fmts
    }

    private fun fsize(f: JSONObject, dur: Double): Double {
        val n = f.optDouble("filesize", 0.0).takeIf { it > 0 } ?: f.optDouble("filesize_approx", 0.0)
        if (n > 0) return n
        val tbr = f.optDouble("tbr", 0.0)
        return if (tbr > 0 && dur > 0) tbr * 1000 / 8 * dur else 0.0
    }

    private fun mb(n: Double) = if (n > 0) "约 ${max(1L, (n / 1e6).roundToLong())}MB" else ""

    /** 近似 yt-dlp 对 FORMAT 的选择：优先 H.264 + m4a，其次 mp4，最后任意 */
    private fun pick(fmts: List<JSONObject>): List<JSONObject>? {
        val score = compareBy<JSONObject>({ shortSide(it) }, { it.optDouble("tbr", 0.0) })
        val vids = fmts.filter { hasVideo(it) }
        val auds = fmts.filter { hasAudio(it) && !hasVideo(it) }
        val m4a = auds.filter { it.optString("ext") == "m4a" }.maxByOrNull { it.optDouble("abr", it.optDouble("tbr", 0.0)) }
        val anyA = auds.maxByOrNull { it.optDouble("abr", it.optDouble("tbr", 0.0)) }
        fun withAudio(v: JSONObject?, a: JSONObject?) = v?.let { if (hasAudio(it)) listOf(it) else a?.let { x -> listOf(it, x) } }
        val avc = vids.filter { it.optString("vcodec").startsWith("avc") }
        return withAudio(avc.maxWithOrNull(score), m4a)
            ?: avc.filter { hasAudio(it) && it.optString("ext") == "mp4" }.maxWithOrNull(score)?.let { listOf(it) }
            ?: withAudio(vids.filter { it.optString("ext") == "mp4" }.maxWithOrNull(score), m4a)
            ?: vids.filter { hasAudio(it) && it.optString("ext") == "mp4" }.maxWithOrNull(score)?.let { listOf(it) }
            ?: withAudio(vids.maxWithOrNull(score), anyA)
            ?: fmts.maxWithOrNull(score)?.let { listOf(it) }
    }

    /** options：清晰度菜单（高到低，带预估大小）；audio：「仅音频」的说明，null = 这个平台不支持 */
    data class Prepared(val url: String, val options: List<String>, val duration: Double, val audio: String? = null)

    private fun douyinPlay(uri: String, ratio: String) = "https://aweme.snssdk.com/aweme/v1/play/?video_id=$uri&ratio=$ratio&line=0"

    /** 抖音各清晰度的真实大小（HEAD 请求，拿不到就不显示） */
    private suspend fun douyinSizes(uri: String): Map<String, Long> = coroutineScope {
        listOf("1080p", "720p", "540p", "360p").map { r ->
            async(Dispatchers.IO) {
                r to runCatching {
                    val c = URL(douyinPlay(uri, r)).openConnection() as HttpURLConnection
                    try {
                        c.requestMethod = "HEAD"; c.setRequestProperty("User-Agent", MOBILE_UA)
                        c.connectTimeout = 6000; c.readTimeout = 6000
                        if (c.responseCode == 200 && c.contentType?.contains("video") == true) c.contentLengthLong else 0L
                    } finally { c.disconnect() }
                }.getOrDefault(0L)
            }
        }.awaitAll().toMap()
    }

    /** 解析链接，返回清晰度菜单（带预估大小） */
    suspend fun options(ctx: Context, text: String): Prepared = withContext(Dispatchers.IO) {
        val link = extractLink(text) ?: throw ApiException("没有找到链接，请先复制分享链接")
        val url = normalize(resolve(link))
        if (isDouyin(url)) {
            val item = douyinItem(url)
            val dur = item.optJSONObject("video")?.optDouble("duration", 0.0)?.div(1000) ?: 0.0
            val uri = item.optJSONObject("video")?.optJSONObject("play_addr")?.optString("uri").orEmpty()
            val sizes = if (uri.isNotEmpty()) douyinSizes(uri) else emptyMap()
            val out = mutableListOf<String>()
            val seen = HashSet<Long>()
            for ((label, r) in listOf("原画 1080p" to "1080p", "720p" to "720p", "540p" to "540p", "360p" to "360p")) {
                val n = sizes[r] ?: 0L
                if (n > 0 && !seen.add(n)) continue   // 没有这一档时服务器会给同一个文件
                out += label + (if (n > 0) " · " + mb(n.toDouble()) else "")
            }
            return@withContext Prepared(url, out, dur)
        }
        val j = info(ctx, url)
        val dur = j.optDouble("duration", 0.0)
        val fa = j.optJSONArray("formats") ?: JSONArray()
        val fmts = (0 until fa.length()).map { fa.getJSONObject(it) }
        val out = mutableListOf<String>()
        val seen = HashSet<Int>()
        for ((q, cap) in listOf("best" to null, "1080" to 1080, "720" to 720, "480" to 480, "360" to 360)) {
            val parts = pick(capFormats(fmts, cap)) ?: continue
            val h = parts.maxOf { shortSide(it) }
            if (h == 0 || !seen.add(h)) continue
            val size = parts.sumOf { fsize(it, dur) }
            out += (if (q == "best") "原画 ${h}p" else "${h}p") + (if (size > 0) " · " + mb(size) else "")
        }
        val a = fmts.filter { hasAudio(it) && !hasVideo(it) }.maxByOrNull { it.optDouble("abr", it.optDouble("tbr", 0.0)) }
        val audio = a?.let { "仅音频 " + (if (it.optString("ext") == "m4a") "M4A" else it.optString("ext").uppercase()) +
                (fsize(it, dur).takeIf { n -> n > 0 }?.let { n -> " · " + mb(n) } ?: "") }
        Prepared(url, out.ifEmpty { listOf("原画") }, dur, audio)
    }

    fun capOf(label: String): Int? {
        if (label.startsWith("原画")) return null
        val h = Regex("(\\d+)p").find(label)?.groupValues?.get(1)?.toInt() ?: return null
        return listOf(360, 480, 720, 1080).firstOrNull { h <= it }
    }

    fun jobDir(ctx: Context, jobId: String) = File(ctx.cacheDir, "dl/$jobId")

    /** 暂停：结束 yt-dlp 进程（协程那边会被取消），已下的部分留在 jobDir，继续时接着下 */
    fun stop(jobId: String) { runCatching { YoutubeDL.getInstance().destroyProcessById(jobId) } }

    /** 下载并存入相册，返回 (标题, 相册 uri)。同一个 jobId 再调用 = 断点续传 */
    suspend fun download(ctx: Context, url: String, label: String, audio: Boolean, jobId: String,
                         progress: (String) -> Unit): Pair<String, String> = withContext(Dispatchers.IO) {
        val cap = capOf(label)
        val dir = jobDir(ctx, jobId).apply { mkdirs() }
        if (isDouyin(url)) {
            val item = douyinItem(url)
            val uri = item.getJSONObject("video").getJSONObject("play_addr").getString("uri")
            val title = item.optString("desc").ifBlank { "douyin" }
            val f = File(dir, "douyin.mp4")
            val rf = File(dir, "ratio")
            // 续传必须用同一档清晰度
            val ratios = if (rf.exists() && f.length() > 0) listOf(rf.readText())
                else when (cap) { 360 -> listOf("360p", "540p"); 480 -> listOf("540p", "360p"); 720 -> listOf("720p", "540p"); else -> listOf("1080p", "720p") }
            var last: Exception? = null
            for (r in ratios) {
                val c = URL(douyinPlay(uri, r)).openConnection() as HttpURLConnection
                try {
                    val have = if (f.exists()) f.length() else 0L
                    c.setRequestProperty("User-Agent", MOBILE_UA)
                    if (have > 0) c.setRequestProperty("Range", "bytes=$have-")
                    c.connectTimeout = 10000; c.readTimeout = 30000
                    if (c.responseCode != 416) {
                        if (c.contentType?.contains("video") != true) throw ApiException("不是视频")
                        rf.writeText(r)
                        val append = c.responseCode == 206
                        val total = (if (append) have else 0L) + c.contentLengthLong
                        var got = if (append) have else 0L
                        c.inputStream.use { inp ->
                            FileOutputStream(f, append).use { out ->
                                val buf = ByteArray(1 shl 16)
                                var lastP = 0L
                                while (true) {
                                    coroutineContext.ensureActive()
                                    val n = inp.read(buf)
                                    if (n < 0) break
                                    out.write(buf, 0, n); got += n
                                    if (total > 0 && got - lastP > 256 * 1024) { lastP = got; progress("${(got * 100 / total).toInt().coerceIn(0, 99)}%") }
                                }
                            }
                        }
                    }
                    progress("存入相册")
                    val saved = f.inputStream().use { saveToGallery(ctx, title, it, f.length(), "mp4") {} }
                    dir.deleteRecursively()
                    return@withContext title to saved
                } catch (e: kotlinx.coroutines.CancellationException) {
                    throw e
                } catch (e: Exception) {
                    last = e
                } finally {
                    c.disconnect()
                }
            }
            throw ApiException("抖音下载失败：${last?.message}")
        }
        val j = info(ctx, url)
        val fa = j.optJSONArray("formats") ?: JSONArray()
        val capped = JSONArray().apply { capFormats((0 until fa.length()).map { fa.getJSONObject(it) }, cap).forEach { put(it) } }
        val jf = File(dir, "info.json")
        jf.writeText(JSONObject(j.toString()).put("formats", if (audio) fa else capped).toString())
        val base = if (audio) "audio" else "video"
        var stream = 0; var last = 0f
        val req = YoutubeDLRequest(emptyList()).apply {
            addOption("--load-info-json", jf.absolutePath)
            if (audio) addOption("-f", "ba[ext=m4a]/ba")
            else { addOption("-f", FORMAT); addOption("--merge-output-format", "mp4") }
            addOption("-o", File(dir, "$base.%(ext)s").absolutePath)
            addOption("--continue"); addOption("-N", "4"); addOption("--no-warnings"); addOption("--socket-timeout", "15")
        }
        coroutineContext.ensureActive()
        try {
            YoutubeDL.getInstance().execute(req, jobId) { p, _, _ ->
                if (p + 50 < last) stream++  // 视频下完开始下音频
                last = p
                val done = if (audio) p else if (stream == 0) p * 0.9f else 90 + p * 0.1f
                progress("${done.toInt().coerceIn(0, 99)}%")
            }
        } catch (e: YoutubeDL.CanceledException) {
            throw kotlinx.coroutines.CancellationException("已暂停")
        }
        coroutineContext.ensureActive()
        val file = dir.listFiles()?.firstOrNull { it.name.startsWith("$base.") && !it.name.endsWith(".part") && !it.name.contains(".f") }
            ?: throw ApiException("下载失败：没有生成文件")
        val title = j.optString("title").ifBlank { j.optString("id", "video") }
        progress("存入相册")
        val saved = file.inputStream().use { saveToGallery(ctx, title, it, file.length(), file.extension) {} }
        dir.deleteRecursively()
        title to saved
    }

    /** 存入相册（视频 → Movies/视频下载，音频 → Music/视频下载），返回 uri */
    fun saveToGallery(ctx: Context, title: String, input: InputStream, total: Long, ext: String, progress: (Float) -> Unit): String {
        val isAudio = ext != "mp4"
        val name = title.take(60).replace(Regex("[/\\\\:*?\"<>|\\n\\r\\t#]"), "_").trim().ifEmpty { "video" } + "." + ext
        val cr = ctx.contentResolver
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, when (ext) { "mp4" -> "video/mp4"; "m4a" -> "audio/mp4"; "mp3" -> "audio/mpeg"; else -> "audio/$ext" })
            put(MediaStore.MediaColumns.RELATIVE_PATH, (if (isAudio) Environment.DIRECTORY_MUSIC else Environment.DIRECTORY_MOVIES) + "/视频下载")
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val coll = if (isAudio) MediaStore.Audio.Media.EXTERNAL_CONTENT_URI else MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        val uri = cr.insert(coll, values) ?: throw ApiException("无法写入相册")
        try {
            cr.openOutputStream(uri)!!.use { out ->
                val buf = ByteArray(1 shl 16)
                var got = 0L; var lastP = 0L
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    out.write(buf, 0, n)
                    got += n
                    if (total > 0 && got - lastP > 512 * 1024) { lastP = got; progress(got.toFloat() / total) }
                }
            }
            values.clear(); values.put(MediaStore.MediaColumns.IS_PENDING, 0)
            cr.update(uri, values, null, null)
        } catch (e: Exception) {
            cr.delete(uri, null, null)
            throw e
        }
        return uri.toString()
    }

    fun friendly(e: Throwable): String {
        val m = (e.message ?: e.toString()).trim().lines().lastOrNull { it.isNotBlank() } ?: "出错了"
        return when {
            "Unsupported URL" in m -> "不支持这个链接"
            "No video formats" in m -> "这条笔记没有视频（可能是图文笔记）"
            else -> m.replace(Regex("^ERROR:\\s*(\\[[^]]+]\\s*)?"), "").takeLast(300)
        }
    }
}
