The canonical Operator mark is `operator.svg`, supplied by the maintainer.
Do not redraw or change its five symmetric bars.

Run `bash scripts/generate-branding.sh` from the repository root. Requires Python 3,
macOS `sips`, Bun, and the Mac app's installed Tauri CLI.

Generated square sources center the unscaled mark. Mac icons retain the rounded
white tile. iOS app icons use an opaque white canvas, which
iOS masks. In-app and recording marks use transparent template images. Server UI
uses `currentColor`; favicons use black on white for contrast in either theme.
