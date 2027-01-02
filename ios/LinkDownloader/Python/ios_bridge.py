"""iOS Python adapter layer (PLAN.md §5.1 / §5.3 / §8 / §15.1).

Bridge responsibilities:
- Single JSON entrypoint `dispatch(fn, args_json)` with strict whitelist.
- Reverse host callbacks via built-in `_ldhost.call(kind, payload_json)` (GIL released in PyHost.c).
- Pure-Python `threading.Event` cancellation (zero cross-language polling overhead).
- Level-1 progress throttling (0.25 s, immediate on stage change).
- Overrides `bridge_download._join_motion` to emit `live_pairs` for iOS Live Photos.
- Background URLSession handoff (`handoff_export` / `handoff_import`) over `fastdl.py` `.part.vdstate`.
- Registers `IosJscJCP` YouTube JS Challenge provider backed by Swift JavaScriptCore.
"""

from __future__ import annotations

import base64
import gc
import json
import os
import re
import sqlite3
import sys
import tempfile
import threading
import time
from typing import Any, Callable
from urllib.parse import urlsplit

import ios_pictures  # type: ignore[import-not-found]

try:
    import _ldhost  # type: ignore[import-not-found]
except ImportError:
    _ldhost = None

# Upstream restarts its parse:N counter at 1. Expose only process-scoped
# video handles to iOS and unwrap them before calling the shared bridge.
_VIDEO_PREFIX = f"ios:{os.urandom(16).hex()}:"
_bridge = None
_state_lock = threading.Lock()
_task_cancels: dict[str, threading.Event] = {}
_parse_cancels: dict[str, threading.Event] = {}
_comment_cancels: dict[str, threading.Event] = {}
_active_downloads: dict[str, dict[str, Any]] = {}

_preload_duration_ms: int = 0
_extractor_count: int = 0
_jsc_registered: bool = False
_motion_patched: bool = False
_proxy_settings_patched: bool = False
_rank_urls_patched: bool = False
_current_proxy: str = ""
_tls = threading.local()

_ranked_urls_cache: dict[tuple[str, frozenset[str]], list[str]] = {}
_ranked_host_speeds: dict[str, dict[str, float]] = {}
_ranked_host_order: dict[str, list[str]] = {}
_ranked_task_order: list[str] = []
_MAX_RANKED_TASKS = 64

# Optional test hook replacing `_ldhost.call(kind, payload_json)` on host Python 3.
_host_call_override: Callable[[str, str], str] | None = None

# 0 defers chunk sizing to Swift's 64 MB macro-chunk default; positive site caps (e.g. YouTube 10 MB) are passed through.
DEFAULT_MAX_CHUNK_BYTES = 0


def _set_host_call_for_test(fn: Callable[[str, str], str] | None) -> None:
    global _host_call_override
    _host_call_override = fn


def _host_call(kind: str, payload: dict[str, Any]) -> dict[str, Any]:
    raw_in = json.dumps(payload, ensure_ascii=False)
    if _host_call_override is not None:
        raw_out = _host_call_override(kind, raw_in)
    elif _ldhost is not None:
        raw_out = _ldhost.call(kind, raw_in)
    else:
        return {"ok": False, "error": "_ldhost module unavailable"}
    if not raw_out:
        return {"ok": False, "error": "empty host response"}
    try:
        parsed = json.loads(raw_out)
        return parsed if isinstance(parsed, dict) else {"ok": True, "value": parsed}
    except ValueError as exc:
        return {"ok": False, "error": f"invalid host JSON: {exc}"}


def _ensure_bridge():
    global _bridge
    if _bridge is None:
        import android_bridge  # type: ignore[import-not-found]

        # Enforce identity before the shared URL refresher overlays the old metadata.
        from app import fastdl
        fastdl.STRICT_RANGES = True
        android_bridge._verify_refresh_identity = True
        android_bridge._guard_fallback_ranges = _guard_fallback_ranges
        _bridge = android_bridge
    return _bridge


class _SizedResponse:
    """HttpFD appends every read to its reusable .part. Verify EOF before its first read."""

    def __init__(self, response, expected):
        from app import fastdl

        length = fastdl._header(response, "Content-Length")
        if length and (not length.isascii() or not length.isdigit() or int(length) != expected):
            raise fastdl.DownloadFailed("服务器返回的文件大小不对")
        self._response = response
        self._remaining = expected
        self._verified = None

    def __getattr__(self, name):
        return getattr(self._response, name)

    def __enter__(self):
        return self

    def __exit__(self, *args):
        self.close()

    def close(self):
        if self._verified is not None:
            self._verified.close()
        self._response.close()

    def _stage(self):
        from app import fastdl

        # Open-ended resumes can span the entire file. Bound memory per response.
        staged = tempfile.SpooledTemporaryFile(max_size=512 * 1024)
        try:
            left = self._remaining
            while left:
                block = self._response.read(min(left, 128 * 1024))
                if not block or len(block) > left:
                    raise fastdl.DownloadFailed("服务器返回的文件大小不对")
                staged.write(block)
                left -= len(block)
            if self._response.read(1):
                raise fastdl.DownloadFailed("服务器返回的文件大小不对")
            staged.seek(0)
            return staged
        except BaseException:
            staged.close()
            raise
        finally:
            self._response.close()

    def read(self, size=None):
        if not self._remaining or size == 0:
            return b""
        if self._verified is None:
            self._verified = self._stage()
        block = self._verified.read(size)
        self._remaining -= len(block)
        if not self._remaining:
            self._verified.close()
        return block


def _guard_fallback_ranges(ydl: Any, fmt: dict[str, Any]) -> None:
    """Check requests from yt-dlp's single-connection and fragment downloaders before they read."""
    from app import fastdl, fragfix

    send = ydl.urlopen
    totals = {}
    tags = {}
    live_wrappers = []
    add_close_hook = getattr(ydl, "add_close_hook", None)
    if callable(add_close_hook):
        def close_wrappers():
            while live_wrappers:
                live_wrappers.pop().close()
        add_close_hook(close_wrappers)
    if fmt.get("url") and fmt.get("filesize"):
        totals[fmt["url"]] = int(fmt["filesize"])
    lock = threading.Lock()

    def checked(request):
        requested = getattr(request, "headers", {}).get("Range")
        response = send(request)
        try:
            status = fastdl._status(response)
            content_range = fastdl._header(response, "Content-Range")
            bounds = re.fullmatch(r"bytes=([0-9]+)-([0-9]*)", requested or "bytes=0-", re.I)
            if not bounds:
                raise fastdl.DownloadFailed("无效的分段请求")
            start = int(bounds[1])
            end = int(bounds[2]) + 1 if bounds[2] else None
            url = getattr(request, "url", request)
            with lock:
                known = totals.get(url)
                if status == 200 and not content_range and start == 0 and (end is None or end == known):
                    length = fastdl._header(response, "Content-Length")
                    if not known and length and length.isascii() and length.isdigit():
                        known = int(length)
                    wrapper = _SizedResponse(response, known) if known else response
                    if isinstance(wrapper, _SizedResponse):
                        live_wrappers.append(wrapper)
                    return wrapper
                span = fastdl._CONTENT_RANGE.fullmatch(content_range.strip())
                if status == 206 and start and (int(span[3]) <= start if span and span[3] != "*"
                                                else fastdl._header(response, "Content-Length") == "0"):
                    raise fastdl.DownloadFailed(fragfix.PAST_END)
                if status != 206 or not span or span[3] == "*":
                    raise fastdl.DownloadFailed("服务器没有按分段返回")
                total = int(span[3])
                fastdl._check_range(response, start, known, end if end is not None else total)
                tag = fastdl._strong_tag(response)
                if tag and not fastdl._same_tag(tags.setdefault(url, tag), tag):
                    raise fastdl.DownloadFailed("服务器上的文件和刚才的不一样")
                totals[url] = total
            wrapper = _SizedResponse(response, int(span[2]) + 1 - start)
            live_wrappers.append(wrapper)
            return wrapper
        except Exception:
            response.close()
            raise

    ydl.urlopen = checked


def _ok(data: Any) -> str:
    return json.dumps({"ok": True, "data": data}, ensure_ascii=False)


def _err(code: str, message: str) -> str:
    return json.dumps({"ok": False, "code": code, "error": message}, ensure_ascii=False)


def _parse_json_str(raw: Any) -> Any:
    if isinstance(raw, str):
        return json.loads(raw)
    return raw


# ---------------------------------------------------------------------------
# Proxy objects replacing Android Kotlin objects (PLAN.md §5.1 / §15.1)
# ---------------------------------------------------------------------------


class _Crypto:
    def encrypt(self, b64_plain: str) -> str:
        res = _host_call("crypto.encrypt", {"b64": b64_plain})
        if not res.get("ok"):
            raise OSError(res.get("error") or "iOS keychain encrypt failed")
        return str(res["b64"])

    def decrypt(self, b64_cipher: str) -> str:
        res = _host_call("crypto.decrypt", {"b64": b64_cipher})
        if not res.get("ok"):
            raise OSError(res.get("error") or "iOS keychain decrypt failed")
        return str(res["b64"])


