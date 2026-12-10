package local.vdl

import android.Manifest
import android.app.Application
import android.app.NotificationChannel
import android.app.NotificationManager
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.viewModels
import androidx.compose.foundation.background
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectHorizontalDragGestures
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.text.font.FontWeight
import android.widget.Toast
import kotlin.math.abs
import kotlin.math.roundToInt
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.*
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.util.UUID

// MARK: 数据

sealed class JobState {
    data class Waiting(val progress: String) : JobState()   // 下载中
    data class Transferring(val p: Float) : JobState()      // 从 Mac 传到手机
    data class Paused(val progress: String) : JobState()
    data object Saved : JobState()
    data class Failed(val msg: String) : JobState()
}

data class Job(
    val id: String = UUID.randomUUID().toString(),
    val link: String,
    val quality: String,
    val platform: String,
    val title: String = "",
    val state: JobState = JobState.Waiting(""),
    val engine: String = "",   // 本机 / Mac（独立版为空 = 本机）
    val url: String = "",      // 本机下载用的解析后链接（暂停后继续要用）
    val audio: Boolean = false,
    val uri: String = "",      // 相册里的文件
    val note: String = "",     // 本机失败转 Mac 时的原因
) {
    val active get() = state is JobState.Waiting || state is JobState.Transferring
    val local get() = engine != "Mac"
}

/** 清晰度标签里的数字，比如「720p · 约 40MB」→ 720 */
fun heightOf(label: String) = Regex("(\\d+)p").find(label)?.groupValues?.get(1)?.toIntOrNull() ?: 0

class Model(app: Application) : AndroidViewModel(app) {
    private val prefs = app.getSharedPreferences("vdl", Context.MODE_PRIVATE)

    var input by mutableStateOf("")
    var options by mutableStateOf(listOf<String>())
    var audioOption by mutableStateOf<String?>(null)   // 「仅音频」选项，null = 不支持
    var selQuality by mutableStateOf("")
    var selAudio by mutableStateOf(false)
    private var optionsFor = ""
    var loading by mutableStateOf(false)
    var error by mutableStateOf<String?>(null)
    var toast by mutableStateOf<String?>(null)
    val jobs = mutableStateListOf<Job>()
    var online by mutableStateOf<Boolean?>(null)
    var host by mutableStateOf(prefs.getString("host", "") ?: "")
        private set
    var token by mutableStateOf(prefs.getString("token", "") ?: "")
        private set
    private val tasks = HashMap<String, kotlinx.coroutines.Job>()

    init {
        Api.override = host
        Api.tokenOverride = token
        runCatching {
            val a = JSONArray(prefs.getString("history", "[]"))
            for (i in 0 until a.length()) {
                val o = a.getJSONObject(i)
                val st = when {
                    o.optString("st") == "paused" -> JobState.Paused(o.optString("prog"))
                    o.optBoolean("ok") -> JobState.Saved
                    else -> JobState.Failed(o.optString("err"))
                }
                jobs.add(Job(o.getString("id"), o.getString("link"), o.getString("quality"), o.getString("platform"),
                    o.optString("title"), st, o.optString("engine"), o.optString("url"), o.optBoolean("audio"), o.optString("uri"), o.optString("note")))
            }
        }
        // 后台准备本机下载引擎（首次要解压 Python），顺便按需更新 yt-dlp
        viewModelScope.launch(kotlinx.coroutines.Dispatchers.IO) {
            runCatching { Local.init(app) }
            Local.maybeUpdate(app)
        }
    }

    var localFirst by mutableStateOf(prefs.getBoolean("localFirst", true))
        private set
    fun saveLocalFirst(v: Boolean) { localFirst = v; prefs.edit().putBoolean("localFirst", v).apply() }
    var optionsFrom by mutableStateOf("")   // 当前菜单来自 本机 / Mac
    private var prepared: Local.Prepared? = null

    /** 下载中的本机任务存成「已暂停」，App 被关掉后还能继续 */
    private fun persist() {
        val a = JSONArray()
        jobs.take(80).forEach {
            val o = JSONObject().put("id", it.id).put("link", it.link).put("quality", it.quality).put("platform", it.platform)
                .put("title", it.title).put("engine", it.engine).put("url", it.url).put("audio", it.audio).put("uri", it.uri).put("note", it.note)
            when (val s = it.state) {
                JobState.Saved -> o.put("ok", true)
                is JobState.Failed -> o.put("err", s.msg)
                is JobState.Paused -> o.put("st", "paused").put("prog", s.progress)
                is JobState.Waiting -> if (it.local && it.url.isNotEmpty()) o.put("st", "paused").put("prog", s.progress) else o.put("err", "下载被中断（App 被关闭）")
                is JobState.Transferring -> o.put("err", "下载被中断（App 被关闭）")
            }
            a.put(o)
        }
        prefs.edit().putString("history", a.toString()).apply()
    }

