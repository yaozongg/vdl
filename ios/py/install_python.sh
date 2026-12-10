#!/bin/zsh
# 把 Python 3.13（BeeWare 官方 iOS 包）、yt-dlp 和本项目的 Python 代码装进 .app
# 等同于 Python.xcframework/build/utils.sh 里的 install_python，只是不需要 Xcode 工程
# 用法：install_python.sh <App.app> <bundle id>
set -e
cd "$(dirname "$0")/.."
APP=$1; BID=$2
PYX=../ios-tools/python/Python.xcframework
SITE=$(echo ../venv/lib/python3*/site-packages)

mkdir -p "$APP/Frameworks" "$APP/python/lib" "$APP/app" "$APP/app_packages"
rsync -a "$PYX/ios-arm64/Python.framework" "$APP/Frameworks/"
rm -rf "$APP/Frameworks/Python.framework/Headers"

# 标准库（去掉测试、图形界面等用不到的部分，省 20MB）
rsync -a --delete "$PYX/lib/" "$APP/python/lib/" --exclude 'libpython*.dylib' \
    --exclude test --exclude tests --exclude idlelib --exclude tkinter --exclude turtledemo \
    --exclude ensurepip --exclude lib2to3 --exclude pydoc_data --exclude '__pycache__' --exclude 'config-*'
rsync -a "$PYX/ios-arm64/lib-arm64/" "$APP/python/lib/" --exclude 'libpython*.dylib'

# yt-dlp + 证书（纯 Python，直接用 Mac 上同一版本）
rsync -a --delete --exclude '__pycache__' "$SITE/yt_dlp" "$SITE/certifi" "$APP/app_packages/"
cp ../phone/vdl_local.py py/vdl_bridge.py "$APP/app/"

# 去掉 Python 自带的测试模块（下载用不到，还能让签名工具少签 20 个 framework）
find "$APP/python" \( -name "_test*.so" -o -name "xx*.so" -o -name "_ctypes_test*.so" -o -name "_interp*.so" \
    -o -name "_lsprof*.so" -o -name "_dbm*.so" \) -delete

# iOS 只允许从 Frameworks 加载二进制：每个 .so 转成一个 framework，原位置留 .fwork 指引
TPL=$PYX/build/iOS-dylib-Info-template.plist
find "$APP/python" "$APP/app_packages" -name "*.so" | while read -r so; do
    rel=${so#"$APP"/}
    case $rel in
        python/lib/python3.13/lib-dynload/*) mod=${rel#python/lib/python3.13/lib-dynload/} ;;
        app_packages/*) mod=${rel#app_packages/} ;;
        *) mod=$rel ;;
    esac
    mod=$(echo ${mod%%.*} | tr / .)
    fw="Frameworks/$mod.framework"
    mkdir -p "$APP/$fw"
    cp "$TPL" "$APP/$fw/Info.plist"
    plutil -replace CFBundleExecutable -string "$mod" "$APP/$fw/Info.plist"
    plutil -replace CFBundleIdentifier -string "$(echo $BID.$mod | tr _ -)" "$APP/$fw/Info.plist"
    mv "$so" "$APP/$fw/$mod"
    echo "$fw/$mod" > "${so%.so}.fwork"
    echo "${rel%.so}.fwork" > "$APP/$fw/$mod.origin"
done
echo "Python 已装入：$(du -sh "$APP" | cut -f1)"
