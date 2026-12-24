#!/usr/bin/env python3
"""Finish a test build made by apple/macos/package.sh: its name in every language, and LinkPlayer's own bundle ID.

build_mac.spec has already marked the app itself, so an unfinished package can't pass for the released app.
Usage: name_test_build.py APP
"""

import pathlib
import plistlib
import re
import sys


def main(app: pathlib.Path) -> None:
    contents = app / "Contents"
    name = plistlib.loads((contents / "Info.plist").read_bytes())["LDTestName"]
    player = contents / "Helpers/LinkPlayer.app/Contents/Info.plist"
    info = plistlib.loads(player.read_bytes())
    info["CFBundleIdentifier"] = "io.github.linkdownloader.mac.test.player"
    player.write_bytes(plistlib.dumps(info))
    # The system prefers these to Info.plist.
    for strings in contents.glob("Resources/*.lproj/InfoPlist.strings"):
        text, count = re.subn(r'("CFBundle(?:Display)?Name"\s*=\s*)"[^"]*"', rf'\g<1>"{name}"',
                              strings.read_text(encoding="utf-8"))
        if count != 2:
            sys.exit(f"Error: expected both app names in {strings}")
        strings.write_text(text, encoding="utf-8")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(pathlib.Path(sys.argv[1]))
