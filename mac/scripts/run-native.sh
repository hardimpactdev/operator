#!/usr/bin/env bash
# Builds the native Operator (mac/app) in Debug and runs it for local UI checks. Never installs, and
# never touches ~/Applications/Operator.app: the build stays in $PWD/build/native-derived.
#
#   scripts/run-native.sh [--pinned] [--no-build] [--launcher] [page]
#   scripts/run-native.sh [--pinned] [--no-build] --snapshots <dir>   every page and state, light and dark
#   scripts/run-native.sh [--pinned] [--no-build] --mockups <dir>     window sizes
#
# page        open the demo on that page (OPERATOR_UI_DEMO=1 OPERATOR_UI_SCREEN=<page>): setup,
#             transcriptions, dictionary, settings. Other OPERATOR_UI_* variables pass through (see
#             App/MacDemo.swift). OPERATOR_NATIVE_DERIVED_DATA sets the derived data (default $PWD/build/native-derived).
# OPERATOR_SNAPSHOT_FILTER=<substring> captures only matching names (for example panel).
# --pinned    build against committed versions of OperatorKit (mac/app/Core) and DesignKit instead of
#             their working trees, when another change there does not build yet. The commits are
#             OPERATOR_CORE_REV and OPERATOR_DESIGNKIT_REV (default HEAD of each repository).
# --launcher  start through scripts/OperatorLauncher.swift (LaunchServices), so macOS credits the app
#             itself for permissions. This registers the Debug bundle with LaunchServices next to
#             the installed Operator, which has the same bundle ID; use it only for permission tests.
#             By default the binary runs directly, in demo mode only for pages.
#
# The debug build has the bundle ID com.nckrtl.operator. Demo mode adds no menu-bar item and reads
# none of Operator's data. Snapshots render offscreen; they need no Screen Recording access and show no windows.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
derived=${OPERATOR_NATIVE_DERIVED_DATA:-$root/build/native-derived}
pinned=0 build=1 launcher=0 mode=run out="" page=""
while (($#)); do
  case $1 in
    --pinned) pinned=1 ;;
    --no-build) build=0 ;;
    --launcher) launcher=1 ;;
    --snapshots) mode=snapshots; out=${2:?--snapshots needs a directory}; shift ;;
    --mockups) mode=mockups; out=${2:?--mockups needs a directory}; shift ;;
    -h|--help) sed -n '2,25p' "$0"; exit 0 ;;
    *) page=$1 ;;
  esac
  shift
done

project=$root/app/Operator.xcodeproj
if [[ $pinned == 1 ]]; then
  # A copy of the project tree whose two local packages are the last committed versions.
  work=$root/build/native-pinned
  rm -rf "$work" && mkdir -p "$work/mac/app" "$work/core" "$work/dk"
  git -C "$root/.." archive "${OPERATOR_CORE_REV:-HEAD}" mac/app/Core | tar -x -C "$work/core"
  git -C "${OPERATOR_DESIGNKIT_PATH:-$HOME/apps/design-kit}" archive "${OPERATOR_DESIGNKIT_REV:-HEAD}" DesignKit | tar -x -C "$work/dk"
  for link in app/App app/Resources scripts src-tauri whisper; do ln -s "$root/$link" "$work/mac/$link"; done
  ln -s "$root/../ios" "$work/ios"
  sed -e "s#path: DesignKit#path: $work/dk/DesignKit#" \
      -e "s#path: Core\$#path: $work/core/mac/app/Core#" "$root/app/project.yml" > "$work/mac/app/project.yml"
  # xcodegen writes the Info.plist it generates through the Resources link; it is the same file.
  (cd "$work/mac/app" && xcodegen generate --quiet)
  project=$work/mac/app/Operator.xcodeproj
fi

if [[ $build == 1 ]]; then
  [[ $pinned == 1 ]] || bash "$root/scripts/generate-native-project.sh"
  xcodebuild -project "$project" -scheme Operator -configuration Debug -derivedDataPath "$derived" -destination 'platform=macOS,arch=arm64' -quiet build
