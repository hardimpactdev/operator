#!/usr/bin/env bash
# Prepares a Mac runner for a suite in .github/workflows/ci.yml.
#
#   scripts/ci/prepare-runner.sh <developer folder of the wanted Xcode>
#
# Selects Xcode. A self-hosted runner without that copy uses the Xcode it has selected.
# A self-hosted runner also keeps build output and temporary files in $RUNNER_TEMP/operator-ci,
# which the job's last step deletes. TMPDIR covers Python, Rust, Bun and the Swift checks;
# OPERATOR_SCRATCH is for shell scripts, whose scratch files are otherwise in the build folder.
set -euo pipefail
developer=$1
self_hosted=
[[ $RUNNER_ENVIRONMENT != self-hosted ]] || self_hosted=1

if [[ ! -d $developer ]]; then
  [[ -n $self_hosted ]] || { echo "::error::No Xcode at $developer"; exit 1; }
  echo "No Xcode at $developer; using the selected one."
  developer=$(xcode-select -p)
fi
# Fails for the Command Line Tools: the suites need a full Xcode.
DEVELOPER_DIR=$developer xcodebuild -version
echo "DEVELOPER_DIR=$developer" >> "$GITHUB_ENV"

[[ -n $self_hosted ]] || exit 0
# A runner started by launchd does not have the login shell's PATH.
command -v brew >/dev/null || echo /opt/homebrew/bin >> "$GITHUB_PATH"
command -v cargo >/dev/null || echo "$HOME/.cargo/bin" >> "$GITHUB_PATH"

work=$RUNNER_TEMP/operator-ci
rm -rf "$work"
mkdir -p "$work/tmp"
cat >> "$GITHUB_ENV" <<END
TMPDIR=$work/tmp
OPERATOR_SCRATCH=$work/tmp
OPERATOR_TAURI_TARGET=$work/tauri-target
OPERATOR_NATIVE_SPM=$work/native-spm
OPERATOR_NATIVE_DERIVED_DATA=$work/native-derived
OPERATOR_IOS_DERIVED_DATA=$work/ios-derived
OPERATOR_CI_SIMULATOR=$work/simulator
END
