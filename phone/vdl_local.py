#!/usr/bin/env python3
"""手机本机下载（iPhone 上在 a-Shell 里运行），逻辑和 Mac 上的 server.py 一致。

用法（由快捷指令「视频下载-本机」调用）：
  python vdl_local.py options  "<分享文字或链接>"          → 写 out/options.txt（每行一个清晰度，或「错误：…」）
  python vdl_local.py download "<清晰度文字>" "<分享文字>"  → 下载到 out/video.mp4，结果写 out/result.txt
  （分享文字也可以放在 out/input.txt 里，参数写 @input）

第一次运行会自动 pip install yt-dlp；之后每 3 天自动更新一次。
"""
import os, re, sys, json, time, socket, shutil, subprocess
import urllib.request, urllib.parse, urllib.error
from concurrent.futures import ThreadPoolExecutor

OUT = os.environ.get("VDL_DIR") or os.path.expanduser("~/Documents/vdl")
os.makedirs(OUT, exist_ok=True)

FORMAT = ("bv*[vcodec^=avc]+ba[ext=m4a]/b[ext=mp4][vcodec^=avc]/"
          "bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b")
QUALITIES = {"best": None, "1080": 1080, "720": 720, "480": 480, "small": 720}
URL_RE = re.compile(r"https?://[^\s　，。！？、；：“”‘’（）【】《》]+")
FINAL_HOSTS = ("xiaohongshu.com", "douyin.com", "iesdouyin.com", "bilibili.com")
SHORT_HOSTS = ("v.douyin.com", "xhslink.com", "b23.tv", "bili2233.cn", "vm.tiktok.com", "vt.tiktok.com", "t.co")
MOBILE_UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
             "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")


def write(name, text):
    with open(os.path.join(OUT, name), "w", encoding="utf-8") as f:
        f.write(text)


def ensure_ytdlp():
    """没装就装；超过 3 天就更新（平台经常改接口）。"""
    stamp = os.path.join(OUT, ".ytdlp_updated")
    try:
        import yt_dlp  # noqa: F401
        fresh = os.path.exists(stamp) and time.time() - os.path.getmtime(stamp) < 3 * 86400
        if fresh or os.environ.get("VDL_DIR"):
            return
        cmd = "pip install -q -U yt-dlp"
    except ImportError:
        cmd = "pip install -q yt-dlp"
    print("正在安装/更新 yt-dlp …", flush=True)
    os.system(cmd)
    open(stamp, "w").close()


# ---------- 链接处理（同 server.py） ----------
def extract_url(text):
    m = URL_RE.search(text or "")
    return m.group(0).rstrip(".,!?)\"'") if m else None


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def resolve(url):
    opener = urllib.request.build_opener(_NoRedirect)
    for _ in range(6):
        host = urllib.parse.urlparse(url).hostname or ""
        if host.endswith(FINAL_HOSTS) and not host.endswith(SHORT_HOSTS):
            return url
        try:
            opener.open(urllib.request.Request(url, headers={"User-Agent": "Mozilla/5.0"}), timeout=15)
            return url
        except urllib.error.HTTPError as e:
            loc = e.headers.get("Location")
            if e.code in (301, 302, 303, 307, 308) and loc:
                url = urllib.parse.urljoin(url, loc)
                continue
            return url
        except Exception:
            return url
    return url


def normalize(url):
    url = re.sub(r"(bilibili\.com)/(?:zh-Hans|zh-Hant|en|ja)/", r"\1/", url)
    m = re.match(r"https?://www\.xiaohongshu\.com/discovery/item/([0-9a-f]+)(\?.*)?$", url)
    if m:
        url = "https://www.xiaohongshu.com/explore/" + m.group(1) + (m.group(2) or "")
    m = re.search(r"(?:iesdouyin|douyin)\.com/(?:share/)?(?:video|note|slides)/(\d+)", url) \
        or re.search(r"douyin\.com/.*[?&](?:modal_id|vid)=(\d+)", url)
    if m:
        url = "https://www.douyin.com/video/" + m.group(1)
    return url


# ---------- 抖音：手机分享页 + 匿名 ttwid ----------
def get_ttwid():
    body = json.dumps({"region": "cn", "aid": 1768, "needFid": False, "service": "www.ixigua.com",
                       "migrate_info": {"ticket": "", "source": "node"},
                       "cbUrlProtocol": "https", "union": True}).encode()
    req = urllib.request.Request("https://ttwid.bytedance.com/ttwid/union/register/", data=body,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=15) as r:
        for h in r.headers.get_all("Set-Cookie") or []:
            m = re.match(r"ttwid=([^;]+)", h)
            if m:
                return m.group(1)
    return ""


def douyin_info(vid):
    for _ in range(2):
        req = urllib.request.Request(f"https://www.iesdouyin.com/share/video/{vid}/", headers={
            "User-Agent": MOBILE_UA, "Cookie": "ttwid=" + get_ttwid()})
        with urllib.request.urlopen(req, timeout=20) as r:
            html = r.read().decode("utf-8", "replace")
        m = re.search(r"window\._ROUTER_DATA\s*=\s*(\{.*?\})\s*</script>", html, re.S)
        if not m:
            continue
        for v in json.loads(m.group(1)).get("loaderData", {}).values():
            if isinstance(v, dict) and v.get("videoInfoRes", {}).get("item_list"):
                return v["videoInfoRes"]["item_list"][0]
    return None


