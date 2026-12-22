#!/usr/bin/env bash
# Builds and assembles a clean, unsigned release `Operator.app` (macOS arm64) bundle for
# secretless CI (`apple-signing-inputs.yml`) and Orbit's `macos.app_sign` signer.
#
#   Operator.app/Contents/
#   ├── Info.plist                                  com.nckrtl.operator, OperatorCommit (40-hex), OperatorBuildDate
#   ├── MacOS/operator                              thin arm64 Swift release executable (0755)
#   ├── Helpers/
#   │   ├── OperatorNative.app/Contents/
#   │   │   ├── Info.plist                          com.nckrtl.operator.native, LSUIElement
#   │   │   ├── MacOS/operator-native               thin arm64 Swift release executable (0755)
#   │   │   ├── MacOS/silero-vad -> ../Resources/silero-vad
#   │   │   └── Resources/
#   │   │       ├── OperatorNative_OperatorNative.bundle/
#   │   │       └── silero-vad/
#   │   └── OperatorSTT.app/Contents/
#   │       ├── Info.plist                          com.nckrtl.operator.whisper, LSBackgroundOnly
#   │       ├── MacOS/operator-stt                  thin arm64 Swift release executable (0755)
#   │       ├── MacOS/silero-vad -> ../Resources/silero-vad
#   │       ├── MacOS/mlx.metallib -> ../Resources/mlx.metallib
#   │       ├── MacOS/cohere-kernels.metallib -> ../Resources/cohere-kernels.metallib
#   │       ├── MacOS/gemma-kernels.metallib -> ../Resources/gemma-kernels.metallib
#   │       └── Resources/
#   │           ├── silero-vad/
#   │           ├── mlx.metallib
#   │           ├── cohere-kernels.metallib
#   │           └── gemma-kernels.metallib
#   └── Resources/
#       ├── icon.icns
#       ├── DesignKit_DesignKit.bundle/
#       └── speech/...
#
# Usage:
#   mac/scripts/bundle-unsigned.sh \
#     [--version <semver>] \
#     --commit <40-hex-sha> \
#     [--build <n[.n[.n]]>] \
#     [--out <dir>] \
#     [--zip <archive.zip>]
#
# Never runs `codesign` or `security`, guarantees zero `_CodeSignature` directories in both
# `Operator.app` and nested helpers, normalizes Unix permissions (`0755` dirs + 3 approved
# executables, `0644` regular non-executable files, preserving the exact 5 helper symlinks),
# and packages deterministically with `/usr/bin/ditto -c -k --keepParent --norsrc --noextattr --noacl`
# plus a `<zip>.sha256` sidecar.
set -euo pipefail

CALLER_PWD="$PWD"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MAC_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$MAC_DIR"

source scripts/vm-build-cleanup.sh
source scripts/product-identity.sh

BUNDLE_NAME="Operator.app"
BUNDLE_ID="$OPERATOR_BUNDLE_ID"
NATIVE_HELPER_ID="${OPERATOR_BUNDLE_ID}.native"
STT_HELPER_ID="${OPERATOR_BUNDLE_ID}.whisper"

die() {
    echo "bundle-unsigned: $*" >&2
    exit 1
}