class _Caps:
    def __init__(self) -> None:
        self._cache: dict[tuple[str, int, int, int, bool], str] = {}
        self._lock = threading.Lock()

    def container_for(self, codec: str, width: int, height: int, fps: float, hdr: bool = False) -> str:
        fam = str(codec or "").lower()
        # iOS AVFoundation cannot open WebM or decode VP9; always filter VP9 out.
        if fam == "vp9":
            return ""
        key = (fam, int(width or 0), int(height or 0), int(round(float(fps or 0))), bool(hdr))
        with self._lock:
            cached = self._cache.get(key)
        if cached is not None:
            return cached
        res = _host_call(
            "caps.container_for",
            {
                "codec": fam,
                "width": key[1],
                "height": key[2],
                "fps": float(fps or 0),
                "hdr": key[4],
            },
        )
        container = str(res.get("container") or "")
        if container == "webm":
            container = ""
        with self._lock:
            self._cache[key] = container
        return container


class _Js:
    def available(self) -> bool:
        res = _host_call("js.available", {})
        return bool(res.get("available", res.get("ok", False)))

    def evaluate(self, script: str, timeout_sec: int = 120) -> str:
        res = _host_call("js.evaluate", {"script": script, "timeoutSec": int(timeout_sec)})
        if not res.get("ok"):
            raise RuntimeError(res.get("error") or "iOS JavaScriptCore evaluation failed")
        return str(res.get("output") or "")


class _Pages:
    def fetch(self, url: str, marks: str = "") -> str:
        mark_list = [m for m in str(marks or "").split("\n") if m]
        res = _host_call("page.fetch", {"url": str(url or ""), "marks": mark_list})
        return str(res.get("html") or "")

    def watch(self, url: str, autoplay_script: str = "", _timeout_ms: int = 25000, _note: Any = None) -> str:
        res = _host_call("page.watch", {"url": str(url or ""), "script": str(autoplay_script or "")})
        return json.dumps(
            {
                "title": str(res.get("title") or ""),
                "url": str(res.get("url") or url or ""),
                "html": str(res.get("html") or ""),
                "ua": str(res.get("ua") or ""),
                "drm": bool(res.get("drm", False)),
                "hits": res.get("hits") if isinstance(res.get("hits"), list) else [],
            },
            ensure_ascii=False,
        )


class _Progress:
    """DownloadCallback proxy: 0.25 s throttle (immediate on stage change), local Event cancel."""

    THROTTLE_SEC = 0.25

    def __init__(self, task_id: str, cancel_event: threading.Event) -> None:
        self._task_id = task_id
        self._cancel = cancel_event
        self._last_sent = 0.0
        self._last_stage = ""
        self._lock = threading.Lock()

    def on_progress(self, done: int, total: int, speed: int, stage: str = "") -> None:
        now = time.monotonic()
        stage_text = str(stage or "")
        with self._lock:
            stage_changed = stage_text != self._last_stage
            if not stage_changed and (now - self._last_sent) < self.THROTTLE_SEC:
                return
            self._last_sent = now
            self._last_stage = stage_text
        _host_call(
            "progress.download",
            {
                "task_id": self._task_id,
                "done": int(done or 0),
                "total": int(total or 0),
                "speed": int(speed or 0),
                "stage": stage_text,
            },
        )

    def on_retry(self, text: str) -> None:
        _host_call("clip.retry", {"task_id": self._task_id, "text": str(text or "")})

    def is_cancelled(self) -> bool:
        return self._cancel.is_set()


class _Note:
    def __init__(self, card_id: str, cancel_event: threading.Event) -> None:
        self._card_id = card_id
        self._cancel = cancel_event

    def show(self, text: str) -> bool:
        if self._cancel.is_set():
            return False
        res = _host_call("parse.note", {"card_id": self._card_id, "text": str(text or "")})
        return bool(res.get("alive", True))


class _CoreUpdateProgress:
    def on_progress(self, fraction: float) -> None:
        _host_call("progress.core_update", {"fraction": float(fraction)})


class _CommentsCallback:
    def __init__(self, job_id: str, cancel_event: threading.Event) -> None:
        self._job_id = job_id
        self._cancel = cancel_event

    def on_progress(self, payload_json: str) -> None:
        try:
            d = json.loads(payload_json or "{}")
        except ValueError:
            d = {}
        _host_call(
            "progress.comments",
            {
                "job_id": self._job_id,
                "stage": str(d.get("stage") or ""),
                "fetched_main": int(d.get("main") or 0),
                "fetched_sub": int(d.get("sub") or 0),
                "fetched_pictures": int(d.get("media") or 0),
            },
        )

    def is_cancelled(self) -> bool:
        return self._cancel.is_set()


# ---------------------------------------------------------------------------
# YouTube JS Challenge provider: IosJscJCP (PLAN.md §5.3)
# ---------------------------------------------------------------------------


def _register_ios_jsc_provider(js_engine: _Js) -> None:
    global _jsc_registered
    if _jsc_registered:
        return
    ab = _ensure_bridge()
    from yt_dlp.extractor.youtube.jsc._builtin.ejs import EJSBaseJCP  # type: ignore[import-not-found]
    from yt_dlp.extractor.youtube.jsc.provider import (  # type: ignore[import-not-found]
        JsChallengeProviderError,
        register_preference,
        register_provider,
    )

    class _IosJscRuntimeInfo:
        name = "ios-jsc"
        path = ""
        version = "1"
        version_tuple = (1,)
        supported = True

    @register_provider
    class IosJscJCP(EJSBaseJCP):
        PROVIDER_NAME = "ios-jsc"
        JS_RUNTIME_NAME = "ios-jsc"
        PROVIDER_VERSION = "1.0"
        BUG_REPORT_LOCATION = "链接解析下载器"

        @property
        def runtime_info(self):
            return _IosJscRuntimeInfo()

        def is_available(self):
            try:
                return self._available and bool(js_engine.available())
            except Exception:  # noqa: BLE001
                return False

        def _run_js_runtime(self, stdin, /):
            try:
                out = js_engine.evaluate(ab.v8_script(stdin))
            except Exception as exc:  # noqa: BLE001
                raise JsChallengeProviderError(f"iOS JS 引擎执行失败：{exc}") from exc
            if not out:
                raise JsChallengeProviderError("iOS JS 引擎没有返回结果")
            return str(out)

    @register_preference(IosJscJCP)
    def _ios_jsc_preference(provider, requests):
        return 1000

    ab._js_engine = js_engine
    _jsc_registered = True


# ---------------------------------------------------------------------------
# Live Photo pairing override (replaces bridge_download._join_motion without modifying upstream)
# ---------------------------------------------------------------------------


def _ios_join_motion(jobs, files, numbers=None, _compact=None, stopped=None, *, keep_image=False, keep_video=False, **_kinds):
    """Records (photo, video) pairs for iOS Live Photos instead of synthesizing Google Motion Photo.

    Same contract as upstream `bridge_download._join_motion`: returns the kept files and, when `numbers`
    is a list, appends each kept file's gallery item number to it. A Live Photo always keeps both parts."""
    if stopped and stopped():
        import bridge_download  # type: ignore[import-not-found]

        raise bridge_download._Cancelled()
    kept, _tls.live_pairs, standalone = ios_pictures.pair_up(jobs, files, keep_image, keep_video)
    _tls.kept_files = kept
    _tls.standalone_files = [p for _n, p in standalone]
    _tls.standalone_numbers = [n for n, _p in standalone]
    if numbers is not None:
        numbers.extend(n for n, _p in kept)
    # Return non-empty list so the bridge's `files[0]` extension inspection succeeds.
    return [p for _n, p in kept]


def _install_motion_patch() -> None:
    global _motion_patched
    if _motion_patched:
        return
    ab = _ensure_bridge()
    import bridge_download  # type: ignore[import-not-found]  # upstream 2.9: the gallery download calls its own _join_motion

    bridge_download._join_motion = _ios_join_motion
    ab._join_motion = _ios_join_motion
    ios_pictures.install(bridge_download, _host_call)
    _motion_patched = True


def _common_crypto_aes_cbc() -> Callable[[bytes, bytes, bytes], bytes] | None:
    """AES-CBC decryption for encrypted HLS pieces, in the shape `app/fragfix.py` expects.

    The Android bridge installs a Java cipher that does not exist here. CommonCrypto does the same job; without it
    (host tests on Linux) None makes yt-dlp use its own, much slower, Python code.
    """
    import ctypes

    try:
        crypt = ctypes.CDLL(None).CCCrypt
    except (AttributeError, OSError):
        return None
    crypt.restype = ctypes.c_int32
    crypt.argtypes = [
        ctypes.c_uint32, ctypes.c_uint32, ctypes.c_uint32,
        ctypes.c_char_p, ctypes.c_size_t, ctypes.c_char_p,
        ctypes.c_char_p, ctypes.c_size_t,
        ctypes.c_void_p, ctypes.c_size_t, ctypes.POINTER(ctypes.c_size_t),
    ]

    def decrypt(data: bytes, key: bytes, iv: bytes) -> bytes:
        # Same checks and exception type as the Android and desktop versions: a cut-off piece must fail, not decrypt.
        if len(data) % 16:
            raise ValueError("Data must be padded to 16 byte boundary in CBC mode")
        if len(key) not in (16, 24, 32):
            raise ValueError(f"Incorrect AES key length ({len(key)} bytes)")
        if len(iv) != 16:
            raise ValueError("Incorrect IV length (it must be 16 bytes long)")
        if not data:
            return b""
        out = ctypes.create_string_buffer(len(data))
        moved = ctypes.c_size_t(0)
        # kCCDecrypt = 1, kCCAlgorithmAES = 0, options 0 = CBC without padding
        status = crypt(1, 0, 0, bytes(key), len(key), bytes(iv), bytes(data), len(data), out, len(data), ctypes.byref(moved))
        if status != 0 or moved.value != len(data):
            raise ValueError(f"AES decryption failed ({status})")
        return out.raw

    return decrypt