fi
app=$derived/Build/Products/Debug/Operator.app
[[ -x $app/Contents/MacOS/operator ]] || { echo "No Debug build at $app" >&2; exit 1; }
lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
# Xcode registers each built app with LaunchServices. This build has the installed Operator's bundle
# ID, so take it out again: `open -b com.nckrtl.operator` and the login item must keep finding
# ~/Applications/Operator.app.
"$lsregister" -u "$app" 2>/dev/null || true

if [[ $mode == run ]]; then
  if [[ $launcher == 1 ]]; then
    launcher_bin=$derived/operator-launcher
    if [[ ! -x $launcher_bin || $root/scripts/OperatorLauncher.swift -nt $launcher_bin ]]; then
      swiftc "$root/scripts/OperatorLauncher.swift" -o "$launcher_bin"
    fi
    # LaunchServices registers the bundle again; take it out when the app quits.
    "$launcher_bin" "$app" || true
    "$lsregister" -u "$app" 2>/dev/null || true
    exit 0
  fi
  if [[ -n $page ]]; then export OPERATOR_UI_DEMO=1 OPERATOR_UI_SCREEN=$page; fi
  # Running the bundle registers it with LaunchServices too; take it out when the app quits.
  "$app/Contents/MacOS/operator" -ApplePersistenceIgnoreState YES || true
  "$lsregister" -u "$app" 2>/dev/null || true
  exit 0
fi

# Snapshots render the demo's own views offscreen. Never activate or capture the desktop.
mkdir -p "$out"
snapshot_pid=""
cleanup_snapshot() {
  if [[ -n $snapshot_pid ]]; then kill "$snapshot_pid" 2>/dev/null || true; wait "$snapshot_pid" 2>/dev/null || true; fi
  "$lsregister" -u "$app" 2>/dev/null || true
}
trap cleanup_snapshot EXIT
trap 'exit 130' INT TERM
capture() {
  local name=$1; shift
  if [[ -n ${OPERATOR_SNAPSHOT_FILTER:-} && $name != *"$OPERATOR_SNAPSHOT_FILTER"* ]]; then return 0; fi
  if [[ ${1:-} == POPOVER=1 || ${1:-} == POPUP=1 ]]; then shift; fi
  rm -f "$out/$name.png"
  env OPERATOR_UI_DEMO=1 OPERATOR_UI_SNAPSHOT="$out/$name.png" "$@" "$app/Contents/MacOS/operator" -ApplePersistenceIgnoreState YES >"$out/$name.log" 2>&1 &
  snapshot_pid=$!
  local done=0
  for _ in $(seq 100); do
    if ! kill -0 "$snapshot_pid" 2>/dev/null; then done=1; break; fi
    sleep 0.1
  done
  if [[ $done != 1 ]]; then echo "Snapshot timed out: $name" >&2; return 1; fi
  wait "$snapshot_pid" || { echo "Snapshot failed: $name" >&2; return 1; }
  snapshot_pid=""
  [[ -s $out/$name.png ]] || { echo "No snapshot for $name" >&2; return 1; }
  grep -q 'snapshot: offscreen, no services, no visible windows' "$out/$name.log" || { echo "Snapshot isolation was not verified: $name" >&2; return 1; }
  echo "$out/$name.png"
}