    fun saveSettings(h: String, t: String) {
        host = h.trim(); token = t.trim()
        Api.override = host; Api.tokenOverride = token; Api.active = null
        prefs.edit().putString("host", host).putString("token", token).apply()
    }

    fun checkServer() = viewModelScope.launch { online = Api.discover() != null; macHost = Api.active }

    // ---------- 顶部状态：手机现在连的是什么网络、Mac 经什么路线能用 ----------
    var net by mutableStateOf(Net())
        private set
    var macHost by mutableStateOf<String?>(null)
        private set

    data class Net(val wifi: Boolean = false, val cell: Boolean = false, val vpn: Boolean = false, val up: Boolean = true)

    private fun readNet(): Net {
        val cm = getApplication<Application>().getSystemService(android.net.ConnectivityManager::class.java)
        val c = cm.getNetworkCapabilities(cm.activeNetwork) ?: return Net(up = false)
        // 开着 VPN 时，底层网络要从所有网络里找
        val all = cm.allNetworks.mapNotNull { cm.getNetworkCapabilities(it) }
        fun has(t: Int) = c.hasTransport(t) || all.any { it.hasTransport(t) && !it.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN) }
        return Net(wifi = has(android.net.NetworkCapabilities.TRANSPORT_WIFI),
            cell = has(android.net.NetworkCapabilities.TRANSPORT_CELLULAR) && !has(android.net.NetworkCapabilities.TRANSPORT_WIFI),
            vpn = all.any { it.hasTransport(android.net.NetworkCapabilities.TRANSPORT_VPN) })
    }

    init {
        net = readNet()
        val cm = app.getSystemService(android.net.ConnectivityManager::class.java)
        cm.registerDefaultNetworkCallback(object : android.net.ConnectivityManager.NetworkCallback() {
            override fun onCapabilitiesChanged(n: android.net.Network, c: android.net.NetworkCapabilities) = changed()
            override fun onLost(n: android.net.Network) = changed()
            fun changed() {
                viewModelScope.launch {
                    val now = readNet()
                    if (now != net) { net = now; Api.active = null; online = null; checkServer() }
                }
            }
        })
    }

    /** 第一行：下载走的网络 */
    val netText get() = when {
        !net.up -> "没有网络"
        net.wifi -> "Wi-Fi" + (if (net.vpn) " + VPN" else "") + " · 本机直连"
        net.cell -> "移动数据" + (if (net.vpn) " + VPN" else "") + " · 本机直连（耗流量）"
        else -> "已联网" + (if (net.vpn) " + VPN" else "")
    }

    /** 第二行：Mac（压缩、手机下载失败时备用）经什么路线能用 */
    val macText get() = when (online) {
        null -> "Mac 备用：检查中"
        false -> "Mac 备用：未连接"
        true -> "Mac 备用：" + when {
            macHost?.startsWith("100.") == true -> "Tailscale"
            net.vpn && !net.wifi -> "VPN"
            else -> "局域网"
        }
    }

    /** 收到分享或粘贴的文字 */
    fun receive(text: String) {
        if (extractLink(text) == null || extractLink(text) == extractLink(input)) return
        input = text
        loadOptions()
    }

    fun clearOptions() { options = emptyList(); audioOption = null; selAudio = false }

    /** 默认选 720p 及以下里最清楚的一档，不默认原画 */
    private fun defaultPick(list: List<String>): String {
        val plain = list.filter { !it.startsWith("压缩") }
        return plain.filter { !it.startsWith("原画") && heightOf(it) in 1..720 }.maxByOrNull { heightOf(it) }
            ?: plain.lastOrNull() ?: list.firstOrNull() ?: ""
    }

    private fun applyOptions(list: List<String>) {
        options = list
        if (selQuality !in list) selQuality = defaultPick(list)
    }

    fun loadOptions() {
        val text = input.trim()
        if (extractLink(text) == null) {
            error = if (text.isEmpty()) null else "没有找到链接，请粘贴分享链接或分享文字"
            clearOptions(); return
        }
        loading = true; error = null; clearOptions(); selQuality = ""
        viewModelScope.launch {
            val errs = mutableListOf<String>()
            try {
                val engines = if (BuildConfig.STANDALONE) listOf("本机") else if (localFirst) listOf("本机", "Mac") else listOf("Mac", "本机")
                for (engine in engines) {
                    try {
                        if (engine == "本机") {
                            val p = Local.options(getApplication(), text)
                            prepared = p
                            applyOptions(p.options)
                            audioOption = p.audio
                            if (!BuildConfig.STANDALONE) addMacCompress(p.duration)
                        } else {
                            val r = Api.text("/options", listOf("url" to text), 90000)
                            online = true; macHost = Api.active
                            if (r.startsWith("错误")) throw ApiException(r.removePrefix("错误："))
                            applyOptions(r.lines().filter { it.isNotBlank() })
                        }
                        optionsFor = text; optionsFrom = engine
                        return@launch
                    } catch (e: Exception) {
                        errs += (if (BuildConfig.STANDALONE) "" else "$engine：") + (if (engine == "本机") Local.friendly(e) else friendly(e))
                    }
                }
                error = errs.joinToString("\n")
            } finally {
                loading = false
            }
        }
    }

    /** 本机菜单里追加「压缩」：压缩交给 Mac 的硬件编码（手机上压缩又慢又费电） */
    private fun addMacCompress(dur: Double) {
        viewModelScope.launch {
            if (Api.discover() != null) {
                online = true; macHost = Api.active
                val size = if (dur > 0) " · 约 ${maxOf(1, Math.round(dur * 564000 / 8 / 1e6))}MB" else ""
                if (options.isNotEmpty() && options.none { it.startsWith("压缩") }) options = options + "压缩 540p$size（Mac 压缩）"
            }
        }
    }

    fun start() {
        val audio = selAudio && audioOption != null
        val quality = if (audio) audioOption!! else selQuality.ifEmpty { return }
        val text = optionsFor
        val useLocal = optionsFrom == "本机" && !quality.startsWith("压缩")
        val job = Job(link = text, quality = quality, platform = platformName(text),
            engine = if (BuildConfig.STANDALONE) "" else if (useLocal) "本机" else "Mac",
            url = if (useLocal) prepared?.url.orEmpty() else "", audio = audio)
        jobs.add(0, job)
        clearOptions(); input = ""
        if (useLocal) runLocal(job.id)
        else tasks[job.id] = viewModelScope.launch { macDownload(job.id, text, quality); persist() }
        persist()
    }

    private fun runLocal(id: String) {
        val j = jobs.firstOrNull { it.id == id } ?: return
        val task = viewModelScope.launch {
            try {
                val (title, uri) = Local.download(getApplication(), j.url, j.quality, j.audio, id) { s ->
                    viewModelScope.launch { update(id) { if (it.state is JobState.Waiting) it.copy(state = JobState.Waiting(s)) else it } }
                }
                update(id) { it.copy(title = title, uri = uri, state = JobState.Saved) }
                notify("✅ 已保存到相册", title)
            } catch (e: kotlinx.coroutines.CancellationException) {
                throw e   // 暂停 / 删除：状态已在 pause()/remove() 里改好
            } catch (e: Exception) {
                val m = Local.friendly(e)
                if (BuildConfig.STANDALONE || j.audio || Api.discover() == null) {
                    update(id) { it.copy(state = JobState.Failed(if (BuildConfig.STANDALONE) m else "本机下载失败：$m")) }
                    notify("下载失败", m)
                } else {
                    update(id) { it.copy(engine = "Mac", note = "本机失败转 Mac：$m", state = JobState.Waiting("本机失败，改用 Mac")) }
                    macDownload(id, j.link, j.quality)
                }
            } finally {
                if (tasks[id] === coroutineContext[kotlinx.coroutines.Job]) tasks.remove(id)
            }
            persist()
        }
        tasks[id] = task
    }

    private suspend fun macDownload(id: String, text: String, quality: String) {
        try {
            val jid = Api.text("/start", listOf("q" to quality, "url" to text))
            var st = "pending"
            while (st.startsWith("pending")) {
                delay(1500)
                st = Api.text("/status", listOf("id" to jid), 20000)
                update(id) { it.copy(state = JobState.Waiting(st.removePrefix("pending").trim())) }
            }
            if (st != "ready") throw ApiException(st.removePrefix("error:"))
            update(id) { it.copy(state = JobState.Transferring(0f)) }
            val (title, uri) = Api.saveToGallery(getApplication(), jid) { p ->
                viewModelScope.launch { update(id) { it.copy(state = JobState.Transferring(p)) } }
            }
            update(id) { it.copy(title = title, uri = uri, state = JobState.Saved) }
            notify("✅ 已保存到相册", title)
        } catch (e: kotlinx.coroutines.CancellationException) {
            throw e
        } catch (e: Exception) {
            val m = friendly(e)
            update(id) { it.copy(state = JobState.Failed(m)) }
            notify("下载失败", m)
        }
    }

    // ---------- 暂停 / 继续 / 删除 ----------

    fun pause(id: String) {
        val j = jobs.firstOrNull { it.id == id } ?: return
        if (!j.active) return
        if (!j.local || j.url.isEmpty()) { toast = "Mac 下载的任务不能暂停"; return }
        tasks.remove(id)?.cancel()
        Local.stop(id)
        update(id) { it.copy(state = JobState.Paused((it.state as? JobState.Waiting)?.progress.orEmpty())) }
        persist()
    }

    fun resume(id: String) {
        val j = jobs.firstOrNull { it.id == id } ?: return
        if (j.local && j.url.isNotEmpty()) {
            update(id) { it.copy(state = JobState.Waiting((it.state as? JobState.Paused)?.progress ?: "")) }
            runLocal(id)
        } else {   // Mac 任务失败后重试：重新解析
            input = j.link; loadOptions()
        }
    }

    fun toggle(id: String) {
        val j = jobs.firstOrNull { it.id == id } ?: return
        if (j.active) pause(id) else if (j.state is JobState.Paused) resume(id)
    }

    /** 只删记录（和没下完的临时文件），相册里的视频保留 */
    fun remove(id: String) {
        tasks.remove(id)?.cancel()
        Local.stop(id)
        Local.jobDir(getApplication(), id).deleteRecursively()
        jobs.removeAll { it.id == id }
        persist()
    }

    private var pendingDelete: String? = null

    /** 删除相册里的视频和记录。返回非空 = 需要用户在系统弹窗里确认（重装 App 后旧视频不归本 App 管） */
    fun deleteVideo(j: Job): android.content.IntentSender? {
        val ctx = getApplication<Application>()
        val uri = Media.find(ctx, j)
        if (uri != null) {
            try {
                ctx.contentResolver.delete(uri, null, null)
            } catch (e: SecurityException) {
                pendingDelete = j.id
                return if (Build.VERSION.SDK_INT >= 30) android.provider.MediaStore.createDeleteRequest(ctx.contentResolver, listOf(uri)).intentSender
                else (e as? android.app.RecoverableSecurityException)?.userAction?.actionIntent?.intentSender
                    ?: run { toast = "没有权限删除，请到相册里手动删除"; null }
            }
        }
        remove(j.id)
        toast = "已删除"
        return null
    }

    fun deleteConfirmed(ok: Boolean) {
        val id = pendingDelete ?: return
        pendingDelete = null
        if (ok) { remove(id); toast = "已删除" }
    }

    private fun update(id: String, f: (Job) -> Job) {
        val i = jobs.indexOfFirst { it.id == id }
        if (i >= 0) jobs[i] = f(jobs[i])
    }

    fun clearHistory() {
        jobs.removeAll { it.state is JobState.Saved || it.state is JobState.Failed }
        persist()
    }

    private fun friendly(e: Exception) = when (e) {
        is ApiException -> e.message ?: "出错了"
        is java.io.IOException -> Api.OFFLINE
        else -> e.message ?: e.toString()
    }

    private fun notify(title: String, body: String) {
        val ctx = getApplication<Application>()
        if (MainActivity.visible) return
        if (Build.VERSION.SDK_INT >= 33 &&
            ContextCompat.checkSelfPermission(ctx, Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) return
        val nm = ctx.getSystemService(NotificationManager::class.java)
        nm.createNotificationChannel(NotificationChannel("vdl", "下载完成", NotificationManager.IMPORTANCE_DEFAULT))
        nm.notify(body.hashCode(), NotificationCompat.Builder(ctx, "vdl")
            .setSmallIcon(android.R.drawable.stat_sys_download_done).setContentTitle(title).setContentText(body)
            .setAutoCancel(true).build())
    }
}

