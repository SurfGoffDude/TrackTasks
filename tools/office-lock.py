#!/usr/bin/env python3
"""Regenerates Resources/office/requirements.lock: latest versions from pypi.org, hashes of wheels for macOS (arm64, x86_64) and Python 3.12-3.14."""
import json, re, sys, urllib.request
TOP = ["python-pptx", "openpyxl", "python-docx", "pypdf", "matplotlib"]
EXTRA = ["pillow", "XlsxWriter", "lxml", "typing_extensions", "et_xmlfile", "contourpy", "cycler", "fonttools", "kiwisolver",
         "numpy", "packaging", "pyparsing", "python-dateutil", "six"]
TAGS = ("cp312", "cp313", "cp314", "abi3", "py3", "py2.py3")

def meta(name, version=None):
    url = "https://pypi.org/pypi/%s/%s/json" % (name, version) if version else "https://pypi.org/pypi/%s/json" % name
    with urllib.request.urlopen(url, timeout=60) as r:
        return json.load(r)

def wheel_ok(f):
    m = re.match(r"^(.+?)-(.+?)-(.+?)-(.+?)-(.+)\.whl$", f)
    if not m: return False
    py, abi, plat = m.group(3), m.group(4), m.group(5)
    if plat == "any": return py in ("py3", "py2.py3", "py3.py3") or py.startswith("py3")
    if "macosx" not in plat: return False
    if not any(a in plat for a in ("arm64", "x86_64", "universal2")): return False
    return py in ("cp312", "cp313", "cp314") or abi == "abi3" and py in ("cp39", "cp310", "cp311", "cp312")

out = ["# TrackTasks office environment: pinned packages, SHA-256 of wheels (macOS arm64/x86_64, Python 3.12-3.14).",
       "# Regenerate with tools/office-lock.py. Lines '#pkg name version download-bytes' are shown in Settings."]
for name in sorted(TOP + EXTRA, key=str.lower):
    d = meta(name)
    v = d["info"]["version"]
    files = [f for f in meta(name, v)["urls"] if f["packagetype"] == "bdist_wheel" and wheel_ok(f["filename"])]
    if not files: sys.exit("no wheels: " + name)
    size = max(f["size"] for f in files)
    out.append("#pkg %s %s %d" % (name, v, size))
    hashes = sorted({f["digests"]["sha256"] for f in files})
    out.append("%s==%s \\" % (name, v) + "".join("\n    --hash=sha256:%s \\" % h for h in hashes[:-1]) + "\n    --hash=sha256:%s" % hashes[-1])
    print(name, v, len(hashes), file=sys.stderr)
print("\n".join(out))
