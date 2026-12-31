#!/usr/bin/env python3
"""Give the app and both extensions the same new build number."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
PLISTS = ("Config/Info.plist", "Config/Activity.plist", "Templates/EmbeddedTunnel/Info.plist")
KEY = re.compile(r"(<key>CFBundleVersion</key><string>)[^<]*(</string>)")

number = sys.argv[1]
if not re.fullmatch(r"\d+(\.\d+){0,2}", number):
    raise SystemExit("Build number must be one to three whole numbers separated by dots.")
for name in PLISTS:
    path = ROOT / name
    text, count = KEY.subn(rf"\g<1>{number}\g<2>", path.read_text())
    if count != 1:
        raise SystemExit(f"Expected one CFBundleVersion in {name}, found {count}.")
    path.write_text(text)