// MARK: 界面

class MainActivity : ComponentActivity() {
    private val model: Model by viewModels()

    companion object { @Volatile var visible = false }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()
        handle(intent)
        if (Build.VERSION.SDK_INT >= 33) requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        setContent {
            val scheme = if (isSystemInDarkTheme()) darkColorScheme() else lightColorScheme()
            MaterialTheme(colorScheme = scheme) { Screen(model) }
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        handle(intent)
    }

    private fun handle(i: Intent?) {
        if (i?.action == Intent.ACTION_SEND) {
            val t = listOfNotNull(i.getStringExtra(Intent.EXTRA_SUBJECT), i.getStringExtra(Intent.EXTRA_TEXT)).joinToString(" ")
            model.receive(t)
        }
    }

    override fun onResume() { super.onResume(); visible = true; model.checkServer() }
    override fun onPause() { super.onPause(); visible = false }

    // 安卓 10+ 只有获得焦点后才能读剪贴板
    override fun onWindowFocusChanged(hasFocus: Boolean) {
        super.onWindowFocusChanged(hasFocus)
        if (hasFocus) readClipboard()?.let { model.receive(it) }
    }

    fun readClipboard(): String? {
        val cm = getSystemService(ClipboardManager::class.java)
        return cm.primaryClip?.takeIf { it.itemCount > 0 }?.getItemAt(0)?.coerceToText(this)?.toString()
    }
}

