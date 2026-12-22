#!/usr/bin/env python3
"""Generate Xcode's bundle ID from the native compatibility constant."""
import re
from pathlib import Path
root = Path(__file__).resolve().parent.parent
source = (root / "app/Core/Sources/OperatorCore/ProductIdentity.swift").read_text()
value = re.search(r'public static let bundleID = "([^"]+)"', source)[1]
project = root / "app/project.yml"
project.write_text(re.sub(r'(PRODUCT_BUNDLE_IDENTIFIER: )[^ #\n]+', lambda match: match[1] + value, project.read_text()))

# The legacy helper build reads the same CDN identity from this generated text file.
model_url = re.search(r'public static let modelBaseURL = "([^"]+)"', source)[1]
(root / "src-tauri/model-base-url.txt").write_text(model_url + "\n")
