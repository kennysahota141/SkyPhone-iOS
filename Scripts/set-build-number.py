#!/usr/bin/env python3
"""Give the app and both extensions the same new build number."""
from pathlib import Path
import re
import sys

ROOT = Path(__file__).resolve().parents[1]
PLISTS = ("Config/Info.plist", "Config/Activity.plist", "Templates/EmbeddedTunnel/Info.plist")
KEY = re.compile(r"(<key>CFBundleVersion</key><string>)[^<]*(</string>)")

number = sys.argv[1]
# Same rule as DiagnosticWireContext.isValidBuildNumber in DeviceHubKit. App Store
# Connect also takes dots, but then the app cannot prepare its connection (NET-01).
if not re.fullmatch(r"[0-9]{1,18}", number):
    raise SystemExit("Build number must be one whole number, digits only.")
for name in PLISTS:
    path = ROOT / name
    text, count = KEY.subn(rf"\g<1>{number}\g<2>", path.read_text())
    if count != 1:
        raise SystemExit(f"Expected one CFBundleVersion in {name}, found {count}.")
    path.write_text(text)
