#!/bin/zsh
# 一键安装：建虚拟环境、生成 token、注册开机自启的下载服务、编译 Mac App、生成快捷指令。
# 项目需要放在 ~/vdl-server（vdl 脚本和 App 都按这个路径找）。
set -e
DIR="$HOME/vdl-server"
cd "$DIR"
[[ "$(pwd -P)" == "$(cd "$DIR" && pwd -P)" ]] || { echo "请把项目放在 $DIR"; exit 1; }

for b in python3 ffmpeg node; do
  command -v $b >/dev/null || { echo "缺少 $b，请先运行：brew install python ffmpeg node"; exit 1; }
done

[[ -d venv ]] || python3 -m venv venv
./venv/bin/pip install -q -U -r requirements.txt

if [[ ! -f token.txt ]]; then
  python3 -c 'import secrets;print(secrets.token_urlsafe(12))' > token.txt
  chmod 600 token.txt
fi

PLIST="$HOME/Library/LaunchAgents/com.vdl.server.plist"
sed "s#__DIR__#$DIR#g" launchd/com.vdl.server.plist > "$PLIST"
launchctl unload "$PLIST" 2>/dev/null || true
launchctl load "$PLIST"
echo "✓ 下载服务已启动（开机自启），日志：$DIR/server.log"

ln -sf "$DIR/vdl" /opt/homebrew/bin/vdl 2>/dev/null && echo "✓ 终端命令 vdl 已可用"

zsh app/build.sh && cp -R "app/build/视频下载.app" /Applications/ && echo "✓ 已安装 /Applications/视频下载.app"

python3 shortcut/build_mac.py shortcut/unsigned_mac.shortcut
shortcuts sign -m anyone -i shortcut/unsigned_mac.shortcut -o "shortcut/下载视频到Mac.shortcut" && echo "✓ Mac 快捷指令：shortcut/下载视频到Mac.shortcut（双击导入）"

TS=$(ifconfig | awk '/inet 100\./{print $2; exit}')
if [[ -n "$TS" ]]; then
  python3 shortcut/build.py token.txt "$TS" shortcut/unsigned.shortcut
  shortcuts sign -m anyone -i shortcut/unsigned.shortcut -o "shortcut/视频下载.shortcut" && echo "✓ iPhone 快捷指令：shortcut/视频下载.shortcut（AirDrop 到手机导入）"
else
  echo "（没检测到 Tailscale 地址，跳过 iPhone 快捷指令；装好 Tailscale 后重新运行本脚本）"
fi
