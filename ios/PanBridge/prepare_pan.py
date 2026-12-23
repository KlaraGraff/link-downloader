#!/usr/bin/env python3
"""将 pan/ 副本中的 cmd/pan-engine 改写为可被 gomobile bind 的 mobile 包（panmobile），
并拷贝 ios/PanBridge/*.go 与 ios/PanBridge/remux/。

严禁修改仓库根目录下的上游 pan/：只允许对副本目录（如 ios/Build/pan）执行。

用法：python3 ios/PanBridge/prepare_pan.py <pan_copy_dir>
"""

import pathlib
import shutil
import sys


REQUIRED_FILES = ("main.go", "util.go", "protect.go", "lock_other.go")

MAIN_REPLACEMENTS = (
    ("os.Exit(2)", "runtime.Goexit()"),
    ("bufio.NewWriter(os.Stdout)", "bufio.NewWriter(stdout)"),
    ("bufio.NewReaderSize(os.Stdin, 1<<20)", "bufio.NewReaderSize(stdin, 1<<20)"),
    ('\t"flag"\n', ""),
)


def fail(message: str) -> None:
    print(f"prepare_pan.py error: {message}", file=sys.stderr)
    sys.exit(1)


def transform_main_go(text: str) -> str:
    start_marker = "func main() {"
    end_marker = "flag.Parse()"

    if start_marker not in text:
        fail(f"cmd/pan-engine/main.go 缺少起始标记：{start_marker!r}")
    if end_marker not in text:
        fail(f"cmd/pan-engine/main.go 缺少结束标记：{end_marker!r}")

    start = text.index(start_marker)
    end = text.index(end_marker) + len(end_marker)
    if end <= start:
        fail("cmd/pan-engine/main.go 中 flag.Parse() 位于 func main() 之前")

    header = (
        "func engineMain(dataDirV, downloadDirV, appVersionV string, "
        "stdin io.Reader, stdout io.Writer) {\n"
        "\tdataDir, downloadDir, appVersion := &dataDirV, &downloadDirV, &appVersionV"
    )
    text = text[:start] + header + text[end:]

    for old, new in MAIN_REPLACEMENTS:
        if old not in text:
            fail(f"cmd/pan-engine/main.go 中找不到预期替换点：{old!r}")
        text = text.replace(old, new)

    return text


def main() -> None:
    if len(sys.argv) != 2:
        fail("用法：python3 ios/PanBridge/prepare_pan.py <pan_copy_dir>")

    bridge_dir = pathlib.Path(__file__).resolve().parent
    repo_root = bridge_dir.parent.parent
    upstream_pan = (repo_root / "pan").resolve()
    pan_copy = pathlib.Path(sys.argv[1]).resolve()

    if pan_copy == upstream_pan:
        fail(f"禁止直接修改上游目录：{upstream_pan}（请传入副本目录，例如 ios/Build/pan）")

    src = pan_copy / "cmd" / "pan-engine"
    if not src.is_dir():
        fail(f"找不到 pan-engine 源码目录：{src}")

    mobile_dir = pan_copy / "mobile"
    if mobile_dir.exists():
        shutil.rmtree(mobile_dir)
    mobile_dir.mkdir(parents=True, exist_ok=True)

    for name in REQUIRED_FILES:
        src_file = src / name
        if not src_file.is_file():
            fail(f"缺少源文件：{src_file}")
        text = src_file.read_text(encoding="utf-8")
        if "package main" not in text:
            fail(f"{src_file} 中找不到 'package main'")
        text = text.replace("package main", "package panmobile", 1)
        if name == "main.go":
            text = transform_main_go(text)
        (mobile_dir / name).write_text(text, encoding="utf-8")

    if not (bridge_dir / "mobile.go").is_file():
        fail(f"缺少桥接文件：{bridge_dir / 'mobile.go'}")
    for bridge_file in sorted(bridge_dir.glob("*.go")):
        shutil.copy2(bridge_file, mobile_dir / bridge_file.name)

    remux_src = bridge_dir / "remux"
    if not remux_src.is_dir():
        fail(f"缺少 remux 目录：{remux_src}")
    remux_dst = mobile_dir / "remux"
    shutil.copytree(remux_src, remux_dst)

    print(
        "prepare_pan.py ok:",
        sorted(p.name for p in mobile_dir.iterdir()),
        "remux:",
        sorted(p.name for p in remux_dst.iterdir()),
    )


if __name__ == "__main__":
    main()
