#!/usr/bin/env python3
"""Read-only: show whether recent builds are processed and reach testers.

The log is public, so this prints counts, never names or email addresses.
"""
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import urllib.error
import urllib.parse
import urllib.request

here = Path(__file__).parent
spec = importlib.util.spec_from_file_location("apple", here / "check-apple-key.py")
apple = importlib.util.module_from_spec(spec)
spec.loader.exec_module(apple)

with tempfile.TemporaryDirectory() as folder:
    key = Path(folder) / "key.p8"
    fixed = subprocess.run([sys.executable, here / "normalize-p8.py"], capture_output=True, text=True, check=True).stdout
    key.touch(mode=0o600)
    key.write_text(fixed)
    bearer = apple.token(key, os.environ["ASC_KEY_ID"].strip(), os.environ["ASC_ISSUER_ID"].strip())


def get(path, **query):
    url = f"https://api.appstoreconnect.apple.com/v1/{path}?{urllib.parse.urlencode(query)}"
    request = urllib.request.Request(url, headers={"Authorization": f"Bearer {bearer}"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            return json.load(response)["data"]
    except urllib.error.HTTPError as error:
        print(f"{path.split('/')[-1]}: Apple answered HTTP {error.code}")
        return []


app = get("apps", **{"filter[bundleId]": os.environ["BUNDLE_ID"]})[0]["id"]
groups = get("betaGroups", **{"filter[app]": app, "limit": 20})
for number, group in enumerate(groups, 1):
    info = group["attributes"]
    people = get(f"betaGroups/{group['id']}/betaTesters", limit=50)
    builds = {item["id"]: item["attributes"]["version"] for item in get(f"betaGroups/{group['id']}/builds", limit=50)}
    print(f"group {number}: internal={info.get('isInternalGroup')} all_builds={info.get('hasAccessToAllBuilds')} "
          f"testers={len(people)} states={sorted({str(p['attributes'].get('state')) for p in people})} "
          f"builds={sorted(builds.values(), key=lambda v: [int(x) for x in v.split('.')])}")
if not groups:
    print("no testing groups")
for build in get("builds", **{"filter[app]": app, "sort": "-uploadedDate", "limit": 8}):
    info = build["attributes"]
    detail = get(f"builds/{build['id']}/buildBetaDetail") or {"attributes": {}}
    beta = detail["attributes"]
    direct = len(get(f"builds/{build['id']}/individualTesters", limit=50))
    print(f"build {info['version']}: uploaded={info['uploadedDate']} processing={info['processingState']} "
          f"expired={info['expired']} encryption={info.get('usesNonExemptEncryption')} "
          f"internal={beta.get('internalBuildState')} external={beta.get('externalBuildState')} direct_testers={direct}")
