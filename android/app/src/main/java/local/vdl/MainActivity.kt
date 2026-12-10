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
import androidx.compose.foundation.clickable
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
    data class Waiting(val progress: String) : JobState()   // Mac 正在下载
    data class Transferring(val p: Float) : JobState()      // 传到手机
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
    val engine: String = "",   // 本机 / Mac
)

class Model(app: Application) : AndroidViewModel(app) {
    private val prefs = app.getSharedPreferences("vdl", Context.MODE_PRIVATE)

    var input by mutableStateOf("")
    var options by mutableStateOf(listOf<String>())
    private var optionsFor = ""
    var loading by mutableStateOf(false)
    var error by mutableStateOf<String?>(null)
    val jobs = mutableStateListOf<Job>()
    var online by mutableStateOf<Boolean?>(null)
    var host by mutableStateOf(prefs.getString("host", "") ?: "")
        private set
    var token by mutableStateOf(prefs.getString("token", "") ?: "")
        private set

    init {
        Api.override = host
        Api.tokenOverride = token
        runCatching {
            val a = JSONArray(prefs.getString("history", "[]"))
            for (i in 0 until a.length()) {
                val o = a.getJSONObject(i)
                jobs.add(Job(o.getString("id"), o.getString("link"), o.getString("quality"), o.getString("platform"),
                    o.optString("title"), if (o.optBoolean("ok")) JobState.Saved else JobState.Failed(o.optString("err")),
                    o.optString("engine")))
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

    private fun persist() {
        val a = JSONArray()
        jobs.filter { it.state is JobState.Saved || it.state is JobState.Failed }.take(50).forEach {
            a.put(JSONObject().put("id", it.id).put("link", it.link).put("quality", it.quality).put("platform", it.platform)
                .put("title", it.title).put("engine", it.engine).put("ok", it.state is JobState.Saved).put("err", (it.state as? JobState.Failed)?.msg ?: ""))
        }
        prefs.edit().putString("history", a.toString()).apply()
    }

    fun saveSettings(h: String, t: String) {
        host = h.trim(); token = t.trim()
        Api.override = host; Api.tokenOverride = token; Api.active = null
        prefs.edit().putString("host", host).putString("token", token).apply()
    }

    fun checkServer() = viewModelScope.launch { online = Api.discover() != null }

    /** 收到分享或粘贴的文字 */
    fun receive(text: String) {
        if (extractLink(text) == null || extractLink(text) == extractLink(input)) return
        input = text
        loadOptions()
    }

    fun loadOptions() {
        val text = input.trim()
        if (extractLink(text) == null) {
            error = if (text.isEmpty()) null else "没有找到链接，请粘贴分享链接或分享文字"
            options = emptyList(); return
        }
        loading = true; error = null; options = emptyList()
        viewModelScope.launch {
            val errs = mutableListOf<String>()
            try {
                val engines = if (BuildConfig.STANDALONE) listOf("本机") else if (localFirst) listOf("本机", "Mac") else listOf("Mac", "本机")
                for (engine in engines) {
                    try {
                        if (engine == "本机") {
                            val p = Local.options(getApplication(), text)
                            prepared = p
                            options = p.options
                            if (!BuildConfig.STANDALONE) addMacCompress(p.duration)
                        } else {
                            val r = Api.text("/options", listOf("url" to text), 90000)
                            online = true
                            if (r.startsWith("错误")) throw ApiException(r.removePrefix("错误："))
                            options = r.lines().filter { it.isNotBlank() }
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
                online = true
                val size = if (dur > 0) " · 约 ${maxOf(1, Math.round(dur * 564000 / 8 / 1e6))}MB" else ""
                if (options.isNotEmpty() && options.none { it.startsWith("压缩") }) options = options + "压缩 540p$size（Mac 压缩）"
            }
        }
    }

    fun start(quality: String) {
        val text = optionsFor
        val useLocal = optionsFrom == "本机" && !quality.startsWith("压缩")
        val job = Job(link = text, quality = quality, platform = platformName(text),
            engine = if (BuildConfig.STANDALONE) "" else if (useLocal) "本机" else "Mac")
        jobs.add(0, job)
        options = emptyList(); input = ""
        val p = prepared
        viewModelScope.launch {
            if (useLocal && p != null) {
                try {
                    val title = Local.download(getApplication(), p.url, quality) { s ->
                        viewModelScope.launch { update(job.id) { it.copy(state = JobState.Waiting(s)) } }
                    }
                    update(job.id) { it.copy(title = title, state = JobState.Saved) }
                    notify("✅ 已保存到相册", title)
                    persist(); return@launch
                } catch (e: Exception) {
                    val m = Local.friendly(e)
                    if (BuildConfig.STANDALONE || Api.discover() == null) {
                        update(job.id) { it.copy(state = JobState.Failed(if (BuildConfig.STANDALONE) m else "本机下载失败：$m")) }
                        notify("下载失败", m); persist(); return@launch
                    }
                    update(job.id) { it.copy(engine = "Mac", state = JobState.Waiting("本机失败，改用 Mac")) }
                }
            }
            macDownload(job, text, quality)
            persist()
        }
    }

    private suspend fun macDownload(job: Job, text: String, quality: String) {
            try {
                val jid = Api.text("/start", listOf("q" to quality, "url" to text))
                var st = "pending"
                while (st.startsWith("pending")) {
                    delay(1500)
                    st = Api.text("/status", listOf("id" to jid), 20000)
                    update(job.id) { it.copy(state = JobState.Waiting(st.removePrefix("pending").trim())) }
                }
                if (st != "ready") throw ApiException(st.removePrefix("error:"))
                update(job.id) { it.copy(state = JobState.Transferring(0f)) }
                val title = Api.saveToGallery(getApplication(), jid) { p ->
                    viewModelScope.launch { update(job.id) { it.copy(state = JobState.Transferring(p)) } }
                }
                update(job.id) { it.copy(title = title, state = JobState.Saved) }
                notify("✅ 已保存到相册", title)
            } catch (e: Exception) {
                val m = friendly(e)
                update(job.id) { it.copy(state = JobState.Failed(m)) }
                notify("下载失败", m)
            }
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
    Scaffold(
        topBar = {
            TopAppBar(
                title = {
                    Column {
                        Text("视频下载")
                        if (BuildConfig.STANDALONE) Text("抖音 · 小红书 · B站 · 微博 · 西瓜 · AcFun",
                            style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.outline)
                        else Row(verticalAlignment = Alignment.CenterVertically) {
                            Box(Modifier.size(8.dp).clip(CircleShape).background(
                                when (m.online) { null -> Color.Gray; true -> Color(0xFF34C759); false -> Color.Red }))
                            Spacer(Modifier.width(5.dp))
                            Text(when (m.online) { null -> "检查中"; true -> "Mac 已连接"; false -> "Mac 未连接" },
                                style = MaterialTheme.typography.labelSmall, color = MaterialTheme.colorScheme.outline)
                        }
                    }
                },
                actions = { if (!BuildConfig.STANDALONE) IconButton(onClick = { settings = true }) { Icon(Icons.Default.Settings, "设置") } },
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
                    if (m.input.isNotEmpty()) TextButton(onClick = { m.input = ""; m.options = emptyList(); m.error = null }) { Text("清空") }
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
            if (m.options.isNotEmpty()) {
                item { Text(if (BuildConfig.STANDALONE) "选择清晰度" else "选择清晰度（${if (m.optionsFrom == "本机") "手机本机下载" else "Mac 下载"}）", style = MaterialTheme.typography.titleSmall) }
                items(m.options) { o ->
                    Card(Modifier.fillMaxWidth().clickable { m.start(o) }) {
                        Row(Modifier.padding(16.dp), verticalAlignment = Alignment.CenterVertically) {
                            Text(o, Modifier.weight(1f))
                            Icon(Icons.Default.KeyboardArrowDown, null, tint = MaterialTheme.colorScheme.primary)
                        }
                    }
                }
            }
            if (m.jobs.isNotEmpty()) {
                item {
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Text("下载记录", style = MaterialTheme.typography.titleSmall, modifier = Modifier.weight(1f))
                        TextButton(onClick = { m.clearHistory() }) { Text("清空") }
                    }
                }
                items(m.jobs, key = { it.id }) { JobRow(it) }
            }
        }
    }
    if (settings) SettingsDialog(m) { settings = false }
}

@Composable
fun JobRow(j: Job) {
    Card(Modifier.fillMaxWidth()) {
        Row(Modifier.padding(14.dp), verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(28.dp), contentAlignment = Alignment.Center) {
                when (val s = j.state) {
                    is JobState.Waiting -> CircularProgressIndicator(Modifier.size(22.dp), strokeWidth = 2.dp)
                    is JobState.Transferring -> CircularProgressIndicator(progress = { s.p }, modifier = Modifier.size(22.dp), strokeWidth = 2.dp)
                    JobState.Saved -> Icon(Icons.Default.CheckCircle, null, tint = Color(0xFF34C759))
                    is JobState.Failed -> Icon(Icons.Default.Close, null, tint = Color.Red)
                }
            }
            Spacer(Modifier.width(12.dp))
            Column {
                Text(j.title.ifEmpty { j.platform + " 视频" }, maxLines = 1, overflow = TextOverflow.Ellipsis)
                val head = listOf(j.platform, j.quality.substringBefore(" ·"), j.engine).filter { it.isNotEmpty() }.joinToString(" · ")
                val (detail, color) = when (val s = j.state) {
                    is JobState.Waiting -> "$head · 下载中 ${s.progress}" to MaterialTheme.colorScheme.outline
                    is JobState.Transferring -> "$head · 传到手机 ${(s.p * 100).toInt()}%" to MaterialTheme.colorScheme.outline
                    JobState.Saved -> "$head · 已存入相册" to MaterialTheme.colorScheme.outline
                    is JobState.Failed -> s.msg to Color.Red
                }
                Text(detail, style = MaterialTheme.typography.bodySmall, color = color, maxLines = 3)
            }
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
