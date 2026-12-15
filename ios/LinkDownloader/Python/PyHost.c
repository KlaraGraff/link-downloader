#include "PyHost.h"

#include <CFNetwork/CFNetwork.h>
#include <CoreFoundation/CoreFoundation.h>
#include <Python/Python.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static pthread_mutex_t g_init_lock = PTHREAD_MUTEX_INITIALIZER;
static bool g_started = false;
static bool g_python_initialized = false;
static PyObject *g_dispatch_fn = NULL;
static PyThreadState *g_main_tstate = NULL;
static _Atomic(pyhost_callback_fn) g_host_callback = NULL;

static void set_error_out(char **errorOut, const char *msg) {
    if (!errorOut) {
        return;
    }
    *errorOut = strdup(msg ? msg : "unknown error");
}

static char *json_error_envelope(const char *code, const char *message) {
    const char *safeCode = code ? code : "bridge_error";
    const char *safeMsg = message ? message : "unknown error";

    size_t msgLen = strlen(safeMsg);
    size_t codeLen = strlen(safeCode);
    /* Worst-case escaping expands each char up to 6 bytes (\u00xx). */
    size_t cap = codeLen + msgLen * 6 + 96;
    char *buf = (char *)malloc(cap);
    if (!buf) {
        return NULL;
    }

    char *p = buf;
    p += sprintf(p, "{\"ok\":false,\"code\":\"%s\",\"error\":\"", safeCode);
    for (size_t i = 0; i < msgLen; i++) {
        unsigned char c = (unsigned char)safeMsg[i];
        switch (c) {
            case '"':  *p++ = '\\'; *p++ = '"'; break;
            case '\\': *p++ = '\\'; *p++ = '\\'; break;
            case '\b': *p++ = '\\'; *p++ = 'b'; break;
            case '\f': *p++ = '\\'; *p++ = 'f'; break;
            case '\n': *p++ = '\\'; *p++ = 'n'; break;
            case '\r': *p++ = '\\'; *p++ = 'r'; break;
            case '\t': *p++ = '\\'; *p++ = 't'; break;
            default:
                if (c < 0x20) {
                    p += sprintf(p, "\\u%04x", c);
                } else {
                    *p++ = (char)c;
                }
                break;
        }
    }
    *p++ = '"';
    *p++ = '}';
    *p = '\0';
    return buf;
}

static bool cf_dict_get_bool(CFDictionaryRef dict, CFStringRef key) {
    if (!dict || !key) {
        return false;
    }
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (!val) {
        return false;
    }
    if (CFGetTypeID(val) == CFNumberGetTypeID()) {
        int n = 0;
        if (CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &n)) {
            return n != 0;
        }
    } else if (CFGetTypeID(val) == CFBooleanGetTypeID()) {
        return CFBooleanGetValue((CFBooleanRef)val);
    }
    return false;
}

static int cf_dict_get_int(CFDictionaryRef dict, CFStringRef key) {
    if (!dict || !key) {
        return 0;
    }
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (!val || CFGetTypeID(val) != CFNumberGetTypeID()) {
        return 0;
    }
    int n = 0;
    CFNumberGetValue((CFNumberRef)val, kCFNumberIntType, &n);
    return n;
}

static bool cf_dict_get_string(CFDictionaryRef dict, CFStringRef key, char *out, size_t outSize) {
    if (!dict || !key || !out || outSize == 0) {
        return false;
    }
    CFTypeRef val = CFDictionaryGetValue(dict, key);
    if (!val || CFGetTypeID(val) != CFStringGetTypeID()) {
        return false;
    }
    return CFStringGetCString((CFStringRef)val, out, (CFIndex)outSize, kCFStringEncodingUTF8);
}

