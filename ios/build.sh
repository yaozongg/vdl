#!/bin/zsh
# 编译 iPhone 版「视频下载」并打包成 IPA（给巨魔 TrollStore 安装）
# 用法：./build.sh（或 VARIANT=cn ./build.sh）→ 生成 build-*/*.ipa，并复制到「下载」文件夹
set -e
cd "$(dirname "$0")"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
T=arm64-apple-ios15.0
# VARIANT=py（默认）：内置 Python + yt-dlp，支持的平台和 Mac 一样
# VARIANT=cn        ：只用 Swift 原生解析抖音/小红书/B站，体积小
VARIANT=${VARIANT:-py}
if [[ $VARIANT == cn ]]; then
    BID=local.vdl.ios.cn; NAME="视频下载国内"; SCHEME=vdlcn; IPA=VideoDownloader-CN.ipa; LOCAL=LocalNative.swift
else
    BID=local.vdl.ios; NAME="视频下载"; SCHEME=vdl; IPA=VideoDownloader.ipa; LOCAL=LocalPy.swift
fi
B=build-$VARIANT; APP="$B/Payload/VideoDownloader.app"; EXT="$APP/PlugIns/Share.appex"
rm -rf "$B"; mkdir -p "$EXT"

# Mac 地址和令牌写进 App（App 设置里也能改）
# 家里局域网地址（出门时经 WireGuard 回家访问）；不在家编译时用上次记下的地址
LAN=$(ipconfig getifaddr en0 || true)
[[ $LAN == 10.10.1.* ]] && echo $LAN > .lan_ip
LAN=$(cat .lan_ip 2>/dev/null || echo 10.10.1.118)
# 备用：Tailscale 地址（WireGuard 连不上时用）
TS=$(ifconfig | awk '/inet 100\./{print $2; exit}')
TS=${TS:-100.65.202.48}
HOSTS="\"$LAN\", \"$(scutil --get LocalHostName).local\", \"$TS\""
TOKEN=$(cat ../token.txt)
# PUBLIC=1 ./build.sh → 公开发布版：不内置令牌和地址，装好后在 App 设置里填
if [[ -n $PUBLIC ]]; then HOSTS=""; TOKEN=""; fi
cat > "$B/Config.swift" <<EOF
enum Config {
    static let hosts: [String] = [$HOSTS]
    static let token = "$TOKEN"
}
EOF

SW=(xcrun -sdk iphoneos swiftc -target $T -sdk "$SDK" -O -swift-version 5)
if [[ $VARIANT == py ]]; then
    PYX=../ios-tools/python/Python.xcframework; FW=$PYX/ios-arm64
    xcrun -sdk iphoneos clang -target $T -isysroot "$SDK" -O2 -F $FW -c py/pybridge.c -o "$B/pybridge.o"
    $SW -parse-as-library App.swift AVMerge.swift Transfer.swift $LOCAL "$B/Config.swift" -import-objc-header py/pybridge.h "$B/pybridge.o" \
        -F $FW -Xlinker -weak_framework -Xlinker Python -Xlinker -rpath -Xlinker @executable_path/Frameworks -o "$APP/VideoDownloader"
    ./py/install_python.sh "$APP" "$BID"
else
    $SW -parse-as-library App.swift AVMerge.swift Transfer.swift $LOCAL "$B/Config.swift" -o "$APP/VideoDownloader"
fi
$SW -parse-as-library -application-extension ShareVC.swift -o "$EXT/Share" \
    -Xlinker -e -Xlinker _NSExtensionMain

# 图标
env -u DEVELOPER_DIR swiftc icon.swift -o "$B/mkicon" && "$B/mkicon" "$B/icon.png"
sips -z 120 120 "$B/icon.png" --out "$APP/AppIcon60x60@2x.png" >/dev/null
sips -z 180 180 "$B/icon.png" --out "$APP/AppIcon60x60@3x.png" >/dev/null
sips -z 152 152 "$B/icon.png" --out "$APP/AppIcon76x76@2x~ipad.png" >/dev/null

python3 -I - "$APP" "$EXT" "$BID" "$NAME" "$SCHEME" <<'EOF'
import plistlib, sys
app, ext, bid, name, scheme = sys.argv[1:6]
common = {
    "CFBundleDevelopmentRegion": "zh_CN", "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleShortVersionString": "1.3", "CFBundleVersion": "3",
    "MinimumOSVersion": "15.0", "CFBundleSupportedPlatforms": ["iPhoneOS"],
    "UIDeviceFamily": [1], "DTPlatformName": "iphoneos",
    "NSAppTransportSecurity": {"NSAllowsArbitraryLoads": True},  # Mac 服务是 http
}
plistlib.dump(dict(common,
    CFBundleIdentifier=bid, CFBundleName=name, CFBundleDisplayName=name,
    CFBundleExecutable="VideoDownloader", CFBundlePackageType="APPL",
    CFBundleIcons={"CFBundlePrimaryIcon": {"CFBundleIconFiles": ["AppIcon60x60"]}},
    CFBundleURLTypes=[{"CFBundleURLName": bid, "CFBundleURLSchemes": [scheme]}],
    LSRequiresIPhoneOS=True, UILaunchScreen={}, UIRequiredDeviceCapabilities=["arm64"],
    UISupportedInterfaceOrientations=["UIInterfaceOrientationPortrait"],
    UIApplicationSceneManifest={"UIApplicationSupportsMultipleScenes": False},
    NSPhotoLibraryAddUsageDescription="下载的视频需要存入相册",
    NSPhotoLibraryUsageDescription="发送、删除已下载的视频时需要读取相册",
    UIFileSharingEnabled=True, LSSupportsOpeningDocumentsInPlace=True,   # 「仅音频」存在 文件 App → 我的 iPhone → 视频下载
    LSApplicationQueriesSchemes=["weixin", "mqq", "dingtalk"],
    NSLocalNetworkUsageDescription="在家时通过局域网连接 Mac 上的下载服务",
), open(app + "/Info.plist", "wb"))
plistlib.dump(dict(common,
    CFBundleIdentifier=bid + ".share", CFBundleName="Share", CFBundleDisplayName=name, VDLScheme=scheme,
    CFBundleExecutable="Share", CFBundlePackageType="XPC!",
    NSExtension={
        "NSExtensionPointIdentifier": "com.apple.share-services",
        "NSExtensionPrincipalClass": "ShareVC",
        "NSExtensionAttributes": {"NSExtensionActivationRule": {
            "NSExtensionActivationSupportsWebURLWithMaxCount": 1,
            "NSExtensionActivationSupportsText": True}},
    },
), open(ext + "/Info.plist", "wb"))
EOF
printf 'APPL????' > "$APP/PkgInfo"

# 巨魔会用自己的证书重签，这里先做 ad-hoc 签名
for f in "$APP"/Frameworks/*.framework(N); do codesign -f -s - "$f"; done
codesign -f -s - "$EXT"
codesign -f -s - "$APP"

(cd "$B" && zip -qry $IPA Payload)
[[ -z $PUBLIC ]] && cp "$B/$IPA" ~/Downloads/
echo "OK → ~/Downloads/$IPA ($(du -h "$B/$IPA" | cut -f1))"
