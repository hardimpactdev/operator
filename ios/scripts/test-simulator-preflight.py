"""An unsigned app must be rejected before any simulator process is launched."""
import plistlib
import re
import struct
import subprocess
import sys
import tempfile
from pathlib import Path

root = Path(__file__).resolve().parents[1]
identity = (root / 'Shared/ProductIdentity.swift').read_text()
app_id = re.search(r'static let appBundleID = "([^"]+)"', identity)[1]
with tempfile.TemporaryDirectory() as directory:
    app = Path(directory) / 'Operator.app'
    app.mkdir()
    (app / 'Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': app_id, 'CFBundleDisplayName': 'Operator', 'CFBundleExecutable': 'Operator'}))
    # Valid Mach-O header, zero load commands: what a build without entitlements omits.
    (app / 'Operator').write_bytes(struct.pack('<8I', 0xFEEDFACF, 0, 0, 0, 0, 0, 0, 0))
    result = subprocess.run([sys.executable, str(root / 'scripts/check-simulator-app.py'), str(app)], capture_output=True, text=True)
    if result.returncode != 1 or 'missing simulator entitlements' not in result.stderr:
        sys.exit('Unsigned simulator preflight did not fail cleanly')
print('Unsigned simulator app rejected with exit 1 before launch')
