package local.vdl

import android.content.ActivityNotFoundException
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.graphics.Canvas
import android.net.Uri
import android.provider.MediaStore
import android.widget.Toast

/** 已下载视频：在相册里找到它、播放、发送到聊天 App */
object Media {
    /** 发送目标：只显示手机上装了的 */
    /** guide 非空：这个 App 不接收别的 App 发来的视频，只能打开它并提示操作步骤 */
    data class Target(val name: String, val pkg: String, val cls: String? = null, val guide: String? = null)

    /** 微信好友、朋友圈固定在前，其余按国内日常使用频率排 */
    val TARGETS = listOf(
        Target("微信好友", "com.tencent.mm", "com.tencent.mm.ui.tools.ShareImgUI"),
        Target("朋友圈", "com.tencent.mm", guide = "微信 → 发现 → 朋友圈 → 右上角相机 → 从相册选择"),
        Target("视频号", "com.tencent.mm", guide = "微信 → 发现 → 视频号 → 右上角头像 → 发表视频 → 从相册选择"),
        Target("抖音", "com.ss.android.ugc.aweme", "com.ss.android.ugc.aweme.share.ui.SystemShareNewActivity"),
        Target("快手", "com.smile.gifmaker"),
        Target("小红书", "com.xingin.xhs"),
        Target("B站", "tv.danmaku.bili", guide = "B站 → 底部「+」→ 上传 → 从相册选择"),
        Target("钉钉", "com.alibaba.android.rimet"),
        Target("企业微信", "com.tencent.wework"),
        Target("飞书", "com.ss.android.lark"),
        Target("QQ", "com.tencent.mobileqq", "com.tencent.mobileqq.activity.JumpActivity"),
        Target("微博", "com.sina.weibo", "com.sina.weibo.composerinde.ComposerDispatchActivity"),
    )

    /** 只显示装了、并且能接收视频的 App（比如 B站 App 不接收别人分享的视频，就不显示） */
    fun installed(ctx: Context) = TARGETS.filter { t ->
        val acts = runCatching {
            ctx.packageManager.queryIntentActivities(Intent(Intent.ACTION_SEND).setType("video/mp4").setPackage(t.pkg), 0)
        }.getOrDefault(emptyList())
        if (t.guide != null) ctx.packageManager.getLaunchIntentForPackage(t.pkg) != null
        else acts.isNotEmpty() && (t.cls == null || acts.any { it.activityInfo.name == t.cls })
    }

    fun icon(ctx: Context, pkg: String): Bitmap? = runCatching {
        val d = ctx.packageManager.getApplicationIcon(pkg)
        Bitmap.createBitmap(96, 96, Bitmap.Config.ARGB_8888).also { b ->
            d.setBounds(0, 0, 96, 96); d.draw(Canvas(b))
        }
    }.getOrNull()

    /** 相册里的文件；旧版本的记录没存 uri，按文件名找 */
    fun find(ctx: Context, j: Job): Uri? {
        if (j.uri.isNotEmpty()) {
            val u = Uri.parse(j.uri)
            val ok = runCatching { ctx.contentResolver.query(u, arrayOf(MediaStore.MediaColumns._ID), null, null, null)?.use { it.count > 0 } }.getOrNull()
            return if (ok == true) u else null
        }
        if (j.title.isEmpty()) return null
        val name = j.title.take(60).replace(Regex("[/\\\\:*?\"<>|\\n\\r\\t#]"), "_").trim()
        val coll = MediaStore.Video.Media.EXTERNAL_CONTENT_URI
        return runCatching {
            ctx.contentResolver.query(coll, arrayOf(MediaStore.MediaColumns._ID),
                "${MediaStore.MediaColumns.DISPLAY_NAME} LIKE ? AND ${MediaStore.MediaColumns.RELATIVE_PATH} LIKE ?",
                arrayOf("$name%", "Movies/视频下载%"), "${MediaStore.MediaColumns.DATE_ADDED} DESC")?.use {
                if (it.moveToFirst()) android.content.ContentUris.withAppendedId(coll, it.getLong(0)) else null
            }
        }.getOrNull()
    }

    private fun mime(j: Job) = if (j.audio) "audio/*" else "video/mp4"

    private fun missing(ctx: Context) = Toast.makeText(ctx, "相册里找不到这个文件（可能已被删除）", Toast.LENGTH_LONG).show()

    fun play(ctx: Context, j: Job) {
        val u = find(ctx, j) ?: return missing(ctx)
        try {
            ctx.startActivity(Intent(Intent.ACTION_VIEW).setDataAndType(u, mime(j)).addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
        } catch (e: ActivityNotFoundException) {
            Toast.makeText(ctx, "没有可以播放的 App", Toast.LENGTH_SHORT).show()
        }
    }

    /** t == null：系统分享面板（所有 App） */
    fun send(ctx: Context, j: Job, t: Target?) {
        val u = find(ctx, j) ?: return missing(ctx)
        if (t?.guide != null) {
            // 这些 App 不接收别人发来的视频：打开它，提示从相册选（视频已在相册「视频下载」里）
            ctx.packageManager.getLaunchIntentForPackage(t.pkg)?.let { ctx.startActivity(it) }
            Toast.makeText(ctx, "${t.name}不支持直接发送，请在${t.guide}", Toast.LENGTH_LONG).show()
            return
        }
        val send = Intent(Intent.ACTION_SEND).setType(mime(j)).putExtra(Intent.EXTRA_STREAM, u)
            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        try {
            when {
                t == null -> ctx.startActivity(Intent.createChooser(send, "发送到").addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION))
                t.cls != null -> ctx.startActivity(send.setComponent(ComponentName(t.pkg, t.cls)))
                else -> ctx.startActivity(send.setPackage(t.pkg))
            }
        } catch (e: Exception) {
            // 指定的界面不存在（App 版本不同），退回只限这个 App 的分享
            runCatching { ctx.startActivity(send.setComponent(null).setPackage(t?.pkg)) }
                .onFailure { Toast.makeText(ctx, "${t?.name ?: ""} 不能接收这个文件", Toast.LENGTH_SHORT).show() }
        }
    }
}
