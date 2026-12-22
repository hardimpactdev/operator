#!/usr/bin/env python3
"""Exercise the host installer in a temporary filesystem, without quitting or launching apps."""
import os
from pathlib import Path
import subprocess
import shutil
import tempfile
import unittest

SCRIPT = Path(__file__).with_name('install.sh').read_text()


class InstallerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='operator-installer-test-')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.home = self.root / 'user'
        self.bin = self.root / 'bin'
        self.bin.mkdir()
        scripts = self.root / 'scripts'
        scripts.mkdir()
        # Redirect only external effects. The installer control flow and real file copies stay.
        script = SCRIPT.replace('$HOME', str(self.home))
        script = script.replace('/usr/sbin/scutil', str(self.bin / 'scutil'))
        script = script.replace('/usr/libexec/PlistBuddy', str(self.bin / 'PlistBuddy'))
        script = script.replace('/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister', str(self.bin / 'lsregister'))
        self.script = scripts / 'install.sh'
        self.script.write_text(script)
        (scripts / 'check-native-bundle.sh').write_text('exit 0\n')
        (scripts / 'product-identity.sh').write_text('OPERATOR_BUNDLE_ID=com.nckrtl.operator\nOPERATOR_DATA_FOLDER=com.nckrtl.operator\n')
        mock = self.bin / 'mock'
        mock.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
root = pathlib.Path(os.environ['INSTALL_TEST_ROOT'])
if name == 'scutil': print(os.environ.get('INSTALL_TEST_HOST', 'workstation'))
elif name == 'PlistBuddy':
    key = args[1].split(':')[-1]
    print({'CFBundleIdentifier': 'com.nckrtl.operator', 'CFBundleShortVersionString': '0.1.0', 'OperatorCommit': 'test', 'OperatorBuildDate': '2026-10-13'}[key])
elif name == 'codesign':
    app = pathlib.Path(args[-1])
    if '--verify' in args:
        invalid_stage = os.environ.get('INSTALL_TEST_INVALID_STAGE') and '.operator-install.' in str(app)
        sys.exit(1 if (app / 'invalid').exists() or invalid_stage else 0)
    print('designated => ' + (app / 'requirement').read_text())
elif name == 'ps':
    if (root / 'running').exists(): print('123 ' + str(root / 'user/Applications' / os.environ.get('INSTALL_TEST_RUNNING', 'Operator.app/Contents/MacOS/operator')))
elif name == 'curl': print(os.environ.get('INSTALL_TEST_STATUS', ''))
elif name == 'osascript':
    assert args[:2] == ['-l', 'JavaScript'], args
    assert args[-1] in [str(root / 'user/Applications' / app / 'Contents/MacOS' / exe) for app in ['Operator.app'] for exe in ['operator']], args
    (root / 'quit').touch()
    (root / 'running').unlink(missing_ok=True)
elif name == 'open': (root / 'launched').touch()
''')
        mock.chmod(0o755)
        for name in ['scutil', 'PlistBuddy', 'codesign', 'ps', 'curl', 'osascript', 'open', 'lsregister', 'sleep']:
            (self.bin / name).symlink_to(mock)
        self.old = self.app(self.home / 'Applications/Operator.app', 'old')
        self.new = self.app(self.root / 'input/Operator.app', 'new')
        self.env = dict(os.environ, PATH=f'{self.bin}:' + os.environ['PATH'], INSTALL_TEST_ROOT=str(self.root), OPERATOR_INSTALL_HOST='workstation')
        self.env['INSTALL_TEST_STATUS'] = '{"status":"ready","loaded":"cohere","commandActive":false,"queued":false,"keyboard":{"accessibility":true,"inputMonitoring":true,"hotkey":true},"microphone":true}'

    def app(self, path, marker):
        path.mkdir(parents=True)
        (path / 'requirement').write_text('identifier com.nckrtl.operator and team 9SVJ4SYB9B')
        (path / 'marker').write_text(marker)
        return path

    def run_install(self, *args):
        return subprocess.run(['bash', str(self.script), *args], cwd=self.root, env=self.env, text=True, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

    def unchanged(self):
        self.assertEqual((self.old / 'marker').read_text(), 'old')
        self.assertFalse((self.root / 'quit').exists())
        self.assertFalse((self.root / 'launched').exists())

    def test_refuses_vm(self):
        self.env['INSTALL_TEST_HOST'] = 'build-vm'
        result = self.run_install(str(self.new))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('only on the Mac named by OPERATOR_INSTALL_HOST', result.stdout)
        self.unchanged()

    def test_rejects_invalid_signature_before_quitting(self):
        (self.new / 'invalid').touch()
        result = self.run_install(str(self.new))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('does not verify', result.stdout)
        self.unchanged()

    def test_rejects_requirement_change_before_quitting(self):
        (self.new / 'requirement').write_text('another certificate')
        result = self.run_install(str(self.new))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('designated requirement differs', result.stdout)
        self.unchanged()

    def test_force_does_not_interrupt_recording(self):
        (self.root / 'running').touch()
        self.env['INSTALL_TEST_STATUS'] = '{"status":"recording"}'
        result = self.run_install('--force', str(self.new))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('busy', result.stdout)
        self.unchanged()

    def test_unreachable_api_refuses_quit(self):
        (self.root / 'running').touch()
        self.env['INSTALL_TEST_STATUS'] = ''
        result = self.run_install(str(self.new))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('does not answer', result.stdout)
        self.unchanged()

    def test_relative_source_backup_install_and_launch(self):
        (self.root / 'running').touch()
        result = self.run_install('input/Operator.app')
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((self.old / 'marker').read_text(), 'new')
        self.assertTrue((self.root / 'quit').exists())
        self.assertTrue((self.root / 'launched').exists())
        backups = list((self.home / 'Backups/operator').glob('*.zip'))
        self.assertEqual(len(backups), 1)
        subprocess.run(['ditto', '-x', '-k', str(backups[0]), str(self.root / 'backup')], check=True)
        self.assertEqual((self.root / 'backup/Operator.app/marker').read_text(), 'old')

    def test_first_install_succeeds_without_backup(self):
        shutil.rmtree(self.old)
        result = self.run_install(str(self.new))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((self.old / 'marker').read_text(), 'new')
        self.assertFalse((self.home / 'Backups/operator').exists())

    def test_invalid_staged_copy_preserves_installed_app(self):
        self.env['INSTALL_TEST_INVALID_STAGE'] = '1'
        result = self.run_install(str(self.new))
        self.assertNotEqual(result.returncode, 0)
        self.assertIn('staged app does not verify', result.stdout)
        self.unchanged()

    def test_zip_source(self):
        archive = self.root / 'Operator-test.zip'
        subprocess.run(['ditto', '-c', '-k', '--keepParent', str(self.new), str(archive)], check=True)
        result = self.run_install(str(archive))
        self.assertEqual(result.returncode, 0, result.stdout)
        self.assertEqual((self.old / 'marker').read_text(), 'new')

    def test_rejects_extra_path(self):
        self.assertEqual(self.run_install(str(self.new), 'extra').returncode, 2)
        self.unchanged()


if __name__ == '__main__':
    unittest.main()
