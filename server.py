#!/usr/bin/env python3
"""视频下载服务：iPhone 快捷指令把分享文本发过来，这里用 yt-dlp 下载后把 mp4 返回。

GET /dl?token=XXX&url=<分享文本或链接>
  成功：返回 video/mp4
  失败：返回 text/plain 的中文错误信息（HTTP 200，方便快捷指令直接显示）
GET /ping?token=XXX  ->  ok
"""
import os, re, sys, time, glob, json, uuid, socket, hashlib, ipaddress, subprocess, threading
import urllib.request, urllib.parse, urllib.error
from concurrent.futures import ThreadPoolExecutor
from http.server import ThreadingHTTPServer, BaseHTTPRequestHandler

HOME = os.path.dirname(os.path.abspath(__file__))
YTDLP = os.path.join(HOME, "venv", "bin", "yt-dlp")
OUT = os.path.join(HOME, "downloads")
TOKEN = open(os.path.join(HOME, "token.txt")).read().strip()
PORT = int(os.environ.get("VDL_PORT", "8765"))
KEEP_SECONDS = 24 * 3600

# iOS 相册能直接收的格式：优先 H.264 + AAC 的 mp4
FORMAT = ("bv*[vcodec^=avc]+ba[ext=m4a]/b[ext=mp4][vcodec^=avc]/"
          "bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4]/bv*+ba/b")
# 清晰度选项：best=原画, 1080/720/480=不超过该高度, small=720p 再压缩
QUALITIES = {"best": None, "1080": 1080, "720": 720, "480": 480, "small": 720}


def fmt_for(h):
    if not h:
        return FORMAT
    c = f"[height<={h}]"
    return (f"bv*[vcodec^=avc]{c}+ba[ext=m4a]/b[ext=mp4][vcodec^=avc]{c}/"
            f"bv*[ext=mp4]{c}+ba[ext=m4a]/b[ext=mp4]{c}/bv*{c}+ba/b{c}/wv*+ba/w")


def compress(path):
    """用 Mac 硬件编码压到 540p、约 0.5 Mbps（约 4MB/分钟），适合发微信、省手机空间。"""
    tmp = path[:-4] + ".small.mp4"
    vf = "scale='if(gt(iw,ih),-2,min(540,iw))':'if(gt(iw,ih),min(540,ih),-2)'"
    p = subprocess.run(["ffmpeg", "-y", "-v", "error", "-i", path, "-vf", vf,
                        "-c:v", "h264_videotoolbox", "-b:v", "500k", "-maxrate", "800k", "-bufsize", "1600k",
                        "-c:a", "aac", "-b:a", "64k", "-movflags", "+faststart", tmp],
                       capture_output=True, text=True, timeout=900)
    if p.returncode == 0 and os.path.exists(tmp) and os.path.getsize(tmp) < os.path.getsize(path):
        os.replace(tmp, path)
    elif os.path.exists(tmp):
        os.remove(tmp)


URL_RE = re.compile(r"https?://[^\s　，。！？、；：“”‘’（）【】《》]+")


def log(*a):
    print(time.strftime("%F %T"), *a, flush=True)


def extract_url(text):
    m = URL_RE.search(text or "")
    return m.group(0).rstrip(".,!?)\"'") if m else None


FINAL_HOSTS = ("xiaohongshu.com", "douyin.com", "iesdouyin.com", "bilibili.com")
SHORT_HOSTS = ("v.douyin.com", "xhslink.com", "b23.tv", "bili2233.cn", "vm.tiktok.com", "vt.tiktok.com", "t.co")


class _NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *a, **k):
        return None


def resolve(url):
    """展开 xhslink.com / v.douyin.com / b23.tv 短链；到达正站就停（不跟去登录页）。"""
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
    # B站 App 简体/繁体界面分享的链接带 /zh-Hans/ 之类，yt-dlp 不认
    url = re.sub(r"(bilibili\.com)/(?:zh-Hans|zh-Hant|en|ja)/", r"\1/", url)
    # 小红书分享链接会跳到 /discovery/item/<id>，yt-dlp 认 /explore/<id>
    m = re.match(r"https?://www\.xiaohongshu\.com/discovery/item/([0-9a-f]+)(\?.*)?$", url)
    if m:
        url = "https://www.xiaohongshu.com/explore/" + m.group(1) + (m.group(2) or "")
    # 抖音：统一成 douyin.com/video/<id>
    m = re.search(r"(?:iesdouyin|douyin)\.com/(?:share/)?(?:video|note|slides)/(\d+)", url) \
        or re.search(r"douyin\.com/.*[?&](?:modal_id|vid)=(\d+)", url)
    if m:
        url = "https://www.douyin.com/video/" + m.group(1)
    return url