if [[ $mode == snapshots ]]; then
  for appearance in light dark; do
    a=OPERATOR_UI_APPEARANCE=$appearance
    for scene in overlay-recording overlay-processing overlay-caption; do
      capture "$appearance-26-$scene" $a OPERATOR_UI_PANELS=$scene OPERATOR_UI_BACKDROP=1
    done
    capture "$appearance-01-setup" $a OPERATOR_UI_SCREEN=setup OPERATOR_UI_SETUP=1 OPERATOR_UI_EMPTY=1 OPERATOR_UI_STATUS=downloading
    capture "$appearance-02-transcriptions" $a OPERATOR_UI_SCREEN=transcriptions
    capture "$appearance-03-transcriptions-search" $a OPERATOR_UI_SCREEN=transcriptions OPERATOR_UI_SEARCH=the
    capture "$appearance-04-transcriptions-empty" $a OPERATOR_UI_SCREEN=transcriptions OPERATOR_UI_EMPTY=1
    capture "$appearance-05-dictionary" $a OPERATOR_UI_SCREEN=dictionary
    capture "$appearance-05a-dictionary-app-filter" $a OPERATOR_UI_SCREEN=dictionary OPERATOR_UI_DICT_FILTER=com.apple.mail
    capture "$appearance-05b-dictionary-learn" $a OPERATOR_UI_SCREEN=dictionary OPERATOR_UI_LEARN_CORRECTIONS=on
    capture "$appearance-05c-dictionary-import" $a OPERATOR_UI_SCREEN=dictionary OPERATOR_UI_DICT_NOTE=import
    capture "$appearance-05d-dictionary-word" $a OPERATOR_UI_SCREEN=dictionary OPERATOR_UI_DICT_WORD=Orbit
    capture "$appearance-21-commands" $a OPERATOR_UI_SCREEN=commands OPERATOR_UI_EXPAND=steps
    capture "$appearance-21a-commands-diagnostics" $a OPERATOR_UI_SCREEN=commands OPERATOR_UI_EXPAND=diagnostics
    capture "$appearance-21b-commands-empty" $a OPERATOR_UI_SCREEN=commands OPERATOR_UI_EMPTY=1
    capture "$appearance-22-saved" $a OPERATOR_UI_SCREEN=saved
    capture "$appearance-22a-saved-empty" $a OPERATOR_UI_SCREEN=saved OPERATOR_UI_EMPTY=1
    capture "$appearance-23-triggers" $a OPERATOR_UI_SCREEN=triggers
    capture "$appearance-23a-trigger-editor" $a OPERATOR_UI_SCREEN=triggers OPERATOR_UI_EXPAND=trigger-editor
    capture "$appearance-23b-calibration" $a OPERATOR_UI_SCREEN=triggers OPERATOR_UI_EXPAND=calibration
    capture "$appearance-25-panel-commands" $a OPERATOR_UI_PANELS=panel-commands OPERATOR_UI_BACKDROP=0
    capture "$appearance-25a-panel-transcriptions" $a OPERATOR_UI_PANELS=panel OPERATOR_UI_BACKDROP=0
    capture "$appearance-25b-panel-commands-scrolled" $a OPERATOR_UI_PANELS=panel-commands OPERATOR_UI_BACKDROP=0 OPERATOR_UI_PANEL_SCROLL=140 OPERATOR_UI_EXPAND=steps
    capture "$appearance-25c-panel-transcriptions-scrolled" $a OPERATOR_UI_PANELS=panel OPERATOR_UI_BACKDROP=0 OPERATOR_UI_PANEL_SCROLL=140
    capture "$appearance-24-settings-commands" $a OPERATOR_UI_SCREEN=settings OPERATOR_UI_SCROLL=commands
    capture "$appearance-06-settings" $a OPERATOR_UI_SCREEN=settings
    capture "$appearance-07-settings-server" $a OPERATOR_UI_SCREEN=settings OPERATOR_UI_SERVER=1 OPERATOR_UI_SCROLL=server
    capture "$appearance-08-card-loading" $a OPERATOR_UI_SCREEN=transcriptions OPERATOR_UI_STATUS=loading
    capture "$appearance-09-card-downloading" $a OPERATOR_UI_SCREEN=transcriptions OPERATOR_UI_STATUS=downloading
    capture "$appearance-10-card-cleanup" $a OPERATOR_UI_SCREEN=transcriptions OPERATOR_UI_STATUS=cleanup
    capture "$appearance-11-notice-microphone" $a OPERATOR_UI_SCREEN=transcriptions OPERATOR_UI_NOTICE=microphone
    capture "$appearance-12-notice-keyboard" $a OPERATOR_UI_SCREEN=settings OPERATOR_UI_NOTICE=keyboard
    capture "$appearance-13-notice-worker" $a OPERATOR_UI_SCREEN=transcriptions OPERATOR_UI_NOTICE=worker
    capture "$appearance-14-notice-model" $a OPERATOR_UI_SCREEN=dictionary OPERATOR_UI_NOTICE=model OPERATOR_UI_STATUS=loading
    # Set up downloading is 01.
    setup="OPERATOR_UI_SCREEN=setup OPERATOR_UI_SETUP=1 OPERATOR_UI_EMPTY=1"
    capture "$appearance-19-setup-fresh" $a $setup OPERATOR_UI_STATUS=loading OPERATOR_UI_DOWNLOAD=0 OPERATOR_UI_PERMISSIONS=none
    capture "$appearance-19b-setup-ready" $a $setup OPERATOR_UI_PRACTISED=1
    capture "$appearance-19c-setup-8gb" $a $setup OPERATOR_UI_MEMORY=8
    capture "$appearance-19d-setup-error" $a $setup OPERATOR_UI_STATUS=loading OPERATOR_UI_NOTICE=model
    capture "$appearance-19e-setup-cleanup-error" $a $setup OPERATOR_UI_CLEANUP=error
    # Signed out is 07.
    server="OPERATOR_UI_SCREEN=settings OPERATOR_UI_SERVER=1 OPERATOR_UI_SCROLL=server"
    capture "$appearance-20-server-signed-in" $a $server OPERATOR_UI_ACCOUNT=signed-in
    for state in running passed failed; do
      capture "$appearance-server-test-$state" $a $server OPERATOR_UI_ACCOUNT=signed-in OPERATOR_UI_SERVER_TEST=$state
    done
    for state in synced error; do
      capture "$appearance-server-dictionary-$state" $a OPERATOR_UI_SCREEN=dictionary OPERATOR_UI_SERVER=1 OPERATOR_UI_ACCOUNT=signed-in OPERATOR_UI_DICTIONARY_SYNC=$state
    done
    capture "$appearance-20a-server-signin" POPUP=1 $a $server OPERATOR_UI_ACCOUNT=signing-in
    capture "$appearance-20b-server-signin-error" POPUP=1 $a $server OPERATOR_UI_ACCOUNT=signing-in-error
    capture "$appearance-15-settings-api" $a OPERATOR_UI_SCREEN=settings OPERATOR_UI_SCROLL=api
    capture "$appearance-15a-settings-api-recent" $a OPERATOR_UI_SCREEN=settings OPERATOR_UI_SCROLL=recent
    for variant in default long local; do
      capture "$appearance-15b-website-prompt-$variant" POPUP=1 $a OPERATOR_UI_WEBSITE_PROMPT=$variant
    done
    capture "$appearance-16-settings-screen-off" $a OPERATOR_UI_SCREEN=settings OPERATOR_UI_SCROLL=screen
    capture "$appearance-17-settings-screen-on" $a OPERATOR_UI_SCREEN=settings OPERATOR_UI_SCROLL=screen OPERATOR_UI_SCREEN_CONTEXT=1 OPERATOR_UI_EXPAND=context
    capture "$appearance-18-settings-about" $a OPERATOR_UI_SCREEN=settings OPERATOR_UI_SCROLL=about OPERATOR_UI_EXPAND=privacy
    capture "$appearance-18a-settings-notices" $a OPERATOR_UI_SCREEN=settings OPERATOR_UI_SCROLL=about OPERATOR_UI_EXPAND=notices
  done
else
  for appearance in light dark; do
    capture "$appearance-size-min" OPERATOR_UI_APPEARANCE=$appearance OPERATOR_UI_SIZE=900x560 OPERATOR_UI_SCREEN=transcriptions
    capture "$appearance-size-default" OPERATOR_UI_APPEARANCE=$appearance OPERATOR_UI_SCREEN=settings
  done
fi
"$lsregister" -u "$app" 2>/dev/null || true
