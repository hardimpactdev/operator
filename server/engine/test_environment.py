"""Deployment settings without a GPU: python engine/test_environment.py."""
import os
import subprocess
import unittest
from pathlib import Path
from unittest.mock import patch

from operator_server.environment import env


class EnvironmentTests(unittest.TestCase):
    def test_precedence_including_empty(self):
        with patch.dict(os.environ, {}, clear=True):
            self.assertEqual(env('OPERATOR_SERVER_NAME', 'default'), 'default')
            os.environ['OPERATOR_SERVER_NAME'] = 'new'
            self.assertEqual(env('OPERATOR_SERVER_NAME'), 'new')
            os.environ['OPERATOR_SERVER_NAME'] = ''
            self.assertEqual(env('OPERATOR_SERVER_NAME'), '')

    def test_container_defaults_keep_explicit_values(self):
        script = Path(__file__).resolve().parents[1] / 'docker/environment.sh'
        for current, expected in [(None, '/data'), ('new', 'new'), ('', '')]:
            values = {'PATH': os.environ['PATH']}
            if current is not None:
                values['OPERATOR_SERVER_DATA'] = current
            result = subprocess.run(['bash', '-c', 'source "$1"; printf "%s|%s" "$OPERATOR_SERVER_DATA" "$OPERATOR_ADDRESSES_FROM_REQUEST"', 'test', str(script)],
                                    env=values, capture_output=True, text=True, check=True)
            self.assertEqual(result.stdout, expected + '|true')


if __name__ == '__main__':
    unittest.main()
