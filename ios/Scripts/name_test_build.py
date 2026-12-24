#!/usr/bin/env python3
"""Turn a built, unsigned iPhone/iPad .app into a test build that installs beside the released app.

It gets its own name and bundle ID, and it can't take magnet links, thunder links or torrent files from the released app.
An iPhone cuts names to about six characters, so the Home Screen shows 链接测试版. The full name with the version
is in LDTestName, which Settings shows.
Usage: name_test_build.py APP
"""

import pathlib
import plistlib
import sys

NAMES = dict.fromkeys(("CFBundleDisplayName", "CFBundleName"), "链接测试版")


def edit(path: pathlib.Path, change) -> None:
    data = path.read_bytes()
    fmt = plistlib.FMT_BINARY if data.startswith(b"bplist") else plistlib.FMT_XML
    path.write_bytes(plistlib.dumps(change(plistlib.loads(data)), fmt=fmt))


def main(app: pathlib.Path) -> None:
    info = plistlib.loads((app / "Info.plist").read_bytes())
    old_id = info["CFBundleIdentifier"]
    if "LDTestName" in info:
        sys.exit("Error: this app is already a test build")
    name = f"链接解析下载器 测试版 {info['CFBundleShortVersionString']} ({info['CFBundleVersion']})"

    def own(value):
        """Give every identifier in Info.plist the new prefix, and the share extension its own way into the app."""
        if isinstance(value, dict):
            return {key: own(item) for key, item in value.items()}
        if isinstance(value, list):
            return [own(item) for item in value]
        if value == "linkdl":
            return "linkdl-test"
        if isinstance(value, str) and (value + ".").startswith(old_id + "."):
            return old_id + ".test" + value[len(old_id):]
        return value

    def change(values):
        values = own(values) | NAMES | {"LDTestName": name}
        values.pop("CFBundleDocumentTypes", None)
        if "CFBundleURLTypes" in values:
            values["CFBundleURLTypes"] = [kind for kind in values["CFBundleURLTypes"]
                                          if kind["CFBundleURLSchemes"] == ["linkdl-test"]]
        return values

    for bundle in (app, *app.glob("PlugIns/*.appex")):
        edit(bundle / "Info.plist", change)
        # The system prefers these to Info.plist.
        for strings in bundle.glob("*.lproj/InfoPlist.strings"):
            edit(strings, lambda values: values | NAMES)
    print(f"==> Test build: {name}, {old_id}.test")


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit(__doc__)
    main(pathlib.Path(sys.argv[1]))