_DOUYIN_USER_NOTE = "iPhone/iPad 版还不支持抖音作者主页，请复制单个作品的链接"
_DOUYIN_COMMENTS_NOTE = "iPhone/iPad 版还不支持导出抖音评论"


def _install_unsupported_patch() -> None:
    """Features that need a phone web page or a converter this app does not have yet say so, instead of failing half-way."""
    import bridge_formats  # type: ignore[import-not-found]
    import bridge_parse  # type: ignore[import-not-found]
    from app import comments, douyin_comments, douyin_detail, douyin_posts  # type: ignore[import-not-found]

    def no_user_page(*_args: Any, **_kwargs: Any) -> Any:
        raise RuntimeError(_DOUYIN_USER_NOTE)  # DouyinUserIE shows a RuntimeError's text as it is

    def no_comments(*_args: Any, **_kwargs: Any) -> Any:
        raise comments.CommentError(_DOUYIN_COMMENTS_NOTE, fatal=True)

    def no_pixiv(url: str, *_args: Any, **_kwargs: Any) -> Any:
        return _unsupported_link(url)

    douyin_posts.first = no_user_page
    douyin_comments.fetch = no_comments
    douyin_detail.higher = lambda *_args, **_kwargs: ([], "")  # the share page's own qualities stay
    bridge_parse._pixiv_result = no_pixiv
    if not hasattr(bridge_formats._usable, "shared"):
        shared = bridge_formats._usable

        def usable(info: Any, opt: Any) -> bool:
            # The download queue cannot make MP3 files.
            if opt.convert == "mp3":
                return False
            return shared(info, opt)

        usable.shared = shared  # type: ignore[attr-defined]
        bridge_formats._usable = _ensure_bridge()._usable = usable


_UNSUPPORTED_HOSTS = {"pixiv.net": "Pixiv", "drive.uc.cn": "UC网盘", "pan.xunlei.com": "迅雷云盘"}


def _unsupported_link(url: str) -> dict[str, Any] | None:
    """A site only the computer and Android versions can open so far: a plain card, without a login or retry button."""
    from urllib.parse import urlsplit

    try:
        host = (urlsplit(url if "://" in url else "https://" + url).hostname or "").lower()
    except ValueError:
        return None
    for name, label in _UNSUPPORTED_HOSTS.items():
        if host == name or host.endswith("." + name):
            return {
                "error": f"iPhone/iPad 版还不支持{label}",
                "body": "请在电脑版或安卓版里下载这个链接。",
                "act": "",
                "site": name,
                "dead": True,
            }
    return None


def _record_ranked_urls(
    task_id: str,
    input_urls: list[str],
    ranked_urls: list[str],
    known: dict[str, float] | None = None,
    was_cancelled: bool = False,
) -> None:
    if not task_id or not ranked_urls:
        return
    if was_cancelled and known:
        positive_known = {h: float(v) for h, v in known.items() if h and float(v) > 0}
        if not positive_known:
            return
        known = positive_known
    elif was_cancelled:
        return

    hosts = list(dict.fromkeys(h for h in (urlsplit(u).hostname for u in ranked_urls) if h))
    with _state_lock:
        if task_id in _ranked_task_order:
            _ranked_task_order.remove(task_id)
        _ranked_task_order.append(task_id)
        while len(_ranked_task_order) > _MAX_RANKED_TASKS:
            evicted = _ranked_task_order.pop(0)
            for cache_key in [k for k in _ranked_urls_cache if k[0] == evicted]:
                _ranked_urls_cache.pop(cache_key, None)
            _ranked_host_speeds.pop(evicted, None)
            _ranked_host_order.pop(evicted, None)

        if input_urls:
            _ranked_urls_cache[(task_id, frozenset(input_urls))] = list(ranked_urls)
        if known:
            bucket = _ranked_host_speeds.setdefault(task_id, {})
            for host, speed in known.items():
                if host:
                    bucket[host] = float(speed)
        if hosts:
            _ranked_host_order[task_id] = hosts


def _clear_ranked_urls(task_id: str) -> None:
    if not task_id:
        return
    with _state_lock:
        for cache_key in [k for k in _ranked_urls_cache if k[0] == task_id]:
            _ranked_urls_cache.pop(cache_key, None)
        _ranked_host_speeds.pop(task_id, None)
        _ranked_host_order.pop(task_id, None)
        if task_id in _ranked_task_order:
            _ranked_task_order.remove(task_id)


def _apply_ranked_urls(task_id: str, urls: list[str]) -> list[str]:
    clean = list(dict.fromkeys(u for u in urls if u))
    if len(clean) <= 1 or not task_id:
        return clean

    with _state_lock:
        exact = _ranked_urls_cache.get((task_id, frozenset(clean)))
        host_speeds = dict(_ranked_host_speeds.get(task_id) or {})
        host_order = list(_ranked_host_order.get(task_id) or [])

    if exact:
        clean_set = set(clean)
        ordered = [u for u in exact if u in clean_set]
        seen = set(ordered)
        ordered.extend(u for u in clean if u not in seen)
        return ordered

    if host_speeds:
        hosts = [urlsplit(u).hostname or "" for u in clean]
        if any(h in host_speeds for h in hosts):
            def _speed_key(item: tuple[int, str]) -> tuple[int, float, int]:
                idx, url = item
                host = urlsplit(url).hostname or ""
                if host not in host_speeds:
                    return (1, 0.0, idx)
                speed = host_speeds[host]
                return (0, -speed, idx) if speed > 0 else (2, -speed, idx)

            return [u for _, u in sorted(enumerate(clean), key=_speed_key)]

    if host_order:
        pos_map = {h: i for i, h in enumerate(host_order)}
        hosts = [urlsplit(u).hostname or "" for u in clean]
        if any(h in pos_map for h in hosts):
            return [
                u
                for _, u in sorted(
                    enumerate(clean),
                    key=lambda item: (
                        0 if (urlsplit(item[1]).hostname or "") in pos_map else 1,
                        pos_map.get(urlsplit(item[1]).hostname or "", 0),
                        item[0],
                    ),
                )
            ]

    return clean


def _install_rank_urls_patch() -> None:
    global _rank_urls_patched
    if _rank_urls_patched:
        return
    try:
        from app import fastdl  # type: ignore[import-not-found]
    except Exception:  # noqa: BLE001
        return

    orig_rank_urls = fastdl.rank_urls

    def _ios_rank_urls(urls, *args, **kwargs):
        clean_in = list(dict.fromkeys(u for u in (urls or []) if u))
        ranked = orig_rank_urls(urls, *args, **kwargs)
        task_id = getattr(_tls, "download_task_id", "") or ""
        if task_id and ranked:
            known = kwargs.get("known")
            if known is None and len(args) >= 6:
                known = args[5]
            is_cancelled = kwargs.get("is_cancelled")
            if is_cancelled is None and len(args) >= 5:
                is_cancelled = args[4]
            was_cancelled = bool(is_cancelled()) if callable(is_cancelled) else False
            clean_out = list(dict.fromkeys(u for u in ranked if u))
            _record_ranked_urls(
                task_id,
                clean_in,
                clean_out,
                known if isinstance(known, dict) else None,
                was_cancelled=was_cancelled,
            )
        return ranked

    fastdl.rank_urls = _ios_rank_urls
    _rank_urls_patched = True


# ---------------------------------------------------------------------------
# Background Handoff over fastdl.py `.part.vdstate` (PLAN.md §8 / §15.1)
# ---------------------------------------------------------------------------


def _subtract_intervals(
    remaining: list[tuple[int, int]],
    done_ranges: list[tuple[int, int]],
) -> list[tuple[int, int]]:
    """Subtracts half-open [ds, de) ranges from remaining [s, e) ranges."""
    current = [(s, e) for s, e in remaining if e > s]
    for ds, de in done_ranges:
        if de <= ds:
            continue
        nxt: list[tuple[int, int]] = []
        for s, e in current:
            if de <= s or ds >= e:
                nxt.append((s, e))
            else:
                if ds > s:
                    nxt.append((s, ds))
                if de < e:
                    nxt.append((de, e))
        current = nxt
    current.sort()
    # Merge any touching or overlapping intervals.
    merged: list[tuple[int, int]] = []
    for s, e in current:
        if merged and s <= merged[-1][1]:
            merged[-1] = (merged[-1][0], max(merged[-1][1], e))
        else:
            merged.append((s, e))
    return merged


def _read_vdstate_remaining(state_path: str, stream_index: int) -> tuple[int, list[dict[str, Any]], str]:
    with open(state_path, encoding="utf-8") as fh:
        st = json.load(fh)
    total = int(st.get("total") or 0)
    ranges: list[dict[str, Any]] = []
    for seg in st.get("segments") or []:
        if len(seg) < 3:
            continue
        start, end, done = int(seg[0]), int(seg[1]), int(seg[2])
        pos = start + done
        if pos < end:
            ranges.append(
                {
                    "streamIndex": stream_index,
                    "startOffset": pos,
                    "endOffset": end,
                }
            )
    return total, ranges, str(st.get('etag') or st.get('handoff_etag') or '')