def douyin_item(url):
    item = douyin_info(re.search(r"/video/(\d+)", url).group(1))
    if not item:
        raise RuntimeError("抖音解析失败（作品可能已删除或设为私密）")
    if item.get("images"):
        raise RuntimeError("这是抖音图集，不是视频")
    return item


def fetch(url, path, headers=None):
    req = urllib.request.Request(url, headers=headers or {"User-Agent": MOBILE_UA})
    with urllib.request.urlopen(req, timeout=30) as r, open(path + ".part", "wb") as f:
        if "video" not in (r.headers.get("Content-Type") or ""):
            raise IOError("不是视频")
        total, got, last = int(r.headers.get("Content-Length") or 0), 0, -10
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
            got += len(chunk)
            if total and got * 100 // total >= last + 10:
                last = got * 100 // total
                print(f"下载 {last}%", flush=True)
    os.replace(path + ".part", path)


def douyin_download(url, q, path):
    item = douyin_item(url)
    uri = item["video"]["play_addr"]["uri"]
    ratios = {"720": ("720p", "540p"), "small": ("720p", "540p"), "480": ("540p", "360p")}
    last = None
    for ratio in ratios.get(q, ("1080p", "720p")):
        try:
            fetch(f"https://aweme.snssdk.com/aweme/v1/play/?video_id={uri}&ratio={ratio}&line=0", path)
            return item.get("desc") or "douyin"
        except Exception as e:
            last = e
    raise RuntimeError(f"抖音下载失败：{last}")


# ---------- 其他平台：yt-dlp ----------
def reachable(netloc):
    host, _, port = netloc.rpartition(":") if ":" in netloc else (netloc, "", "443")
    try:
        socket.create_connection((host, int(port or 443)), timeout=4).close()
        return True
    except OSError:
        return False


def get_info(url):
    from yt_dlp import YoutubeDL
    with YoutubeDL({"quiet": True, "no_warnings": True, "noplaylist": True, "socket_timeout": 15}) as y:
        info = y.extract_info(url, download=False)
    info = y.sanitize_info(info)
    fmts = info.get("formats") or []
    hosts = {urllib.parse.urlparse(f["url"]).netloc for f in fmts if f.get("url")}
    with ThreadPoolExecutor(16) as ex:  # B站 PCDN 节点有时连不上，先剔除
        ok = dict(zip(hosts, ex.map(reachable, hosts)))
    good = [f for f in fmts if ok.get(urllib.parse.urlparse(f.get("url", "")).netloc)]
    if fmts and not good:
        raise RuntimeError("视频服务器全部连不上，稍后再试")
    info["formats"] = good
    return info


def short_side(f):
    w, h = f.get("width"), f.get("height")
    return min(w, h) if w and h else (h or w or 0)


def cap_formats(fmts, cap):
    if not cap:
        return fmts
    keep = [f for f in fmts if f.get("vcodec") in (None, "none") or not short_side(f) or short_side(f) <= cap]
    return keep if any(f.get("vcodec") not in (None, "none") for f in keep) else fmts


def fsize(f, dur):
    n = f.get("filesize") or f.get("filesize_approx")
    if not n and f.get("tbr") and dur:
        n = f["tbr"] * 1000 / 8 * dur
    return n or 0


def mb(n):
    return f"约 {max(1, round(n / 1e6))}MB" if n else ""


def options(url):
    if url.startswith("https://www.douyin.com/video/"):
        dur = (douyin_item(url)["video"].get("duration") or 0) / 1000
        return ["原画 1080p", "720p", "480p", "压缩 540p · " + mb(dur * 564000 / 8) + "（适合微信）"]
    from yt_dlp import YoutubeDL
    info = get_info(url)
    dur = info.get("duration") or 0
    fmts = info.get("formats") or []
    ydl = YoutubeDL({"quiet": True, "no_warnings": True})
    out, seen = [], set()
    for q in ("best", "1080", "720", "480"):
        try:
            chosen = list(ydl.build_format_selector(FORMAT)({"formats": cap_formats(fmts, QUALITIES[q]),
                                                             "has_merged_format": True, "incomplete_formats": False}))
        except Exception:
            chosen = []
        if not chosen:
            continue
        parts = chosen[-1].get("requested_formats") or [chosen[-1]]
        h = max(short_side(f) for f in parts)
        if not h or h in seen:
            continue
        seen.add(h)
        size = sum(fsize(f, dur) for f in parts)
        out.append((f"原画 {h}p" if q == "best" else f"{h}p") + (" · " + mb(size) if size else ""))
    out = out or ["原画"]
    out.append("压缩 540p" + (" · " + mb(dur * 564000 / 8) if dur else "") + "（适合微信）")
    return out


