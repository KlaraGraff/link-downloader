#!/usr/bin/env python3
"""Turn a freshly built, not yet signed Mac .app into a test build that can't be taken for the released app.
apple/macos/package.sh calls this for every local build that is not a release.

Usage: name_test_build.py APP BUILD    prints the full name, such as 链接解析下载器 测试版 2.9.3 (3)

It sets the name in every language, its own bundle IDs, and LDTestName, which apple/macos/test_build.py reads
to keep the data apart.
"""

import pathlib
import plistlib
import re
import sys

ID = "io.github.linkdownloader.mac"


def edit(info: pathlib.Path, **values) -> None:
    info.write_bytes(plistlib.dumps(plistlib.loads(info.read_bytes()) | values))


def main(app: pathlib.Path, build: str) -> None:
    contents = app / "Contents"
    info = plistlib.loads((contents / "Info.plist").read_bytes())
    if info["CFBundleIdentifier"] != ID:
        sys.exit(f"Error: unexpected bundle ID {info['CFBundleIdentifier']}")
    name = f"链接解析下载器 测试版 {info['CFBundleShortVersionString']} ({build})"
    edit(contents / "Info.plist", CFBundleDisplayName=name, CFBundleName=name, CFBundleIdentifier=f"{ID}.test",
         LDTestName=name)
    edit(contents / "Helpers/LinkPlayer.app/Contents/Info.plist", CFBundleIdentifier=f"{ID}.test.player")
    # The system prefers these to Info.plist.
    for strings in contents.glob("Resources/*.lproj/InfoPlist.strings"):
        text, count = re.subn(r'("CFBundle(?:Display)?Name"\s*=\s*)"[^"]*"', rf'\g<1>"{name}"',
                              strings.read_text(encoding="utf-8"))
        if count != 2:
            sys.exit(f"Error: expected both app names in {strings}")
        strings.write_text(text, encoding="utf-8")
    print(name)


if __name__ == "__main__":
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    main(pathlib.Path(sys.argv[1]), sys.argv[2])
