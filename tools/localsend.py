"""用 LocalSend 协议（v2）把文件发到手机上打开着的 LocalSend。
用法：python3 localsend.py <文件> [手机IP]   不给 IP 就在局域网里自动找"""
import hashlib, json, os, socket, ssl, struct, sys, time, urllib.request, uuid

PORT = 53317
ME = {"alias": "Mac 视频下载", "version": "2.1", "deviceModel": "Mac", "deviceType": "desktop",
      "fingerprint": uuid.uuid4().hex, "port": PORT, "protocol": "https", "download": False, "announce": True}
HERE = os.path.dirname(os.path.abspath(__file__))
CTX = ssl._create_unverified_context()  # LocalSend 用自签名证书
# 新版 LocalSend 要求对方也出示证书（双向 TLS）
CTX.load_cert_chain(os.path.join(HERE, "ls_cert.pem"), os.path.join(HERE, "ls_key.pem"))
ME["fingerprint"] = hashlib.sha256(ssl.PEM_cert_to_DER_cert(open(os.path.join(HERE, "ls_cert.pem")).read())).hexdigest().upper()


def discover(wait=6):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM, socket.IPPROTO_UDP)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEPORT, 1)
    s.bind(("", PORT))
    s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, struct.pack("4sl", socket.inet_aton("224.0.0.167"), socket.INADDR_ANY))
    lan = os.popen("ipconfig getifaddr en0").read().strip()
    if lan:  # 有 VPN 时组播默认会走错网卡，固定从 Wi-Fi 发
        s.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, socket.inet_aton(lan))
    s.settimeout(1)
    found, end = {}, time.time() + wait
    while time.time() < end:
        s.sendto(json.dumps(ME).encode(), ("224.0.0.167", PORT))
        try:
            d, (ip, _) = s.recvfrom(65535)
            j = json.loads(d)
            if j.get("fingerprint") != ME["fingerprint"]:
                found[ip] = j
        except (socket.timeout, ValueError):
            pass
    return found


def call(ip, proto, path, body, ctype="application/json"):
    req = urllib.request.Request(f"{proto}://{ip}:{PORT}{path}", data=body, method="POST", headers={"Content-Type": ctype})
    with urllib.request.urlopen(req, context=CTX if proto == "https" else None, timeout=300) as r:
        return r.read()


def send(path, ip=None):
    if ip:
        devs = {ip: {"alias": ip, "protocol": "https"}}
    else:
        devs = discover()
        print("找到：", {k: v.get("alias") for k, v in devs.items()} or "没有")
    if not devs:
        sys.exit("局域网里没找到 LocalSend：确认手机和 Mac 连同一个 Wi-Fi，并且手机上 LocalSend 开着")
    for ip, info in devs.items():
        proto = info.get("protocol", "https")
        data = open(path, "rb").read()
        fid = "f1"
        meta = {"info": {k: ME[k] for k in ("alias", "version", "deviceModel", "deviceType", "fingerprint", "port", "protocol", "download")},
                "files": {fid: {"id": fid, "fileName": os.path.basename(path), "size": len(data),
                                "fileType": "application/octet-stream", "sha256": hashlib.sha256(data).hexdigest()}}}
        print(f"发送到 {info.get('alias')}（{ip}），请在手机上点「接受」…")
        r = json.loads(call(ip, proto, "/api/localsend/v2/prepare-upload", json.dumps(meta).encode()))
        call(ip, proto, f"/api/localsend/v2/upload?sessionId={r['sessionId']}&fileId={fid}&token={r['files'][fid]}",
             data, "application/octet-stream")
        print("sent", ip)
        return


if __name__ == "__main__":
    send(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else None)