static void format_proxy_url(char *out, size_t outSize, const char *scheme, const char *host, int port) {
    if (strchr(host, ':') != NULL && host[0] != '[') {
        snprintf(out, outSize, "%s://[%s]:%d", scheme, host, port);
    } else {
        snprintf(out, outSize, "%s://%s:%d", scheme, host, port);
    }
}

static void pyhost_apply_system_proxy(void) {
    CFDictionaryRef proxyDict = CFNetworkCopySystemProxySettings();
    if (!proxyDict) {
        return;
    }

    char host[512] = {0};
    char url[600] = {0};

    if (cf_dict_get_bool(proxyDict, kCFNetworkProxiesHTTPEnable)) {
        int port = cf_dict_get_int(proxyDict, kCFNetworkProxiesHTTPPort);
        if (port > 0 && cf_dict_get_string(proxyDict, kCFNetworkProxiesHTTPProxy, host, sizeof(host)) && host[0] != '\0') {
            format_proxy_url(url, sizeof(url), "http", host, port);
            setenv("HTTP_PROXY", url, 0);
            setenv("HTTPS_PROXY", url, 0);
            setenv("http_proxy", url, 0);
            setenv("https_proxy", url, 0);
        }
    }

    /* Check HTTPS-specific proxy keys by string name (constants are macOS-only in CFProxySupport.h). */
    if (cf_dict_get_bool(proxyDict, CFSTR("HTTPSEnable"))) {
        int port = cf_dict_get_int(proxyDict, CFSTR("HTTPSPort"));
        memset(host, 0, sizeof(host));
        if (port > 0 && cf_dict_get_string(proxyDict, CFSTR("HTTPSProxy"), host, sizeof(host)) && host[0] != '\0') {
            format_proxy_url(url, sizeof(url), "http", host, port);
            setenv("HTTPS_PROXY", url, 1);
            setenv("https_proxy", url, 1);
        }
    }

    /* Check SOCKS5 proxy keys by string name (also macOS-only constants in CFProxySupport.h). */
    if (cf_dict_get_bool(proxyDict, CFSTR("SOCKSEnable"))) {
        int port = cf_dict_get_int(proxyDict, CFSTR("SOCKSPort"));
        memset(host, 0, sizeof(host));
        if (port > 0 && cf_dict_get_string(proxyDict, CFSTR("SOCKSProxy"), host, sizeof(host)) && host[0] != '\0') {
            format_proxy_url(url, sizeof(url), "socks5", host, port);
            setenv("ALL_PROXY", url, 0);
            setenv("all_proxy", url, 0);
            setenv("HTTP_PROXY", url, 0);
            setenv("HTTPS_PROXY", url, 0);
            setenv("http_proxy", url, 0);
            setenv("https_proxy", url, 0);
        }
    }

    CFRelease(proxyDict);
}

static PyObject *ldhost_call(PyObject *self, PyObject *args) {
    (void)self;
    const char *kind = NULL;
    const char *payload = NULL;
    if (!PyArg_ParseTuple(args, "ss", &kind, &payload)) {
        return NULL;
    }

    pyhost_callback_fn cb = atomic_load(&g_host_callback);
    if (!cb) {
        return PyUnicode_FromString("{\"ok\":false,\"error\":\"host callback not registered\"}");
    }

    char *kindCopy = strdup(kind ? kind : "");
    char *payloadCopy = strdup(payload ? payload : "{}");
    if (!kindCopy || !payloadCopy) {
        free(kindCopy);
        free(payloadCopy);
        return PyErr_NoMemory();
    }

    char *result = NULL;
    Py_BEGIN_ALLOW_THREADS
    result = cb(kindCopy, payloadCopy);
    Py_END_ALLOW_THREADS

    free(kindCopy);
    free(payloadCopy);

    if (!result) {
        return PyUnicode_FromString("{\"ok\":false,\"error\":\"null host callback response\"}");
    }

    PyObject *pyResult = PyUnicode_FromString(result);
    free(result);
    return pyResult;
}