def _takes_login(ydl: Any, url: str) -> bool:
    import urllib.request

    jar = getattr(ydl, "cookiejar", None)
    if jar is None:
        return False
    req = urllib.request.Request(url)
    jar.add_cookie_header(req)
    return req.has_header("Cookie")


def _ensure_vdstate_for_exact_stream(part_path: str, state_path: str, exact_size: int, part_size: int) -> None:
    """Initializes `.part.vdstate` for an exact-filesize stream so `handoff_import` can reconcile/finalize on cold wake."""
    if os.path.exists(state_path) or exact_size <= 0:
        return
    parent = os.path.dirname(state_path)
    if not parent or not os.path.isdir(parent):
        return
    try:
        if part_size > 0 and os.path.exists(part_path) and os.path.getsize(part_path) < exact_size:
            with open(part_path, "r+b") as fh:
                fh.truncate(exact_size)
        tmp_path = state_path + ".tmp"
        with open(tmp_path, "w", encoding="utf-8") as fh:
            json.dump({"total": exact_size, "segments": [[0, exact_size, part_size]]}, fh)
        os.replace(tmp_path, state_path)
    except OSError:
        pass


def _finish_plan(info: dict[str, Any], opt: Any, index: int, fmts: dict[str, Any], work_dir: str) -> dict[str, Any] | None:
    """What `download` would return once every stream is complete, so the app can merge and save after a restart,
    when this parse result is gone. None when Python still has to repair the finished file."""
    from app.history import video_key

    if info.get("extractor_key") == "Twitter":
        return None  # `download` runs fix_mp4_ctts on these files
    files = []
    for fid, _est in opt.streams:
        f = fmts.get(fid) or {}
        path = _bridge._fast_path(info, f, fid, work_dir)
        size = os.path.getsize(path) if os.path.exists(path) else int(f.get("filesize") or 0)
        files.append({"name": os.path.basename(path), "size": size})
    convert = getattr(opt, "convert", "")
    return {
        "videoKey": video_key(info) or "",
        "title": info.get("title") or info.get("id") or "",
        "tag": getattr(opt, "tag", ""),
        "index": index,
        "audioOnly": getattr(opt, "kind", "") == "audio",
        "extractAudio": convert == "m4a",
        "gifMaxBytes": opt.limit if convert == "gif" else None,
        "files": files,
    }


def handoff_export(
    task_id: str,
    work_dir: str | None = None,
    key: str | None = None,
    index: int | None = None,
) -> dict[str, Any]:
    """Exports remaining direct-stream byte ranges from `.part.vdstate` for iOS URLSession background handoff."""
    with _state_lock:
        meta = dict(_active_downloads.get(task_id) or {})

    resolved_work_dir = work_dir or meta.get("work_dir") or ""
    resolved_key = key if key is not None else meta.get("key")
    resolved_index = index if index is not None else meta.get("index")

    info = None
    options = None
    if resolved_key is not None and _bridge is not None:
        import parse_results  # type: ignore[import-not-found]  # upstream 2.9 moved _lock/_infos out of android_bridge

        with parse_results._lock:
            info, options = parse_results._infos.get(resolved_key, (None, None))

    if info is not None and options is not None and resolved_index is not None:
        idx = int(resolved_index)
        if not (0 <= idx < len(options)):
            return {
                "taskID": task_id,
                "supportsBackgroundHandoff": False,
                "reason": "无效的清晰度索引",
                "streams": [],
            }
        opt = options[idx]
        if getattr(opt, "kind", "") == "gallery":
            return {
                "taskID": task_id,
                "supportsBackgroundHandoff": False,
                "reason": "图文任务不支持后台 URLSession 交接",
                "streams": [],
            }
        if getattr(opt, "convert", "") == "photo_movie":
            return {
                "taskID": task_id,
                "supportsBackgroundHandoff": False,
                "reason": "配乐照片不支持后台 URLSession 交接",  # the plan could not tell the photo from a video
                "streams": [],
            }
        fmts = {f.get("format_id"): f for f in info.get("formats") or []}
        stream_plans: list[dict[str, Any]] = []
        non_direct = False

        ydl_ctx = None
        try:
            if _bridge._core is not None:
                ydl_ctx = _bridge._core.new_ydl(_bridge._core.base_options(_bridge._settings(), _bridge._core._Logger()))
        except Exception:  # noqa: BLE001
            ydl_ctx = None

        try:
            for stream_idx, (fid, _est) in enumerate(opt.streams):
                f = fmts.get(fid) or {}
                if not _bridge._is_direct(f):
                    non_direct = True
                    continue
                final_path = _bridge._fast_path(info, f, fid, resolved_work_dir)
                if os.path.exists(final_path):
                    continue
                part_path = final_path + ".part"
                state_path = part_path + ".vdstate"

                total = 0
                etag = ''
                remaining: list[dict[str, Any]] = []
                whole_file = False
                exact_size = int(f.get("filesize") or 0)
                approx_size = int(f.get("filesize_approx") or 0)

                if os.path.exists(state_path):
                    try:
                        total, remaining, etag = _read_vdstate_remaining(state_path, stream_idx)
                        if exact_size and total != exact_size:
                            return {"taskID": task_id, "supportsBackgroundHandoff": False,
                                    "reason": "服务器返回的文件大小不对", "streams": []}
                        if not remaining:
                            continue
                    except (OSError, ValueError, TypeError):
                        total, remaining = 0, []

                if not remaining:
                    if exact_size > 0:
                        part_size = os.path.getsize(part_path) if os.path.exists(part_path) else 0
                        if part_size < exact_size:
                            total = exact_size
                            remaining = [{"streamIndex": stream_idx, "startOffset": part_size, "endOffset": exact_size}]
                            whole_file = False
                            _ensure_vdstate_for_exact_stream(part_path, state_path, exact_size, part_size)
                        else:
                            total = exact_size
                            remaining = [{"streamIndex": stream_idx, "startOffset": 0, "endOffset": -1}]
                            whole_file = True
                    else:
                        total = approx_size
                        remaining = [{"streamIndex": stream_idx, "startOffset": 0, "endOffset": -1}]
                        whole_file = True

                raw_urls = list(dict.fromkeys(u for u in (f.get("url_candidates") or [f.get("url")]) if u))
                urls = _apply_ranked_urls(task_id, raw_urls)
                if not urls:
                    return {"taskID": task_id, "supportsBackgroundHandoff": False,
                            "reason": "没有可交接的剩余直链区间", "streams": []}
                # Saved logins stay here. iOS sends one fixed set of headers to every backup address, and a background
                # session follows redirects without asking, so a cookie could reach a host it doesn't belong to.
                # Without the login such a host may refuse, or send another file: leave it to Python in the app.
                urls = [u for u in urls if not _takes_login(ydl_ctx, u)]
                if not urls:
                    return {"taskID": task_id, "supportsBackgroundHandoff": False,
                            "reason": "需要登录的地址不支持后台 URLSession 交接", "streams": []}
                headers = dict(_bridge._headers(info, f))
                headers.setdefault("Accept-Encoding", "identity")
                if len(etag) >= 2 and etag.startswith('"') and etag.endswith('"'):
                    headers["If-Match"] = etag
                http_chunk = int((f.get("downloader_options") or {}).get("http_chunk_size") or 0)
                max_chunk = http_chunk if http_chunk > 0 else DEFAULT_MAX_CHUNK_BYTES

                stream_plans.append(
                    {
                        "streamIndex": stream_idx,
                        "urlCandidates": urls,
                        "headers": headers,
                        "partFilePath": part_path,
                        "stateFilePath": state_path,
                        "finalFilePath": final_path,
                        "totalBytes": total,
                        "maxChunkBytes": max_chunk,
                        "wholeFile": whole_file,
                        "approximateSize": whole_file and exact_size <= 0,
                        "remainingRanges": remaining,
                    }
                )
        finally:
            if ydl_ctx is not None:
                try:
                    ydl_ctx.close()
                except Exception:  # noqa: BLE001
                    pass

        if non_direct:
            return {
                "taskID": task_id,
                "supportsBackgroundHandoff": False,
                "reason": "HLS / DASH 分片流不支持后台 URLSession 交接",
                "streams": [],
            }
        return {
            "taskID": task_id,
            "supportsBackgroundHandoff": bool(stream_plans),
            "reason": None if stream_plans else "没有可交接的剩余直链区间",
            "streams": stream_plans,
            "finish": _finish_plan(info, opt, idx, fmts, resolved_work_dir) if stream_plans else None,
        }

    # Fallback: scan `.part.vdstate` files directly inside `resolved_work_dir` (e.g. offline/unit tests).
    if not resolved_work_dir or not os.path.isdir(resolved_work_dir):
        return {
            "taskID": task_id,
            "supportsBackgroundHandoff": False,
            "reason": "未找到任务工作目录",
            "streams": [],
        }

    stream_plans = []
    state_files = sorted(f for f in os.listdir(resolved_work_dir) if f.endswith(".part.vdstate"))
    for stream_idx, name in enumerate(state_files):
        state_path = os.path.join(resolved_work_dir, name)
        part_path = state_path[: -len(".vdstate")]
        try:
            total, remaining, _ = _read_vdstate_remaining(state_path, stream_idx)
        except (OSError, ValueError, TypeError):
            continue
        if not remaining:
            continue
        final_path = part_path[: -len(".part")] if part_path.endswith(".part") else part_path
        stream_plans.append(
            {
                "streamIndex": stream_idx,
                "urlCandidates": [],
                "headers": {"Accept-Encoding": "identity"},
                "partFilePath": part_path,
                "stateFilePath": state_path,
                "finalFilePath": final_path,
                "totalBytes": total,
                "maxChunkBytes": 0,
                "wholeFile": False,
                "remainingRanges": remaining,
            }
        )

    return {
        "taskID": task_id,
        "supportsBackgroundHandoff": bool(stream_plans),
        "reason": None if stream_plans else "未找到可交接的 .part.vdstate 文件",
        "streams": stream_plans,
    }


