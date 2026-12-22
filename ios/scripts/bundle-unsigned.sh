#!/usr/bin/env bash
# Builds and assembles a clean, unsigned release iOS `Operator.app` (iphoneos arm64) bundle
# including its embedded `.appex` extensions (`OperatorKeyboard.appex`, `OperatorRecording.appex`)
# for secretless CI (`apple-signing-inputs.yml`) and Orbit's iOS signer.
#
#   Operator.app/
#   ├── Info.plist                                  com.nckrtl.operator.ios, DTPlatformName=iphoneos, OperatorCommit
#   ├── Operator                                    thin arm64 iOS Mach-O executable (0755)
#   └── PlugIns/
#       ├── OperatorKeyboard.appex/
#       │   ├── Info.plist                          com.nckrtl.operator.ios.keyboard, XPC!, com.apple.keyboard-service
#       │   └── OperatorKeyboard                    thin arm64 iOS Mach-O executable (0755)
#       └── OperatorRecording.appex/
#           ├── Info.plist                          com.nckrtl.operator.ios.recording, XPC!, com.apple.widgetkit-extension
#           └── OperatorRecording                   thin arm64 iOS Mach-O executable (0755)
#
# Usage:
#   ios/scripts/bundle-unsigned.sh \
#     [--version <semver>] \
#     --commit <40-hex-sha> \
#     [--build <n[.n[.n]]>] \
#     [--out <dir>] \
#     [--zip <archive.zip>]
#
# Never runs `codesign` or `security`, guarantees zero `_CodeSignature` / `embedded.mobileprovision`
# and zero symlinks, normalizes Unix permissions (`0755` dirs + 3 executables, `0644` regular files),
# and packages deterministically with `/usr/bin/ditto -c -k --keepParent --norsrc --noextattr --noacl`
# plus a `<zip>.sha256` sidecar.
set -euo pipefail

CALLER_PWD="$PWD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$IOS_DIR"

source scripts/vm-build-cleanup.sh

BUNDLE_NAME="Operator.app"
BUNDLE_ID="com.nckrtl.operator.ios"
KEYBOARD_EXT_ID="com.nckrtl.operator.ios.keyboard"
RECORDING_EXT_ID="com.nckrtl.operator.ios.recording"

die() {
    echo "bundle-unsigned-ios: $*" >&2
    exit 1
}

usage() {
    cat >&2 <<'USAGE'
usage:
  ios/scripts/bundle-unsigned.sh \
    [--version <semver>] \
    --commit <40-hex-sha> \
    [--build <n[.n[.n]]>] \
    [--out <dir>] \
    [--zip <archive.zip>]
USAGE
}

RELEASE_VERSION=""
RELEASE_COMMIT=""
RELEASE_BUILD=""
OUT_DIR=""
ZIP_OUT=""

while (($#)); do
    case "$1" in
        --version)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "--version requires a semantic version"
            RELEASE_VERSION="$2"
            shift 2
            ;;
        --commit)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "--commit requires a 40-character lowercase hex commit SHA"
            RELEASE_COMMIT="$2"
            shift 2
            ;;
        --build)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "--build requires a numeric CFBundleVersion"
            RELEASE_BUILD="$2"
            shift 2
            ;;
        --out)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "--out requires a directory path"
            OUT_DIR="$2"
            shift 2
            ;;
        --zip)
            [[ $# -ge 2 && -n "${2:-}" ]] || die "--zip requires a .zip file path"
            ZIP_OUT="$2"
            shift 2
            ;;
        -h | --help)
            usage
            exit 0
            ;;
        *)
            usage
            die "unknown argument '$1'"
            ;;
    esac
done

[[ "$(uname -s)" == Darwin ]] || die "builds on macOS only"
command -v xcodegen >/dev/null || die "xcodegen is missing: brew install xcodegen"

