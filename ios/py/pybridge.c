#include <Python/Python.h>
#include <stdlib.h>
#include <dlfcn.h>
#include <string.h>
#include "pybridge.h"

static int inited = 0;
static char last_err[512] = "";
const char *vdl_py_last_error(void) { return last_err; }
#define FAIL_IF(code) if (PyStatus_Exception(st)) { snprintf(last_err, sizeof last_err, "%s: %s", st.func ? st.func : "", st.err_msg ? st.err_msg : ""); rc = code; goto fail; }

int vdl_py_init(const char *exe, const char *home, const char *paths) {
    if (inited) return 0;
    PyStatus st;
    int rc = 0;
    PyPreConfig pre;
    PyConfig cfg;
    PyPreConfig_InitIsolatedConfig(&pre);
    pre.utf8_mode = 1;
    st = Py_PreInitialize(&pre);
    if (PyStatus_Exception(st)) { snprintf(last_err, sizeof last_err, "%s", st.err_msg ? st.err_msg : ""); return 1; }
    PyConfig_InitIsolatedConfig(&cfg);
    cfg.buffered_stdio = 0;
    cfg.write_bytecode = 0;
    cfg.install_signal_handlers = 0;
    st = PyConfig_SetBytesString(&cfg, &cfg.executable, exe);
    FAIL_IF(2)
    st = PyConfig_SetBytesString(&cfg, &cfg.home, home);
    FAIL_IF(2)
    st = PyConfig_Read(&cfg);
    FAIL_IF(2)
    st = Py_InitializeFromConfig(&cfg);
    FAIL_IF(3)
    PyConfig_Clear(&cfg);
    // 把 App 自己的目录加到 sys.path 最前面（标准库路径由 Python 按 home 自动算）
    PyObject *sys_path = PySys_GetObject("path");
    char *copy = strdup(paths), *save = NULL;
    Py_ssize_t i = 0;
    for (char *p = strtok_r(copy, ":", &save); p; p = strtok_r(NULL, ":", &save)) {
        PyObject *s = PyUnicode_FromString(p);
        PyList_Insert(sys_path, i++, s);
        Py_DECREF(s);
    }
    free(copy);
    PyEval_SaveThread();  // 释放 GIL，之后各线程用 PyGILState_Ensure 调用
    inited = 1;
    return 0;
fail:
    PyConfig_Clear(&cfg);
    return rc;
}

static char *err_json(const char *msg) {
    const char *head = "{\"error\":\"";
    size_t n = strlen(msg);
    char *out = malloc(strlen(head) + n * 6 + 4), *o = out;
    o += sprintf(o, "%s", head);
    for (size_t i = 0; i < n; i++) {
        unsigned char c = (unsigned char)msg[i];
        if (c == '"' || c == '\\') { *o++ = '\\'; *o++ = c; }
        else if (c < 0x20) { o += sprintf(o, "\\u%04x", c); }
        else *o++ = c;
    }
    strcpy(o, "\"}");
    return out;
}

char *vdl_py_call(const char *func, const char *arg) {
    if (!inited) return err_json("Python 没有初始化");
    PyGILState_STATE g = PyGILState_Ensure();
    char *result = NULL;
    PyObject *mod = PyImport_ImportModule("vdl_bridge");
    if (mod) {
        PyObject *r = PyObject_CallMethod(mod, "call", "ss", func, arg);
        if (r) {
            const char *s = PyUnicode_AsUTF8(r);
            result = s ? strdup(s) : NULL;
            Py_DECREF(r);
        }
        Py_DECREF(mod);
    }
    if (!result) {
        PyObject *exc = PyErr_GetRaisedException();
        PyObject *s = exc ? PyObject_Str(exc) : NULL;
        const char *m = s ? PyUnicode_AsUTF8(s) : "Python 出错";
        result = err_json(m ? m : "Python 出错");
        Py_XDECREF(s);
        Py_XDECREF(exc);
        PyErr_Clear();
    }
    PyGILState_Release(g);
    return result;
}

void vdl_py_free(char *p) { free(p); }

/// Python.framework 是弱链接：加载失败时 App 照常启动，这里返回 0
int vdl_py_available(void) { return dlsym(RTLD_DEFAULT, "Py_PreInitialize") != NULL; }
