#!/usr/bin/env bash
# No app launch. Run the actual bootstrap in a subprocess and verify a fake installed home is intact.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
task_tmp=$(mktemp -d "${OPERATOR_SCRATCH:-$PWD/build}/demo-test.XXXXXX")
trap 'rm -rf "$task_tmp"' EXIT
swiftc -DDEBUG app/App/DemoStorage.swift scripts/test-demo-storage.swift -o "$task_tmp/probe"
python3 - "$task_tmp" <<'PY'
import os, pathlib, subprocess, sys
root = pathlib.Path(sys.argv[1]) / 'installed-home'
for name in ['Library/Application Support/com.nckrtl.operator/state/commands.json',
             'Library/Application Support/com.nckrtl.operator/control.json',
             'Library/Preferences/com.nckrtl.operator.plist']:
    path = root / name
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_bytes(b'installed sentinel')
def snapshot():
    return {str(p.relative_to(root)): (p.read_bytes(), p.stat().st_mtime_ns)
            for p in root.rglob('*') if p.is_file()}
before = snapshot()
for mode, value in [('OPERATOR_UI_DEMO', '1'), ('OPERATOR_UI_SNAPSHOT', '/tmp/unused.png'),
                    ('OPERATOR_UI_PANELS', 'panel')]:
    env = {k: v for k, v in os.environ.items() if not k.startswith('OPERATOR_UI_')}
    env.update(HOME=str(root), CFFIXED_USER_HOME=str(root), OPERATOR_DATA_FOLDER=str(root), **{mode: value})
    subprocess.run([str(pathlib.Path(sys.argv[1]) / 'probe')], env=env, check=True)
    assert snapshot() == before, f'{mode} changed installed storage/defaults'
# Invalid bootstrap state must exit normally, never SIGTRAP / a Crash Reporter dialog.
env.update(OPERATOR_DEMO_HOME=str(root), HOME=str(root), CFFIXED_USER_HOME=str(root))
failed = subprocess.run([str(pathlib.Path(sys.argv[1]) / 'probe')], env=env, capture_output=True, text=True)
assert failed.returncode == 1, (failed.returncode, failed.stderr)
assert 'Demo process defaults are not isolated' in failed.stderr
assert snapshot() == before
print('Demo, snapshot and panel storage isolation: 3 passed; installed sentinel bytes and mtimes unchanged')
print('Invalid isolation configuration: exits 1 normally, no crash signal')
PY