if [[ -z "$RELEASE_VERSION" ]]; then
    RELEASE_VERSION="$(sed -n 's/^[[:space:]]*MARKETING_VERSION:[[:space:]]*"\([^"]*\)".*/\1/p' "$IOS_DIR/project.yml" | head -n 1)"
fi
if [[ -z "$RELEASE_BUILD" ]]; then
    RELEASE_BUILD="$(sed -n 's/^[[:space:]]*CURRENT_PROJECT_VERSION:[[:space:]]*"\([^"]*\)".*/\1/p' "$IOS_DIR/project.yml" | head -n 1)"
fi

SEMVER_PATTERN='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'
COMMIT_PATTERN='^[0-9a-f]{40}$'
BUILD_PATTERN='^[0-9]+(\.[0-9]+){0,2}$'

(( ${#RELEASE_VERSION} <= 64 )) && [[ "$RELEASE_VERSION" =~ $SEMVER_PATTERN ]] \
    || die "--version '$RELEASE_VERSION' must be a valid semantic version (1..64 chars, no +build metadata)"

[[ -n "$RELEASE_COMMIT" ]] || die "--commit <40-hex-sha> is required"
[[ "$RELEASE_COMMIT" =~ $COMMIT_PATTERN ]] \
    || die "--commit '$RELEASE_COMMIT' must be a full 40-character lowercase hexadecimal Git SHA"

[[ "$RELEASE_BUILD" =~ $BUILD_PATTERN ]] \
    || die "--build '$RELEASE_BUILD' must be one to three dot-separated integers"

if [[ -n "$OUT_DIR" ]]; then
    if [[ "$OUT_DIR" != /* ]]; then
        OUT_DIR="$CALLER_PWD/$OUT_DIR"
    fi
    OUT_DIR="${OUT_DIR%/}"
    [[ -n "$OUT_DIR" ]] || die "--out cannot be '/'"
    [[ ! -f "$OUT_DIR" && ! -L "$OUT_DIR" ]] || die "--out '$OUT_DIR' must be a directory path"
fi
if [[ -n "$ZIP_OUT" ]]; then
    if [[ "$ZIP_OUT" != /* ]]; then
        ZIP_OUT="$CALLER_PWD/$ZIP_OUT"
    fi
    [[ "$ZIP_OUT" == *.zip ]] || die "--zip '$ZIP_OUT' must end with .zip"
    [[ ! -d "$ZIP_OUT" && ! -L "$ZIP_OUT" ]] || die "--zip '$ZIP_OUT' must be a regular file path"
fi
if [[ -z "$OUT_DIR" && -z "$ZIP_OUT" ]]; then
    OUT_DIR="$IOS_DIR/dist/unsigned"
fi

# Resolve DesignKit: prefer sibling ../../design-kit, else OPERATOR_DESIGNKIT_PATH, else $HOME/apps/design-kit.
DESIGNKIT_ROOT=""
if [[ -n "${OPERATOR_DESIGNKIT_PATH:-}" && -d "${OPERATOR_DESIGNKIT_PATH}/DesignKit" ]]; then
    DESIGNKIT_ROOT="$(cd "$OPERATOR_DESIGNKIT_PATH" && pwd)"
elif [[ -d "$IOS_DIR/../../design-kit/DesignKit" ]]; then
    DESIGNKIT_ROOT="$(cd "$IOS_DIR/../../design-kit" && pwd)"
elif [[ -d "$HOME/apps/design-kit/DesignKit" ]]; then
    DESIGNKIT_ROOT="$(cd "$HOME/apps/design-kit" && pwd)"
else
    die "could not locate DesignKit (set OPERATOR_DESIGNKIT_PATH or check out design-kit alongside operator)"
fi

umask 022

DERIVED_DIR="${OPERATOR_IOS_DERIVED_DATA:-$IOS_DIR/build/ios-unsigned-derived}"
STAGE_WORK="$(mktemp -d "${TMPDIR:-/tmp}/operator-ios-unsigned.XXXXXX")"
TMP_XCODEPROJ="$IOS_DIR/OperatorUnsigned.xcodeproj"
TMP_OUT_APP=""
TMP_ZIP=""
TMP_SHA=""
cleanup() {
    local status=$?
    if [[ -n "$TMP_XCODEPROJ" && -e "$TMP_XCODEPROJ" ]]; then
        rm -rf "$TMP_XCODEPROJ"
    fi
    if [[ -n "$TMP_SHA" && -e "$TMP_SHA" ]]; then
        rm -f "$TMP_SHA"
    fi
    if [[ -n "$TMP_ZIP" && -e "$TMP_ZIP" ]]; then
        rm -f "$TMP_ZIP"
    fi
    if [[ -n "$TMP_OUT_APP" && -e "$TMP_OUT_APP" ]]; then
        chmod -R u+w "$TMP_OUT_APP" 2>/dev/null || true
        rm -rf "$TMP_OUT_APP"
    fi
    if [[ -n "$STAGE_WORK" && -e "$STAGE_WORK" ]]; then
        chmod -R u+w "$STAGE_WORK" 2>/dev/null || true
        rm -rf "$STAGE_WORK"
    fi
    vm_build_cleanup "$status" "$DERIVED_DIR"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

# 1. Sync product identity and generate temporary Xcode project in IOS_DIR (keeping SRCROOT=$IOS_DIR
#    without mutating tracked Operator.xcodeproj).
python3 scripts/sync-product-identity.py
rm -rf "$TMP_XCODEPROJ"
SPEC_PATH="$STAGE_WORK/project.yml"
/usr/bin/python3 -I - "$IOS_DIR/project.yml" "$SPEC_PATH" "$DESIGNKIT_ROOT/DesignKit" <<'PY'
import re, sys
src, dst, dk = sys.argv[1:4]
text = open(src, "r", encoding="utf-8").read()
text, n_name = re.subn(r"(?m)^name:\s*Operator\s*$", "name: OperatorUnsigned", text, count=1)
if n_name != 1:
    sys.exit(f"bundle-unsigned-ios: expected top-level 'name: Operator' in {src}")
old = "path: ../../design-kit/DesignKit"
if old not in text:
    sys.exit(f"bundle-unsigned-ios: expected {old!r} in {src}")
open(dst, "w", encoding="utf-8").write(text.replace(old, f"path: {dk}", 1))
PY

xcodegen generate \
    --spec "$SPEC_PATH" \
    --project "$IOS_DIR" \
    --project-root "$IOS_DIR" \
    --quiet >&2

# 2. Build unsigned Release iphoneos (arm64).
xcodebuild \
    -project "$TMP_XCODEPROJ" \
    -scheme Operator \
    -configuration Release \
    -sdk iphoneos \
    -destination 'generic/platform=iOS' \
    -derivedDataPath "$DERIVED_DIR" \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    MARKETING_VERSION="$RELEASE_VERSION" \
    CURRENT_PROJECT_VERSION="$RELEASE_BUILD" \
    -quiet build >&2

BUILT_APP="$DERIVED_DIR/Build/Products/Release-iphoneos/$BUNDLE_NAME"
[[ ! -L "$BUILT_APP" && -d "$BUILT_APP" ]] || die "built iOS app missing at $BUILT_APP"
[[ ! -L "$BUILT_APP/Operator" && -f "$BUILT_APP/Operator" ]] \
    || die "built iOS executable missing at $BUILT_APP/Operator"

# 3. Stage bundle cleanly without resource forks, extended attributes, or ACLs.
STAGE_APP="$STAGE_WORK/$BUNDLE_NAME"
/usr/bin/ditto --norsrc --noextattr --noacl "$BUILT_APP" "$STAGE_APP"

# Strip any signature, provisioning, or Finder metadata if Xcode produced any.
find "$STAGE_APP" \( -name _CodeSignature -o -name embedded.mobileprovision -o -name embedded.provisionprofile -o -name .DS_Store -o -name '._*' \) -exec rm -rf {} +

# 4. Stamp authoritative release version, build, commit SHA, and UTC build date into Operator.app/Info.plist.
BUILD_DATE="$(date -u +%Y-%m-%d)"
APP_PLIST="$STAGE_APP/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "$RELEASE_VERSION" "$APP_PLIST"
/usr/bin/plutil -replace CFBundleVersion -string "$RELEASE_BUILD" "$APP_PLIST"
/usr/bin/plutil -replace OperatorCommit -string "$RELEASE_COMMIT" "$APP_PLIST"
/usr/bin/plutil -replace OperatorBuildDate -string "$BUILD_DATE" "$APP_PLIST"
/usr/bin/plutil -lint "$APP_PLIST" >/dev/null

stage_check_unsigned() {
    /usr/bin/python3 -I - "$1" "$BUNDLE_ID" "$KEYBOARD_EXT_ID" "$RECORDING_EXT_ID" "$RELEASE_VERSION" "$RELEASE_BUILD" "$RELEASE_COMMIT" "$BUILD_DATE" <<'PY'
import os, plistlib, re, stat, struct, sys

app_root = sys.argv[1]
want_bundle_id, want_kb_id, want_rec_id, want_version, want_build, want_commit, want_date = sys.argv[2:9]

KB_APPEX = "PlugIns/OperatorKeyboard.appex"
REC_APPEX = "PlugIns/OperatorRecording.appex"
ALLOWED_APPEX = {KB_APPEX, REC_APPEX}

ALLOWED_EXECUTABLES = {
    "Operator",
    f"{KB_APPEX}/OperatorKeyboard",
    f"{REC_APPEX}/OperatorRecording",
}
REQUIRED_FILES = ALLOWED_EXECUTABLES | {
    "Info.plist",
    f"{KB_APPEX}/Info.plist",
    f"{REC_APPEX}/Info.plist",
}
FORBIDDEN_BUNDLE_SUFFIXES = (
    ".app", ".xpc", ".framework", ".appex", ".plugin", ".kext", ".qlgenerator", ".mdimporter",
)
FORBIDDEN_NATIVE_SUFFIXES = (".dylib", ".so", ".node", ".exe", ".dll")
FORBIDDEN_EXEC_SCRIPT_SUFFIXES = (
    ".sh", ".bash", ".zsh", ".csh", ".ksh", ".command", ".tool", ".py", ".rb", ".pl", ".bat", ".cmd",
)

def fail(msg):
    sys.stderr.write(f"bundle-unsigned-ios: {msg}\n")
    sys.exit(1)

def is_arm64_ios_mh_execute(data):
    if len(data) < 32:
        return False
    magic, cputype, _cpusubtype, filetype, ncmds, sizeofcmds, _flags, _reserved = struct.unpack_from("<IIIIIIII", data, 0)
    if magic != 0xFEEDFACF or cputype != 0x0100000C or filetype != 2:
        return False
    end_cmds = 32 + sizeofcmds
    if ncmds == 0 or sizeofcmds < 8 or len(data) < end_cmds:
        return False
    pos = 32
    found_ios_platform = False
    for _ in range(ncmds):
        if pos + 8 > end_cmds:
            return False
        cmd, cmdsize = struct.unpack_from("<II", data, pos)
        if cmdsize < 8 or (cmdsize % 4) != 0 or pos + cmdsize > end_cmds:
            return False
        if cmd == 0x32:  # LC_BUILD_VERSION
            if cmdsize < 24:
                return False
            platform = struct.unpack_from("<I", data, pos + 8)[0]
            if platform != 2:  # PLATFORM_IOS
                return False
            found_ios_platform = True
        elif cmd == 0x25:  # LC_VERSION_MIN_IPHONEOS
            if cmdsize < 16:
                return False
            found_ios_platform = True
        elif cmd in (0x24, 0x2F, 0x30):  # LC_VERSION_MIN_MACOSX / TVOS / WATCHOS
            return False
        pos += cmdsize
    return pos == end_cmds and found_ios_platform

def is_macho_header(hdr):
    if len(hdr) < 4:
        return False
    magic = struct.unpack_from(">I", hdr, 0)[0]
    if magic in (0xFEEDFACE, 0xCEFAEDFE, 0xFEEDFACF, 0xCFFAEDFE, 0xCAFEBABF, 0xBFBAFECA):
        return True
    if magic == 0xCAFEBABE and len(hdr) >= 8:
        return 1 <= struct.unpack_from(">I", hdr, 4)[0] <= 32
    if magic == 0xBEBAFECA and len(hdr) >= 8:
        return 1 <= struct.unpack_from("<I", hdr, 4)[0] <= 32
    return False

def is_disallowed_nested_bundle(rel):
    if rel in ALLOWED_APPEX:
        return False
    last = rel.rsplit("/", 1)[-1].lower()
    if any(last.endswith(ext) for ext in FORBIDDEN_BUNDLE_SUFFIXES):
        return True
    if last.endswith(".bundle"):
        # Allow top-level SwiftPM resource bundles in Operator.app/*.bundle (e.g. DesignKit_DesignKit.bundle)
        return "/" in rel
    return False

root_st = os.lstat(app_root)
if not stat.S_ISDIR(root_st.st_mode):
    fail("staged iOS bundle root is not a real directory")

seen_lower = set()
dirs = [os.fsencode(app_root)]
exec_files = []
non_exec_files = []
files_seen = set()

def walk(dir_bytes, rel_prefix):
    for name_bytes in sorted(os.listdir(dir_bytes)):
        try:
            name = name_bytes.decode("utf-8", "strict")
        except UnicodeDecodeError:
            fail(f"non-UTF-8 filename in unsigned iOS bundle under {rel_prefix or '.'}")
        if name in ("__MACOSX", ".DS_Store", "embedded.mobileprovision", "embedded.provisionprofile") or name.startswith("._"):
            fail(f"disallowed metadata/provisioning entry in unsigned iOS bundle: {rel_prefix + '/' if rel_prefix else ''}{name}")
        if name == "_CodeSignature":
            fail(f"signature metadata present in unsigned iOS bundle: {rel_prefix + '/' if rel_prefix else ''}{name}")
        if any(ord(ch) <= 0x1F or ord(ch) == 0x7F or ch in ("/", "\\") for ch in name):
            fail(f"unsafe filename in unsigned iOS bundle: {name!r}")
        rel = f"{rel_prefix}/{name}" if rel_prefix else name
        lower = rel.lower()
        if lower in seen_lower:
            fail(f"case-colliding entry in unsigned iOS bundle: {rel}")
        seen_lower.add(lower)
        full_bytes = os.path.join(dir_bytes, name_bytes)
        st = os.lstat(full_bytes)
        mode = stat.S_IMODE(st.st_mode)
        if stat.S_ISLNK(st.st_mode):
            fail(f"symlink not permitted in unsigned iOS bundle: {rel}")
        if stat.S_ISDIR(st.st_mode):
            if is_disallowed_nested_bundle(rel):
                fail(f"disallowed nested bundle in unsigned iOS bundle: {rel}")
            dirs.append(full_bytes)
            walk(full_bytes, rel)
        elif stat.S_ISREG(st.st_mode):
            files_seen.add(rel)
            if rel in ALLOWED_EXECUTABLES:
                with open(full_bytes, "rb") as f:
                    exe_data = f.read()
                if not is_arm64_ios_mh_execute(exe_data):
                    fail(f"{rel} is not a thin arm64 iOS MH_EXECUTE Mach-O binary")
                exec_files.append(full_bytes)
            else:
                with open(full_bytes, "rb") as f:
                    hdr = f.read(4096)
                if is_macho_header(hdr):
                    fail(f"unexpected Mach-O binary outside signing policy: {rel}")
                if hdr[:4] == b"\x7fELF":
                    fail(f"unexpected ELF binary outside signing policy: {rel}")
                if any(lower.endswith(ext) for ext in FORBIDDEN_NATIVE_SUFFIXES):
                    fail(f"unexpected native binary or shared library outside signing policy: {rel}")
                if hdr[:2] == b"#!":
                    fail(f"unexpected executable script (#!) outside signing policy: {rel}")
                if (mode & 0o111) and any(lower.endswith(ext) for ext in FORBIDDEN_EXEC_SCRIPT_SUFFIXES):
                    fail(f"unexpected executable script outside signing policy: {rel}")
                non_exec_files.append(full_bytes)
        else:
            fail(f"unsupported special file in unsigned iOS bundle: {rel}")

walk(os.fsencode(app_root), "")

for required in sorted(REQUIRED_FILES):
    if required not in files_seen:
        fail(f"required file missing from unsigned iOS bundle: {required}")

with open(os.path.join(app_root, "Info.plist"), "rb") as f:
    info = plistlib.loads(f.read())
app_expect = {
    "CFBundleIdentifier": want_bundle_id,
    "CFBundleExecutable": "Operator",
    "CFBundleDisplayName": "Operator",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": want_version,
    "CFBundleVersion": want_build,
    "CFBundleSupportedPlatforms": ["iPhoneOS"],
    "DTPlatformName": "iphoneos",
    "OperatorCommit": want_commit,
    "OperatorBuildDate": want_date,
}
for key, want in app_expect.items():
    if info.get(key) != want:
        fail(f"Info.plist {key} is {info.get(key)!r}, expected {want!r}")
if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(info.get("OperatorBuildDate", ""))):
    fail(f"Info.plist OperatorBuildDate invalid: {info.get('OperatorBuildDate')!r}")

with open(os.path.join(app_root, f"{KB_APPEX}/Info.plist"), "rb") as f:
    kb_info = plistlib.loads(f.read())
if (
    kb_info.get("CFBundleIdentifier") != want_kb_id
    or kb_info.get("CFBundleExecutable") != "OperatorKeyboard"
    or kb_info.get("CFBundlePackageType") != "XPC!"
    or kb_info.get("CFBundleShortVersionString") != want_version
    or kb_info.get("CFBundleVersion") != want_build
    or (kb_info.get("NSExtension") or {}).get("NSExtensionPointIdentifier") != "com.apple.keyboard-service"
):
    fail(f"OperatorKeyboard.appex Info.plist metadata mismatch: {kb_info}")

with open(os.path.join(app_root, f"{REC_APPEX}/Info.plist"), "rb") as f:
    rec_info = plistlib.loads(f.read())
if (
    rec_info.get("CFBundleIdentifier") != want_rec_id
    or rec_info.get("CFBundleExecutable") != "OperatorRecording"
    or rec_info.get("CFBundlePackageType") != "XPC!"
    or rec_info.get("CFBundleShortVersionString") != want_version
    or rec_info.get("CFBundleVersion") != want_build
    or (rec_info.get("NSExtension") or {}).get("NSExtensionPointIdentifier") != "com.apple.widgetkit-extension"
):
    fail(f"OperatorRecording.appex Info.plist metadata mismatch: {rec_info}")

for d in dirs:
    os.chmod(d, 0o755)
for f in exec_files:
    os.chmod(f, 0o755)
for f in non_exec_files:
    os.chmod(f, 0o644)
PY
}

stage_check_unsigned "$STAGE_APP"

if [[ -n "$OUT_DIR" ]]; then
    mkdir -p "$OUT_DIR"
    TMP_OUT_APP="$OUT_DIR/.${BUNDLE_NAME}.tmp.$$"
    rm -rf "$TMP_OUT_APP"
    /usr/bin/ditto --norsrc --noextattr --noacl "$STAGE_APP" "$TMP_OUT_APP"
    stage_check_unsigned "$TMP_OUT_APP"
    OUT_APP="$OUT_DIR/$BUNDLE_NAME"
    rm -rf "$OUT_APP"
    mv "$TMP_OUT_APP" "$OUT_APP"
    TMP_OUT_APP=""
fi

if [[ -n "$ZIP_OUT" ]]; then
    mkdir -p "$(dirname "$ZIP_OUT")"
    TMP_ZIP="$ZIP_OUT.tmp.$$"
    TMP_SHA="$ZIP_OUT.sha256.tmp.$$"
    rm -f "$TMP_ZIP" "$TMP_SHA"
    /usr/bin/ditto -c -k --keepParent --norsrc --noextattr --noacl "$STAGE_APP" "$TMP_ZIP"
    /usr/bin/python3 -I - "$TMP_ZIP" <<'PY'
import stat, sys, zipfile

zip_path = sys.argv[1]
required = {
    "Operator.app/Info.plist",
    "Operator.app/Operator",
    "Operator.app/PlugIns/OperatorKeyboard.appex/Info.plist",
    "Operator.app/PlugIns/OperatorKeyboard.appex/OperatorKeyboard",
    "Operator.app/PlugIns/OperatorRecording.appex/Info.plist",
    "Operator.app/PlugIns/OperatorRecording.appex/OperatorRecording",
}
with zipfile.ZipFile(zip_path, "r") as zf:
    names = set()
    for zi in zf.infolist():
        name = zi.filename
        names.add(name)
        if name.startswith("__MACOSX/") or "/._" in name or name.startswith("._") or name.endswith("/.DS_Store") or name == ".DS_Store":
            sys.exit(f"bundle-unsigned-ios: zip contains AppleDouble/metadata entry: {name}")
        if "_CodeSignature" in name.split("/"):
            sys.exit(f"bundle-unsigned-ios: zip contains signature metadata: {name}")
        if "embedded.mobileprovision" in name.split("/") or "embedded.provisionprofile" in name.split("/"):
            sys.exit(f"bundle-unsigned-ios: zip contains provisioning profile: {name}")
        if not (name == "Operator.app/" or name.startswith("Operator.app/")):
            sys.exit(f"bundle-unsigned-ios: zip contains unexpected root entry: {name}")
        unix_mode = (zi.external_attr >> 16) & 0xFFFF
        if stat.S_ISLNK(unix_mode):
            sys.exit(f"bundle-unsigned-ios: zip contains disallowed symlink: {name}")
    missing = required - names
    if missing:
        sys.exit(f"bundle-unsigned-ios: zip missing required entries: {sorted(missing)}")
PY
    zip_sha="$(/usr/bin/shasum -a 256 "$TMP_ZIP" | awk '{print $1}')"
    printf '%s  %s\n' "$zip_sha" "$(basename "$ZIP_OUT")" > "$TMP_SHA"
    mv -f "$TMP_ZIP" "$ZIP_OUT"
    TMP_ZIP=""
    mv -f "$TMP_SHA" "${ZIP_OUT}.sha256"
    TMP_SHA=""
    echo "$ZIP_OUT"
else
    echo "$OUT_APP"
fi
