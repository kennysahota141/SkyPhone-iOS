#!/usr/bin/env python3
"""Confirm that Apple accepts the App Store Connect key and that the app exists."""
import base64
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request


def encode(data):
    return base64.urlsafe_b64encode(data).rstrip(b"=")


def raw_signature(der):
    """Convert an ASN.1 ECDSA signature to the 64 bytes used in a token."""
    assert der[0] == 0x30 and der[2] == 0x02
    r_end = 4 + der[3]
    assert der[r_end] == 0x02
    r, s = der[4:r_end], der[r_end + 2:r_end + 2 + der[r_end + 1]]
    return b"".join(int.from_bytes(part, "big").to_bytes(32, "big") for part in (r, s))


def token(key_file, key_id, issuer):
    now = int(time.time())
    parts = ({"alg": "ES256", "kid": key_id, "typ": "JWT"},
             {"iss": issuer, "iat": now, "exp": now + 300, "aud": "appstoreconnect-v1"})
    message = b".".join(encode(json.dumps(part).encode()) for part in parts)
    der = subprocess.run(["openssl", "dgst", "-sha256", "-sign", key_file], input=message,
                         check=True, capture_output=True).stdout
    return (message + b"." + encode(raw_signature(der))).decode()


def main():
    bundle = os.environ["BUNDLE_ID"]
    script = Path(__file__).with_name("normalize-p8.py")
    with tempfile.TemporaryDirectory() as folder:
        key_file = Path(folder) / "key.p8"
        result = subprocess.run([sys.executable, script], capture_output=True, text=True)
        if result.returncode:
            raise SystemExit(result.stderr.strip())
        key_file.touch(mode=0o600)
        key_file.write_text(result.stdout)
        bearer = token(key_file, os.environ["ASC_KEY_ID"].strip(), os.environ["ASC_ISSUER_ID"].strip())
    query = urllib.parse.urlencode({"filter[bundleId]": bundle, "fields[apps]": "bundleId"})
    request = urllib.request.Request(f"https://api.appstoreconnect.apple.com/v1/apps?{query}",
                                     headers={"Authorization": f"Bearer {bearer}"})
    try:
        with urllib.request.urlopen(request, timeout=30) as response:
            apps = json.load(response)["data"]
    except urllib.error.HTTPError as error:
        if error.code == 401:
            raise SystemExit("::error::Apple refused the key. ASC_KEY_P8 must be the file for the key named in "
                             "ASC_KEY_ID, and ASC_ISSUER_ID must match.") from None
        raise SystemExit(f"::error::Apple answered with HTTP {error.code}. Check for unsigned agreements in "
                         "App Store Connect.") from None
    if not any(app["attributes"]["bundleId"] == bundle for app in apps):
        raise SystemExit(f"::error::No app with bundle ID {bundle} in App Store Connect.")
    print("Apple accepted the key and the app exists.")


if __name__ == "__main__":
    main()