# ---------- 抖音：手机分享页 + 匿名 ttwid，不需要登录或浏览器 cookie ----------
MOBILE_UA = ("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) AppleWebKit/605.1.15 "
             "(KHTML, like Gecko) Version/17.0 Mobile/15E148 Safari/604.1")
_ttwid = {"v": "", "t": 0}


def get_ttwid(force=False):
    if _ttwid["v"] and not force and time.time() - _ttwid["t"] < 12 * 3600:
        return _ttwid["v"]
    body = json.dumps({"region": "cn", "aid": 1768, "needFid": False, "service": "www.ixigua.com",
                       "migrate_info": {"ticket": "", "source": "node"},
                       "cbUrlProtocol": "https", "union": True}).encode()
    req = urllib.request.Request("https://ttwid.bytedance.com/ttwid/union/register/", data=body,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=15) as r:
        for h in r.headers.get_all("Set-Cookie") or []:
            m = re.match(r"ttwid=([^;]+)", h)
            if m:
                _ttwid.update(v=m.group(1), t=time.time())
    return _ttwid["v"]


def douyin_info(vid):
    for attempt in range(2):
        req = urllib.request.Request(f"https://www.iesdouyin.com/share/video/{vid}/", headers={
            "User-Agent": MOBILE_UA, "Cookie": "ttwid=" + get_ttwid(force=attempt > 0)})
        with urllib.request.urlopen(req, timeout=20) as r:
            html = r.read().decode("utf-8", "replace")
        m = re.search(r"window\._ROUTER_DATA\s*=\s*(\{.*?\})\s*</script>", html, re.S)
        if not m:
            continue
        data = json.loads(m.group(1)).get("loaderData", {})
        for v in data.values():
            if isinstance(v, dict) and v.get("videoInfoRes", {}).get("item_list"):
                return v["videoInfoRes"]["item_list"][0]
    return None


def douyin_download(url, key, q="best"):
    vid = re.search(r"/video/(\d+)", url).group(1)
    item = douyin_info(vid)
    if not item:
        return None, "抖音解析失败（作品可能已删除或设为私密）"
    if item.get("images"):
        return None, "这是抖音图集，不是视频"
    save_title(key, item.get("desc") or ("douyin_" + vid))
    uri = item["video"]["play_addr"]["uri"]
    path = os.path.join(OUT, key + ".mp4")
    last = None
    ratios = {"720": ("720p", "540p"), "small": ("720p", "540p"), "480": ("540p", "360p")}
    for ratio in ratios.get(q, ("1080p", "720p")):
        play = f"https://aweme.snssdk.com/aweme/v1/play/?video_id={uri}&ratio={ratio}&line=0"
        try:
            req = urllib.request.Request(play, headers={"User-Agent": MOBILE_UA})
            with urllib.request.urlopen(req, timeout=30) as r, open(path + ".part", "wb") as f:
                if "video" not in (r.headers.get("Content-Type") or ""):
                    raise IOError("不是视频: " + str(r.headers.get("Content-Type")))
                total, got = int(r.headers.get("Content-Length") or 0), 0
                while chunk := r.read(1 << 20):
                    f.write(chunk)
                    got += len(chunk)
                    if total:
                        PROG[key] = f"{got * 100 // total}%"
            os.replace(path + ".part", path)
            return path, None
        except Exception as e:
            last = e
    return None, f"抖音下载失败：{last}"


def reachable(netloc):
    host, _, port = netloc.rpartition(":") if ":" in netloc else (netloc, "", "443")
    try:
        socket.create_connection((host, int(port or 443)), timeout=4).close()
        return True
    except OSError:
        return False


def cleanup():
    now = time.time()
    for f in glob.glob(os.path.join(OUT, "*")):
        try:
            if now - os.path.getmtime(f) > KEEP_SECONDS:
                os.remove(f)
        except OSError:
            pass


def save_title(key, title):
    title = re.sub(r"[\\/:*?\"<>|\n\r\t#]+", " ", title or "").strip()[:80] or "video"
    with open(os.path.join(OUT, key + ".title"), "w") as f:
        f.write(title)


