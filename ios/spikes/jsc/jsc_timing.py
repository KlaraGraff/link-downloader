"""YouTube JS 验证（yt-dlp-ejs）在 JavaScriptCore 上要多久：有 JIT 和没有 JIT（iOS 的 App 里只有解释器）各跑一次。

脚本和安卓版给系统 V8 的完全一样（android_bridge.v8_script），只在最后加一句 print 把结果打出来。
用法（macOS，已装 yt-dlp 和 yt-dlp-ejs）：python3 ios/spikes/jsc/jsc_timing.py
"""
import json
import os
import pathlib
import re
import subprocess
import sys
import tempfile
import time
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / 'android' / 'app' / 'src' / 'main' / 'python'))
import android_bridge  # noqa: E402
import yt_dlp_ejs.yt.solver as solver  # noqa: E402

JSC = '/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc'
UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15'


def get(url):
    req = urllib.request.Request(url, headers={'User-Agent': UA})
    return urllib.request.urlopen(req, timeout=60).read().decode()


def stdin_for(data):
    # 和 yt-dlp 的 EJSBaseJCP._construct_stdin 一样
    return f'''{solver.lib()}
function require(name) {{ const r = (lib?.lib ?? lib)[name]; if (!r) throw `Missing library: ${{name}}`; return r; }}
if (typeof structuredClone !== "function") {{ function structuredClone(x) {{ return JSON.parse(JSON.stringify(x)); }} }}
{solver.core()}
console.log(JSON.stringify(jsc.default({json.dumps(data)})));
'''


def run(code, jit):
    with tempfile.NamedTemporaryFile('w', suffix='.js', delete=False) as f:
        f.write(android_bridge.v8_script(code) + '\nprint(__vd_out);\n')
    env = dict(os.environ)
    if not jit:
        env['JSC_useJIT'] = 'false'
    t = time.time()
    p = subprocess.run([JSC, f.name], capture_output=True, text=True, env=env, timeout=600)
    dt = time.time() - t
    os.unlink(f.name)
    if p.returncode:
        raise RuntimeError(p.stderr[-500:])
    return dt, json.loads(p.stdout.strip().splitlines()[-1])


api = get('https://www.youtube.com/iframe_api')
pid = re.search(r'player\\?/([0-9a-fA-F]{8})\\?/', api).group(1)
player = get(f'https://www.youtube.com/s/player/{pid}/player_ias.vflset/en_US/base.js')
print(f'JSC player {pid}: {len(player) // 1024} KB; cpu:',
      subprocess.run(['sysctl', '-n', 'machdep.cpu.brand_string'], capture_output=True, text=True).stdout.strip())
reqs = [{'type': 'n', 'challenges': ['ZdZIqFPQK-Ty8wId']}]
for jit in (True, False):
    dt, out = run(stdin_for({'type': 'player', 'player': player, 'requests': reqs, 'output_preprocessed': True}), jit)
    pre = out.get('preprocessed_player') or ''
    print(f'JSC jit={jit} full player: {dt:.2f} s, type={out.get("type")}, responses={json.dumps(out.get("responses"))[:120]}')
    if pre:
        dt2, out2 = run(stdin_for({'type': 'preprocessed', 'preprocessed_player': pre, 'requests': reqs}), jit)
        print(f'JSC jit={jit} preprocessed (cached) player: {dt2:.2f} s, type={out2.get("type")}')