usage() {
    cat >&2 <<'USAGE'
usage:
  mac/scripts/bundle-unsigned.sh \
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
    RELEASE_VERSION="$(/usr/bin/python3 -I -c 'import json, sys; print(json.load(open(sys.argv[1]))["version"])' "$MAC_DIR/package.json")" \
        || die "could not read version from $MAC_DIR/package.json"
fi

SEMVER_PATTERN='^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'
COMMIT_PATTERN='^[0-9a-f]{40}$'
BUILD_PATTERN='^[0-9]+(\.[0-9]+){0,2}$'

(( ${#RELEASE_VERSION} <= 64 )) && [[ "$RELEASE_VERSION" =~ $SEMVER_PATTERN ]] \
    || die "--version '$RELEASE_VERSION' must be a valid semantic version (1..64 chars, no +build metadata)"

[[ -n "$RELEASE_COMMIT" ]] || die "--commit <40-hex-sha> is required"
[[ "$RELEASE_COMMIT" =~ $COMMIT_PATTERN ]] \
    || die "--commit '$RELEASE_COMMIT' must be a full 40-character lowercase hexadecimal Git SHA"

RELEASE_BUILD="${RELEASE_BUILD:-${RELEASE_VERSION%%[-+]*}}"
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
    OUT_DIR="$MAC_DIR/dist/unsigned"
fi

umask 022

source scripts/designkit-path.sh

DERIVED_DIR="${OPERATOR_NATIVE_DERIVED_DATA:-$MAC_DIR/build/native-unsigned-derived}"
STAGE_WORK="$(mktemp -d "${TMPDIR:-/tmp}/operator-macos-unsigned.XXXXXX")"
TMP_XCODEPROJ="$MAC_DIR/app/OperatorUnsigned.xcodeproj"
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
    vm_build_cleanup "$status" "$DERIVED_DIR" "$MAC_DIR/build/helper-native" "$MAC_DIR/build/helper-whisper"
}
trap cleanup EXIT
trap 'exit 143' TERM
trap 'exit 130' INT
trap 'exit 129' HUP

# 1. Build both release helpers without running codesign.
OPERATOR_SKIP_ADHOC_CODESIGN=1 bash scripts/build-native.sh >&2
OPERATOR_SKIP_ADHOC_CODESIGN=1 bash scripts/build-whisper.sh >&2

for required_kernel in cohere-kernels.metallib gemma-kernels.metallib; do
    [[ -s "$MAC_DIR/src-tauri/binaries/$required_kernel" ]] \
        || die "missing compiled Metal kernel $required_kernel (ensure Metal toolchain is installed)"
done

# 2. Generate a temporary Xcode project in mac/app (keeping SRCROOT=$MAC_DIR/app without mutating
#    tracked Operator.xcodeproj) and build Release arm64 unsigned.
python3 scripts/sync-product-identity.py
link="$MAC_DIR/app/DesignKit"
if [[ -L "$link" && "$(readlink "$link")" != "$OPERATOR_DESIGNKIT_PATH/DesignKit" ]]; then
    rm "$link"
fi
[[ -e "$link" ]] || ln -s "$OPERATOR_DESIGNKIT_PATH/DesignKit" "$link"

rm -rf "$TMP_XCODEPROJ"
SPEC_PATH="$STAGE_WORK/project.yml"
/usr/bin/python3 -I - "$MAC_DIR/app/project.yml" "$SPEC_PATH" <<'PY'
import re, sys
src, dst = sys.argv[1:3]
text = open(src, "r", encoding="utf-8").read()
text, n_name = re.subn(r"(?m)^name:\s*Operator\s*$", "name: OperatorUnsigned", text, count=1)
if n_name != 1:
    sys.exit(f"bundle-unsigned: expected top-level 'name: Operator' in {src}")
open(dst, "w", encoding="utf-8").write(text)
PY

xcodegen generate \
    --spec "$SPEC_PATH" \
    --project "$MAC_DIR/app" \
    --project-root "$MAC_DIR/app" \
    --quiet >&2

xcodebuild \
    -project "$TMP_XCODEPROJ" \
    -scheme Operator \
    -configuration Release \
    -derivedDataPath "$DERIVED_DIR" \
    -destination 'platform=macOS,arch=arm64' \
    CODE_SIGNING_ALLOWED=NO \
    CODE_SIGNING_REQUIRED=NO \
    CODE_SIGN_IDENTITY="" \
    DEVELOPMENT_TEAM="" \
    MARKETING_VERSION="$RELEASE_VERSION" \
    CURRENT_PROJECT_VERSION="$RELEASE_BUILD" \
    -quiet build >&2

BUILT_APP="$DERIVED_DIR/Build/Products/Release/$BUNDLE_NAME"
[[ ! -L "$BUILT_APP" && -d "$BUILT_APP" ]] || die "built app missing at $BUILT_APP"
[[ ! -L "$BUILT_APP/Contents/MacOS/operator" && -f "$BUILT_APP/Contents/MacOS/operator" ]] \
    || die "built app executable missing at $BUILT_APP/Contents/MacOS/operator"

# Unregister derived build from LaunchServices so installed Operator.app remains the sole handler.
"/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister" \
    -u "$BUILT_APP" 2>/dev/null || true

# 3. Stage bundle cleanly without resource forks, extended attributes, or ACLs (preserving symlinks).
STAGE_APP="$STAGE_WORK/$BUNDLE_NAME"
/usr/bin/ditto --norsrc --noextattr --noacl "$BUILT_APP" "$STAGE_APP"

# Remove any stray signature/provisioning/metadata files if Xcode produced them.
find "$STAGE_APP" \( -name _CodeSignature -o -name embedded.provisionprofile -o -name embedded.mobileprovision -o -name .DS_Store -o -name '._*' \) -exec rm -rf {} +

# 4. Stamp authoritative release version, full 40-char commit SHA, and UTC build date.
BUILD_DATE="$(date -u +%Y-%m-%d)"
APP_PLIST="$STAGE_APP/Contents/Info.plist"
/usr/bin/plutil -replace CFBundleShortVersionString -string "$RELEASE_VERSION" "$APP_PLIST"
/usr/bin/plutil -replace CFBundleVersion -string "$RELEASE_BUILD" "$APP_PLIST"
/usr/bin/plutil -replace OperatorCommit -string "$RELEASE_COMMIT" "$APP_PLIST"
/usr/bin/plutil -replace OperatorBuildDate -string "$BUILD_DATE" "$APP_PLIST"
/usr/bin/plutil -convert xml1 "$APP_PLIST"
/usr/bin/plutil -lint "$APP_PLIST" >/dev/null

# Verify Core Foundation can pack CFBundleVersion (CFBundleGetVersionNumber returns 0 on overflow).
packed="$(/usr/bin/python3 -I - "$STAGE_APP" <<'PY'
import ctypes, sys
cf = ctypes.CDLL("/System/Library/Frameworks/CoreFoundation.framework/CoreFoundation")
cf.CFURLCreateFromFileSystemRepresentation.restype = ctypes.c_void_p
cf.CFURLCreateFromFileSystemRepresentation.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_long, ctypes.c_bool]
cf.CFBundleCreate.restype = ctypes.c_void_p
cf.CFBundleCreate.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
cf.CFBundleGetVersionNumber.restype = ctypes.c_uint32
cf.CFBundleGetVersionNumber.argtypes = [ctypes.c_void_p]
path = sys.argv[1].encode()
url = cf.CFURLCreateFromFileSystemRepresentation(None, path, len(path), True)
bundle = cf.CFBundleCreate(None, url) if url else None
if not bundle:
    sys.exit("CFBundleCreate failed")
print(cf.CFBundleGetVersionNumber(bundle))
PY
)" || die "could not read bundle version with Core Foundation"
[[ "$packed" =~ ^[0-9]+$ && "$packed" != 0 ]] \
    || die "Core Foundation cannot parse CFBundleVersion $RELEASE_BUILD (CFBundleGetVersionNumber returned ${packed:-nothing})"

stage_check_unsigned() {
    /usr/bin/python3 -I - "$1" "$BUNDLE_ID" "$NATIVE_HELPER_ID" "$STT_HELPER_ID" "$RELEASE_VERSION" "$RELEASE_BUILD" "$RELEASE_COMMIT" "$BUILD_DATE" <<'PY'
import os, plistlib, re, stat, struct, sys

app_root = sys.argv[1]
want_bundle_id, want_native_id, want_stt_id, want_version, want_build, want_commit, want_date = sys.argv[2:9]

NATIVE_HELPER = "Contents/Helpers/OperatorNative.app"
STT_HELPER = "Contents/Helpers/OperatorSTT.app"
ALLOWED_NESTED_APPS = {NATIVE_HELPER, STT_HELPER}

ALLOWED_EXECUTABLES = {
    "Contents/MacOS/operator",
    f"{NATIVE_HELPER}/Contents/MacOS/operator-native",
    f"{STT_HELPER}/Contents/MacOS/operator-stt",
}
ALLOWED_SYMLINKS = {
    f"{NATIVE_HELPER}/Contents/MacOS/silero-vad": "../Resources/silero-vad",
    f"{STT_HELPER}/Contents/MacOS/silero-vad": "../Resources/silero-vad",
    f"{STT_HELPER}/Contents/MacOS/mlx.metallib": "../Resources/mlx.metallib",
    f"{STT_HELPER}/Contents/MacOS/cohere-kernels.metallib": "../Resources/cohere-kernels.metallib",
    f"{STT_HELPER}/Contents/MacOS/gemma-kernels.metallib": "../Resources/gemma-kernels.metallib",
}
REQUIRED_FILES = ALLOWED_EXECUTABLES | {
    "Contents/Info.plist",
    "Contents/Resources/icon.icns",
    f"{NATIVE_HELPER}/Contents/Info.plist",
    f"{STT_HELPER}/Contents/Info.plist",
    f"{STT_HELPER}/Contents/Resources/mlx.metallib",
    f"{STT_HELPER}/Contents/Resources/cohere-kernels.metallib",
    f"{STT_HELPER}/Contents/Resources/gemma-kernels.metallib",
    "Contents/Resources/speech/models.json",
    "Contents/Resources/speech/cleanup_rules.json",
}
REQUIRED_DIRS = {
    "Contents/Resources/DesignKit_DesignKit.bundle",
    f"{NATIVE_HELPER}/Contents/Resources/OperatorNative_OperatorNative.bundle",
    f"{NATIVE_HELPER}/Contents/Resources/silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc",
    f"{STT_HELPER}/Contents/Resources/silero-vad/silero-vad-unified-256ms-v6.2.1.mlmodelc",
}
FORBIDDEN_BUNDLE_SUFFIXES = (
    ".app", ".xpc", ".framework", ".appex", ".plugin", ".kext", ".qlgenerator", ".mdimporter",
)
FORBIDDEN_NATIVE_SUFFIXES = (".dylib", ".so", ".node", ".exe", ".dll")
FORBIDDEN_EXEC_SCRIPT_SUFFIXES = (
    ".sh", ".bash", ".zsh", ".csh", ".ksh", ".command", ".tool", ".py", ".rb", ".pl", ".bat", ".cmd",
)

def fail(msg):
    sys.stderr.write(f"bundle-unsigned: {msg}\n")
    sys.exit(1)

def is_arm64_mh_execute(hdr):
    if len(hdr) < 16:
        return False
    magic, cputype, _cpusubtype, filetype = struct.unpack_from("<IIII", hdr, 0)
    return magic == 0xFEEDFACF and cputype == 0x0100000C and filetype == 2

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

def is_allowed_bundle_dir(rel):
    parts = rel.split("/")
    if len(parts) == 3 and parts[:2] == ["Contents", "Resources"]:
        return True
    if len(parts) == 6 and "/".join(parts[:3]) in ALLOWED_NESTED_APPS and parts[3:5] == ["Contents", "Resources"]:
        return True
    return False

def is_disallowed_nested_bundle(rel):
    if rel in ALLOWED_NESTED_APPS:
        return False
    last = rel.rsplit("/", 1)[-1].lower()
    if any(last.endswith(ext) for ext in FORBIDDEN_BUNDLE_SUFFIXES):
        return True
    if last.endswith(".bundle"):
        return not is_allowed_bundle_dir(rel)
    return False

root_st = os.lstat(app_root)
if not stat.S_ISDIR(root_st.st_mode):
    fail("staged bundle root is not a real directory")

seen_lower = set()
dirs = [os.fsencode(app_root)]
dirs_seen = set()
exec_files = []
non_exec_files = []
files_seen = set()
symlinks_seen = {}
app_macos_children = []
native_macos_children = []
stt_macos_children = []

def walk(dir_bytes, rel_prefix):
    for name_bytes in sorted(os.listdir(dir_bytes)):
        try:
            name = name_bytes.decode("utf-8", "strict")
        except UnicodeDecodeError:
            fail(f"non-UTF-8 filename in unsigned bundle under {rel_prefix or '.'}")
        if name in ("__MACOSX", ".DS_Store", "embedded.provisionprofile", "embedded.mobileprovision") or name.startswith("._"):
            fail(f"disallowed metadata/provisioning entry in unsigned bundle: {rel_prefix + '/' if rel_prefix else ''}{name}")
        if name == "_CodeSignature":
            fail(f"signature metadata present in unsigned bundle: {rel_prefix + '/' if rel_prefix else ''}{name}")
        if any(ord(ch) <= 0x1F or ord(ch) == 0x7F or ch in ("/", "\\") for ch in name):
            fail(f"unsafe filename in unsigned bundle: {name!r}")
        rel = f"{rel_prefix}/{name}" if rel_prefix else name
        lower = rel.lower()
        if lower in seen_lower:
            fail(f"case-colliding entry in unsigned bundle: {rel}")
        seen_lower.add(lower)
        full_bytes = os.path.join(dir_bytes, name_bytes)
        st = os.lstat(full_bytes)
        mode = stat.S_IMODE(st.st_mode)
        if stat.S_ISLNK(st.st_mode):
            expected_target = ALLOWED_SYMLINKS.get(rel)
            if expected_target is None:
                fail(f"disallowed symlink in unsigned bundle: {rel}")
            actual_target = os.readlink(full_bytes).decode("utf-8", "strict")
            if actual_target != expected_target:
                fail(f"symlink {rel} points to {actual_target!r}, expected {expected_target!r}")
            symlinks_seen[rel] = actual_target
            if rel_prefix == f"{NATIVE_HELPER}/Contents/MacOS":
                native_macos_children.append(name)
            elif rel_prefix == f"{STT_HELPER}/Contents/MacOS":
                stt_macos_children.append(name)
        elif stat.S_ISDIR(st.st_mode):
            if is_disallowed_nested_bundle(rel):
                fail(f"disallowed nested bundle in unsigned bundle: {rel}")
            dirs.append(full_bytes)
            dirs_seen.add(rel)
            walk(full_bytes, rel)
        elif stat.S_ISREG(st.st_mode):
            files_seen.add(rel)
            if rel_prefix == "Contents/MacOS":
                app_macos_children.append(name)
            elif rel_prefix == f"{NATIVE_HELPER}/Contents/MacOS":
                native_macos_children.append(name)
            elif rel_prefix == f"{STT_HELPER}/Contents/MacOS":
                stt_macos_children.append(name)
            with open(full_bytes, "rb") as f:
                hdr = f.read(4096)
            if rel in ALLOWED_EXECUTABLES:
                if not is_arm64_mh_execute(hdr):
                    fail(f"{rel} is not a thin arm64 MH_EXECUTE Mach-O binary")
                exec_files.append(full_bytes)
            else:
                if rel.startswith("Contents/MacOS/") or rel.startswith(f"{NATIVE_HELPER}/Contents/MacOS/") or rel.startswith(f"{STT_HELPER}/Contents/MacOS/"):
                    fail(f"unexpected file in Contents/MacOS: {rel}")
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
            fail(f"unsupported special file in unsigned bundle: {rel}")

walk(os.fsencode(app_root), "")

for required in sorted(REQUIRED_FILES):
    if required not in files_seen:
        fail(f"required file missing from unsigned bundle: {required}")
for required in sorted(REQUIRED_DIRS):
    if required not in dirs_seen:
        fail(f"required directory missing from unsigned bundle: {required}")
if symlinks_seen != ALLOWED_SYMLINKS:
    fail(f"symlinks mismatch: got {sorted(symlinks_seen.items())}, expected {sorted(ALLOWED_SYMLINKS.items())}")
for link_rel, target in symlinks_seen.items():
    resolved = os.path.normpath(os.path.join(os.path.dirname(link_rel), target))
    if resolved not in files_seen and resolved not in dirs_seen:
        fail(f"symlink {link_rel} -> {target} target {resolved} missing from bundle")

if app_macos_children != ["operator"]:
    fail(f"unexpected Contents/MacOS entries: {app_macos_children}")
if sorted(native_macos_children) != ["operator-native", "silero-vad"]:
    fail(f"unexpected OperatorNative.app Contents/MacOS entries: {native_macos_children}")
if sorted(stt_macos_children) != ["cohere-kernels.metallib", "gemma-kernels.metallib", "mlx.metallib", "operator-stt", "silero-vad"]:
    fail(f"unexpected OperatorSTT.app Contents/MacOS entries: {stt_macos_children}")

with open(os.path.join(app_root, "Contents/Resources/icon.icns"), "rb") as f:
    if not f.read(4) == b"icns":
        fail("Contents/Resources/icon.icns does not start with icns header")

with open(os.path.join(app_root, "Contents/Info.plist"), "rb") as f:
    raw_plist = f.read()
if b"$(" in raw_plist:
    fail("Contents/Info.plist contains unexpanded build settings")
info = plistlib.loads(raw_plist)
app_expect = {
    "CFBundleIdentifier": want_bundle_id,
    "CFBundleName": "Operator",
    "CFBundleDisplayName": "Operator",
    "CFBundleExecutable": "operator",
    "CFBundleIconFile": "icon",
    "CFBundlePackageType": "APPL",
    "CFBundleShortVersionString": want_version,
    "CFBundleVersion": want_build,
    "OperatorCommit": want_commit,
    "OperatorBuildDate": want_date,
    "LSUIElement": True,
}
for key, want in app_expect.items():
    if info.get(key) != want:
        fail(f"Info.plist {key} is {info.get(key)!r}, expected {want!r}")
if not re.fullmatch(r"\d{4}-\d{2}-\d{2}", str(info.get("OperatorBuildDate", ""))):
    fail(f"Info.plist OperatorBuildDate invalid: {info.get('OperatorBuildDate')!r}")

with open(os.path.join(app_root, f"{NATIVE_HELPER}/Contents/Info.plist"), "rb") as f:
    native_info = plistlib.loads(f.read())
native_expect = {
    "CFBundleIdentifier": want_native_id,
    "CFBundleExecutable": "operator-native",
    "CFBundlePackageType": "APPL",
    "LSUIElement": True,
}
for key, want in native_expect.items():
    if native_info.get(key) != want:
        fail(f"OperatorNative Info.plist {key} is {native_info.get(key)!r}, expected {want!r}")

with open(os.path.join(app_root, f"{STT_HELPER}/Contents/Info.plist"), "rb") as f:
    stt_info = plistlib.loads(f.read())
stt_expect = {
    "CFBundleIdentifier": want_stt_id,
    "CFBundleExecutable": "operator-stt",
    "CFBundlePackageType": "APPL",
    "LSBackgroundOnly": True,
}
for key, want in stt_expect.items():
    if stt_info.get(key) != want:
        fail(f"OperatorSTT Info.plist {key} is {stt_info.get(key)!r}, expected {want!r}")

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
    "Operator.app/Contents/Info.plist",
    "Operator.app/Contents/MacOS/operator",
    "Operator.app/Contents/Resources/icon.icns",
    "Operator.app/Contents/Helpers/OperatorNative.app/Contents/Info.plist",
    "Operator.app/Contents/Helpers/OperatorNative.app/Contents/MacOS/operator-native",
    "Operator.app/Contents/Helpers/OperatorSTT.app/Contents/Info.plist",
    "Operator.app/Contents/Helpers/OperatorSTT.app/Contents/MacOS/operator-stt",
}
expected_symlinks = {
    "Operator.app/Contents/Helpers/OperatorNative.app/Contents/MacOS/silero-vad": "../Resources/silero-vad",
    "Operator.app/Contents/Helpers/OperatorSTT.app/Contents/MacOS/silero-vad": "../Resources/silero-vad",
    "Operator.app/Contents/Helpers/OperatorSTT.app/Contents/MacOS/mlx.metallib": "../Resources/mlx.metallib",
    "Operator.app/Contents/Helpers/OperatorSTT.app/Contents/MacOS/cohere-kernels.metallib": "../Resources/cohere-kernels.metallib",
    "Operator.app/Contents/Helpers/OperatorSTT.app/Contents/MacOS/gemma-kernels.metallib": "../Resources/gemma-kernels.metallib",
}
with zipfile.ZipFile(zip_path, "r") as zf:
    names = set()
    found_symlinks = {}
    for zi in zf.infolist():
        name = zi.filename
        names.add(name)
        if name.startswith("__MACOSX/") or "/._" in name or name.startswith("._") or name.endswith("/.DS_Store") or name == ".DS_Store":
            sys.exit(f"bundle-unsigned: zip contains AppleDouble/metadata entry: {name}")
        if "_CodeSignature" in name.split("/"):
            sys.exit(f"bundle-unsigned: zip contains signature metadata: {name}")
        if "embedded.provisionprofile" in name.split("/") or "embedded.mobileprovision" in name.split("/"):
            sys.exit(f"bundle-unsigned: zip contains provisioning profile: {name}")
        if not (name == "Operator.app/" or name.startswith("Operator.app/")):
            sys.exit(f"bundle-unsigned: zip contains unexpected root entry: {name}")
        unix_mode = (zi.external_attr >> 16) & 0xFFFF
        if stat.S_ISLNK(unix_mode):
            found_symlinks[name] = zf.read(zi).decode("utf-8", "strict")
    missing = required - names
    if missing:
        sys.exit(f"bundle-unsigned: zip missing required entries: {sorted(missing)}")
    if found_symlinks != expected_symlinks:
        sys.exit(f"bundle-unsigned: zip symlinks mismatch: {found_symlinks}")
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