def get_title(path):
    try:
        return open(path[:-4] + ".title").read().strip() or "video"
    except OSError:
        return "video"


def download(url, q="best"):
    key = hashlib.md5((url + "|" + q).encode()).hexdigest()[:12]
    path, err = _download(url, q, key)
    if path and q == "small" and not os.path.exists(path[:-4] + ".done"):
        PROG[key] = "压缩中"
        compress(path)
    if path:
        open(path[:-4] + ".done", "w").close()
    return path, err


YT_BASE = [YTDLP, "--no-playlist", "--no-warnings", "--no-progress", "--socket-timeout", "15",
           "--js-runtimes", "node:/opt/homebrew/bin/node"]  # 用 Node 解 YouTube 签名，避免被限速/403
_info_cache = {}


def get_info(url):
    """yt-dlp 解析 + 去掉连不上的 CDN 节点；10 分钟内复用。"""
    hit = _info_cache.get(url)
    if hit and time.time() - hit[0] < 600:
        return hit[1], None
    p = subprocess.run(YT_BASE + ["-J", url], capture_output=True, text=True, timeout=120)
    if p.returncode != 0:
        err = (p.stderr or p.stdout).strip().splitlines()
        return None, (err[-1] if err else "未知错误")
    info = json.loads(p.stdout)
    fmts = info.get("formats") or []
    hosts = {urllib.parse.urlparse(f["url"]).netloc for f in fmts if f.get("url")}
    with ThreadPoolExecutor(16) as ex:
        ok = dict(zip(hosts, ex.map(reachable, hosts)))
    good = [f for f in fmts if ok.get(urllib.parse.urlparse(f.get("url", "")).netloc)]
    if fmts and not good:
        return None, "视频服务器全部连不上，稍后再试"
    info["formats"] = good
    _info_cache[url] = (time.time(), info)
    return info, None


def is_douyin(url):
    return bool(re.match(r"https://www\.douyin\.com/video/\d+", url))


def short_side(f):
    w, h = f.get("width"), f.get("height")
    return min(w, h) if w and h else (h or w or 0)


def cap_formats(fmts, cap):
    """按短边限制清晰度（竖屏 1080x1920 算 1080p）。"""
    if not cap:
        return fmts
    keep = [f for f in fmts if f.get("vcodec") in (None, "none") or not short_side(f) or short_side(f) <= cap]
    vids = [f for f in keep if f.get("vcodec") not in (None, "none")]
    return keep if vids else fmts


def _fsize(f, dur):
    n = f.get("filesize") or f.get("filesize_approx")
    if not n and f.get("tbr") and dur:
        n = f["tbr"] * 1000 / 8 * dur
    return n or 0


def mb(n):
    return f"约 {max(1, round(n / 1e6))}MB" if n else ""


def options(url):
    """返回给手机菜单用的选项文字，每行一个，比如「720p · 约 30MB」。"""
    if is_douyin(url):
        item = douyin_info(re.search(r"/video/(\d+)", url).group(1))
        if not item:
            return None, "抖音解析失败（作品可能已删除或设为私密）"
        if item.get("images"):
            return None, "这是抖音图集，不是视频"
        dur = (item["video"].get("duration") or 0) / 1000
        small = mb(dur * 564000 / 8)
        return ["原画 1080p", "720p", "480p", "压缩 540p · " + small + "（适合微信）"], None
    info, err = get_info(url)
    if not info:
        return None, err
    dur = info.get("duration") or 0
    from yt_dlp import YoutubeDL
    ydl = YoutubeDL({"quiet": True, "no_warnings": True})
    fmts = info.get("formats") or []
    out, seen = [], set()
    for label, q in (("原画", "best"), ("1080p", "1080"), ("720p", "720"), ("480p", "480")):
        try:  # 用 yt-dlp 自己的选择逻辑，算出实际会下载的格式
            sel = ydl.build_format_selector(FORMAT)
            chosen = list(sel({"formats": cap_formats(fmts, QUALITIES[q]),
                               "has_merged_format": True, "incomplete_formats": False}))
        except Exception:
            chosen = []
        if not chosen:
            continue
        c = chosen[-1]
        parts = c.get("requested_formats") or [c]
        h = max(short_side(f) for f in parts)
        if not h or h in seen:
            continue
        seen.add(h)
        size = sum(_fsize(f, dur) for f in parts)
        name = f"原画 {h}p" if q == "best" else f"{h}p"
        out.append(name + (" · " + mb(size) if size else ""))
    if not out:
        out = ["原画"]
    out.append("压缩 540p" + (" · " + mb(dur * 564000 / 8) if dur else "") + "（适合微信）")
    return out, None