def handoff_import(
    task_id: str,
    done_ranges: list[dict[str, Any]],
    completed_whole_files: list[str] | None = None,
) -> dict[str, Any]:
    """Atomically deducts completed byte ranges from `.part.vdstate` and accounts for completed whole-file streams."""
    by_part: dict[str, list[tuple[int, int]]] = {}
    for item in done_ranges or []:
        part_path = item.get("partFilePath") or item.get("part_file_path") or ""
        start = int(item.get("startOffset", item.get("start_offset", 0)))
        end = int(item.get("endOffset", item.get("end_offset", 0)))
        if part_path and end > start:
            by_part.setdefault(part_path, []).append((start, end))

    updated_files = 0
    completed_files: list[str] = []
    remaining_bytes = 0

    for part_path, ranges in by_part.items():
        state_path = part_path + ".vdstate"
        if not os.path.exists(state_path):
            continue
        # A truncated or foreign state skips only this part (like a missing one), so the other parts and
        # whole files of the batch still reconcile and later retries do not fail on it forever.
        try:
            with open(state_path, encoding="utf-8") as fh:
                st = json.load(fh)
            total = int(st.get("total") or 0)
            current_remaining: list[tuple[int, int]] = []
            for seg in st.get("segments") or []:
                if len(seg) < 3:
                    continue
                s, e, d = int(seg[0]), int(seg[1]), int(seg[2])
                if s + d < e:
                    current_remaining.append((s + d, e))
        except (OSError, ValueError, TypeError, AttributeError):
            continue

        new_remaining = _subtract_intervals(current_remaining, ranges)
        updated_files += 1

        if not new_remaining:
            for p in (state_path, state_path + ".tmp"):
                try:
                    os.remove(p)
                except OSError:
                    pass
            if part_path.endswith(".part") and os.path.exists(part_path):
                final_path = part_path[: -len(".part")]
                os.replace(part_path, final_path)
                completed_files.append(final_path)
            else:
                completed_files.append(part_path)
        else:
            if total > 0 and os.path.exists(part_path):
                try:
                    if os.path.getsize(part_path) < total:
                        with open(part_path, "r+b") as fh:
                            fh.truncate(total)
                except OSError:
                    pass
            new_segments = [[s, e, 0] for s, e in new_remaining]
            remaining_bytes += sum(e - s for s, e in new_remaining)
            # Keep the handoff precondition independent of fastdl's foreground CDN sampling.
            from app import fsutil  # type: ignore[import-not-found]

            updated = {"total": total, "segments": new_segments}
            tag = st.get("etag") or st.get("handoff_etag")
            if isinstance(tag, str) and len(tag) >= 2 and tag.startswith('"') and tag.endswith('"'):
                updated["handoff_etag"] = tag
            fsutil.write_json(state_path, updated, unique=True)

    for raw_path in completed_whole_files or []:
        final_path = str(raw_path or "")
        if not final_path:
            continue
        try:
            if not os.path.isfile(final_path) or os.path.getsize(final_path) <= 0:
                continue
        except OSError:
            continue
        for leftover in (final_path + ".part", final_path + ".part.vdstate", final_path + ".part.vdstate.tmp"):
            try:
                os.remove(leftover)
            except OSError:
                pass
        if final_path not in completed_files:
            completed_files.append(final_path)
            updated_files += 1

    return {
        "taskID": task_id,
        "updatedFiles": updated_files,
        "completedFiles": completed_files,
        "remainingBytes": remaining_bytes,
    }


# ---------------------------------------------------------------------------
# Whitelisted dispatch handlers (PLAN.md §15.1)
# ---------------------------------------------------------------------------


def _is_core_update_disabled() -> bool:
    try:
        from apple.shared import core_policy  # type: ignore[import-not-found]

        return not core_policy.allows_core_update()
    except ImportError:
        return os.environ.get("LD_DISABLE_CORE_UPDATE") == "1"


def _is_app_update_check_disabled() -> bool:
    try:
        from apple.shared import core_policy  # type: ignore[import-not-found]

        return not core_policy.allows_app_update_check()
    except ImportError:
        return os.environ.get("LD_DISABLE_CORE_UPDATE") == "1"


def _fn_init(args: dict[str, Any]) -> Any:
    ab = _ensure_bridge()
    files_dir = str(args.get("files_dir") or args.get("app_support") or os.environ.get("APPDATA") or "")
    cache_dir = str(args.get("cache_dir") or args.get("caches") or os.environ.get("TMPDIR") or "")
    if not files_dir or not cache_dir:
        raise ValueError("files_dir and cache_dir are required")

    os.makedirs(files_dir, exist_ok=True)
    os.makedirs(cache_dir, exist_ok=True)

    # Ensure certifi CA bundle is visible to stdlib urllib/ssl when available.
    if not os.environ.get("SSL_CERT_FILE"):
        try:
            import certifi  # type: ignore[import-not-found]

            os.environ["SSL_CERT_FILE"] = certifi.where()
        except Exception:  # noqa: BLE001
            pass

    if _is_core_update_disabled():
        # App Review 2.5.2: never load or execute downloaded yt-dlp override code in TestFlight builds.
        try:
            from app import core_update as cu  # type: ignore[import-not-found]

            cu.install_override = lambda: False  # type: ignore[assignment]
        except Exception:  # noqa: BLE001
            pass

    failed = False
    try:
        ab.init(files_dir, cache_dir, _Crypto())
    except (sqlite3.DatabaseError, UnicodeDecodeError):
        failed = True
    if failed:
        # The failed connection may still lock the file. The exception kept it alive, and it is part of a reference cycle.
        gc.collect()
        # A damaged history would stop every later launch too. Move it aside and start a new one, as the Mac does.
        # Anything else, such as a locked file, is raised again and changes nothing.
        from app.history import History  # type: ignore[import-not-found]

        db = os.path.join(files_dir, "history.db")
        history, kept = History.open(db)
        history.conn.close()
        if kept:
            try:
                open(db + ".lost-notice", "wb").close()  # the app tells the user, then deletes it
            except OSError:
                pass
        ab.init(files_dir, cache_dir, _Crypto())
    _install_motion_patch()
    _install_proxy_settings_patch()
    _install_rank_urls_patch()
    ab.set_media_caps(_Caps())
    ab.set_page_fetcher(_Pages())
    ab._core.fragfix.aes_cbc = _common_crypto_aes_cbc()
    _install_unsupported_patch()
    ab._js_engine = _Js()
    return _fn_diagnostics({})


def _ensure_jsc_registered() -> None:
    if not _jsc_registered:
        _register_ios_jsc_provider(_Js())


def _fn_preload(_args: dict[str, Any]) -> Any:
    global _preload_duration_ms, _extractor_count
    ab = _ensure_bridge()
    t0 = time.monotonic()
    ab.preload()
    _ensure_jsc_registered()
    try:
        from yt_dlp.extractor import gen_extractor_classes  # type: ignore[import-not-found]

        _extractor_count = len(list(gen_extractor_classes()))
    except Exception:  # noqa: BLE001
        pass
    _preload_duration_ms = int(round((time.monotonic() - t0) * 1000))
    return _fn_diagnostics({})


def _fn_diagnostics(_args: dict[str, Any]) -> Any:
    ab = _ensure_bridge()
    py_ver = f"{sys.version_info.major}.{sys.version_info.minor}.{sys.version_info.micro}"
    ytdlp_ver = ""
    try:
        from app import core_update as cu  # type: ignore[import-not-found]

        ytdlp_ver = str(cu.current_version(block=False) or cu.bundled_version() or "")
    except Exception:  # noqa: BLE001
        try:
            import yt_dlp  # type: ignore[import-not-found]

            ytdlp_ver = str(getattr(yt_dlp.version, "__version__", ""))
        except Exception:  # noqa: BLE001
            ytdlp_ver = ""

    err = ab._core_override_error[0] if getattr(ab, "_core_override_error", None) else ""
    return {
        "pythonVersion": py_ver,
        "ytdlpVersion": ytdlp_ver,
        "extractorCount": int(_extractor_count),
        "preloadDurationMs": int(_preload_duration_ms),
        "isReady": bool(getattr(ab, "_ready", False)),
        "coreOverrideActive": bool(getattr(ab, "_core_override", False)),
        "coreOverrideError": err or None,
    }


def _fn_set_codec_pref(args: dict[str, Any]) -> Any:
    _ensure_bridge().set_codec_pref(str(args.get("pref") or "compat"))
    return {"ok": True}


def _fn_set_show_hdr(args: dict[str, Any]) -> Any:
    _ensure_bridge().set_show_hdr(bool(args.get("on", True)))
    return {"ok": True}


