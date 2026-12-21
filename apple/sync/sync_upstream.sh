#!/bin/bash
# Report only. Keep Python isolated from the checkout and user site packages.
set -eu
set +x
umask 077
if [[ $# != 1 || $1 != --watch ]]; then
  echo "Usage: sync_upstream.sh --watch (report only)" >&2
  exit 2
fi

exec python3 -I -B -S -c '
import datetime
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys
import secrets

def version(tag):
    if isinstance(tag, str) and re.fullmatch(r"v[0-9]{1,6}\.[0-9]{1,6}(\.[0-9]{1,6})?", tag):
        return tuple(map(int, tag[1:].split(".")))
    return ()


def report():
    state = Path(sys.argv[1]).with_name("last_synced.json")
    baseline = json.loads(state.read_text(encoding="utf-8"))["upstream_tag"]
    if not version(baseline):
        raise ValueError
    # No checkout config, inherited Git tracing, credential helpers or prompts.
    result = subprocess.run(
        ["git", "-c", "credential.helper=", "ls-remote", "--tags", "--refs",
         "https://github.com/MoyerZhang-Claude/link-downloader.git", "refs/tags/v*"],
        cwd="/", stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL, check=True, timeout=60,
        env={"PATH": os.environ["PATH"], "GIT_CONFIG_NOSYSTEM": "1",
             "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0",
             "GIT_ALLOW_PROTOCOL": "https"},
    )
    tags = []
    for line in result.stdout.decode("ascii", errors="replace").splitlines():
        match = re.fullmatch(r"[0-9a-f]{40}\trefs/tags/(.+)", line)
        if match and version(match[1]):
            tags.append(match[1])
    latest = max(tags, key=version)
    status = "newer" if version(latest) > version(baseline) else "current"
    return f"last_synced={baseline} latest_upstream={latest} status={status}"


try:
    home = Path.home()
    if not home.is_absolute() or home.resolve(strict=True) != home:
        raise ValueError
    logs = home / ".link-upstream-watch"
    logs.mkdir(mode=0o700, exist_ok=True)
    fd = os.open(logs, os.O_DIRECTORY | os.O_NOFOLLOW)
    info = os.fstat(fd)
    if info.st_uid != os.getuid() or stat.S_IMODE(info.st_mode) != 0o700:
        raise ValueError
    # Exclusive creation prevents writes through existing links or log files.
    name = f"watch-{secrets.token_hex(12)}.log"
    output = os.open(name, os.O_CREAT | os.O_WRONLY | os.O_EXCL, 0o600, dir_fd=fd)
    with os.fdopen(output, "w") as log:
        try:
            message = report()
            code = 0
        except Exception:
            message = "Upstream release check failed."
            code = 1
        log.write(f"{datetime.datetime.now(datetime.timezone.utc).isoformat()} {message}\n")
    print(message)
    sys.exit(code)
except Exception:
    sys.exit("Cannot create private watcher log. Check ~/.link-upstream-watch (0700).")
' "$(cd -P "$(dirname "$0")" && pwd -P)/sync_upstream.sh"
