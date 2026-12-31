#!/usr/bin/env python3
"""Print the ASC_KEY_P8 environment variable as a well-formed private key file.

Pasting on a phone can drop line breaks, turn the dashes into long dashes, or
lose the BEGIN and END lines. None of that changes the key itself.
"""
import base64
import binascii
import os
import re

BEGIN, END = "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----"
P256_KEY = bytes.fromhex("06072a8648ce3d0201" "06082a8648ce3d030107")


def normalize(text):
    text = text.replace("\\n", "\n").replace("\\r", "")
    body = re.sub(r"(BEGIN|END)\s*(EC\s*)?PRIVATE\s*KEY", "", text, flags=re.IGNORECASE)
    # Base64 has none of these characters, so removing them cannot alter a key.
    body = re.sub(r"[\s\-\u00a0\u00ad\u200b-\u200f\u2010-\u2015\u2212\ufeff\"'\u2018-\u201d]", "", body)
    if not body:
        raise ValueError("it has no key text")
    try:
        der = base64.b64decode(body, validate=True)
    except (binascii.Error, ValueError):
        raise ValueError("it has missing or extra characters") from None
    if der[:1] != b"\x30" or P256_KEY not in der:
        raise ValueError("it is not an App Store Connect private key")
    size = der[1] + 2 if der[1] < 128 else int.from_bytes(der[2:2 + (der[1] & 127)], "big") + 2 + (der[1] & 127)
    if size != len(der):
        raise ValueError("part of the key is missing")
    return "\n".join([BEGIN, *(body[i:i + 64] for i in range(0, len(body), 64)), END])


if __name__ == "__main__":
    try:
        print(normalize(os.environ.get("ASC_KEY_P8", "")))
    except ValueError as error:
        raise SystemExit(f"::error::ASC_KEY_P8 can't be used: {error}. "
                         "Copy all the text in the .p8 file and save the secret again.") from None
