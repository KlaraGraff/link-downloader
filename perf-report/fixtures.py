"""Shared headless and VM fixture helpers. Set environment before app imports."""
import os
import sys
from pathlib import Path


def isolate(folder):
    root = Path(folder).resolve(strict=True)
    if Path("/tmp").resolve() not in root.parents or not root.name.startswith("ld-perf-"):
        raise SystemExit("Expected a disposable /tmp/ld-perf-* root")
    os.environ.update(HOME=str(root), APPDATA=str(root), TMPDIR=str(root),
                      XDG_CONFIG_HOME=str(root), XDG_CACHE_HOME=str(root),
                      NO_PROXY="*", no_proxy="*")
    os.chdir(root)
    sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
    return root


def seed(n):
    from app import core, config, history
    path = Path(config.DATA)
    assert path.resolve().parent == Path.cwd()
    path.mkdir(exist_ok=True)
    db = history.History()
    db.conn.executemany(
        "INSERT INTO downloads(vkey,title,platform,uploader,url,quality,filepath,size,ts,kind)"
        " VALUES (?,?,'fixture','author',?,'720p',?,10000,?,'video')",
        [(str(i), f"Fixture {i:05}", f"https://example.invalid/{i}", str(path / f"{i}.mp4"), i)
         for i in range(n)])
    db.conn.commit()
    tasks = []
    for i in range(n):
        url = f"https://example.invalid/{i}.mp4"
        info = dict(id=str(i), title=f"Fixture {i:05}", webpage_url=url, extractor_key="Generic",
                    duration=10, formats=[dict(format_id="v", ext="mp4", height=720,
                                               vcodec="avc1", acodec="none", url=url)])
        v = core.Parser._make(url, info, config.Settings())
        t = core.DownloadTask(v, v.options[0], str(path))
        t.status = core.PAUSED
        tasks.append(t)
    return db, tasks