static PyMethodDef g_ldhost_methods[] = {
    {"call", ldhost_call, METH_VARARGS, "Invoke Swift host callback with GIL released."},
    {NULL, NULL, 0, NULL}
};

static struct PyModuleDef g_ldhost_module = {
    PyModuleDef_HEAD_INIT,
    "_ldhost",
    "Native Swift host callback bridge for LinkDownloader iOS.",
    -1,
    g_ldhost_methods
};

static PyObject *PyInit__ldhost(void) {
    return PyModule_Create(&g_ldhost_module);
}

static char *extract_python_error_string(void) {
    PyObject *exc = PyErr_GetRaisedException();
    if (!exc) {
        return strdup("unknown Python error");
    }

    char *formatted = NULL;
    PyObject *tbMod = PyImport_ImportModule("traceback");
    if (tbMod) {
        PyObject *fmtFn = PyObject_GetAttrString(tbMod, "format_exception_only");
        if (fmtFn) {
            PyObject *lines = PyObject_CallFunctionObjArgs(fmtFn, (PyObject *)Py_TYPE(exc), exc, NULL);
            if (lines) {
                PyObject *sep = PyUnicode_FromString("");
                PyObject *joined = sep ? PyUnicode_Join(sep, lines) : NULL;
                if (joined) {
                    const char *utf8 = PyUnicode_AsUTF8(joined);
                    if (utf8) {
                        formatted = strdup(utf8);
                    }
                    Py_DECREF(joined);
                }
                Py_XDECREF(sep);
                Py_DECREF(lines);
            }
            Py_DECREF(fmtFn);
        }
        Py_DECREF(tbMod);
    }

    if (!formatted) {
        PyObject *strObj = PyObject_Str(exc);
        if (strObj) {
            const char *utf8 = PyUnicode_AsUTF8(strObj);
            if (utf8) {
                formatted = strdup(utf8);
            }
            Py_DECREF(strObj);
        }
    }

    Py_DECREF(exc);
    PyErr_Clear();

    if (!formatted) {
        return strdup("unformattable Python exception");
    }
    /* Trim trailing newlines for cleaner single-line diagnostics. */
    size_t len = strlen(formatted);
    while (len > 0 && (formatted[len - 1] == '\n' || formatted[len - 1] == '\r')) {
        formatted[--len] = '\0';
    }
    return formatted;
}

static bool path_exists(const char *path) {
    struct stat st;
    return path && stat(path, &st) == 0;
}