def parse_q(v):
    v = (v or "").strip()
    if v in QUALITIES:
        return v
    if v.startswith("原画"):
        return "best"
    if v.startswith("压缩"):
        return "small"
    m = re.match(r"(\d+)p", v)
    if m:  # 360p 之类映射到不低于它的最小档位
        h = int(m.group(1))
        for cap in (480, 720, 1080):
            if h <= cap:
                return str(cap)
    return "best"


def _download(url, q, key):
    for f in glob.glob(os.path.join(OUT, key + ".*")):
        if f.endswith(".mp4"):
            return f, None
    if is_douyin(url):
        return douyin_download(url, key, q)
    base = YT_BASE + ["-N", "8"]  # 分片并发，YouTube 明显更快
    info, err = get_info(url)
    if not info:
        return None, err
    save_title(key, info.get("title") or info.get("description") or info.get("id"))
    info = dict(info, formats=cap_formats(info.get("formats") or [], QUALITIES[q]))
    jf = os.path.join(OUT, key + ".info.json")
    with open(jf, "w") as fh:
        json.dump(info, fh)
    cmd = base + ["-f", FORMAT, "--merge-output-format", "mp4",
                  "-o", os.path.join(OUT, key + ".%(ext)s"), "--load-info-json", jf]
    cmd = [a for a in cmd if a != "--no-progress"]
    cmd[1:1] = ["--newline", "--progress-template", "download:PROG %(progress._percent_str)s"]
    p = subprocess.Popen(cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    timer = threading.Timer(600, p.kill)
    timer.start()
    other, stream, last = [], 0, 0.0
    for line in p.stdout:
        if line.startswith("PROG "):
            try:
                v = float(line[5:].strip().rstrip("%"))
            except ValueError:
                continue
            if v + 50 < last:  # 进入下一段（音频）
                stream += 1
            last = v
            # 视频段占 90%，音频段占 10%
            done = v * 0.9 if stream == 0 else 90 + v * 0.1
            PROG[key] = f"{min(int(done), 99)}%"
        else:
            other.append(line)
    p.wait()
    timer.cancel()
    os.remove(jf)
    files = glob.glob(os.path.join(OUT, key + ".mp4"))
    if p.returncode == 0 and files:
        return files[0], None
    if p.returncode < 0:
        raise subprocess.TimeoutExpired(cmd, 600)
    err = "".join(other).strip().splitlines()
    return None, (err[-1] if err else "未知错误")


def friendly(err):
    if err.startswith(("抖音", "这是抖音", "视频服务器")):
        return err
    if "No video formats" in err:
        return "这条笔记没有视频（可能是图文笔记）"
    if "Unsupported URL" in err:
        return "不支持这个链接"
    return "下载失败：" + err[-300:]


JOBS = {}
PROG = {}  # 下载 key -> 进度文字


def run_job(jid, url, q):
    JOBS[jid]["key"] = hashlib.md5((url + "|" + q).encode()).hexdigest()[:12]
    try:
        path, err = download(url, q)
    except subprocess.TimeoutExpired:
        path, err = None, "下载超时"
    except Exception as e:
        path, err = None, str(e)
    if path:
        log("ok", q, path, os.path.getsize(path))
        JOBS[jid].update(state="ready", path=path)
    else:
        log("fail", err)
        JOBS[jid].update(state="error", err=friendly(err))


LAN_NETS = [ipaddress.ip_network(n) for n in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "127.0.0.0/8", "100.64.0.0/10")]


TS = "/Applications/Tailscale.app/Contents/MacOS/Tailscale"


def lan_ip():
    return subprocess.run(["ipconfig", "getifaddr", "en0"], capture_output=True, text=True).stdout.strip()


def ts_ip():
    # 直接从网卡里找 Tailscale 的 100.64.0.0/10 地址（launchd 环境下 Tailscale CLI 不可用）
    out = subprocess.run(["/sbin/ifconfig"], capture_output=True, text=True).stdout
    net = ipaddress.ip_network("100.64.0.0/10")
    for ip in re.findall(r"inet (\d+\.\d+\.\d+\.\d+)", out):
        if ipaddress.ip_address(ip) in net:
            return ip
    return ""


def my_ips():
    return [ip for ip in (lan_ip(), ts_ip()) if ip]