def _fn_set_connections(args: dict[str, Any]) -> Any:
    _ensure_bridge().set_connections(int(args.get("n", 8)))
    return {"ok": True}


_PROXY_ENV_KEYS = ("HTTP_PROXY", "HTTPS_PROXY", "http_proxy", "https_proxy", "ALL_PROXY", "all_proxy")


def _install_proxy_settings_patch() -> None:
    global _proxy_settings_patched
    if _proxy_settings_patched:
        return
    ab = _ensure_bridge()
    orig_settings = ab._settings

    def _ios_settings():
        s = orig_settings()
        if _current_proxy:
            s.proxy = _current_proxy
        return s

    ab._settings = _ios_settings
    _proxy_settings_patched = True


def _fn_set_proxy(args: dict[str, Any]) -> Any:
    global _current_proxy
    proxy = str(args.get("proxy") or "").strip()
    _current_proxy = proxy
    if proxy:
        for key in _PROXY_ENV_KEYS:
            os.environ[key] = proxy
    else:
        for key in _PROXY_ENV_KEYS:
            os.environ.pop(key, None)
    try:
        _install_proxy_settings_patch()
    except Exception:  # noqa: BLE001
        pass
    return {"ok": True, "proxy": proxy}


def _fn_unwrap_links(args: dict[str, Any]) -> Any:
    return {"text": str(_ensure_bridge().unwrap_links(str(args.get("text") or "")))}


def _fn_extract_urls(args: dict[str, Any]) -> Any:
    urls = _parse_json_str(_ensure_bridge().extract_urls(str(args.get("text") or "")))
    return {"urls": urls if isinstance(urls, list) else []}


def _fn_no_link_reason(args: dict[str, Any]) -> Any:
    reason = str(_ensure_bridge().no_link_reason(str(args.get("text") or "")) or "")
    return {"reason": reason}


def _fn_needs_queue(args: dict[str, Any]) -> Any:
    return {"needs_queue": bool(_ensure_bridge().needs_queue(str(args.get("url") or "")))}


def _fn_parse(args: dict[str, Any]) -> Any:
    ab = _ensure_bridge()
    _ensure_jsc_registered()
    url = str(args.get("url") or "")
    if refused := _unsupported_link(url.strip()):
        return refused
    probe = bool(args.get("probe", True))
    card_id = str(args.get("card_id") or "")
    cancel_ev = threading.Event()
    if card_id:
        with _state_lock:
            _parse_cancels[card_id] = cancel_ev
    note = _Note(card_id, cancel_ev) if card_id else None
    try:
        raw = ab.parse(url, probe, note)
        result = _parse_json_str(raw)
        for video in result.get("videos", [result]):
            if video.get("video_key") and video.get("key"):
                video["key"] = _VIDEO_PREFIX + video["key"]
        return result
    finally:
        if card_id:
            with _state_lock:
                if _parse_cancels.get(card_id) is cancel_ev:
                    _parse_cancels.pop(card_id, None)


def _fn_dispose_task(args: dict[str, Any]) -> None:
    task_id = str(args.get("task_id") or "")
    work_dir = args.get("work_dir") or args.get("out_dir")
    if task_id and work_dir:
        _ensure_bridge()._halfway.pop(work_dir, None)
        _clear_ranked_urls(task_id)


def _fn_release_result(args: dict[str, Any]) -> None:
    import parse_results

    # A card supplies just the key. A caller discarding both owners may include the task.
    if args.get("task_id"):
        _fn_dispose_task(args)
    parse_results.release_result(str(args.get("key") or ""))


def _fn_cancel_parse(args: dict[str, Any]) -> Any:
    card_id = str(args.get("card_id") or "")
    with _state_lock:
        ev = _parse_cancels.get(card_id)
    if ev is not None:
        ev.set()
    return {"cancelled": ev is not None}


def _fn_collection_entries(args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().collection_entries(str(args.get("key") or "")))


def _fn_collection_switch(args: dict[str, Any]) -> Any:
    return _parse_json_str(
        _ensure_bridge().collection_switch(str(args.get("key") or ""), str(args.get("source") or ""))
    )


def _fn_bili_favorites(_args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().bili_favorites())


def _fn_download(args: dict[str, Any]) -> Any:
    ab = _ensure_bridge()
    _install_motion_patch()
    _install_rank_urls_patch()
    _ensure_jsc_registered()
    task_id = str(args.get("task_id") or "")
    key = str(args.get("key") or "")
    index = int(args.get("index", 0))
    out_dir = str(args.get("out_dir") or args.get("work_dir") or "")
    want_subs = bool(args.get("want_subs", True))
    pick = str(args.get("pick") or "")

    cancel_ev = threading.Event()
    if task_id:
        with _state_lock:
            _task_cancels[task_id] = cancel_ev
            _active_downloads[task_id] = {"key": key, "index": index, "work_dir": out_dir}

    cb = _Progress(task_id, cancel_ev)
    _tls.live_pairs = None
    _tls.standalone_files = None
    _tls.standalone_numbers = None
    _tls.download_task_id = task_id
    try:
        res = _parse_json_str(ab.download(key, index, out_dir, cb, want_subs, pick))
        if isinstance(res, dict) and _tls.live_pairs:
            res["live_pairs"], res["files"] = ios_pictures.renamed(
                _tls.kept_files, res.get("files") or [], _tls.live_pairs, _tls.standalone_files or [])
            res["numbers"] = list(_tls.standalone_numbers or [])
            # Upstream counts every pair kept as two files as a failed merge. Here the pair becomes a Live Photo.
            res["note"] = "。".join(s for s in str(res.get("note") or "").split("。") if "组实况无法安全合成" not in s)
        if (
            task_id
            and not cancel_ev.is_set()
            and isinstance(res, dict)
            and not res.get("error")
            and not res.get("cancelled")
        ):
            _clear_ranked_urls(task_id)
        return res
    finally:
        _tls.live_pairs = None
        _tls.standalone_files = None
        _tls.standalone_numbers = None
        _tls.download_task_id = ""
        if task_id:
            with _state_lock:
                if _task_cancels.get(task_id) is cancel_ev:
                    _task_cancels.pop(task_id, None)
                    _active_downloads.pop(task_id, None)


def _fn_extract_motion_video(args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().extract_motion_video(str(args.get("source") or ""), str(args.get("destination") or "")))


def _fn_cancel_task(args: dict[str, Any]) -> Any:
    task_id = str(args.get("task_id") or "")
    with _state_lock:
        ev = _task_cancels.get(task_id)
    if ev is not None:
        ev.set()
    return {"cancelled": ev is not None}


def _fn_handoff_export(args: dict[str, Any]) -> Any:
    return handoff_export(
        task_id=str(args.get("task_id") or args.get("taskID") or ""),
        work_dir=args.get("work_dir") or args.get("workDir"),
        key=args.get("key"),
        index=args.get("index"),
    )


def _fn_handoff_import(args: dict[str, Any]) -> Any:
    return handoff_import(
        task_id=str(args.get("task_id") or args.get("taskID") or ""),
        done_ranges=args.get("done_ranges") or args.get("doneRanges") or [],
        completed_whole_files=args.get("completed_whole_files") or args.get("completedWholeFiles"),
    )


def _fn_clip_prepare(args: dict[str, Any]) -> Any:
    ab = _ensure_bridge()
    import parse_results  # type: ignore[import-not-found]

    _info, options, index = parse_results.selection(str(args.get("key") or ""), int(args.get("index", 0)))
    if options and options[index].convert == "photo_movie":
        return {"error": "配乐照片暂不支持截取片段"}
    task_id = str(args.get("task_id") or "")
    cancel_ev = threading.Event()
    if task_id:
        with _state_lock:
            _task_cancels[task_id] = cancel_ev
    cb = _Progress(task_id, cancel_ev)
    try:
        raw = ab.clip_prepare(
            str(args.get("key") or ""),
            int(args.get("index", 0)),
            float(args.get("start", 0.0)),
            float(args.get("end", 0.0)),
            str(args.get("out_dir") or args.get("work_dir") or ""),
            cb,
        )
        return _parse_json_str(raw)
    finally:
        if task_id:
            with _state_lock:
                if _task_cancels.get(task_id) is cancel_ev:
                    _task_cancels.pop(task_id, None)


def _fn_clip_read(args: dict[str, Any]) -> Any:
    data = _ensure_bridge().clip_read(
        int(args.get("id", args.get("reader_id", 0))),
        int(args.get("start", 0)),
        int(args.get("end", 0)),
    )
    raw_bytes = bytes(data) if data else b""
    return {"b64": base64.b64encode(raw_bytes).decode("ascii"), "length": len(raw_bytes)}


def _fn_clip_error(args: dict[str, Any]) -> Any:
    raw = _ensure_bridge().clip_error(int(args.get("id", args.get("reader_id", 0))))
    return _parse_json_str(raw) if raw else {}


def _fn_clip_close(args: dict[str, Any]) -> Any:
    _ensure_bridge().clip_close(int(args.get("id", args.get("reader_id", 0))))
    return {"ok": True}


def _fn_cover(args: dict[str, Any]) -> Any:
    return _parse_json_str(
        _ensure_bridge().cover(str(args.get("key") or ""), str(args.get("out_dir") or ""))
    )


