#!/usr/bin/env python3
"""Keep generated Xcode identities in sync with the held Swift constants."""
from pathlib import Path
import re
root = Path(__file__).resolve().parent.parent
values = dict(re.findall(r'static let (\w+) = "([^"]+)"', (root / 'Shared/ProductIdentity.swift').read_text()))
keys = dict(zip(['Operator', 'OperatorKeyboard', 'OperatorRecording', 'KeyboardHarness', 'HarnessUITests', 'DeviceUITests'],
                ['appBundleID', 'keyboardBundleID', 'recordingBundleID', 'harnessBundleID', 'harnessTestsBundleID', 'deviceTestsBundleID']))
project = root / 'project.yml'
text = project.read_text()
for target, key in keys.items():
    pattern = rf'(  {target}:\n.*?PRODUCT_BUNDLE_IDENTIFIER: )[^\n]+'
    text = re.sub(pattern, lambda m: m[1] + values[key], text, count=1, flags=re.S)
text = re.sub(r'(CFBundleURLName: )[^\n]+', lambda m: m[1] + values['appBundleID'], text)
text = re.sub(r'(com.apple.security.application-groups: )\[[^\]]+\]', lambda m: m[1] + '[' + values['appGroup'] + ']', text)
project.write_text(text)
