// Swift 调用内置 Python 的最小桥接
#ifndef PYBRIDGE_H
#define PYBRIDGE_H
/// 初始化解释器（只做一次）。exe=App 可执行文件（扩展模块按它定位 Frameworks），home=python 目录，
/// paths=额外的 sys.path（冒号分隔）。成功返回 0
int vdl_py_init(const char *exe, const char *home, const char *paths);
/// 调用 vdl_bridge.call(func, arg)，返回 JSON 字符串（需要 vdl_py_free 释放）
char *vdl_py_call(const char *func, const char *arg);
void vdl_py_free(char *p);
/// 初始化失败时的原因
const char *vdl_py_last_error(void);
/// Python.framework 是否已加载
int vdl_py_available(void);
#endif