@Composable
fun isSystemInDarkTheme() = androidx.compose.foundation.isSystemInDarkTheme()

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun Screen(m: Model) {
    val ctx = LocalContext.current
    var settings by remember { mutableStateOf(false) }
    var menuFor by remember { mutableStateOf<String?>(null) }
    var confirmDelete by remember { mutableStateOf<String?>(null) }
    val deleter = rememberLauncherForActivityResult(ActivityResultContracts.StartIntentSenderForResult()) {
        m.deleteConfirmed(it.resultCode == android.app.Activity.RESULT_OK)
    }
    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Column {
                        Text("视频下载")
                        Row(verticalAlignment = Alignment.CenterVertically) {
                            Box(Modifier.size(8.dp).clip(CircleShape).background(if (m.net.up) Color(0xFF34C759) else Color.Red))
                            Spacer(Modifier.width(5.dp))
                            Text(m.netText, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.outline)
                        }
                        if (!BuildConfig.STANDALONE) Row(verticalAlignment = Alignment.CenterVertically) {
                            Box(Modifier.size(8.dp).clip(CircleShape).background(
                                when (m.online) { null -> Color.Gray; true -> Color(0xFF34C759); false -> Color(0xFFFF9500) }))
                            Spacer(Modifier.width(5.dp))
                            Text(m.macText, style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.outline)
                        }
                    }
                },
                actions = { if (!BuildConfig.STANDALONE) IconButton(onClick = { settings = true }) { Icon(Icons.Default.Settings, "设置") } },
                expandedHeight = if (BuildConfig.STANDALONE) 72.dp else 88.dp,
            )
        },
    ) { pad ->
        LazyColumn(Modifier.padding(pad).fillMaxSize(), contentPadding = PaddingValues(16.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)) {
            item {
                OutlinedTextField(
                    value = m.input, onValueChange = { m.input = it }, modifier = Modifier.fillMaxWidth(),
                    placeholder = { Text("粘贴分享链接或分享文字") }, maxLines = 4,
                    keyboardOptions = KeyboardOptions(imeAction = ImeAction.Go),
                    keyboardActions = KeyboardActions(onGo = { m.loadOptions() }),
                )
                Spacer(Modifier.height(8.dp))
                Row(verticalAlignment = Alignment.CenterVertically) {
                    OutlinedButton(onClick = {
                        (ctx as? MainActivity)?.readClipboard()?.let { m.input = it; m.loadOptions() }
                    }) { Icon(Icons.Default.Add, null); Spacer(Modifier.width(4.dp)); Text("粘贴") }
                    Spacer(Modifier.weight(1f))
                    if (m.input.isNotEmpty()) TextButton(onClick = { m.input = ""; m.clearOptions(); m.error = null }) { Text("清空") }
                    Button(onClick = { m.loadOptions() }, enabled = m.input.isNotBlank() && !m.loading) {
                        Icon(Icons.Default.Search, null); Spacer(Modifier.width(4.dp)); Text("解析")
                    }
                }
                Text("在抖音、小红书、B站等 App 里点「分享 → 视频下载」，或复制链接后打开本 App 自动识别",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.outline,
                    modifier = Modifier.padding(top = 6.dp))
            }
            if (m.loading) item {
                Row(verticalAlignment = Alignment.CenterVertically) {
                    CircularProgressIndicator(Modifier.size(20.dp), strokeWidth = 2.dp)
                    Spacer(Modifier.width(10.dp)); Text("正在解析…")
                }
            }
            m.error?.let { e -> item {
                Card(colors = CardDefaults.cardColors(containerColor = MaterialTheme.colorScheme.errorContainer)) {
                    Row(Modifier.padding(14.dp)) { Icon(Icons.Default.Warning, null); Spacer(Modifier.width(8.dp)); Text(e) }
                }
            } }
            if (m.options.isNotEmpty()) item { OptionsCard(m) }
            if (m.jobs.isNotEmpty()) {
                item {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("下载记录", style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
                        TextButton(onClick = { m.clearHistory() }) { Text("清空记录") }
                    }
                }
                items(m.jobs, key = { it.id }) { j ->
                    JobRow(j, onTap = {
                        when {
                            j.active || j.state is JobState.Paused -> m.toggle(j.id)
                            j.state == JobState.Saved -> Media.play(ctx, j)
                            else -> menuFor = j.id
                        }
                    }, onMenu = { menuFor = j.id })
                }
                item {
                    Text("点按：暂停/继续/播放　长按或左右滑：更多",
                        style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.outline)
                }
            }
        }
    }
    if (settings) SettingsDialog(m) { settings = false }
    m.jobs.firstOrNull { it.id == menuFor }?.let { j ->
        JobMenu(m, j, close = { menuFor = null }, askDelete = { confirmDelete = it; menuFor = null })
    }
    m.jobs.firstOrNull { it.id == confirmDelete }?.let { j ->
        AlertDialog(
            onDismissRequest = { confirmDelete = null },
            title = { Text(if (j.audio) "删除音频？" else "删除视频？") },
            text = { Text("「${j.title.ifEmpty { j.platform + " 视频" }}」会同时从手机${if (j.audio) "音乐" else "相册"}里删除，不能恢复。") },
            confirmButton = {
                TextButton(onClick = {
                    confirmDelete = null
                    m.deleteVideo(j)?.let { deleter.launch(IntentSenderRequest.Builder(it).build()) }
                }) { Text("删除", color = Color.Red) }
            },
            dismissButton = { TextButton(onClick = { confirmDelete = null }) { Text("取消") } },
        )
    }
    LaunchedEffect(m.toast) {
        m.toast?.let { Toast.makeText(ctx, it, Toast.LENGTH_SHORT).show(); m.toast = null }
    }
}