def _publish_date(info: dict[str, Any]) -> str:
    raw = str(info.get("upload_date") or "")
    if len(raw) == 8 and raw.isdigit():
        return f"{raw[:4]}-{raw[4:6]}-{raw[6:]}"
    ts = info.get("timestamp") or info.get("release_timestamp")
    if isinstance(ts, (int, float)) and ts > 0:
        from datetime import datetime, timezone

        return datetime.fromtimestamp(ts, timezone.utc).strftime("%Y-%m-%d")
    return ""


def description_text(info: dict[str, Any] | None) -> str:
    """Plain-text sidecar for a parsed video: title, uploader, URL, publish date, description.
    Empty when the video has no description text (nothing worth saving)."""
    info = info or {}
    desc = str(info.get("description") or "").strip()
    if not desc or desc == "-":  # Bilibili shows "-" for an empty description
        return ""
    rows = [
        ("标题", info.get("title")),
        ("作者", info.get("uploader") or info.get("channel")),
        ("链接", info.get("webpage_url") or info.get("original_url")),
        ("发布日期", _publish_date(info)),
    ]
    head = [f"{name}：{str(value).strip()}" for name, value in rows if value and str(value).strip()]
    return "\n".join(head + ["", "简介：", desc]) + "\n"


def _fn_description(args: dict[str, Any]) -> Any:
    """Writes `description.txt` (UTF-8) into out_dir. Returns {path} or {error}; the host never fails a download on error."""
    _ensure_bridge()
    import parse_results  # type: ignore[import-not-found]

    info, _ = parse_results.video(str(args.get("key") or ""))
    text = description_text(info)
    if not text:
        return {"error": "这个视频没有简介"}
    out_dir = str(args.get("out_dir") or "")
    if not out_dir:
        return {"error": "out_dir is required"}
    try:
        os.makedirs(out_dir, exist_ok=True)
        path = os.path.join(out_dir, "description.txt")
        with open(path, "w", encoding="utf-8") as fp:
            fp.write(text)
    except OSError as e:
        return {"error": f"保存简介失败：{e}"}
    return {"path": path}


def _fn_comments_fetch(args: dict[str, Any]) -> Any:
    ab = _ensure_bridge()
    job_id = str(args.get("job_id") or "")
    cancel_ev = threading.Event()
    if job_id:
        with _state_lock:
            _comment_cancels[job_id] = cancel_ev
    cb = _CommentsCallback(job_id, cancel_ev)
    opts = args.get("opts_json")
    if opts is None:
        opts = json.dumps(args.get("options") or {}, ensure_ascii=False)
    elif not isinstance(opts, str):
        opts = json.dumps(opts, ensure_ascii=False)
    try:
        raw = ab.comments_fetch(
            str(args.get("url") or ""),
            opts,
            str(args.get("out_root") or ""),
            cb,
            str(args.get("yt_key") or ""),
        )
        return _parse_json_str(raw)
    finally:
        if job_id:
            with _state_lock:
                if _comment_cancels.get(job_id) is cancel_ev:
                    _comment_cancels.pop(job_id, None)


def _fn_cancel_comments(args: dict[str, Any]) -> Any:
    job_id = str(args.get("job_id") or "")
    with _state_lock:
        ev = _comment_cancels.get(job_id)
    if ev is not None:
        ev.set()
    return {"cancelled": ev is not None}


def _fn_danmaku_prepare(args: dict[str, Any]) -> Any:
    return _parse_json_str(
        _ensure_bridge().danmaku_prepare(
            str(args.get("key") or ""),
            int(args.get("index", 0)),
            str(args.get("out_dir") or ""),
            float(args.get("start", 0.0)),
            float(args.get("end", 0.0)),
            int(args.get("area", 75)),
        )
    )


def _fn_history_add(args: dict[str, Any]) -> Any:
    _ensure_bridge().history_add(
        str(args.get("key") or ""),
        int(args.get("index", 0)),
        str(args.get("uri") or ""),
        int(args.get("size", 0)),
        str(args.get("suffix") or ""),
        str(args.get("outputs") or ""),
    )
    return {"ok": True}


def _fn_history_list(args: dict[str, Any]) -> Any:
    return _parse_json_str(
        _ensure_bridge().history_list(str(args.get("search") or ""), int(args.get("section", -1)))
    )


def _fn_history_details(args: dict[str, Any]) -> Any:
    found = _parse_json_str(
        _ensure_bridge().history_details(
            int(args.get("row_id", args.get("id", 0))),
            str(args.get("media_json") or "{}"),
            str(args.get("where") or ""),
        )
    )
    return found.get("rows") or []  # the app shows the rows only; `texts` (separately copied parts) is not used yet


def _fn_history_rename(args: dict[str, Any]) -> Any:
    _ensure_bridge().history_rename(int(args.get("row_id", args.get("id", 0))), str(args.get("title") or ""))
    return {"ok": True}


def _fn_history_move(args: dict[str, Any]) -> Any:
    _ensure_bridge().history_move(
        int(args.get("row_id", args.get("id", 0))),
        int(args.get("section_id", -1)),
    )
    return {"ok": True}


def _fn_history_outputs(args: dict[str, Any]) -> Any:
    bridge = _ensure_bridge()
    return [{"id": int(i), "outputs": json.loads(bridge.history_outputs(int(i)))} for i in args.get("ids") or []]


def _fn_history_delete(args: dict[str, Any]) -> Any:
    _ensure_bridge().history_delete(int(args.get("row_id", args.get("id", 0))))
    return {"ok": True}


def _fn_history_clear(_args: dict[str, Any]) -> Any:
    _ensure_bridge().history_clear()
    return {"ok": True}


def _fn_history_sections(_args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().history_sections())


def _fn_section_create(args: dict[str, Any]) -> Any:
    sid = _ensure_bridge().section_create(
        str(args.get("name") or ""),
        str(args.get("icon") or ""),
        str(args.get("kind") or "video"),
    )
    return {"id": int(sid)}


def _fn_section_update(args: dict[str, Any]) -> Any:
    _ensure_bridge().section_update(
        int(args.get("section_id", args.get("id", 0))),
        str(args.get("name") or ""),
        str(args.get("icon") or ""),
    )
    return {"ok": True}


def _fn_section_hidden(args: dict[str, Any]) -> Any:
    _ensure_bridge().section_hidden(
        int(args.get("section_id", args.get("id", 0))),
        bool(args.get("hidden", False)),
    )
    return {"ok": True}


def _fn_section_delete(args: dict[str, Any]) -> Any:
    deleted = _ensure_bridge().section_delete(int(args.get("section_id", args.get("id", 0))))
    return {"deleted": bool(deleted)}


def _fn_parse_add(args: dict[str, Any]) -> Any:
    rid = _ensure_bridge().parse_add(
        str(args.get("kind") or "video"),
        str(args.get("pkey") or ""),
        str(args.get("title") or ""),
        str(args.get("platform") or ""),
        str(args.get("uploader") or ""),
        str(args.get("url") or ""),
        str(args.get("info") or ""),
        int(args.get("count", 0)),
        int(args.get("size", 0)),
    )
    return {"id": int(rid)}


def _fn_parse_list(args: dict[str, Any]) -> Any:
    return _parse_json_str(
        _ensure_bridge().parse_list(
            str(args.get("search") or ""),
            str(args.get("kind") or ""),
            int(args.get("section", -1)),
            int(args.get("limit", 500)),
        )
    )


def _fn_parse_counts(_args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().parse_counts())


def _fn_parse_rename(args: dict[str, Any]) -> Any:
    _ensure_bridge().parse_rename(int(args.get("row_id", args.get("id", 0))), str(args.get("title") or ""))
    return {"ok": True}


def _fn_parse_move(args: dict[str, Any]) -> Any:
    _ensure_bridge().parse_move(
        int(args.get("row_id", args.get("id", 0))),
        int(args.get("section_id", -1)),
    )
    return {"ok": True}


def _fn_parse_delete(args: dict[str, Any]) -> Any:
    _ensure_bridge().parse_delete(int(args.get("row_id", args.get("id", 0))))
    return {"ok": True}


def _fn_parse_clear(args: dict[str, Any]) -> Any:
    _ensure_bridge().parse_clear(str(args.get("kind") or ""))
    return {"ok": True}


def _fn_bili_status(_args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().bili_status())


def _fn_bili_logout(_args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().bili_logout())


def _fn_save_bilibili_cookies(args: dict[str, Any]) -> Any:
    return _parse_json_str(
        _ensure_bridge().save_bilibili_cookies(str(args.get("cookie_header") or ""))
    )


def _fn_qr_start(args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().qr_start(str(args.get("out_png") or "")))


def _fn_qr_poll(_args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().qr_poll())


def _fn_cookies_import(args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().cookies_import(str(args.get("src_path") or "")))


def _fn_cookies_status(_args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().cookies_status())


def _fn_cookies_clear(args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().cookies_clear(str(args.get("site") or "")))


def _fn_site_cookies_save(args: dict[str, Any]) -> Any:
    cookies_json = args.get("cookies_json")
    if cookies_json is None:
        cookies_json = json.dumps(args.get("cookies_by_domain") or {}, ensure_ascii=False)
    elif not isinstance(cookies_json, str):
        cookies_json = json.dumps(cookies_json, ensure_ascii=False)
    return _parse_json_str(
        _ensure_bridge().site_cookies_save(str(args.get("site") or ""), cookies_json)
    )


