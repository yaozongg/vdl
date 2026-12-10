"""iPhone App 内置 Python 的入口：Swift 通过 pybridge 调 call(func, arg) ，返回 JSON 字符串。

复用 phone/vdl_local.py（和 Mac 上 server.py 同样的解析逻辑）。iOS 上没有 ffmpeg，
所以视频和音频分开下载，由 Swift 用 AVFoundation 合并。
"""
import json, os, re, sys, threading, urllib.request
from concurrent.futures import ThreadPoolExecutor

import vdl_local as v

STATE = {"progress": ""}
PROGRESS = {}   # 每个任务的进度


class _Capture:
    """vdl_local 里的进度用 print 输出，这里截下最后一行给 App 显示"""
    def write(self, s):
        s = s.strip()
        if s:
            STATE["progress"] = s.splitlines()[-1]
        return len(s)

    def flush(self):
        pass


sys.stdout = _Capture()
sys.stderr = _Capture()


CAPS = (("best", None), ("1080", 1080), ("720", 720), ("480", 480), ("360", 360))
AUDIO = "ba[ext=m4a]/ba"
CANCEL = set()


class Cancelled(Exception):
    pass


def _cap_of(label):
    if label.startswith("原画"):
        return None
    m = re.search(r"(\d+)p", label)
    if not m:
        return None
    h = int(m.group(1))
    return next((c for c in (360, 480, 720, 1080) if h <= c), None)


def _douyin_play(uri, ratio):
    return f"https://aweme.snssdk.com/aweme/v1/play/?video_id={uri}&ratio={ratio}&line=0"


def _remote_size(u):
    """只请求第 1 个字节，从 Content-Range 拿总长"""
    try:
        req = urllib.request.Request(u, headers={"User-Agent": v.MOBILE_UA, "Range": "bytes=0-0"})
        with urllib.request.urlopen(req, timeout=8) as r:
            return int((r.headers.get("Content-Range") or "/0").split("/")[-1] or 0)
    except Exception:
        return 0


DOUYIN = (("原画 1080p", ("1080p", "720p")), ("720p", ("720p", "540p")), ("540p", ("540p", "360p")), ("360p", ("360p",)))


def _select(fmts, spec):
    from yt_dlp import YoutubeDL
    ydl = YoutubeDL({"quiet": True, "no_warnings": True})
    try:
        chosen = list(ydl.build_format_selector(spec)({"formats": fmts, "has_merged_format": True,
                                                        "incomplete_formats": False}))
    except Exception:
        chosen = []
    return (chosen[-1].get("requested_formats") or [chosen[-1]]) if chosen else None


def _options(text):
    link = v.extract_url(text)
    if not link:
        raise RuntimeError("没有找到链接，请先复制分享链接")
    url = v.normalize(v.resolve(link))
    if url.startswith("https://www.douyin.com/video/"):
        uri = v.douyin_item(url)["video"]["play_addr"]["uri"]
        with ThreadPoolExecutor(4) as ex:
            sizes = dict(zip(["1080p", "720p", "540p", "360p"],
                             ex.map(lambda r: _remote_size(_douyin_play(uri, r)), ["1080p", "720p", "540p", "360p"])))
        out, seen = [], set()
        for label, ratios in DOUYIN:
            n = sizes.get(ratios[0]) or 0
            if n and n in seen:
                continue   # 没有这一档时服务器给同一个文件
            seen.add(n)
            out.append(label + (" · " + v.mb(n) if n else ""))
        return {"url": url, "options": out, "audio": None}
    info = v.get_info(url)
    dur = info.get("duration") or 0
    fmts = info.get("formats") or []
    out, seen = [], set()
    for q, cap in CAPS:
        parts = _select(v.cap_formats(fmts, cap), v.FORMAT)
        if not parts:
            continue
        h = max(v.short_side(f) for f in parts)
        if not h or h in seen:
            continue
        seen.add(h)
        size = sum(v.fsize(f, dur) for f in parts)
        out.append((f"原画 {h}p" if q == "best" else f"{h}p") + (" · " + v.mb(size) if size else ""))
    audio = None
    a = _select(fmts, AUDIO)
    if a and (a[0].get("vcodec") in (None, "none")):
        n = v.fsize(a[0], dur)
        audio = "仅音频 " + ("M4A" if a[0].get("ext") == "m4a" else (a[0].get("ext") or "").upper()) + (" · " + v.mb(n) if n else "")
    return {"url": url, "options": out or ["原画"], "audio": audio}