/** 解析完成后：选格式和清晰度，默认 720p（不默认原画），确认后才下载 */
@Composable
fun OptionsCard(m: Model) {
    Card(Modifier.fillMaxWidth()) {
        Column(Modifier.padding(14.dp)) {
            Text(if (BuildConfig.STANDALONE) "下载选项" else "下载选项（${if (m.optionsFrom == "本机") "手机本机下载" else "Mac 下载"}）",
                style = MaterialTheme.typography.titleSmall)
            if (m.audioOption != null) {
                Row(Modifier.padding(top = 8.dp), horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    FilterChip(selected = !m.selAudio, onClick = { m.selAudio = false }, label = { Text("视频 MP4") })
                    FilterChip(selected = m.selAudio, onClick = { m.selAudio = true }, label = { Text("仅音频") })
                }
            }
            if (m.selAudio && m.audioOption != null) {
                Row(Modifier.fillMaxWidth().padding(top = 4.dp), verticalAlignment = Alignment.CenterVertically) {
                    RadioButton(selected = true, onClick = {})
                    Text(m.audioOption!!)
                }
            } else {
                Text("清晰度越高文件越大", style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.outline,
                    modifier = Modifier.padding(top = 6.dp))
                m.options.forEach { o ->
                    Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(8.dp)).clickable { m.selQuality = o },
                        verticalAlignment = Alignment.CenterVertically) {
                        RadioButton(selected = o == m.selQuality, onClick = { m.selQuality = o })
                        Text(o)
                    }
                }
            }
            val chosen = if (m.selAudio && m.audioOption != null) m.audioOption!! else m.selQuality
            Button(onClick = { m.start() }, enabled = chosen.isNotEmpty(), modifier = Modifier.fillMaxWidth().padding(top = 8.dp)) {
                Icon(Icons.Default.KeyboardArrowDown, null); Spacer(Modifier.width(4.dp))
                Text("下载 " + chosen.substringBefore("（"), maxLines = 1, overflow = TextOverflow.Ellipsis)
            }
        }
    }
}

