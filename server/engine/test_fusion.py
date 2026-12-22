"""torch.compile for graph passes (operator_server/fusion.py), without a GPU or weights.

Run in the engine image: `python test_fusion.py`. The last test compiles a few lines for real and
needs a GPU; without one it is skipped and the others still run.
"""
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import torch

from operator_server import fusion


class Fusion(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        clean = {k: v for k, v in os.environ.items()
                 if k not in ("TORCHINDUCTOR_CACHE_DIR", "OPERATOR_SERVER_COMPILE", "OPERATOR_SERVER_COMPILE_CACHE")}
        patcher = patch.dict(os.environ, {**clean, "OPERATOR_SERVER_DATA": self.tmp.name}, clear=True)
        patcher.start()
        self.addCleanup(patcher.stop)
        self.logged = []
        log = patch.object(fusion, "log", self.logged.append)
        log.start()
        self.addCleanup(log.stop)

    def test_nothing_is_set_or_made_until_something_is_compiled(self):
        # A server without the option: importing the models points nothing at the data folder
        # and makes nothing in it. (PyTorch itself names a folder in /tmp on import.)
        ours = str(Path(self.tmp.name) / "torch-compile")
        code = ("import os\n"
                "from operator_server import models, fusion\n"
                "assert not models.COMPILE, models.COMPILE\n"
                "print(os.environ.get('TORCHINDUCTOR_CACHE_DIR'))\n")
        done = subprocess.run([sys.executable, "-c", code], env=dict(os.environ), capture_output=True, text=True)
        self.assertEqual(done.returncode, 0, done.stderr[-2000:])
        self.assertNotEqual(done.stdout.strip().splitlines()[-1], ours)
        self.assertEqual(os.listdir(self.tmp.name), [])
        run = fusion.fused(lambda: None, "a pass")
        self.assertNotEqual(os.environ.get("TORCHINDUCTOR_CACHE_DIR"), ours)  # wrapping a pass is not compiling it
        with patch.object(torch, "compile", return_value=lambda: None):
            run()
        self.assertEqual(os.environ["TORCHINDUCTOR_CACHE_DIR"], ours)
        self.assertEqual(os.listdir(self.tmp.name), [])  # PyTorch makes it when it writes

    def test_the_folder_can_be_named(self):
        os.environ["TORCHINDUCTOR_CACHE_DIR"] = "/tmp/torchinductor_root"  # what PyTorch sets on import
        self.assertEqual(fusion.cache_folder(), str(Path(self.tmp.name) / "torch-compile"))
        os.environ["OPERATOR_SERVER_COMPILE_CACHE"] = "/somewhere/else"
        self.assertEqual(fusion.cache_folder(), "/somewhere/else")
        self.assertEqual(os.environ["TORCHINDUCTOR_CACHE_DIR"], "/somewhere/else")

    def test_a_pass_that_does_not_compile_runs_plain(self):
        calls = []
        with patch.object(torch, "compile", side_effect=RuntimeError("no compiler")) as compile_:
            run = fusion.fused(lambda value: calls.append(value), "the test pass")
            run(1)
            run(2)
            run(3)
        self.assertEqual(calls, [1, 2, 3])
        self.assertEqual(compile_.call_count, 1)  # not tried again
        self.assertEqual(len(self.logged), 1)
        self.assertIn("the test pass", self.logged[0])
        self.assertIn("RuntimeError", self.logged[0])
        self.assertNotIn("no compiler", self.logged[0])  # a type, not a message that may carry paths or data

    def test_compiled_code_that_fails_runs_plain_from_then_on(self):
        calls = []

        def compiled(value):
            if value == 2:
                raise ValueError("a kernel failed")
            calls.append(("compiled", value))

        with patch.object(torch, "compile", return_value=compiled):
            run = fusion.fused(lambda value: calls.append(("plain", value)))
            for value in (1, 2, 3):
                run(value)
        self.assertEqual(calls, [("compiled", 1), ("plain", 2), ("plain", 3)])
        self.assertEqual(len(self.logged), 1)

    def test_the_plain_pass_runs_without_gradients_too(self):
        seen = []
        with patch.object(torch, "compile", side_effect=RuntimeError("no compiler")):
            fusion.fused(lambda: seen.append(torch.is_grad_enabled()))()
        self.assertEqual(seen, [False])

    def test_a_real_compile_fills_the_folder_set_at_first_use(self):
        if not torch.cuda.is_available():
            self.skipTest("the real compile needs a GPU (the image has no C++ compiler for CPU kernels)")
        torch.cuda.set_per_process_memory_fraction(0.05)
        buffer = torch.zeros(8, device="cuda")
        steps = torch.arange(8.0, device="cuda")

        def step(n):
            buffer.add_(torch.tanh(steps * n) * 2 + steps)

        run = fusion.fused(step, "a small pass")
        folder = Path(self.tmp.name) / "torch-compile"
        self.assertFalse(folder.exists())
        run(2)
        run(2)
        want = (torch.tanh(steps * 2) * 2 + steps) * 2
        self.assertTrue(torch.allclose(buffer, want))
        self.assertEqual(self.logged, [], "the compile fell back to plain code")
        self.assertTrue(folder.is_dir() and any(folder.rglob("*")), "nothing was written to the cache folder")


if __name__ == "__main__":
    unittest.main(verbosity=2)
