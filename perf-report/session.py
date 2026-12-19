"""Time fresh, empty yt-dlp sessions without a fetch or any shared cookies."""
import cProfile
import pstats
import tempfile
import time
from fixtures import isolate

with tempfile.TemporaryDirectory(dir="/tmp", prefix="ld-perf-") as root:
    isolate(root)
    from apple.macos import bootstrap
    bootstrap.install_core_adapters()
    from app import core, config
    core.preload()

    def construct():
        with core.new_ydl(core.base_options(config.Settings(), core._Logger())) as session:
            return tuple(session._ies)

    profiler = cProfile.Profile()
    profiler.runcall(construct)
    pstats.Stats(profiler).strip_dirs().sort_stats("cumulative").print_stats(18)
    from importlib import import_module
    from unittest.mock import patch
    module = import_module("yt_dlp.YoutubeDL")
    original = module.orderedSet_from_options
    expected = construct()
    print("extractor keys", len(expected))
    cache = {}

    def cached(options, aliases, **kw):
        if options != ["default"] or kw != dict(use_regex=True):
            return original(options, aliases, **kw)
        key = tuple(aliases["default"])
        if key not in cache:
            cache[key] = tuple(original(options, aliases, **kw))
        return cache[key]

    for fn in (original, cached):
        with patch.object(module, "orderedSet_from_options", fn):
            assert construct() == expected
            for _ in range(7):
                start = time.perf_counter()
                assert construct() == expected
                print(fn.__name__, "warm new_ydl_ms", round((time.perf_counter()-start)*1000, 3))
    assert cache
