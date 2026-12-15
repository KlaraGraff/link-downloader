"""macOS adapter for upstream `app/proc_job.py`.

Provides:
- Watchdog-based child process cleanup + nice(+10) for background ffmpeg/ffprobe/pan-engine.
- Non-blocking `stay_awake()` compatible with both upstream 0-arg heartbeat calls
  (auto-releases after `IDLE_RELEASE_SECONDS` without heartbeat) and explicit `stay_awake(False)`.
"""

from __future__ import annotations

import atexit
import os
import subprocess
import threading

from apple.macos import mac_native

IDLE_RELEASE_SECONDS = 35.0

_installed = False
_awake_timer_lock = threading.Lock()
_awake_timer: threading.Timer | None = None
_atexit_registered = False


def _cancel_timer_locked() -> None:
    global _awake_timer
    if _awake_timer is not None:
        _awake_timer.cancel()
        _awake_timer = None


def stay_awake(active: bool = True, *, idle_timeout: float = IDLE_RELEASE_SECONDS) -> None:
    """Keep Mac awake during active downloads/merges without blocking the calling thread.

    Calling `stay_awake()` with no arguments (upstream contract) starts/refreshes a long-lived
    `caffeinate -i -w <pid>` and resets an idle timer that releases it automatically after
    `idle_timeout` seconds of silence. Calling `stay_awake(False)` releases it immediately.
    """
    global _awake_timer, _atexit_registered
    if not active:
        with _awake_timer_lock:
            _cancel_timer_locked()
        mac_native.stay_awake(False)
        return

    if not _atexit_registered:
        _atexit_registered = True
        atexit.register(lambda: stay_awake(False))

    mac_native.stay_awake(True)
    with _awake_timer_lock:
        _cancel_timer_locked()
        if idle_timeout and idle_timeout > 0:
            timer = threading.Timer(idle_timeout, lambda: mac_native.stay_awake(False))
            timer.daemon = True
            timer.start()
            _awake_timer = timer


def install_mac_watchdog() -> bool:
    """Install macOS child-process watchdog + background nice priority on subprocess.Popen."""
    from app import proc_job

    if proc_job._job is not None:
        return True
    mac_native.start_watchdog()
    proc_job._job = mac_native
    original = subprocess.Popen.__init__

    def init(self, *args, **kwargs):
        original(self, *args, **kwargs)
        if getattr(proc_job._local, "detached", 0):
            return
        cmd = args[0] if args else kwargs.get("args")
        if isinstance(cmd, (list, tuple)) and cmd:
            mac_native.watch(self.pid, cmd[0])
        if proc_job._program(cmd) in proc_job._BACKGROUND_EXES:
            try:
                os.setpriority(os.PRIO_PROCESS, self.pid, 10)
            except OSError:
                pass

    subprocess.Popen.__init__ = init
    return True


def install() -> None:
    global _installed
    if _installed:
        return
    from app import proc_job

    proc_job.install = install_mac_watchdog
    proc_job.stay_awake = stay_awake
    _installed = True
