#!/bin/zsh
# 编译 iPhone 版「视频下载」并打包成 IPA（给巨魔 TrollStore 安装）
# 用法：./build.sh   → 生成 build/VideoDownloader.ipa，并复制到「下载」文件夹
set -e
cd "$(dirname "$0")"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
T=arm64-apple-ios15.0
B=build; APP="$B/Payload/VideoDownloader.app"; EXT="$APP/PlugIns/Share.appex"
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
$SW -parse-as-library App.swift "$B/Config.swift" -o "$APP/VideoDownloader"
$SW -parse-as-library -application-extension ShareVC.swift -o "$EXT/Share" \
    -Xlinker -e -Xlinker _NSExtensionMain

# 图标
env -u DEVELOPER_DIR swiftc icon.swift -o "$B/mkicon" && "$B/mkicon" "$B/icon.png"
sips -z 120 120 "$B/icon.png" --out "$APP/AppIcon60x60@2x.png" >/dev/null
sips -z 180 180 "$B/icon.png" --out "$APP/AppIcon60x60@3x.png" >/dev/null
sips -z 152 152 "$B/icon.png" --out "$APP/AppIcon76x76@2x~ipad.png" >/dev/null

python3 -I - "$APP" "$EXT" <<'EOF'
import plistlib, sys
app, ext = sys.argv[1], sys.argv[2]
common = {
    "CFBundleDevelopmentRegion": "zh_CN", "CFBundleInfoDictionaryVersion": "6.0",
    "CFBundleShortVersionString": "1.0", "CFBundleVersion": "1",
    "MinimumOSVersion": "15.0", "CFBundleSupportedPlatforms": ["iPhoneOS"],
    "UIDeviceFamily": [1], "DTPlatformName": "iphoneos",
    "NSAppTransportSecurity": {"NSAllowsArbitraryLoads": True},  # Mac 服务是 http
}
plistlib.dump(dict(common,
    CFBundleIdentifier="local.vdl.ios", CFBundleName="视频下载", CFBundleDisplayName="视频下载",
    CFBundleExecutable="VideoDownloader", CFBundlePackageType="APPL",
    CFBundleIcons={"CFBundlePrimaryIcon": {"CFBundleIconFiles": ["AppIcon60x60"]}},
    CFBundleURLTypes=[{"CFBundleURLName": "local.vdl.ios", "CFBundleURLSchemes": ["vdl"]}],
    LSRequiresIPhoneOS=True, UILaunchScreen={}, UIRequiredDeviceCapabilities=["arm64"],
    UISupportedInterfaceOrientations=["UIInterfaceOrientationPortrait"],
    UIApplicationSceneManifest={"UIApplicationSupportsMultipleScenes": False},
    NSPhotoLibraryAddUsageDescription="下载的视频需要存入相册",
    NSLocalNetworkUsageDescription="在家时通过局域网连接 Mac 上的下载服务",
), open(app + "/Info.plist", "wb"))
plistlib.dump(dict(common,
    CFBundleIdentifier="local.vdl.ios.share", CFBundleName="Share", CFBundleDisplayName="视频下载",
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
codesign -f -s - "$EXT"
codesign -f -s - "$APP"

(cd "$B" && zip -qry VideoDownloader.ipa Payload)
[[ -z $PUBLIC ]] && cp "$B/VideoDownloader.ipa" ~/Downloads/
echo "OK → ~/Downloads/VideoDownloader.ipa ($(du -h "$B/VideoDownloader.ipa" | cut -f1))"
