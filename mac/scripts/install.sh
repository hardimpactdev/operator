#!/usr/bin/env bash
# Installs a signed native Operator, built and tested in the macOS development VM
# (scripts/vm-build.sh), at ~/Applications/Operator.app, and starts it.
# Run it only on the Mac named by OPERATOR_INSTALL_HOST (its LocalHostName). It never builds.
#
#   scripts/install.sh [--force] [<Operator.app | Operator-<commit>.zip>]
#   scripts/install.sh --restore <backup .zip>
#
# Without a path it takes the newest Operator-*.zip in the build VM's shared folder on this Mac,
# set by OPERATOR_VM_SHARE.
#
# 1. Checks the new app: codesign --verify --deep --strict, scripts/check-native-bundle.sh (Developer
#    ID, hardened runtime, entitlements, layout), and the designated requirement must equal the
#    installed app's, or macOS would drop Operator's permissions. --restore skips the bundle check, so
#    a backup of an older (Tauri) Operator can go back; the signature and requirement checks stay.
# 2. Never quits a dictating Operator: GET /status must say idle or ready. When the Local API does not
#    answer, it stops; --force quits it anyway (only when you know Operator is not dictating).
# 3. Quits the running Operator, keeps the old app as ~/Backups/operator/Operator-<version>-<commit>-<time>.zip
#    (backups are kept), installs the new one, registers it with LaunchServices and opens it.
# 4. Waits up to two minutes for the model to load and names any permission still missing.
set -euo pipefail
source "$(dirname "${BASH_SOURCE[0]}")/product-identity.sh"
root=$(cd "$(dirname "$0")/.." && pwd)
usage="usage: install.sh [--force] [<Operator.app | .zip>] | install.sh --restore <backup .zip>"
force=0 restore=0 source=""
while (($#)); do
  case $1 in
    --force) force=1 ;;
    --restore) restore=1 ;;
    -h|--help) sed -n '2,22p' "$0"; exit 0 ;;
    -*) echo "$usage" >&2; exit 2 ;;
    *) [[ -z $source ]] || { echo "$usage" >&2; exit 2; }; source=$1 ;;
  esac
  shift
done
[[ $restore == 0 || -n $source ]] || { echo "$usage" >&2; exit 2; }

bundle=$OPERATOR_BUNDLE_ID
installed=$HOME/Applications/Operator.app
previous=$installed
data="$HOME/Library/Application Support/$OPERATOR_DATA_FOLDER"
backups=$HOME/Backups/operator
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
JQ=/usr/bin/jq; [[ -x $JQ ]] || JQ=jq
step() { printf '\n==> %s\n' "$*"; }
die() { printf '\nFAILED: %s\n' "$*" >&2; exit 1; }

# This script never installs in the development VM or on another Mac.
install_host=${OPERATOR_INSTALL_HOST:-}
[[ -n $install_host && $(/usr/sbin/scutil --get LocalHostName) == "$install_host" ]] || die "run this only on the Mac named by OPERATOR_INSTALL_HOST; test the app in the build VM separately"

if [[ -z $source ]]; then
  share=${OPERATOR_VM_SHARE:-}
  [[ -n $share ]] || die "pass the zip, or set OPERATOR_VM_SHARE to the build VM's shared folder"
  source=$(ls -t "$share"/Operator-*.zip 2>/dev/null | head -1 || true)
  [[ -n $source ]] || die "no Operator-*.zip in $share; build one in the VM with scripts/vm-build.sh"
fi
[[ -e $source ]] || die "no $source"

step "Check $source"
work=$(mktemp -d -t operator-install)
trap 'rm -rf "$work"' EXIT
if [[ -d $source ]]; then
  ditto "$source" "$work/Operator.app"
else
  ditto -x -k "$source" "$work"
  [[ -d $work/Operator.app ]] || die "$source holds no Operator.app"
