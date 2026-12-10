package local.vdl

import android.content.ContentValues
import android.content.Context
import android.os.Environment
import android.provider.MediaStore
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.withContext
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLDecoder
import java.net.URLEncoder

class ApiException(msg: String) : Exception(msg)

/** 和 Mac 上的下载服务通信 */
object Api {
    var override: String = ""          // 设置里手动填的地址
    var tokenOverride: String = ""     // 设置里手动填的令牌
    val token: String get() = tokenOverride.trim().ifEmpty { BuildConfig.TOKEN }
    @Volatile var active: String? = null  // 当前能连上的地址

    /** 候选：家里局域网 IP（出门经 WireGuard）、Tailscale（备用） */
    val candidates: List<String>
        get() = if (override.isNotBlank()) listOf(override.trim())
        else BuildConfig.HOSTS.split(",").map { it.trim() }.filter { it.isNotEmpty() }

    private fun enc(s: String) = URLEncoder.encode(s, "UTF-8")

    fun url(host: String, path: String, q: List<Pair<String, String>> = emptyList()): URL {
        val query = (listOf("token" to token) + q).joinToString("&") { "${it.first}=${enc(it.second)}" }
        return URL("http://$host:8765$path?$query")
    }

    private fun get(u: URL, timeoutMs: Int): String {
        val c = u.openConnection() as HttpURLConnection
        c.connectTimeout = minOf(timeoutMs, 6000)
        c.readTimeout = timeoutMs
        try {
            val code = c.responseCode
            val body = (if (code == 200) c.inputStream else c.errorStream)?.use { it.readBytes().toString(Charsets.UTF_8) }.orEmpty().trim()
            if (code != 200) throw ApiException(body.ifEmpty { "服务器返回 $code" })
            return body
        } finally {
            c.disconnect()
        }
    }

    /** 同时 ping 所有候选地址，用最先响应的 */
    suspend fun discover(): String? = coroutineScope {
        val tries = candidates.map { h ->
            async(Dispatchers.IO) { runCatching { if (get(url(h, "/ping"), 5000) == "ok") h else null }.getOrNull() }
        }
        var found: String? = null
        val pending = tries.toMutableList()
        while (pending.isNotEmpty() && found == null) {
            val (d, r) = select { pending.forEach { d -> d.onAwait { d to it } } }
            pending.remove(d)
            found = r
        }
        pending.forEach { it.cancel() }
        active = found
        found
    }

    suspend fun text(path: String, q: List<Pair<String, String>> = emptyList(), timeoutMs: Int = 60000): String {
        if (candidates.isEmpty() || token.isEmpty()) throw ApiException(SETUP)
        if (active == null && discover() == null) throw ApiException(OFFLINE)
        return withContext(Dispatchers.IO) {
            try {
                get(url(active!!, path, q), timeoutMs)
            } catch (e: IOException) {
                // 网络变了（比如离开家），换个地址再试一次
                discover() ?: throw ApiException(OFFLINE)
                get(url(active!!, path, q), timeoutMs)
            }
        }
    }

    /** 下载成品视频并存入相册（Movies/视频下载），返回 (标题, 相册里的 uri) */
    suspend fun saveToGallery(ctx: Context, jobId: String, progress: (Float) -> Unit): Pair<String, String> = withContext(Dispatchers.IO) {
        val c = url(active ?: throw ApiException(OFFLINE), "/file", listOf("id" to jobId)).openConnection() as HttpURLConnection
        c.connectTimeout = 8000
        c.readTimeout = 60000
        try {
            if (c.responseCode != 200 || c.contentType?.contains("video") != true) {
                val body = (if (c.responseCode == 200) c.inputStream else c.errorStream)?.use { it.readBytes().toString(Charsets.UTF_8) }.orEmpty()
                throw ApiException(body.ifBlank { "文件下载失败" })
            }
            var title = "video"
            c.getHeaderField("Content-Disposition")?.substringAfter("filename*=UTF-8''", "")?.takeIf { it.isNotEmpty() }?.let {
                title = URLDecoder.decode(it, "UTF-8").removeSuffix(".mp4")
            }
            val name = title.take(60).replace(Regex("[/\\\\:*?\"<>|]"), "_") + ".mp4"
            val total = c.contentLengthLong
            val cr = ctx.contentResolver
            val values = ContentValues().apply {
                put(MediaStore.Video.Media.DISPLAY_NAME, name)
                put(MediaStore.Video.Media.MIME_TYPE, "video/mp4")
                put(MediaStore.Video.Media.RELATIVE_PATH, Environment.DIRECTORY_MOVIES + "/视频下载")
                put(MediaStore.Video.Media.IS_PENDING, 1)
            }
            val uri = cr.insert(MediaStore.Video.Media.EXTERNAL_CONTENT_URI, values) ?: throw ApiException("无法写入相册")
            try {
                cr.openOutputStream(uri)!!.use { out ->
                    c.inputStream.use { inp ->
                        val buf = ByteArray(1 shl 16)
                        var got = 0L
                        var last = 0L
                        while (true) {
                            val n = inp.read(buf)
                            if (n < 0) break
                            out.write(buf, 0, n)
                            got += n
                            if (total > 0 && got - last > 512 * 1024) { last = got; progress(got.toFloat() / total) }
                        }
                    }
                }
                values.clear()
                values.put(MediaStore.Video.Media.IS_PENDING, 0)
                cr.update(uri, values, null, null)
            } catch (e: Exception) {
                cr.delete(uri, null, null)
                throw e
            }
            title to uri.toString()
        } finally {
            c.disconnect()
        }
    }

    const val SETUP = "请先点右上角 ⚙️ 设置，填写 Mac 的地址和令牌（Mac 上 ~/vdl-server/token.txt 的内容）"
    const val OFFLINE = "连不上 Mac：在家请连家里 Wi-Fi；出门请打开 WireGuard（或 Tailscale）；并确认 Mac 没睡眠"
}

fun extractLink(s: String): String? = Regex("""https?://[^\s，。、"'“”）)】]+""").find(s)?.value

fun platformName(s: String): String {
    val l = s.lowercase()
    return listOf(
        "douyin" to "抖音", "xhslink" to "小红书", "xiaohongshu" to "小红书", "bilibili" to "B站", "b23.tv" to "B站",
        "bili2233" to "B站", "youtu" to "YouTube", "x.com" to "X", "twitter" to "X", "instagram" to "Instagram",
        "tiktok" to "TikTok", "weibo" to "微博", "ixigua" to "西瓜视频", "toutiao" to "今日头条", "acfun" to "AcFun",
        "zhihu" to "知乎", "kuaishou" to "快手",
    ).firstOrNull { l.contains(it.first) }?.second ?: "视频"
}