/** 长按或左右滑动任务弹出的菜单 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun JobMenu(m: Model, j: Job, close: () -> Unit, askDelete: (String) -> Unit) {
    val ctx = LocalContext.current
    val targets = remember { Media.installed(ctx) }
    ModalBottomSheet(onDismissRequest = close) {
        Column(Modifier.padding(horizontal = 20.dp).padding(bottom = 28.dp)) {
            Text(j.title.ifEmpty { j.platform + " 视频" }, style = MaterialTheme.typography.titleMedium, maxLines = 2, overflow = TextOverflow.Ellipsis)
            Spacer(Modifier.height(8.dp))
            @Composable fun Item(icon: @Composable () -> Unit, text: String, color: Color = Color.Unspecified, onClick: () -> Unit) {
                Row(Modifier.fillMaxWidth().clip(RoundedCornerShape(10.dp)).clickable { onClick() }.padding(vertical = 13.dp, horizontal = 4.dp),
                    verticalAlignment = Alignment.CenterVertically) {
                    Box(Modifier.size(26.dp), contentAlignment = Alignment.Center) { icon() }
                    Spacer(Modifier.width(14.dp)); Text(text, color = color)
                }
            }
            when {
                j.active -> Item({ PauseIcon() }, "暂停下载") { m.pause(j.id); close() }
                j.state is JobState.Paused -> Item({ Icon(Icons.Default.PlayArrow, null) }, "继续下载") { m.resume(j.id); close() }
                j.state is JobState.Failed -> Item({ Icon(Icons.Default.Refresh, null) }, "重新下载") { m.resume(j.id); close() }
            }
            if (j.state == JobState.Saved) {
                Item({ Icon(Icons.Default.PlayArrow, null) }, "播放") { Media.play(ctx, j); close() }
                Text("发送到", style = MaterialTheme.typography.labelLarge, color = MaterialTheme.colorScheme.outline,
                    modifier = Modifier.padding(top = 8.dp, bottom = 6.dp))
                Row(Modifier.fillMaxWidth().horizontalScroll(androidx.compose.foundation.rememberScrollState()),
                    horizontalArrangement = Arrangement.spacedBy(4.dp)) {
                    targets.forEach { t ->
                        ShareTarget(t.name, remember(t.pkg) { Media.icon(ctx, t.pkg) }) { Media.send(ctx, j, t); close() }
                    }
                    ShareTarget("更多", null) { Media.send(ctx, j, null); close() }
                }
                if (targets.isEmpty()) Text("没装微信、QQ 等聊天 App，可点「更多」用系统分享",
                    style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.outline, modifier = Modifier.padding(top = 4.dp))
                Spacer(Modifier.height(8.dp))
                Item({ Icon(Icons.Default.Delete, null, tint = Color.Red) },
                    if (j.audio) "删除音频" else "删除视频", Color.Red) { askDelete(j.id) }
                Item({ Icon(Icons.Default.Close, null) }, "删除记录") {
                    m.remove(j.id); m.toast = "已删除记录"; close()
                }
            } else {
                Item({ Icon(Icons.Default.Delete, null, tint = Color.Red) }, if (j.active || j.state is JobState.Paused) "删除任务" else "删除记录", Color.Red) {
                    m.remove(j.id); close()
                }
            }
        }
    }
}

@Composable
fun ShareTarget(name: String, icon: android.graphics.Bitmap?, onClick: () -> Unit) {
    Column(Modifier.width(62.dp).clip(RoundedCornerShape(10.dp)).clickable { onClick() }.padding(vertical = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally) {
        if (icon != null) Image(icon.asImageBitmap(), name, Modifier.size(44.dp))
        else Box(Modifier.size(44.dp).clip(CircleShape).background(MaterialTheme.colorScheme.secondaryContainer),
            contentAlignment = Alignment.Center) { Icon(Icons.Default.Share, null) }
        Text(name, style = MaterialTheme.typography.labelSmall, maxLines = 1, modifier = Modifier.padding(top = 4.dp))
    }
}

@Composable
fun PauseIcon(size: Int = 14, color: Color = MaterialTheme.colorScheme.onSurface) {
    Row(horizontalArrangement = Arrangement.spacedBy((size / 5).dp)) {
        repeat(2) { Box(Modifier.size((size / 3).dp, size.dp).background(color, RoundedCornerShape(1.dp))) }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
fun JobRow(j: Job, onTap: () -> Unit, onMenu: () -> Unit) {
    var dx by remember { mutableFloatStateOf(0f) }
    val limit = with(androidx.compose.ui.platform.LocalDensity.current) { 90.dp.toPx() }
    Card(Modifier.fillMaxWidth()
        .offset { IntOffset(dx.roundToInt(), 0) }
        .pointerInput(j.id) {
            detectHorizontalDragGestures(
                onDragEnd = { if (abs(dx) > limit * 0.6f) onMenu(); dx = 0f },
                onDragCancel = { dx = 0f },
            ) { change, d -> change.consume(); dx = (dx + d).coerceIn(-limit, limit) }
        }
        .clip(CardDefaults.shape)
        .combinedClickable(onClick = onTap, onLongClick = onMenu)) {
        Row(Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(28.dp), contentAlignment = Alignment.Center) {
                when (val s = j.state) {
                    is JobState.Waiting -> {
                        val p = s.progress.removeSuffix("%").toFloatOrNull()
                        if (p != null) CircularProgressIndicator(progress = { p / 100 }, modifier = Modifier.size(24.dp), strokeWidth = 2.dp)
                        else CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                        if (j.local) PauseIcon(8, MaterialTheme.colorScheme.primary)
                    }
                    is JobState.Transferring -> CircularProgressIndicator(progress = { s.p }, modifier = Modifier.size(22.dp), strokeWidth = 2.dp)
                    is JobState.Paused -> Icon(Icons.Default.PlayArrow, "继续", tint = MaterialTheme.colorScheme.primary)
                    JobState.Saved -> Icon(Icons.Default.CheckCircle, null, tint = Color(0xFF34C759))
                    is JobState.Failed -> Icon(Icons.Default.Close, null, tint = Color.Red)
                }
            }
            Spacer(Modifier.width(12.dp))
            Column(Modifier.weight(1f)) {
                Text(j.title.ifEmpty { j.platform + (if (j.audio) " 音频" else " 视频") }, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val head = listOf(j.platform, j.quality.substringBefore(" ·").substringBefore("（"), j.engine).filter { it.isNotEmpty() }.joinToString(" · ")
                val (detail, color) = when (val s = j.state) {
                    is JobState.Waiting -> "$head · 下载中 ${s.progress}" + (if (j.note.isNotEmpty()) "\n${j.note}" else "") to MaterialTheme.colorScheme.outline
                    is JobState.Transferring -> "$head · 传到手机 ${(s.p * 100).toInt()}%" to MaterialTheme.colorScheme.outline
                    is JobState.Paused -> "$head · 已暂停 ${s.progress}" to MaterialTheme.colorScheme.primary
                    JobState.Saved -> "$head · 已存入${if (j.audio) "音乐" else "相册"}" + (if (j.note.isNotEmpty()) "\n${j.note}" else "") to MaterialTheme.colorScheme.outline
                    is JobState.Failed -> s.msg to Color.Red
                }
                Text(detail, style = MaterialTheme.typography.bodySmall, color = color, maxLines = 3)
            }
            IconButton(onClick = onMenu) { Icon(Icons.Default.MoreVert, "更多") }
        }
    }
}

@Composable
fun SettingsDialog(m: Model, close: () -> Unit) {
    var host by remember { mutableStateOf(m.host) }
    var token by remember { mutableStateOf(m.token) }
    var result by remember { mutableStateOf("") }
    val scope = rememberCoroutineScope()
    AlertDialog(
        onDismissRequest = close,
        title = { Text("设置") },
        text = {
            Column {
                OutlinedTextField(host, { host = it }, label = { Text("Mac 地址") }, placeholder = { Text("自动") }, singleLine = true)
                OutlinedTextField(token, { token = it }, label = { Text("令牌") }, singleLine = true,
                    placeholder = { Text(if (BuildConfig.TOKEN.isEmpty()) "token.txt 的内容" else "留空使用内置令牌") },
                    visualTransformation = androidx.compose.ui.text.input.PasswordVisualTransformation(),
                    modifier = Modifier.padding(top = 6.dp))
                Text((if (BuildConfig.HOSTS.isEmpty()) "地址填 Mac 的局域网 IP 或 Tailscale IP，例如 192.168.1.10"
                      else "地址留空 = 自动在这些地址里找：${BuildConfig.HOSTS.replace(",", "、")}") +
                      "\n当前使用：${Api.active ?: "未连接"}",
                    style = MaterialTheme.typography.bodySmall, modifier = Modifier.padding(top = 6.dp))
                TextButton(onClick = {
                    m.saveSettings(host, token); result = "连接中…"
                    scope.launch {
                        result = Api.discover()?.let { "✅ 已连接 $it" } ?: "❌ 连不上：确认 Mac 没睡眠；出门时打开 WireGuard 或 Tailscale"
                        m.checkServer()
                    }
                }) { Text("测试连接") }
                if (result.isNotEmpty()) Text(result)
                Row(verticalAlignment = Alignment.CenterVertically, modifier = Modifier.padding(top = 10.dp)) {
                    Column(Modifier.weight(1f)) {
                        Text("优先在手机本机下载")
                        Text("不经过 Mac，更快也不用 VPN；失败或选「压缩」时自动交给 Mac",
                            style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.outline)
                    }
                    Switch(checked = m.localFirst, onCheckedChange = { m.saveLocalFirst(it) })
                }
            }
        },
        confirmButton = { TextButton(onClick = { m.saveSettings(host, token); close() }) { Text("完成") } },
    )
}