def parse_q(v):
    v = (v or "").strip()
    if v in QUALITIES:
        return v
    if v.startswith("原画"):
        return "best"
    if v.startswith("压缩"):
        return "small"
    m = re.match(r"(\d+)p", v)
    if m:
        h = int(m.group(1))
        for cap in (480, 720, 1080):
            if h <= cap:
                return str(cap)
    return "best"


def ytdlp_download(url, q, path):
    from yt_dlp import YoutubeDL
    info = get_info(url)
    info["formats"] = cap_formats(info.get("formats") or [], QUALITIES[q])
    state = {"last": -10}

    def hook(d):
        total = d.get("total_bytes") or d.get("total_bytes_estimate")
        if d.get("status") == "downloading" and total:
            p = int(d.get("downloaded_bytes", 0) * 100 / total)
            if p >= state["last"] + 10:
                state["last"] = p
                print(f"下载 {p}%", flush=True)

    base = path[:-4]
    opts = {"format": FORMAT, "merge_output_format": "mp4", "outtmpl": base + ".%(ext)s", "quiet": True,
            "no_warnings": True, "noplaylist": True, "progress_hooks": [hook], "overwrites": True,
            "concurrent_fragment_downloads": 4, "socket_timeout": 15}
    jf = base + ".info.json"  # 和 Mac 上 --load-info-json 同样的做法
    with open(jf, "w") as fh:
        json.dump(info, fh)
    try:
        with YoutubeDL(opts) as y:
            y.download_with_info_file(jf)
    finally:
        os.remove(jf)
    if not os.path.exists(path):
        raise RuntimeError("下载失败：没有生成 mp4 文件")
    return info.get("title") or info.get("description") or info.get("id") or "video"


def compress(path):
    """压到 540p。iPhone 优先用硬件编码，不行再用软件编码。"""
    tmp = path[:-4] + ".small.mp4"
    vf = "scale='if(gt(iw,ih),-2,min(540,iw))':'if(gt(iw,ih),min(540,ih),-2)'"
    for enc in (["-c:v", "h264_videotoolbox", "-b:v", "500k"], ["-c:v", "libx264", "-preset", "veryfast", "-crf", "30"]):
        cmd = ["ffmpeg", "-y", "-v", "error", "-i", path, "-vf", vf] + enc + \
              ["-maxrate", "800k", "-bufsize", "1600k", "-c:a", "aac", "-b:a", "64k", "-movflags", "+faststart", tmp]
        try:
            ok = subprocess.run(cmd).returncode == 0
        except Exception:
            ok = os.system(" ".join(f'"{c}"' if " " in c or "'" in c else c for c in cmd)) == 0
        if ok and os.path.exists(tmp) and os.path.getsize(tmp) < os.path.getsize(path):
            os.replace(tmp, path)
            return True
    if os.path.exists(tmp):
        os.remove(tmp)
    return False


def read_text(arg):
    if arg.startswith("enc:"):  # 快捷指令传进来的参数先做了 URL 编码，避免引号、空格出问题
        return urllib.parse.unquote_plus(arg[4:])
    if arg == "@input":
        with open(os.path.join(OUT, "input.txt"), encoding="utf-8") as f:
            return f.read()
    return arg


def main():
    mode = sys.argv[1] if len(sys.argv) > 1 else ""
    result_file = "options.txt" if mode == "options" else "result.txt"
    write(result_file, "pending")
    try:
        text = read_text(sys.argv[-1])
        url = extract_url(text)
        if not url:
            raise RuntimeError("没有找到链接，请先复制分享链接")
        url = normalize(resolve(url))
        if not url.startswith("https://www.douyin.com/video/"):
            ensure_ytdlp()
        if mode == "options":
            write("options.txt", "\n".join(options(url)))
        elif mode == "download":
            q = parse_q(read_text(sys.argv[2]))
            path = os.path.join(OUT, "video.mp4")
            for f in os.listdir(OUT):
                if f.startswith("video."):
                    os.remove(os.path.join(OUT, f))
            if url.startswith("https://www.douyin.com/video/"):
                title = douyin_download(url, q, path)
            else:
                title = ytdlp_download(url, q, path)
            if q == "small":
                print("压缩中 …", flush=True)
                compress(path)
            write("result.txt", "ok\n" + re.sub(r"[\\/:*?\"<>|\n\r\t#]+", " ", title).strip()[:80])
        else:
            raise RuntimeError("用法：vdl_local.py options|download …")
        print("完成", flush=True)
    except Exception as e:
        msg = str(e).strip().splitlines()[-1] if str(e).strip() else type(e).__name__
        msg = re.sub(r"^ERROR:\s*(\[[^\]]+\]\s*)?", "", msg)
        if "Unsupported URL" in msg:
            msg = "不支持这个链接"
        elif "Sign in to confirm" in msg or "n challenge" in msg or "JavaScript" in msg:
            msg = "YouTube 需要 JavaScript 解析，a-Shell 里做不到，请用 Mac 下载"
        write(result_file, "错误：" + msg[-300:])
        print("错误：" + msg, flush=True)


if __name__ == "__main__":
    main()
