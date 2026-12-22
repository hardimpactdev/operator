#!/usr/bin/env python3
"""VM-only real URLSession regression with actual old/candidate keyboard ATS metadata.
Uses an isolated probe app (not an extension host), one disposable simulator, and a loopback
HTTP fixture. nip.io resolves the loopback address but is a qualified name subject to ATS.
Does not establish physical-device local-network permission or real keyboard acceptance.
"""
import argparse
import http.server
import hashlib
import json
import os
from pathlib import Path
import plistlib
import shutil
import socket
import subprocess
import threading
import time

ROOT = Path(__file__).resolve().parent.parent

def run(*args):
    return subprocess.check_output([str(a) for a in args], cwd=ROOT, text=True, timeout=180).strip()

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('--old-keyboard', required=True, type=Path)
parser.add_argument('--candidate-keyboard', required=True, type=Path)
parser.add_argument('--output', required=True, type=Path)
args = parser.parse_args()
assert run('/usr/sbin/scutil', '--get', 'LocalHostName') == os.environ.get('OPERATOR_BUILD_VM'), 'set OPERATOR_BUILD_VM to the build VM LocalHostName'
output = args.output.resolve()
output.mkdir(parents=True, exist_ok=True)
assert socket.gethostbyname('127.0.0.1.nip.io') == '127.0.0.1'
old = plistlib.loads((args.old_keyboard / 'Info.plist').read_bytes())
candidate = plistlib.loads((args.candidate_keyboard / 'Info.plist').read_bytes())
for bundle, info in [(args.old_keyboard, old), (args.candidate_keyboard, candidate)]:
    assert bundle.suffix == '.appex' and (bundle / info['CFBundleExecutable']).is_file(), 'Use a built keyboard extension'
    assert info['CFBundleIdentifier'] == 'com.nckrtl.operator.ios.keyboard'
assert 'NSAppTransportSecurity' not in old, 'Negative control must use the original missing policy'
assert candidate['NSAppTransportSecurity'] == {'NSAllowsArbitraryLoads': True}
assert candidate['NSExtension']['NSExtensionAttributes']['RequestsOpenAccess'] is True
(output / 'bundle-policy.json').write_text(json.dumps({
    'old': old.get('NSAppTransportSecurity'), 'candidate': candidate['NSAppTransportSecurity'],
    'old_plist_sha256': hashlib.sha256((args.old_keyboard / 'Info.plist').read_bytes()).hexdigest(),
    'candidate_plist_sha256': hashlib.sha256((args.candidate_keyboard / 'Info.plist').read_bytes()).hexdigest(),
    'old_bundle': str(args.old_keyboard.resolve()), 'candidate_bundle': str(args.candidate_keyboard.resolve()),
}, indent=2) + '\n')
requests = []
class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        path = self.path.split('?')[0]
        requests.append(path)
        assert path.endswith('/health'), path
        status = int(path.split('/')[1])
        self.send_response(status)
        self.send_header('Content-Length', '0')
        self.end_headers()
    def log_message(self, *args):
        pass
fixture = http.server.ThreadingHTTPServer(('127.0.0.1', 0), Handler)
threading.Thread(target=fixture.serve_forever, daemon=True).start()
sim = None
try:
    app = output / 'ServerCheckProbe.app'
    app.mkdir(exist_ok=True)
    sdk = run('xcrun', '--sdk', 'iphonesimulator', '--show-sdk-path')
    run('xcrun', '--sdk', 'iphonesimulator', 'swiftc', '-sdk', sdk, '-target', 'arm64-apple-ios26.0-simulator', '-j', '4',
        '-module-cache-path', output / 'module-cache', '-o', app / 'Probe',
        ROOT / 'scripts/test-server-check.swift', ROOT / 'Shared/Shared.swift',
        ROOT / 'Shared/ProductIdentity.swift', ROOT / 'Shared/ProductStorage.swift',
        ROOT / 'Keyboard/Breadcrumbs.swift')
    sim = run('xcrun', 'simctl', 'create', f'OperatorConnection-{os.getpid()}',
              'com.apple.CoreSimulator.SimDeviceType.iPhone-16-Pro-Max', 'com.apple.CoreSimulator.SimRuntime.iOS-27-0')
    (output / 'simulator.txt').write_text(sim + '\n')
    run('xcrun', 'simctl', 'boot', sim)
    run('xcrun', 'simctl', 'bootstatus', sim, '-b')
    for name, policy in [('old', old), ('candidate', candidate)]:
        bundle_id = f'com.nckrtl.operator.servercheck.{name}'
        info = dict(CFBundleIdentifier=bundle_id, CFBundleExecutable='Probe', CFBundleName='ServerCheckProbe',
                    CFBundlePackageType='APPL', CFBundleVersion='1', CFBundleShortVersionString='1.0',
                    MinimumOSVersion='26.0', LSRequiresIPhoneOS=True, UILaunchScreen={},
                    UIApplicationSceneManifest={'UIApplicationSupportsMultipleScenes': False})
        if 'NSAppTransportSecurity' in policy:
            info['NSAppTransportSecurity'] = policy['NSAppTransportSecurity']
        (app / 'Info.plist').write_bytes(plistlib.dumps(info))
        run('codesign', '--force', '--sign', '-', app)
        run('xcrun', 'simctl', 'install', sim, app)
        run('xcrun', 'simctl', 'launch', sim, bundle_id, str(fixture.server_port))
        container = Path(run('xcrun', 'simctl', 'get_app_container', sim, bundle_id, 'data'))
        result = container / 'Documents/results.json'
        for _ in range(300):
            if result.exists():
                break
            time.sleep(0.1)
        assert result.exists(), f'{name}: probe timed out'
        data = json.loads(result.read_text())
        shutil.copyfile(result, output / f'{name}-results.json')
        log = (container / 'Library/Caches/keyboard-diagnostics.txt').read_text()
        (output / f'{name}-keyboard-log.txt').write_text(log)
        assert all(secret not in log for secret in ['do-not-log', 'secret', '127.0.0.1', 'http://'])
        by_name = {r['name']: r for r in data}
        if name == 'old':
            assert all(not r['reachable'] for r in data), data
            assert 'NSURLErrorDomain -1022' in log, log
            assert requests == [], requests
        else:
            assert {r['name']: r['reachable'] for r in data} == dict(ok=True, unhealthy=False,
                not200=False, refused=False, fallback=True, empty=False), data
            assert by_name['ok']['diagnostics'] == ['server health[1]: HTTP 200']
            assert by_name['unhealthy']['diagnostics'] == ['server health[1]: HTTP 503']
            assert by_name['not200']['diagnostics'] == ['server health[1]: HTTP 204']
            assert 'NSURLErrorDomain -1004' in '\n'.join(by_name['refused']['diagnostics'])
        run('xcrun', 'simctl', 'terminate', sim, bundle_id)
        print(f'PASS: {name} policy; six health cases; sanitized keyboard log', flush=True)
    (output / 'requests.json').write_text(json.dumps(requests, indent=2) + '\n')
finally:
    fixture.shutdown()
    fixture.server_close()
    if sim:
        subprocess.run(['xcrun', 'simctl', 'shutdown', sim], check=False)
        subprocess.run(['xcrun', 'simctl', 'delete', sim], check=False)
