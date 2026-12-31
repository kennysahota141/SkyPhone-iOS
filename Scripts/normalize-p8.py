#!/usr/bin/env python3
"""Print the ASC_KEY_P8 environment variable as a well-formed private key file."""
import base64
import binascii
import os
import re

BEGIN, END = "-----BEGIN PRIVATE KEY-----", "-----END PRIVATE KEY-----"
match = re.search(f"{BEGIN}(.*?){END}", os.environ.get("ASC_KEY_P8", "").replace("\\n", "\n"), re.DOTALL)
if not match:
    raise SystemExit("::error::ASC_KEY_P8 must be the whole .p8 file, including the BEGIN and END lines.")
body = re.sub(r"\s", "", match[1])
try:
    base64.b64decode(body, validate=True)
except binascii.Error:
    raise SystemExit("::error::ASC_KEY_P8 is incomplete. Copy all the text in the .p8 file again.") from None
print("\n".join([BEGIN, *(body[i:i + 64] for i in range(0, len(body), 64)), END]))
