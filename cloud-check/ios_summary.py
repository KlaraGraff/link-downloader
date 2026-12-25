"""Print run / failed / skipped with names and reasons from an .xcresult. Exit 1 when something failed."""
import json, subprocess, sys

def get(what):
    return json.loads(subprocess.check_output(["xcrun", "xcresulttool", "get", "test-results", what, "--path", sys.argv[1]], text=True))

s = get("summary")
print("RESULT", sys.argv[2], *(f"{k}={s.get(k)}" for k in ("result", "totalTestCount", "passedTests", "failedTests", "skippedTests", "expectedFailures")))
def texts(node):
    for c in node.get("children") or []:
        if c.get("nodeType") != "Test Case":
            if c.get("nodeType") in ("Failure Message", "Skip Message") or not c.get("children"):
                yield f"{c.get('nodeType')}: {c.get('name')}"
            yield from texts(c)
def walk(node):
    if node.get("nodeType") == "Test Case":
        if node.get("result") not in ("Passed",):
            print(str(node.get("result")).upper(), node.get("nodeIdentifier"), "|", " || ".join(dict.fromkeys(texts(node))))
            if node.get("result") == "Failed":
                failed.append(node.get("nodeIdentifierURL", node.get("nodeIdentifier")))
        return
    for c in node.get("children") or []:
        walk(c)
failed = []
for n in get("tests").get("testNodes") or []:
    walk(n)
open(sys.argv[3], "w").write("\n".join(failed))
sys.exit(bool(failed) or s.get("result") == "Failed" or not s.get("totalTestCount"))