def is_lan(addr):
    try:
        a = ipaddress.ip_address(addr)
        return any(a in n for n in LAN_NETS)  # 局域网 + Tailscale(100.64.0.0/10)
    except ValueError:
        return False


class H(BaseHTTPRequestHandler):
    def _text(self, msg, code=200):
        b = msg.encode()
        self.send_response(code)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(b)))
        self.end_headers()
        self.wfile.write(b)

    def do_GET(self):
        if not is_lan(self.client_address[0]):
            return self._text("forbidden", 403)
        u = urllib.parse.urlparse(self.path)
        q = urllib.parse.parse_qs(u.query)
        if q.get("token", [""])[0] != TOKEN:
            return self._text("token 不对", 403)
        if u.path == "/ping":
            return self._text("ok")
        if u.path == "/report":  # 快捷指令回报手机端结果，方便排查
            log("phone", self.client_address[0], q.get("msg", [""])[0][:200])
            return self._text("ok")
        if u.path == "/status":
            j = JOBS.get(q.get("id", [""])[0])
            if not j:
                return self._text("error:任务不存在（Mac 上的服务可能重启过），请重新运行")
            if j["state"] == "pending":  # 快捷指令只认 "pending" 开头，后面附进度给 App 用
                return self._text(("pending " + PROG.get(j.get("key"), "")).strip())
            return self._text("ready" if j["state"] == "ready" else "error:" + j["err"])
        if u.path == "/file":
            j = JOBS.get(q.get("id", [""])[0])
            if not j or j["state"] != "ready":
                return self._text("文件还没准备好")
            return self._send_file(j["path"])
        if u.path not in ("/dl", "/options", "/start"):
            return self._text("not found", 404)
        url = extract_url(q.get("url", [""])[0])
        if not url:
            return self._text(("错误：" if u.path == "/options" else "") + "没有找到链接，请先复制分享链接")
        url = normalize(resolve(url))
        if u.path == "/options":
            log("options", url)
            try:
                opts, err = options(url)
            except Exception as e:
                opts, err = None, str(e)
            return self._text("\n".join(opts) if opts else "错误：" + friendly(err))
        if u.path == "/start":
            qv = parse_q(q.get("q", [""])[0])
            jid = uuid.uuid4().hex[:10]
            JOBS[jid] = {"state": "pending", "t": time.time()}
            log("start", jid, qv, url)
            cleanup()
            threading.Thread(target=run_job, args=(jid, url, qv), daemon=True).start()
            return self._text(jid)
        log("download", q.get("q", ["best"])[0], url)
        cleanup()
        try:
            qv = q.get("q", ["best"])[0]
            path, err = download(url, parse_q(qv))
        except subprocess.TimeoutExpired:
            return self._text("下载超时")
        if not path:
            log("fail", err)
            return self._text(friendly(err))
        log("ok", path, os.path.getsize(path))
        return self._send_file(path)

    def _send_file(self, path):
        size = os.path.getsize(path)
        self.send_response(200)
        self.send_header("Content-Type", "video/mp4")
        self.send_header("Content-Length", str(size))
        name = urllib.parse.quote(get_title(path) + ".mp4")
        self.send_header("Content-Disposition", "attachment; filename=\"video.mp4\"; filename*=UTF-8''" + name)
        self.end_headers()
        try:
            with open(path, "rb") as f:
                while chunk := f.read(1 << 20):
                    self.wfile.write(chunk)
        except (BrokenPipeError, ConnectionResetError):
            log("client disconnected", self.client_address[0])

    def log_message(self, *a):
        pass


def watch_ip(ips):
    # 地址变化（换 Wi-Fi、Tailscale 断开/连上）就退出，由 launchd 重启后重新绑定
    while True:
        time.sleep(10)
        if my_ips() != ips:
            log("IP changed, exiting")
            os._exit(1)


if __name__ == "__main__":
    os.makedirs(OUT, exist_ok=True)
    ips = my_ips()
    while not ips:
        time.sleep(30)
        ips = my_ips()
    threading.Thread(target=watch_ip, args=(ips,), daemon=True).start()
    servers = [ThreadingHTTPServer((ip, PORT), H) for ip in ips]
    log("listening on", ", ".join(ips), PORT, "(仅局域网 + Tailscale)")
    for srv in servers[1:]:
        threading.Thread(target=srv.serve_forever, daemon=True).start()
    servers[0].serve_forever()
