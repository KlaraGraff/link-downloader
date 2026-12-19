"""Summarize an xctrace Time Profiler export without device names or paths."""
from collections import Counter
import sys
import xml.etree.ElementTree as ET

tree = ET.parse(sys.argv[1])
objects = {node.get("id"): node for node in tree.iter() if "id" in node.attrib}


def resolve(node):
    return objects[node.get("ref")] if "ref" in node.attrib else node


leaf = Counter()
inclusive = Counter()
for row in tree.iter("row"):
    if row.find("tagged-backtrace") is None:
        continue
    frames = [resolve(f).get("name", "unknown") for f in resolve(row.find("tagged-backtrace"))]
    if frames:
        leaf[frames[0]] += 1
        inclusive.update(set(frames))

print("Time Profiler samples", leaf.total())
for label, counts in (("leaf", leaf), ("inclusive", inclusive)):
    print(label)
    for name, count in counts.most_common(18):
        print(count, name[:130])
for name, count in inclusive.most_common():
    if name.startswith(("TasksViewModel.", "GRDBDownloadStore.", "TaskRowModel.")):
        print(count, name[:130])