def _plan(arg):
    """能直接 HTTP 下载的，返回地址交给 Swift（可暂停、断点续传）；分片格式（m3u8 等）返回 direct=False"""
    a = json.loads(arg)
    url, label, audio = a["url"], a["label"], a.get("audio")
    if url.startswith("https://www.douyin.com/video/"):
        item = v.douyin_item(url)
        uri = item["video"]["play_addr"]["uri"]
        key = label.split(" ·")[0]
        ratios = next((r for l, r in DOUYIN if l == key or l.replace("原画 ", "") == key.replace("原画 ", "")), DOUYIN[0][1])
        return {"direct": True, "title": item.get("desc") or "douyin", "headers": {"User-Agent": v.MOBILE_UA},
                "parts": [{"urls": [_douyin_play(uri, r) for r in ratios], "ext": "mp4"}]}
    info = v.get_info(url)
    fmts = info.get("formats") or []
    parts = _select(fmts, AUDIO) if audio else _select(v.cap_formats(fmts, _cap_of(label)), v.FORMAT)
    if not parts:
        raise RuntimeError("没有可下载的格式")
    title = info.get("title") or info.get("id") or "video"
    if not all(f.get("protocol") in ("http", "https") and f.get("url") for f in parts):
        return {"direct": False, "title": title}
    headers = dict(parts[0].get("http_headers") or {})
    return {"direct": True, "title": title, "headers": headers,
            "parts": [{"urls": [f["url"]], "ext": f.get("ext") or "mp4"} for f in parts]}


def _download(arg):
    """分片格式由 yt-dlp 下载；暂停时在进度回调里中断，.part 文件保留，下次接着下"""
    a = json.loads(arg)
    url, label, out, jid, audio = a["url"], a["label"], a["dir"], a.get("id", ""), a.get("audio")
    os.makedirs(out, exist_ok=True)
    CANCEL.discard(jid)
    PROGRESS[jid] = ""
    from yt_dlp import YoutubeDL
    info = v.get_info(url)
    fmts = info.get("formats") or []
    parts = _select(fmts, AUDIO) if audio else _select(v.cap_formats(fmts, _cap_of(label)), v.FORMAT)
    if not parts:
        raise RuntimeError("没有可下载的格式")
    jf = os.path.join(out, "info.json")
    with open(jf, "w") as fh:
        json.dump(dict(info, formats=fmts), fh)
    files, n = [], len(parts)
    for i, f in enumerate(parts):
        done_files = [os.path.join(out, x) for x in os.listdir(out) if x.startswith(f"part{i}.") and not x.endswith(".part")
                      and not x.endswith(".ytdl")]
        if done_files:
            files.append(done_files[0])
            continue

        def hook(d, i=i):
            if jid in CANCEL:
                raise Cancelled("已暂停")
            total = d.get("total_bytes") or d.get("total_bytes_estimate")
            if d.get("status") == "downloading" and total:
                frac = d.get("downloaded_bytes", 0) / total
                done = frac * 90 if (n > 1 and i == 0) else (90 + frac * 10 if n > 1 else frac * 100)
                PROGRESS[jid] = f"{min(int(done), 99)}%"
        opts = {"format": f["format_id"], "outtmpl": os.path.join(out, f"part{i}.%(ext)s"),
                "quiet": True, "noprogress": True, "no_warnings": True, "noplaylist": True, "fixup": "never",
                "progress_hooks": [hook], "continuedl": True, "concurrent_fragment_downloads": 4,
                "socket_timeout": 15}
        with YoutubeDL(opts) as y:
            y.download_with_info_file(jf)
        if jid in CANCEL:
            raise Cancelled("已暂停")
        got = [os.path.join(out, x) for x in os.listdir(out) if x.startswith(f"part{i}.") and not x.endswith(".part")
               and not x.endswith(".ytdl")]
        if not got:
            raise RuntimeError("下载失败：没有生成文件")
        files.append(got[0])
    os.remove(jf)
    return {"title": info.get("title") or info.get("id") or "video", "files": files}


def call(func, arg):
    try:
        if func == "options":
            r = _options(arg)
        elif func == "download":
            r = _download(arg)
        elif func == "plan":
            r = _plan(arg)
        elif func == "progress":
            r = {"progress": PROGRESS.get(arg, "")}
        elif func == "cancel":
            CANCEL.add(arg)
            r = {}
        elif func == "version":
            import yt_dlp.version
            r = {"python": sys.version.split()[0], "yt_dlp": yt_dlp.version.__version__}
        else:
            r = {"error": "未知调用 " + func}
    except Cancelled:
        r = {"error": "已暂停", "cancelled": True}
    except Exception as e:
        if "Cancelled" in type(e).__name__ or "已暂停" in str(e):
            return json.dumps({"error": "已暂停", "cancelled": True}, ensure_ascii=False)
        msg = str(e).strip().splitlines()[-1] if str(e).strip() else type(e).__name__
        msg = msg.replace("ERROR: ", "")
        if "Unsupported URL" in msg or "[generic]" in msg:
            msg = "不支持这个链接"
        elif "Sign in to confirm" in msg or "challenge" in msg or "JavaScript" in msg:
            msg = "YouTube 需要 JavaScript 解析，手机上做不到，请用 Mac 下载"
        r = {"error": msg[-300:]}
    return json.dumps(r, ensure_ascii=False)