int pyhost_start(const char *pythonHome, const char *appSupport, const char *caches, char **errorOut) {
    pthread_mutex_lock(&g_init_lock);

    if (g_started) {
        pthread_mutex_unlock(&g_init_lock);
        return 0;
    }

    if (!pythonHome || !pythonHome[0] || !appSupport || !appSupport[0] || !caches || !caches[0]) {
        set_error_out(errorOut, "pythonHome, appSupport, and caches must be non-empty paths");
        pthread_mutex_unlock(&g_init_lock);
        return -1;
    }

    setenv("APPDATA", appSupport, 1);
    setenv("HOME", appSupport, 1);
    setenv("TMPDIR", caches, 1);
    setenv("NO_COLOR", "1", 1);
    setenv("PYTHON_COLORS", "0", 1);
#ifdef LD_DISTRIBUTION_TESTFLIGHT
    setenv("LD_DISABLE_CORE_UPDATE", "1", 1);
#endif

    /* Configure OpenSSL CA bundle from bundled certifi so stdlib urllib/ssl works on iOS. */
    if (!getenv("SSL_CERT_FILE")) {
        char certPath[2048];
        snprintf(certPath, sizeof(certPath), "%s/app_packages/certifi/cacert.pem", pythonHome);
        if (path_exists(certPath)) {
            setenv("SSL_CERT_FILE", certPath, 1);
        } else {
            snprintf(certPath, sizeof(certPath), "%s/lib/python3.13/site-packages/certifi/cacert.pem", pythonHome);
            if (path_exists(certPath)) {
                setenv("SSL_CERT_FILE", certPath, 1);
            }
        }
    }

    pyhost_apply_system_proxy();

    if (!g_python_initialized) {
        if (PyImport_AppendInittab("_ldhost", PyInit__ldhost) == -1) {
            set_error_out(errorOut, "Failed to register built-in module _ldhost");
            pthread_mutex_unlock(&g_init_lock);
            return -1;
        }

        PyPreConfig preconfig;
        PyPreConfig_InitIsolatedConfig(&preconfig);
        preconfig.utf8_mode = 1;

        PyStatus status = Py_PreInitialize(&preconfig);
        if (PyStatus_Exception(status)) {
            set_error_out(errorOut, status.err_msg ? status.err_msg : "Py_PreInitialize failed");
            pthread_mutex_unlock(&g_init_lock);
            return -1;
        }

        PyConfig config;
        PyConfig_InitIsolatedConfig(&config);
        config.buffered_stdio = 0;
        config.write_bytecode = 0;
        config.install_signal_handlers = 0;

        status = PyConfig_SetBytesString(&config, &config.home, pythonHome);
        if (PyStatus_Exception(status)) {
            set_error_out(errorOut, status.err_msg ? status.err_msg : "PyConfig_SetBytesString(home) failed");
            PyConfig_Clear(&config);
            pthread_mutex_unlock(&g_init_lock);
            return -1;
        }

        status = PyConfig_Read(&config);
        if (PyStatus_Exception(status)) {
            set_error_out(errorOut, status.err_msg ? status.err_msg : "PyConfig_Read failed");
            PyConfig_Clear(&config);
            pthread_mutex_unlock(&g_init_lock);
            return -1;
        }

        char srcDir[2048];
        char pkgDir[2048];
        snprintf(srcDir, sizeof(srcDir), "%s/src", pythonHome);
        snprintf(pkgDir, sizeof(pkgDir), "%s/app_packages", pythonHome);

        status = Py_InitializeFromConfig(&config);
        PyConfig_Clear(&config);
        if (PyStatus_Exception(status)) {
            set_error_out(errorOut, status.err_msg ? status.err_msg : "Py_InitializeFromConfig failed");
            pthread_mutex_unlock(&g_init_lock);
            return -1;
        }

        g_python_initialized = true;

        /* Prepend python/src and add python/app_packages to sys.path while preserving CPython's stdlib paths. */
        PyObject *sysPath = PySys_GetObject("path");
        if (sysPath && PyList_Check(sysPath)) {
            PyObject *pySrcDir = PyUnicode_FromString(srcDir);
            if (pySrcDir) {
                if (PySequence_Contains(sysPath, pySrcDir) == 0) {
                    PyList_Insert(sysPath, 0, pySrcDir);
                }
                Py_DECREF(pySrcDir);
            }
            if (path_exists(pkgDir)) {
                PyObject *pyPkgDir = PyUnicode_FromString(pkgDir);
                if (pyPkgDir) {
                    if (PySequence_Contains(sysPath, pyPkgDir) == 0) {
                        PyList_Append(sysPath, pyPkgDir);
                    }
                    Py_DECREF(pyPkgDir);
                }
            }
        }
        PyErr_Clear();

        /* Ensure .pth processing via site.addsitedir when app_packages exists. */
        if (path_exists(pkgDir)) {
            PyObject *siteMod = PyImport_ImportModule("site");
            if (siteMod) {
                PyObject *addSiteDir = PyObject_GetAttrString(siteMod, "addsitedir");
                if (addSiteDir) {
                    PyObject *res = PyObject_CallFunction(addSiteDir, "s", pkgDir);
                    Py_XDECREF(res);
                    Py_DECREF(addSiteDir);
                }
                Py_DECREF(siteMod);
            }
            PyErr_Clear();
        }

        PyObject *bridgeMod = PyImport_ImportModule("ios_bridge");
        if (!bridgeMod) {
            char *pyErr = extract_python_error_string();
            set_error_out(errorOut, pyErr);
            free(pyErr);
            g_main_tstate = PyEval_SaveThread();
            pthread_mutex_unlock(&g_init_lock);
            return -1;
        }

        PyObject *dispatch = PyObject_GetAttrString(bridgeMod, "dispatch");
        Py_DECREF(bridgeMod);
        if (!dispatch || !PyCallable_Check(dispatch)) {
            Py_XDECREF(dispatch);
            set_error_out(errorOut, "ios_bridge.dispatch is missing or not callable");
            g_main_tstate = PyEval_SaveThread();
            pthread_mutex_unlock(&g_init_lock);
            return -1;
        }

        g_dispatch_fn = dispatch;
        g_started = true;
        g_main_tstate = PyEval_SaveThread();
        pthread_mutex_unlock(&g_init_lock);
        return 0;
    }

    /* Retry importing ios_bridge if Python was initialized earlier but bridge import failed. */
    PyGILState_STATE gstate = PyGILState_Ensure();
    PyObject *bridgeMod = PyImport_ImportModule("ios_bridge");
    if (!bridgeMod) {
        char *pyErr = extract_python_error_string();
        set_error_out(errorOut, pyErr);
        free(pyErr);
        PyGILState_Release(gstate);
        pthread_mutex_unlock(&g_init_lock);
        return -1;
    }
    PyObject *dispatch = PyObject_GetAttrString(bridgeMod, "dispatch");
    Py_DECREF(bridgeMod);
    if (!dispatch || !PyCallable_Check(dispatch)) {
        Py_XDECREF(dispatch);
        set_error_out(errorOut, "ios_bridge.dispatch is missing or not callable");
        PyGILState_Release(gstate);
        pthread_mutex_unlock(&g_init_lock);
        return -1;
    }
    g_dispatch_fn = dispatch;
    g_started = true;
    PyGILState_Release(gstate);
    pthread_mutex_unlock(&g_init_lock);
    return 0;
}