fi
new=$work/Operator.app
[[ $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$new/Contents/Info.plist" 2>/dev/null) == "$bundle" ]] \
  || die "$source is not Operator ($bundle)"
codesign --verify --deep --strict "$new" || die "the signature of $source does not verify"
if [[ $restore == 0 ]]; then bash "$root/scripts/check-native-bundle.sh" "$new"; fi
requirement() { codesign -d -r- "$1" 2>/dev/null | sed -n 's/^designated => //p'; }
new_requirement=$(requirement "$new")
[[ -n $new_requirement ]] || die "$source has no designated requirement"
if [[ -d $previous ]]; then
  codesign --verify --deep --strict "$previous" || die "the installed app has an invalid signature"
  old_requirement=$(requirement "$previous")
  [[ $new_requirement == "$old_requirement" ]] || die "the designated requirement differs from $previous's, so macOS would drop Operator's permissions:
  new:       $new_requirement
  installed: $old_requirement"
  echo "Designated requirement: the same as $previous's"
else
  echo "No $previous yet: macOS asks for Operator's permissions on first use"
fi
info() { /usr/libexec/PlistBuddy -c "Print :$2" "$1/Contents/Info.plist" 2>/dev/null || echo unknown; }
echo "New: Operator $(info "$new" CFBundleShortVersionString), commit $(info "$new" OperatorCommit), built $(info "$new" OperatorBuildDate)"

# The Local API (control.json: token, and a port other than the default).
operator_status() {
  local token port
  token=$($JQ -r '.token // ""' "$data/control.json" 2>/dev/null || true)
  port=$($JQ -r '.port // empty' "$data/control.json" 2>/dev/null || true)
  curl -s -m 3 ${token:+-H "Authorization: Bearer $token"} "http://127.0.0.1:${port:-12321}/status" || true
}
# Match complete executable paths, including spaces.
running_pids() {
  ps -axo pid=,comm= | awk -v current="$previous/Contents/MacOS/operator" \
    '{pid=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); if ($0 == current) print pid}'
}
running() { [[ -n $(running_pids) ]]; }

if running; then
  step "Quit the running Operator"
  status=$(operator_status)
  if [[ -z $status ]]; then
    [[ $force == 1 ]] || die "Operator's Local API does not answer, so it may be dictating. Turn it on (Settings > Local API), or run again with --force when Operator is idle."
    echo "Local API unreachable; --force: quitting anyway"
  elif ! $JQ -e '(.status == "ready" or .status == "idle") and (.commandActive | not) and (.queued | not)' <<<"$status" >/dev/null; then
    die "Operator is busy ($($JQ -c '{status, commandActive, queued}' <<<"$status")); try again when it is idle"
  fi
  # Capture the exact PIDs before requesting graceful AppKit termination.
  pids=$(running_pids)
  osascript -l JavaScript "$root/scripts/quit-installed-app.js" "$previous/Contents/MacOS/operator" >/dev/null \
    || die "could not request termination of the installed main process"
  for pid in $pids; do
    for _ in $(seq 1 100); do kill -0 "$pid" 2>/dev/null || break; sleep 0.1; done
    kill -0 "$pid" 2>/dev/null && die "Operator PID $pid did not quit; the installed app was kept"
  done
  running && die "Operator restarted during installation; the installed app was kept"
fi

if [[ -d $previous ]]; then
  step "Back up $previous"
  mkdir -p "$backups"
  backup=$backups/Operator-$(info "$previous" CFBundleShortVersionString)-$(info "$previous" OperatorCommit)-$(date +%Y%m%d-%H%M%S).zip
  ditto -c -k --keepParent "$previous" "$backup"
  echo "$backup"
fi

step "Install $installed"
mkdir -p "$HOME/Applications"
staged=$(mktemp -d "$HOME/Applications/.operator-install.XXXXXX")
cleanup() {
  rm -rf "$work"
  if [[ -d $staged/previous.app ]]; then
    echo "Previous app kept at $staged/previous.app" >&2
  else
    rm -rf "$staged"
  fi
}
trap cleanup EXIT
ditto "$new" "$staged/Operator.app"
codesign --verify --deep --strict "$staged/Operator.app" || die "the staged app does not verify"
# Keep a local copy until the verified replacement is in place.
if [[ -d $previous ]]; then
  "$lsregister" -u "$previous" 2>/dev/null || true
  mv "$previous" "$staged/previous.app"
fi
if ! mv "$staged/Operator.app" "$installed"; then
  [[ ! -d $staged/previous.app ]] || mv "$staged/previous.app" "$previous"
  die "could not install the new app; the previous app was kept"
fi
codesign --verify --deep --strict "$installed" || die "the installed app does not verify; previous app kept at $staged/previous.app"
rm -rf "$staged/previous.app" # the zip backup is retained
"$lsregister" -f "$installed"
open -g "$installed"

step "Wait for Operator"
ready=0
for _ in $(seq 1 60); do
  sleep 2
  status=$(operator_status)
  [[ -n $status ]] || continue
  if $JQ -e '.loaded or (.server.state == "ready" and .server.keepLocal == false)' >/dev/null 2>&1 <<<"$status"; then ready=1; break; fi
done
if [[ -z ${status:-} ]]; then
  echo "Started; the Local API is off, so check Operator's window for the model and permissions."
else
  [[ $ready == 1 ]] && echo "Model loaded ($($JQ -r '.loaded // "server"' <<<"$status"))" || echo "The model has not loaded after two minutes: $($JQ -c '{status, loaded}' <<<"$status")"
  missing=$($JQ -r '[
    (if .keyboard.accessibility then empty else "Accessibility" end),
    (if .keyboard.inputMonitoring then empty else "Input Monitoring" end),
    (if .keyboard.hotkey then empty else "keyboard event tap (the shortcut)" end),
    (if .microphone then empty else "Microphone" end),
    (if (.keyboard.shortcutHotkey.error // 0) == 0 then empty else "dictation shortcut (macOS refused its key combination)" end)
  ] | .[]' <<<"$status")
  [[ -z $missing ]] && echo "Permissions: all granted" || printf 'Still missing (System Settings > Privacy & Security):\n%s\n' "$(sed 's/^/  - /' <<<"$missing")"
fi
echo
echo "Installed Operator $(info "$installed" CFBundleShortVersionString) ($(info "$installed" OperatorCommit)) at $installed"
if [[ -n ${backup:-} ]]; then echo "Restore when requested: bash mac/scripts/install.sh --restore '$backup'"; fi
