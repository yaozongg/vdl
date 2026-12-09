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

到 [Releases](https://github.com/yaozongg/vdl/releases/latest) 下载：

| 平台 | 文件 | 安装 |
|---|---|---|
| 安卓 10+ | `vdl-android.apk` | 直接点开安装（允许「安装未知来源应用」） |
| iPhone（iOS 15+） | `vdl-ios.ipa` | 用 [TrollStore](https://github.com/opa334/TrollStore) 安装。如果启动闪退，是签名问题：先用签名工具（如 appsdupm3）重新签名再安装 |

装好后点右上角 ⚙️ 设置，填写：

- **Mac 地址**：Mac 的局域网 IP（在外面可通过 WireGuard 连回家）或 Tailscale IP
- **令牌**：Mac 上 `~/vdl-server/token.txt` 的内容

用法：在抖音 / 小红书 / B站等 App 里「分享 → 视频下载」，或复制链接后打开 App 自动识别 → 选清晰度（带预估大小）→ Mac 下载，App 显示进度 → 自动存入相册。

> 发布版不内置令牌和地址。自己编译时 `ios/build.sh`、安卓 `gradle assembleRelease` 会从本机读取并写进 App，这样编出的安装包不要外传。

## 功能

- **Mac App**：Dock 上的小窗口，打开时自动读取剪贴板里的链接，选清晰度后下载；支持把链接拖进窗口
- **iPhone 快捷指令**：在 App 里「分享 → 视频下载」，弹出带预估大小的清晰度菜单（如「720p · 约 65MB」），Mac 后台下载后存入相册
- **清晰度**：原画 / 1080p / 720p / 480p / 压缩（用 Mac 硬件编码压到 540p，约 4MB/分钟，适合发微信）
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

## 许可

[MIT](LICENSE)
