"""iPhone App 内置 Python 的入口：Swift 通过 pybridge 调 call(func, arg) ，返回 JSON 字符串。

复用 phone/vdl_local.py（和 Mac 上 server.py 同样的解析逻辑）。iOS 上没有 ffmpeg，
所以视频和音频分开下载，由 Swift 用 AVFoundation 合并。
"""
import json, os, sys, threading

import vdl_local as v

STATE = {"progress": ""}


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


def _options(text):
    link = v.extract_url(text)
    if not link:
        raise RuntimeError("没有找到链接，请先复制分享链接")
    url = v.normalize(v.resolve(link))
    return {"url": url, "options": v.options(url)}


def _download(arg):
    a = json.loads(arg)
    url, label, out = a["url"], a["label"], a["dir"]
    os.makedirs(out, exist_ok=True)
    q = v.parse_q(label)
    STATE["progress"] = ""
    if url.startswith("https://www.douyin.com/video/"):
        path = os.path.join(out, "video.mp4")
        title = v.douyin_download(url, q, path)
        return {"title": title, "files": [path]}

    from yt_dlp import YoutubeDL
    info = v.get_info(url)
    fmts = v.cap_formats(info.get("formats") or [], v.QUALITIES[q])
    ydl = YoutubeDL({"quiet": True, "no_warnings": True})
    chosen = list(ydl.build_format_selector(v.FORMAT)({"formats": fmts, "has_merged_format": True,
                                                      "incomplete_formats": False}))
    if not chosen:
        raise RuntimeError("没有可下载的格式")
    parts = chosen[-1].get("requested_formats") or [chosen[-1]]
    jf = os.path.join(out, "info.json")
    with open(jf, "w") as fh:
        json.dump(dict(info, formats=fmts), fh)
    files, n = [], len(parts)
    try:
        for i, f in enumerate(parts):
            def hook(d, i=i):
                total = d.get("total_bytes") or d.get("total_bytes_estimate")
                if d.get("status") == "downloading" and total:
                    # 视频段占 90%，音频段占 10%
                    frac = d.get("downloaded_bytes", 0) / total
                    done = frac * 90 if (n > 1 and i == 0) else (90 + frac * 10 if n > 1 else frac * 100)
                    STATE["progress"] = f"{min(int(done), 99)}%"
            opts = {"format": f["format_id"], "outtmpl": os.path.join(out, f"part{i}.%(ext)s"),
                    "quiet": True, "noprogress": True, "no_warnings": True, "noplaylist": True, "fixup": "never",
                    "progress_hooks": [hook], "overwrites": True, "concurrent_fragment_downloads": 4,
                    "socket_timeout": 15}
            with YoutubeDL(opts) as y:
                y.download_with_info_file(jf)
            got = [os.path.join(out, x) for x in os.listdir(out) if x.startswith(f"part{i}.") and not x.endswith(".part")]
            if not got:
                raise RuntimeError("下载失败：没有生成文件")
            files.append(got[0])
    finally:
        if os.path.exists(jf):
            os.remove(jf)
    return {"title": info.get("title") or info.get("id") or "video", "files": files}


def call(func, arg):
    try:
        if func == "options":
            r = _options(arg)
        elif func == "download":
            r = _download(arg)
        elif func == "progress":
            r = {"progress": STATE["progress"]}
        elif func == "version":
            import yt_dlp.version
            r = {"python": sys.version.split()[0], "yt_dlp": yt_dlp.version.__version__}
        else:
            r = {"error": "未知调用 " + func}
    except Exception as e:
        msg = str(e).strip().splitlines()[-1] if str(e).strip() else type(e).__name__
        msg = msg.replace("ERROR: ", "")
        if "Unsupported URL" in msg or "[generic]" in msg:
            msg = "不支持这个链接"
        elif "Sign in to confirm" in msg or "challenge" in msg or "JavaScript" in msg:
            msg = "YouTube 需要 JavaScript 解析，手机上做不到，请用 Mac 下载"
        r = {"error": msg[-300:]}
    return json.dumps(r, ensure_ascii=False)
