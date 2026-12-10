import base64, plistlib, uuid, sys, os
# 生成 iPhone 快捷指令「视频下载-本机」：不经过 Mac，用 a-Shell 在手机上跑 yt-dlp 下载后存相册
# 用法：python3 build_local.py <输出文件>      （脚本 phone/vdl_local.py 会内置进快捷指令）
HERE = os.path.dirname(os.path.abspath(__file__))
script = open(os.path.join(HERE, "..", "phone", "vdl_local.py"), "rb").read()
B64 = base64.b64encode(script).decode()
U = lambda: str(uuid.uuid4()).upper()
ASHELL = "AsheKube.app.a-Shell."


def tok(s, atts=None):
    return {"Value": {"string": s, "attachmentsByRange": {f"{{{k}, 1}}": v for k, v in (atts or {}).items()}},
            "WFSerializationType": "WFTextTokenString"}


def out(u, name):
    return {"OutputUUID": u, "OutputName": name, "Type": "ActionOutput"}


def ref(u, name):
    return {"Value": out(u, name), "WFSerializationType": "WFTextTokenAttachment"}


def act(ident, **p):
    full = ident if ident.startswith(ASHELL) else "is.workflow.actions." + ident
    return {"WFWorkflowActionIdentifier": full, "WFWorkflowActionParameters": p}


def text_with(parts):
    s, atts = "", {}
    for x in parts:
        if isinstance(x, tuple):
            atts[len(s)] = out(*x)
            s += "￼"
        else:
            s += x
    return tok(s, atts)


def ashell(commands, uid=None):
    """a-Shell「执行命令」：打开 a-Shell 窗口运行（下载要在前台才不会被系统挂起）"""
    p = {"command": commands, "openWindow": "open"}
    if uid:
        p["UUID"] = uid
    return act(ASHELL + "ExecuteCommandIntent", **p)


def get_text(path, uid_file, uid_text, name):
    return [act(ASHELL + "GetFileIntent", UUID=uid_file, fileName=path, copyFile=True),
            act("detect.text", UUID=uid_text, WFInput=ref(uid_file, "文件"), CustomOutputName=name)]


uIn, uEnc, uOF, uOpt, uLines, uPick, uQ, uRF, uRes, uVid = (U() for _ in range(10))
gErr, gOk = U(), U()
setup = "python3 -c \"import base64;open('vdl_local.py','wb').write(base64.b64decode('" + B64 + "'))\""

actions = [
    act("comment", WFCommentActionText="不经过 Mac，直接在 iPhone 上用 a-Shell 下载（需要先安装 a-Shell）。\n"
                                       "第一次运行会自动安装 yt-dlp，稍等一会儿。下载过程中 a-Shell 要留在前台。\n"
                                       "YouTube 在 a-Shell 里解析受限，失败时请用 Mac 下载。"),
    act("gettext", UUID=uIn, WFTextActionText=tok("￼", {0: {"Type": "ExtensionInput"}}), CustomOutputName="分享内容"),
    act("urlencode", UUID=uEnc, WFInput=text_with([(uIn, "分享内容")]), CustomOutputName="编码链接"),
    # 1. 写入脚本 + 解析清晰度
    ashell(["cd ~/Documents", setup, text_with(["python3 vdl_local.py options enc:", (uEnc, "编码链接")])]),
    *get_text("vdl/options.txt", uOF, uOpt, "选项"),
    act("conditional", GroupingIdentifier=gErr, WFControlFlowMode=0, WFCondition=99, WFConditionalActionString="错误",
        WFInput={"Type": "Variable", "Variable": ref(uOpt, "选项")}),
    act("alert", WFAlertActionTitle="无法下载", WFAlertActionMessage=text_with([(uOpt, "选项")]),
        WFAlertActionCancelButtonShown=False),
    act("exit"),
    act("conditional", GroupingIdentifier=gErr, WFControlFlowMode=2),
    act("text.split", UUID=uLines, text=text_with([(uOpt, "选项")]), WFTextSeparator="New Lines",
        CustomOutputName="清晰度列表"),
    act("choosefromlist", UUID=uPick, WFInput=ref(uLines, "清晰度列表"),
        WFChooseFromListActionPrompt="选择清晰度（本机下载）", CustomOutputName="所选清晰度"),
    act("urlencode", UUID=uQ, WFInput=text_with([(uPick, "所选清晰度")]), CustomOutputName="编码清晰度"),
    # 2. 下载
    ashell(["cd ~/Documents", text_with(["python3 vdl_local.py download enc:", (uQ, "编码清晰度"),
                                         " enc:", (uEnc, "编码链接")])]),
    *get_text("vdl/result.txt", uRF, uRes, "结果"),
    act("conditional", GroupingIdentifier=gOk, WFControlFlowMode=0, WFCondition=99, WFConditionalActionString="错误",
        WFInput={"Type": "Variable", "Variable": ref(uRes, "结果")}),
    act("alert", WFAlertActionTitle="下载失败", WFAlertActionMessage=text_with([(uRes, "结果")]),
        WFAlertActionCancelButtonShown=False),
    act("conditional", GroupingIdentifier=gOk, WFControlFlowMode=1),
    act(ASHELL + "GetFileIntent", UUID=uVid, fileName="vdl/video.mp4", copyFile=True),
    act("savetocameraroll", WFInput=ref(uVid, "文件")),
    act("notification", WFNotificationActionTitle="视频下载", WFNotificationActionBody="✅ 已保存到相册（本机下载）"),
    act("conditional", GroupingIdentifier=gOk, WFControlFlowMode=2),
]
wf = {
    "WFWorkflowActions": actions,
    "WFWorkflowClientVersion": "2302.0.4",
    "WFWorkflowMinimumClientVersion": 900,
    "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowIcon": {"WFWorkflowIconStartColor": 463140863, "WFWorkflowIconGlyphNumber": 59511},
    "WFWorkflowImportQuestions": [],
    "WFWorkflowTypes": ["ActionExtension"],
    "WFWorkflowInputContentItemClasses": ["WFURLContentItem", "WFStringContentItem", "WFRichTextContentItem"],
    "WFWorkflowHasShortcutInputVariables": True,
    "WFWorkflowNoInputBehavior": {"Name": "WFWorkflowNoInputBehaviorGetClipboard", "Parameters": {}},
    "WFWorkflowOutputContentItemClasses": [],
    "WFQuickActionSurfaces": [],
}
plistlib.dump(wf, open(sys.argv[1], "wb"), fmt=plistlib.FMT_BINARY)
print("ok", len(B64), "bytes of script")