def _fn_logins_check(args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().logins_check(bool(args.get("force", False))))


def _fn_login_test(args: dict[str, Any]) -> Any:
    return _parse_json_str(_ensure_bridge().login_test(str(args.get("site") or "")))


def _fn_core_info(_args: dict[str, Any]) -> Any:
    info = _parse_json_str(_ensure_bridge().core_info())
    if _is_core_update_disabled() and isinstance(info, dict):
        bundled = str(info.get("bundled") or info.get("version") or "")
        return {
            "version": bundled,
            "bundled": bundled,
            "downloaded": "",
            "active": False,
            "error": "",
        }
    return info


def _fn_core_latest(args: dict[str, Any]) -> Any:
    if _is_core_update_disabled():
        return {"ok": False, "error": "当前分发版本已禁用解析内核在线更新"}
    return _parse_json_str(_ensure_bridge().core_latest(str(args.get("channel") or "stable")))


def _fn_core_update(args: dict[str, Any]) -> Any:
    if _is_core_update_disabled():
        return {"ok": False, "error": "当前分发版本已禁用解析内核在线更新"}
    return _parse_json_str(
        _ensure_bridge().core_update(_CoreUpdateProgress(), str(args.get("channel") or "stable"))
    )


def _fn_core_reset(_args: dict[str, Any]) -> Any:
    if _is_core_update_disabled():
        return {"ok": False, "error": "当前分发版本已禁用解析内核在线更新"}
    return _parse_json_str(_ensure_bridge().core_reset())


def _resolve_ios_current_version(current: str, build: str, app_update_apple: Any) -> str:
    cur = current.strip()
    if cur.lower().startswith("v"):
        cur = cur[1:].strip()
    bld = build.strip()
    if bld.isdigit() and int(bld) > 0:
        base = cur or app_update_apple.APP_VERSION
        # TestFlight builds can advance independently of the public release.
        if base == app_update_apple.APP_VERSION and int(bld) == app_update_apple.IOS_BUILD:
            return app_update_apple.current_version("ios")
        if not app_update_apple._APPLE_SUFFIX.search(base):
            return f"{base}-apple.{int(bld)}"
        return base
    if not cur or cur == app_update_apple.APP_VERSION:
        return app_update_apple.current_version("ios")
    return cur


def _normalize_release_sections(raw_sections: Any) -> list[dict[str, Any]]:
    if not isinstance(raw_sections, list):
        return []
    result: list[dict[str, Any]] = []
    for entry in raw_sections:
        if not isinstance(entry, dict):
            continue
        title = str(entry.get("title") or "").strip()
        raw_items = entry.get("items") or []
        if not isinstance(raw_items, list):
            continue
        items = [str(item).strip() for item in raw_items if str(item).strip()]
        if items:
            result.append({"title": title, "items": items})
    return result


def _fn_app_check(args: dict[str, Any]) -> Any:
    if _is_app_update_check_disabled():
        return {"ok": False, "error": "当前分发版本已禁用应用内更新检查"}
    current = str(args.get("current") or "").strip()
    build = str(args.get("build") or "").strip()
    try:
        from apple.shared import app_update_apple  # type: ignore[import-not-found]

        resolved_current = _resolve_ios_current_version(current, build, app_update_apple)
        rel = app_update_apple.check("ios", current=resolved_current)
        if not rel:
            return {"ok": True, "version": "", "sections": []}
        sections = _normalize_release_sections(rel.get("sections"))
        return {"ok": True, **rel, "sections": sections}
    except Exception as exc:  # noqa: BLE001
        return {"ok": False, "error": str(exc) or type(exc).__name__}


def _fn_help_json(_args: dict[str, Any]) -> Any:
    import ios_help  # type: ignore[import-not-found]

    return ios_help.help_data()


DISPATCH: dict[str, Callable[[dict[str, Any]], Any]] = {
    # Lifecycle & settings
    "init": _fn_init,
    "preload": _fn_preload,
    "diagnostics": _fn_diagnostics,
    "set_codec_pref": _fn_set_codec_pref,
    "set_show_hdr": _fn_set_show_hdr,
    "set_connections": _fn_set_connections,
    "set_proxy": _fn_set_proxy,
    # Link intake & parse
    "unwrap_links": _fn_unwrap_links,
    "extract_urls": _fn_extract_urls,
    "no_link_reason": _fn_no_link_reason,
    "needs_queue": _fn_needs_queue,
    "parse": _fn_parse,
    "cancel_parse": _fn_cancel_parse,
    "release_result": _fn_release_result,
    "dispose_task": _fn_dispose_task,
    "collection_entries": _fn_collection_entries,
    "collection_switch": _fn_collection_switch,
    "bili_favorites": _fn_bili_favorites,
    # Download, cancel & background handoff
    "download": _fn_download,
    "extract_motion_video": _fn_extract_motion_video,
    "cancel_task": _fn_cancel_task,
    "handoff_export": _fn_handoff_export,
    "handoff_import": _fn_handoff_import,
    # Clip, cover, comments & danmaku
    "clip_prepare": _fn_clip_prepare,
    "clip_read": _fn_clip_read,
    "clip_error": _fn_clip_error,
    "clip_close": _fn_clip_close,
    "cover": _fn_cover,
    "description": _fn_description,
    "comments_fetch": _fn_comments_fetch,
    "cancel_comments": _fn_cancel_comments,
    "danmaku_prepare": _fn_danmaku_prepare,
    # History, parse records & sections
    "history_add": _fn_history_add,
    "history_list": _fn_history_list,
    "history_details": _fn_history_details,
    "history_rename": _fn_history_rename,
    "history_move": _fn_history_move,
    "history_outputs": _fn_history_outputs,
    "history_delete": _fn_history_delete,
    "history_clear": _fn_history_clear,
    "history_sections": _fn_history_sections,
    "section_create": _fn_section_create,
    "section_update": _fn_section_update,
    "section_hidden": _fn_section_hidden,
    "section_delete": _fn_section_delete,
    "parse_add": _fn_parse_add,
    "parse_list": _fn_parse_list,
    "parse_counts": _fn_parse_counts,
    "parse_rename": _fn_parse_rename,
    "parse_move": _fn_parse_move,
    "parse_delete": _fn_parse_delete,
    "parse_clear": _fn_parse_clear,
    # Auth & cookies
    "bili_status": _fn_bili_status,
    "bili_logout": _fn_bili_logout,
    "save_bilibili_cookies": _fn_save_bilibili_cookies,
    "qr_start": _fn_qr_start,
    "qr_poll": _fn_qr_poll,
    "cookies_import": _fn_cookies_import,
    "cookies_status": _fn_cookies_status,
    "cookies_clear": _fn_cookies_clear,
    "site_cookies_save": _fn_site_cookies_save,
    "logins_check": _fn_logins_check,
    "login_test": _fn_login_test,
    # Core update & help
    "core_info": _fn_core_info,
    "core_latest": _fn_core_latest,
    "core_update": _fn_core_update,
    "core_reset": _fn_core_reset,
    "app_check": _fn_app_check,
    "help_json": _fn_help_json,
}


def _dispatch_transfer(handler: Callable, args: dict[str, Any]) -> str:
    """Check the selection before the shared bridge can write into an existing work directory."""
    import parse_results
    from app.history import video_key

    info, _ = parse_results.video(args["key"])
    if (not info or not args.get("video_key") or video_key(info) != args["video_key"]
            or (info.get("title") or info.get("id") or args.get("source_url")) != args.get("title")
            or (info.get("webpage_url") and info["webpage_url"] != args.get("source_url"))):
        return _err("key_error", "下载选项已失效，请重新解析并选择格式")
    result = handler(args)
    if result.get("error") == "所选格式已失效，请重新解析":
        return _err("key_error", result["error"])
    if not result.get("error") and not result.get("cancelled"):
        current, options = parse_results.video(args["key"])
        if not current:
            for stream in result.get("streams", []):
                if "id" in stream:
                    _ensure_bridge().clip_close(stream["id"])
            return _err("key_error", "下载选项已失效，请重新解析并选择格式")
        result["video_key"] = video_key(current)
        if handler is _fn_download and options and "index" in result:
            result["audioOnly"] = options[result["index"]].kind == "audio"
    return _ok(result)


def dispatch(fn: str, args_json: str = "{}") -> str:
    handler = DISPATCH.get(fn)
    if handler is None:
        return _err("unknown_function", f"Function '{fn}' is not registered in ios_bridge")
    try:
        args = json.loads(args_json or "{}")
        if not isinstance(args, dict):
            return _err("invalid_args", "args_json must be a JSON object")
    except ValueError as exc:
        return _err("invalid_json", f"Invalid args_json: {exc}")

    try:
        key = args.get("key")
        if isinstance(key, str) and key.startswith(_VIDEO_PREFIX):
            args["key"] = key.removeprefix(_VIDEO_PREFIX)
        elif fn in ("download", "clip_prepare", "history_add"):
            # Includes legacy bare parse:N keys and handles from earlier processes.
            return _err("key_error", "下载选项已失效，请重新解析并选择格式")
        if fn in ("download", "clip_prepare"):
            return _dispatch_transfer(handler, args)
        result = handler(args)
        return _ok(result)
    except KeyError as exc:
        return _err("key_error", str(exc))
    except Exception as exc:  # noqa: BLE001
        return _err(type(exc).__name__, str(exc) or type(exc).__name__)
