"""可行性验证：把 pan/cmd/pan-engine（标准输入输出的后台进程）复制成能被 gomobile 绑定的包 pan/mobile。

只改进程相关的几处：命令行参数 → 函数参数，标准输入 / 输出 → 管道，os.Exit → 结束这个 goroutine。
正式实现时应把 main.go 里的 server / bridge / writer 挪到 pan/internal/rpc，进程版和 iOS 版共用（见 ios/PLAN.md）。

用法：python3 ios/spikes/gomobile/prepare.py <仓库根目录>
"""
import pathlib
import shutil
import sys

root = pathlib.Path(sys.argv[1]).resolve()
src = root / 'pan' / 'cmd' / 'pan-engine'
dst = root / 'pan' / 'mobile'
dst.mkdir(exist_ok=True)

for name in ('main.go', 'util.go', 'protect.go', 'lock_other.go'):
    text = (src / name).read_text(encoding='utf-8')
    text = text.replace('package main', 'package panmobile', 1)
    if name == 'main.go':
        start = text.index('func main() {')
        end = text.index('flag.Parse()') + len('flag.Parse()')
        text = (text[:start]
                + 'func engineMain(dataDirV, downloadDirV, appVersionV string, stdin io.Reader, stdout io.Writer) {\n'
                + '\tdataDir, downloadDir, appVersion := &dataDirV, &downloadDirV, &appVersionV'
                + text[end:])
        for old, new in (('os.Exit(2)', 'runtime.Goexit()'),
                         ('bufio.NewWriter(os.Stdout)', 'bufio.NewWriter(stdout)'),
                         ('bufio.NewReaderSize(os.Stdin, 1<<20)', 'bufio.NewReaderSize(stdin, 1<<20)'),
                         ('\t"flag"\n', '')):
            if old not in text:
                sys.exit(f'main.go 里找不到：{old!r}')
            text = text.replace(old, new)
    (dst / name).write_text(text, encoding='utf-8')

shutil.copy(pathlib.Path(__file__).with_name('mobile.go'), dst / 'mobile.go')
print('pan/mobile 准备好了：', sorted(p.name for p in dst.iterdir()))
