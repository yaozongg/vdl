import plistlib, uuid, sys
# 生成 iPhone 用的「视频下载」快捷指令（未签名）
# 用法：python3 build.py <token.txt> <服务器地址> <输出文件>
token = open(sys.argv[1]).read().strip()
host = sys.argv[2]
U = lambda: str(uuid.uuid4()).upper()


def tok(s, atts=None):
    return {"Value": {"string": s, "attachmentsByRange": {f"{{{k}, 1}}": v for k, v in (atts or {}).items()}},
            "WFSerializationType": "WFTextTokenString"}


def out(u, name):
    return {"OutputUUID": u, "OutputName": name, "Type": "ActionOutput"}


def ref(u, name):
    return {"Value": out(u, name), "WFSerializationType": "WFTextTokenAttachment"}


def act(ident, **p):
    return {"WFWorkflowActionIdentifier": "is.workflow.actions." + ident, "WFWorkflowActionParameters": p}


def text_with(parts):
    """parts: 字符串或 (uuid, name) 变量，拼成一个带变量的文本"""
    s, atts = "", {}
    for x in parts:
        if isinstance(x, tuple):
            atts[len(s)] = out(*x)
            s += "￼"
        else:
            s += x
    return tok(s, atts)


uS, uIn, uEnc, uOpt, uLines, uPick, uQenc, uJob, uP, uSt, uFile = (U() for _ in range(11))
gErr, gRep, gIf1, gIf2, gIf3 = (U() for _ in range(5))
base = f"http://{host}:8765"
VAR = {"Type": "Variable", "VariableName": "状态"}
var_ref = {"Value": VAR, "WFSerializationType": "WFTextTokenAttachment"}


def api(path, *parts):
    return text_with([(uS, "服务器"), f"/{path}?token={token}"] + list(parts))


def cond(group, mode, **kw):
    return act("conditional", GroupingIdentifier=group, WFControlFlowMode=mode, **kw)


def report(msg):
    return act("downloadurl", WFURL=api("report", f"&msg={msg}"))


actions = [
    act("comment", WFCommentActionText="在抖音/小红书/B站/YouTube/X/Instagram/TikTok 点「分享」→ 选本快捷指令；或复制链接后直接运行。\n需要：Mac 上的下载服务在运行，且 iPhone 已打开 Tailscale。\n流程：选清晰度 → Mac 后台下载 → 自动存入相册。"),
    act("gettext", UUID=uS, WFTextActionText=base, CustomOutputName="服务器"),
    act("gettext", UUID=uIn, WFTextActionText=tok("\ufffc", {0: {"Type": "ExtensionInput"}}), CustomOutputName="分享内容"),
    act("urlencode", UUID=uEnc, WFInput=text_with([(uIn, "分享内容")]), CustomOutputName="编码链接"),
    # 1. 问 Mac 有哪些清晰度
    act("downloadurl", UUID=uOpt, WFURL=api("options", "&url=", (uEnc, "编码链接")), CustomOutputName="选项"),
    cond(gErr, 0, WFCondition=99, WFConditionalActionString="错误",
         WFInput={"Type": "Variable", "Variable": ref(uOpt, "选项")}),
    report("options-error"),
    act("alert", WFAlertActionTitle="无法下载", WFAlertActionMessage=text_with([(uOpt, "选项")]),
        WFAlertActionCancelButtonShown=False),
    act("exit"),
    cond(gErr, 2),
    act("text.split", UUID=uLines, text=text_with([(uOpt, "选项")]), WFTextSeparator="New Lines",
        CustomOutputName="清晰度列表"),
    act("choosefromlist", UUID=uPick, WFInput=ref(uLines, "清晰度列表"),
        WFChooseFromListActionPrompt="选择清晰度（预估大小）", CustomOutputName="所选清晰度"),
    act("urlencode", UUID=uQenc, WFInput=text_with([(uPick, "所选清晰度")]), CustomOutputName="编码清晰度"),
    # 2. 让 Mac 开始下载，拿到任务号
    act("downloadurl", UUID=uJob, WFURL=api("start", "&q=", (uQenc, "编码清晰度"), "&url=", (uEnc, "编码链接")),
        CustomOutputName="任务号"),
    act("notification", WFNotificationActionTitle="视频下载",
        WFNotificationActionBody=text_with(["⏳ Mac 正在下载：", (uPick, "所选清晰度")]), WFNotificationActionSound=False),
    # 3. 每 2 秒查一次进度（最多约 10 分钟）
    act("gettext", UUID=uP, WFTextActionText="pending"),
    act("setvariable", WFVariableName="状态", WFInput=ref(uP, "文本")),
    act("repeat.count", GroupingIdentifier=gRep, WFControlFlowMode=0, WFRepeatCount=300),
    cond(gIf1, 0, WFCondition=99, WFConditionalActionString="pending",
         WFInput={"Type": "Variable", "Variable": var_ref}),
    act("downloadurl", UUID=uSt, WFURL=api("status", "&id=", (uJob, "任务号")), CustomOutputName="进度"),
    act("setvariable", WFVariableName="状态", WFInput=ref(uSt, "进度")),
    cond(gIf2, 0, WFCondition=99, WFConditionalActionString="pending",
         WFInput={"Type": "Variable", "Variable": ref(uSt, "进度")}),
    act("delay", WFDelayTime=2),
    cond(gIf2, 2),
    cond(gIf1, 2),
    act("repeat.count", GroupingIdentifier=gRep, WFControlFlowMode=2),
    # 4. 取回文件存相册
    cond(gIf3, 0, WFCondition=99, WFConditionalActionString="ready",
         WFInput={"Type": "Variable", "Variable": var_ref}),
    act("downloadurl", UUID=uFile, WFURL=api("file", "&id=", (uJob, "任务号")), CustomOutputName="视频"),
    act("savetocameraroll", WFInput=ref(uFile, "视频")),
    report("saved"),
    act("notification", WFNotificationActionTitle="视频下载", WFNotificationActionBody="✅ 已保存到相册"),
    cond(gIf3, 1),
    report("fail"),
    act("alert", WFAlertActionTitle="下载失败", WFAlertActionMessage=tok("\ufffc", {0: VAR}),
        WFAlertActionCancelButtonShown=False),
    cond(gIf3, 2),
]
wf = {
    "WFWorkflowActions": actions,
    "WFWorkflowClientVersion": "2302.0.4",
    "WFWorkflowMinimumClientVersion": 900,
    "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4282601983, "WFWorkflowIconGlyphNumber": 59511},
    "WFWorkflowImportQuestions": [],
    "WFWorkflowTypes": ["ActionExtension"],
    "WFWorkflowInputContentItemClasses": ["WFURLContentItem", "WFStringContentItem", "WFRichTextContentItem"],
    "WFWorkflowHasShortcutInputVariables": True,
    "WFWorkflowNoInputBehavior": {"Name": "WFWorkflowNoInputBehaviorGetClipboard", "Parameters": {}},
    "WFWorkflowOutputContentItemClasses": [],
    "WFQuickActionSurfaces": [],
}
plistlib.dump(wf, open(sys.argv[3], "wb"), fmt=plistlib.FMT_BINARY)
