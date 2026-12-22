#!/usr/bin/env python3
"""Reject unsigned/misidentified simulator apps before launching them."""
import plistlib
import re
import struct
import sys
from pathlib import Path


def entitlements(binary: Path) -> dict:
    data = binary.read_bytes()
    if len(data) < 32 or struct.unpack_from('<I', data)[0] != 0xFEEDFACF:
        raise ValueError('expected a thin 64-bit simulator executable')
    count = struct.unpack_from('<I', data, 16)[0]
    offset = 32
    for _ in range(count):
        command, size = struct.unpack_from('<II', data, offset)
        if command == 0x19:  # LC_SEGMENT_64
            sections = struct.unpack_from('<I', data, offset + 64)[0]
            for index in range(sections):
                section = offset + 72 + index * 80
                if data[section:section + 16].rstrip(b'\0') == b'__entitlements':
                    length, start = struct.unpack_from('<QI', data, section + 40)
                    return plistlib.loads(data[start:start + length])
        offset += size
    raise ValueError('missing simulator entitlements; use ad-hoc signing, not CODE_SIGNING_ALLOWED=NO')


def check(app: Path) -> None:
    identity = (Path(__file__).resolve().parents[1] / 'Shared/ProductIdentity.swift').read_text()
    values = dict(re.findall(r'static let (\w+) = "([^"]+)"', identity))
    for bundle, key in [(app, 'appBundleID'), (app / 'PlugIns/OperatorKeyboard.appex', 'keyboardBundleID')]:
        info = plistlib.loads((bundle / 'Info.plist').read_bytes())
        if info['CFBundleIdentifier'] != values[key] or info['CFBundleDisplayName'] != 'Operator':
            raise ValueError(f'incorrect identity in {bundle.name}')
        claims = entitlements(bundle / info['CFBundleExecutable'])
        if values['appGroup'] not in claims.get('com.apple.security.application-groups', []):
            raise ValueError(f'missing held app-group entitlement in {bundle.name}')
    print('Simulator app and keyboard identities/entitlements passed')


if __name__ == '__main__':
    try:
        check(Path(sys.argv[1]))
    except (ValueError, OSError, KeyError, IndexError, struct.error) as error:
        sys.exit(f'Operator simulator preflight: {error}')
