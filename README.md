# vdl · 视频下载

在 Mac 上自建的视频下载小工具：复制分享链接，一键下载成 mp4。iPhone / 安卓手机上通过 App 或快捷指令让 Mac 代为下载，完成后自动存入相册。

支持：抖音、小红书、B站、YouTube、X、Instagram、TikTok（底层是 [yt-dlp](https://github.com/yt-dlp/yt-dlp)，抖音走免登录的手机分享页）。

## 支持的平台

手机 App 和 Mac 端只负责收发链接，真正解析和下载的是 Mac 上的下载服务（[yt-dlp](https://github.com/yt-dlp/yt-dlp) + 单独写的抖音解析），所以各端能下的平台完全一样。

**已实测**

| 平台 | 说明 |
|---|---|
| 抖音 | 无水印，最高 1080p，短链也能识别 |
| 小红书 | 视频笔记（图文笔记没有视频） |
| B站 | 最高 1080p（更高画质需要大会员登录，暂未配置） |
| YouTube | 普通视频、Shorts，最高 1080p（选 H.264 编码，手机兼容性好） |
| X（推特） | 推文里的视频 |
| Instagram | Reels |
| TikTok | 部分视频有地区限制 |

**理论上也支持（未逐一测试）**：yt-dlp 支持一千多个网站，比如微博、西瓜视频、Vimeo、Twitch（回放和剪辑）、Reddit、Facebook、Dailymotion、SoundCloud（音频）等，分享链接给它大多能直接用。

**不支持**

- 付费正版平台的加密内容（Netflix、Disney+、爱奇艺 / 腾讯视频 / 优酷会员内容等，有 DRM）
- 需要登录才能看的内容（私密视频、仅粉丝可见、B站大会员画质等）
- 正在进行中的直播

## 手机 App

两部手机都是「**先在手机本机下载，失败再交给 Mac**」：在家在外都能直接下，不开 VPN、Mac 关机也能用；YouTube、「压缩 540p」以及本机下载失败的视频自动交给 Mac。

| 平台 | 版本 | 本机下载 | 说明 |
|---|---|---|---|
| 安卓 10+ | 视频下载 | 内置 yt-dlp（Python + ffmpeg + QuickJS） | 支持的平台和 Mac 一样，YouTube 也能本机下 |
| iPhone | 视频下载（完整版） | 内置 Python 3.13 + yt-dlp，音视频用系统 AVFoundation 无损合并 | 抖音、小红书、B站、X、Instagram、TikTok；YouTube 交给 Mac |
| iPhone | 视频下载国内 | Swift 原生解析，0.3MB | 只做抖音、小红书、B站（B站未登录最高 480p，更高清交给 Mac）；可和完整版同时安装 |

设置里可以关掉「优先在手机本机下载」，改为全部交给 Mac。

**手机 App 的操作**（安卓、iPhone 相同）：

- **先选再下**：解析后选「视频 MP4」或「仅音频」，清晰度带预估大小，默认 720p（不默认原画），点「下载」才开始
- **暂停 / 继续**：点一下下载中的任务暂停，再点从断点接着下；App 被关掉后任务变成「已暂停」，可继续
- **长按或左右滑**：播放、发送、删除视频（相册里的文件一起删除）、删除记录（保留文件）
- **发送**：安卓依次为 微信好友、朋友圈、视频号、抖音、快手、小红书、B站、钉钉、企业微信、飞书、QQ、微博、更多（只显示装了的）；朋友圈、视频号、B站不接收别的 App 发来的视频，会打开对应 App 并提示从相册选。iPhone 用系统分享面板
- **顶部状态**：第一行是手机当前网络（Wi-Fi / 移动数据 / VPN，下载都直连平台），第二行是 Mac 备用的连接方式（局域网 / VPN / Tailscale / 未连接）
- 本机失败转给 Mac 的任务，记录里会写明原因

**给朋友用的安卓独立版**：`VDL_STANDALONE=1 gradle assembleRelease`，只在手机本机下载，没有 Mac 地址、令牌等设置，装好就能用（可与自用版同时安装）。微信会把 `.apk` 改名为 `.apk.1`：让对方「用其他应用打开 → 安装器」，或在文件管理里去掉 `.1`。

### 安装

- **安卓**：直接安装 APK（允许「安装未知来源应用」）。
- **iPhone（TrollStore）**：用 **appsdump3** 签名后安装，否则启动闪退。不要用隔空投送（iOS 会直接交给 TrollStore 安装、跳过签名），用 LocalSend 传到手机再用 appsdump3 打开。Mac 上可以直接发送：`python3 tools/localsend.py <ipa> [手机IP]`（手机上 LocalSend 要开着）。

### 连接 Mac（可选）

点右上角 ⚙️ 设置，填写：

- **Mac 地址**：Mac 的局域网 IP（在外面可通过 WireGuard 连回家）或 Tailscale IP
- **令牌**：Mac 上 `~/vdl-server/token.txt` 的内容

> 发布版不内置令牌和地址。自己编译时 `ios/build.sh`、安卓 `gradle assembleRelease` 会从本机读取并写进 App，这样编出的安装包不要外传。

### 自己编译 iPhone 版

```bash
# 完整版需要 BeeWare 的 Python iOS 包，解压到 ios-tools/python
mkdir -p ios-tools/python && curl -L https://github.com/beeware/Python-Apple-support/releases/download/3.13-b19/Python-3.13-iOS-support.b19.tar.gz | tar -xz -C ios-tools/python
ios/build.sh                 # 完整版 → VideoDownloader.ipa
VARIANT=cn ios/build.sh      # 国内版 → VideoDownloader-CN.ipa
```

## 功能

- **Mac App**：Dock 上的小窗口，打开时自动读取剪贴板里的链接，选清晰度后下载；支持把链接拖进窗口
- **iPhone 快捷指令**：在 App 里「分享 → 视频下载」，弹出带预估大小的清晰度菜单（如「720p · 约 65MB」），Mac 后台下载后存入相册
- **清晰度**：原画 / 1080p / 720p / 480p / 360p（手机 App）/ 仅音频（手机 App）/ 压缩（用 Mac 硬件编码压到 540p，约 4MB/分钟，适合发微信）
- **终端命令**：`vdl <链接>`，不带参数时读剪贴板
- 自动展开短链（v.douyin.com、xhslink.com、b23.tv 等），分享文字里夹着链接也能识别
- 优先下载 H.264 + AAC，iOS 相册可以直接保存

## 工作方式

```
手机 App / iPhone 快捷指令 ──(局域网 / WireGuard / Tailscale)──┐
Mac App / 快捷键 / 终端 vdl ──────┤──> server.py（本机 HTTP 服务，端口 8765）──> yt-dlp / 抖音解析 ──> mp4
```

服务只监听局域网和 Tailscale 地址，并且每个请求都要带 `token.txt` 里的随机 token。

## 安装

需要：Apple Silicon Mac（macOS 14+）、Homebrew；iPhone 用的话还需要在 Mac 和手机上都装 [Tailscale](https://tailscale.com)。

```bash
brew install python ffmpeg node
git clone https://github.com/yaozongg/vdl.git ~/vdl-server
cd ~/vdl-server && ./install.sh
```

`install.sh` 会：创建虚拟环境并安装 yt-dlp、生成随机 token、注册开机自启的服务（launchd）、编译并安装「视频下载.app」、生成 Mac 和 iPhone 的快捷指令。

> 项目目前假定放在 `~/vdl-server`。

详细用法见 [使用说明.md](使用说明.md)。

## 文件

| 文件 | 作用 |
|---|---|
| `server.py` | 下载服务 |
| `vdl` | 终端命令，Mac App 和 Mac 快捷指令都调用它 |
| `app/` | Mac App（SwiftUI），`build.sh` 编译 |
| `ios/` | iPhone App（SwiftUI + 分享扩展），`build.sh` 编译成 IPA；`PUBLIC=1` 编译不含令牌的发布版 |
| `android/` | 安卓 App（Kotlin + Jetpack Compose），`gradle assembleRelease`；`VDL_PUBLIC=1` 编译发布版 |
| `ios/Transfer.swift` | iPhone 可暂停、断点续传的下载器（两个版本共用） |
| `android/.../Media.kt` | 安卓已下载视频的播放、发送、相册查找 |
| `ios/py/` | iPhone 完整版内置 Python 的桥接（C）、入口脚本和打包脚本 |
| `phone/vdl_local.py` | 手机本机下载逻辑（iPhone 内置 Python 和 a-Shell 共用） |
| `shortcut/build_local.py` | 生成 a-Shell 快捷指令「视频下载-本机」（备用方案） |
| `tools/localsend.py` | 从 Mac 通过 LocalSend 把文件发到手机 |
| `shortcut/build.py` | 生成 iPhone 快捷指令（会把你的 token 和地址写进去，生成的文件不要外传） |
| `shortcut/build_mac.py` | 生成 Mac 快捷指令 |
| `launchd/` | 开机自启配置模板 |

## 常见问题

平台改了接口导致解析失败时，先更新 yt-dlp：

```bash
~/vdl-server/venv/bin/pip install -U yt-dlp
```

## 声明

仅供个人学习、保存自己有权保存的内容。请遵守各平台的用户协议和当地法律，尊重创作者版权，不要用于批量抓取或再分发。

## 请我喝杯咖啡

觉得好用的话，可以微信扫码赞赏（随喜，不强求）☕

<img src="docs/donate.png" width="220" alt="微信赞赏码">

## 许可

[MIT](LICENSE)
