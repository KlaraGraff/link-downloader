#ifndef PYHOST_H
#define PYHOST_H

#ifdef __cplusplus
extern "C" {
#endif

/// Host callback invoked by embedded Python via `_ldhost.call(kind, payload_json)` with GIL released.
/// The callback MUST return a `malloc`/`strdup`-allocated UTF-8 JSON string (freed by PyHost.c)
/// and MUST NOT synchronously re-enter `pyhost_call`.
typedef char *(*pyhost_callback_fn)(const char *kind, const char *json);

/// Initializes the embedded CPython 3.13 runtime once on a background thread.
/// Returns 0 on success; on failure returns non-zero and writes a heap-allocated UTF-8 message to `*errorOut`
/// which the caller must release with `pyhost_free`.
int pyhost_start(const char *pythonHome, const char *appSupport, const char *caches, char **errorOut);

/// Dispatches `ios_bridge.dispatch(fn, argsJson)` under the GIL and returns a heap-allocated UTF-8 JSON string.
/// The caller MUST release the returned pointer with `pyhost_free`.
char *pyhost_call(const char *fn, const char *argsJson);

/// Releases any heap string returned by `pyhost_call` or `pyhost_start`'s `errorOut`.
void pyhost_free(char *ptr);

/// Registers (or clears with NULL) the Swift host callback invoked by `_ldhost.call`.
void pyhost_set_host(pyhost_callback_fn host);

#ifdef __cplusplus
}
#endif

#endif /* PYHOST_H */