char *pyhost_call(const char *fn, const char *argsJson) {
    if (!g_started || !g_dispatch_fn) {
        return json_error_envelope("not_started", "Python runtime is not started");
    }

    PyGILState_STATE gstate = PyGILState_Ensure();

    PyObject *res = PyObject_CallFunction(
        g_dispatch_fn,
        "ss",
        fn ? fn : "",
        argsJson ? argsJson : "{}"
    );

    char *out = NULL;
    if (!res) {
        char *errMsg = extract_python_error_string();
        out = json_error_envelope("python_exception", errMsg);
        free(errMsg);
    } else if (PyUnicode_Check(res)) {
        const char *utf8 = PyUnicode_AsUTF8(res);
        out = utf8 ? strdup(utf8) : json_error_envelope("encoding_error", "Failed to convert Python string to UTF-8");
        Py_DECREF(res);
    } else {
        PyObject *strObj = PyObject_Str(res);
        Py_DECREF(res);
        if (strObj) {
            const char *utf8 = PyUnicode_AsUTF8(strObj);
            out = utf8 ? strdup(utf8) : json_error_envelope("encoding_error", "Failed to stringify Python return value");
            Py_DECREF(strObj);
        } else {
            char *errMsg = extract_python_error_string();
            out = json_error_envelope("python_exception", errMsg);
            free(errMsg);
        }
    }

    PyGILState_Release(gstate);
    return out ? out : strdup("{\"ok\":false,\"code\":\"oom\",\"error\":\"Out of memory\"}");
}

void pyhost_free(char *ptr) {
    free(ptr);
}

void pyhost_set_host(pyhost_callback_fn host) {
    atomic_store(&g_host_callback, host);
}
