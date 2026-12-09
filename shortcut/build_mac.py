import plistlib, uuid, sys
U = lambda: str(uuid.uuid4()).upper()
def tok(s, atts=None):
    return {"Value": {"string": s, "attachmentsByRange": {f"{{{k}, 1}}": v for k, v in (atts or {}).items()}},
            "WFSerializationType": "WFTextTokenString"}
uIn = U()
actions = [
    {"WFWorkflowActionIdentifier": "is.workflow.actions.comment", "WFWorkflowActionParameters": {
        "WFCommentActionText": "下载视频到 Mac 的「下载」文件夹。\n用法：复制分享链接后运行（可设快捷键 / 菜单栏），或在浏览器「共享」菜单里选本指令。"}},
    {"WFWorkflowActionIdentifier": "is.workflow.actions.gettext", "WFWorkflowActionParameters": {
        "UUID": uIn, "CustomOutputName": "链接",
        "WFTextActionText": tok("￼", {0: {"Type": "ExtensionInput"}})}},
    {"WFWorkflowActionIdentifier": "is.workflow.actions.runshellscript", "WFWorkflowActionParameters": {
        "Shell": "/bin/zsh", "InputMode": "as arguments",
        "Input": {"Value": {"OutputUUID": uIn, "OutputName": "链接", "Type": "ActionOutput"},
                  "WFSerializationType": "WFTextTokenAttachment"},
        "Script": '"$HOME/vdl-server/vdl" "$@"'}},
]
wf = {
    "WFWorkflowActions": actions,
    "WFWorkflowClientVersion": "2302.0.4",
    "WFWorkflowMinimumClientVersion": 900, "WFWorkflowMinimumClientVersionString": "900",
    "WFWorkflowIcon": {"WFWorkflowIconStartColor": 4292093695, "WFWorkflowIconGlyphNumber": 59511},
    "WFWorkflowImportQuestions": [],
    "WFWorkflowTypes": ["ActionExtension", "MenuBar", "QuickActions"],
    "WFQuickActionSurfaces": ["Finder", "Services"],
    "WFWorkflowInputContentItemClasses": ["WFURLContentItem", "WFStringContentItem", "WFRichTextContentItem", "WFSafariWebPageContentItem"],
    "WFWorkflowHasShortcutInputVariables": True,
    "WFWorkflowNoInputBehavior": {"Name": "WFWorkflowNoInputBehaviorGetClipboard", "Parameters": {}},
    "WFWorkflowOutputContentItemClasses": [],
}
plistlib.dump(wf, open(sys.argv[1], "wb"), fmt=plistlib.FMT_BINARY)
