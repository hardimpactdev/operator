"""The upload's WAV path against ffmpeg (no GPU; needs ffmpeg and soundfile, as the engine image has).

`decode_wav` reads a 16 kHz mono 16-bit PCM WAV in process. Its samples must be the ones ffmpeg
gives, bit for bit, and everything else must still go to ffmpeg. Run in the engine image:

    python test_wav_decode.py

`OPERATOR_TEST_AUDIO=<folder>` also compares every WAV in that folder (real recordings).
"""
import io
import os
import struct
import unittest
from pathlib import Path
from unittest.mock import patch

import numpy as np
import soundfile

from operator_server import openai_api
from operator_server.common import RATE

HERE = Path(__file__).resolve().parent


def wav(samples: np.ndarray, rate: int = RATE, subtype: str = "PCM_16", container: str = "WAV") -> bytes:
    data = io.BytesIO()
    soundfile.write(data, samples, rate, subtype=subtype, format=container)
    return data.getvalue()


def through_ffmpeg(data: bytes) -> np.ndarray:
    with patch.object(openai_api, "decode_wav", return_value=None):
        return openai_api.decode(data)


def noise(count: int, channels: int = 1, seed: int = 4) -> np.ndarray:
    samples = np.random.default_rng(seed).integers(-32768, 32768, size=(count, channels) if channels > 1 else count, dtype=np.int16)
    flat = samples.reshape(-1)
    flat[:4] = (-32768, 32767, 0, -1)[:flat.size]  # the ends of the range
    return samples


class WavDecode(unittest.TestCase):
    def assert_same(self, data: bytes) -> np.ndarray:
        fast = openai_api.decode_wav(data)
        self.assertIsNotNone(fast, "the WAV did not take the direct path")
        slow = through_ffmpeg(data)
        self.assertEqual(fast.dtype, np.float32)
        self.assertEqual(fast.shape, slow.shape)
        self.assertEqual(fast.tobytes(), slow.tobytes())  # bit for bit, signed zeros included
        self.assertEqual(openai_api.decode(data).tobytes(), slow.tobytes())
        return fast

    def assert_ffmpeg_only(self, data: bytes) -> np.ndarray:
        self.assertIsNone(openai_api.decode_wav(data))
        with patch.object(openai_api.subprocess, "run", wraps=openai_api.subprocess.run) as run:
            audio = openai_api.decode(data)
        self.assertEqual(run.call_count, 1)
        return audio

    def test_pcm16_mono_16k_is_ffmpegs_samples(self):
        for count in (1, 2, 159, 16000, 16001, 5 * RATE + 7):
            audio = self.assert_same(wav(noise(count, seed=count)))
            self.assertEqual(audio.size, count)
        samples = noise(RATE)
        self.assertEqual(self.assert_same(wav(samples)).tobytes(), (samples.astype(np.float32) / 32768).tobytes())

    def test_the_direct_path_starts_no_ffmpeg(self):
        with patch.object(openai_api.subprocess, "run", side_effect=AssertionError("ffmpeg was started")):
            self.assertEqual(openai_api.decode(wav(noise(RATE))).size, RATE)

    def test_the_fixture_and_real_recordings(self):
        paths = [HERE / "fixtures" / "three-jackson.wav"]
        folder = os.environ.get("OPERATOR_TEST_AUDIO")
        if folder:
            paths += sorted(Path(folder).glob("*.wav"))
        direct = 0
        for path in paths:
            data = path.read_bytes()
            if openai_api.decode_wav(data) is None:
                # Not 16 kHz mono 16-bit: ffmpeg's answer is the only one.
                self.assertGreater(openai_api.decode(data).size, 0)
                continue
            self.assert_same(data)
            direct += 1
        print(f"real WAVs compared with ffmpeg: {direct} of {len(paths)} took the direct path", flush=True)
        if folder:
            self.assertGreaterEqual(direct, len(paths) - 1)  # every recording; the fixture is 8-bit or another rate

    def test_other_rates_and_channels_go_to_ffmpeg(self):
        for rate in (8000, 22050, 44100, 48000):
            audio = self.assert_ffmpeg_only(wav(noise(rate, seed=rate), rate=rate))
            self.assertAlmostEqual(audio.size / RATE, 1.0, delta=0.01)  # resampled to 16 kHz
        stereo = self.assert_ffmpeg_only(wav(noise(RATE, channels=2)))
        self.assertEqual(stereo.size, RATE)  # mixed to mono

    def test_other_sample_formats_go_to_ffmpeg(self):
        samples = noise(RATE)
        for subtype in ("PCM_U8", "PCM_24", "PCM_32", "FLOAT", "DOUBLE", "ULAW", "ALAW"):
            self.assertEqual(self.assert_ffmpeg_only(wav(samples, subtype=subtype)).size, RATE, subtype)

    def test_other_containers_go_to_ffmpeg(self):
        samples = noise(RATE)
        for container, subtype in (("FLAC", "PCM_16"), ("OGG", "VORBIS"), ("AIFF", "PCM_16"), ("W64", "PCM_16")):
            audio = self.assert_ffmpeg_only(wav(samples, subtype=subtype, container=container))
            self.assertAlmostEqual(audio.size / RATE, 1.0, delta=0.05, msg=container)

    def test_extra_chunks_and_odd_headers(self):
        plain = wav(noise(RATE))
        # A LIST chunk after the samples: both readers skip it.
        note = b"LIST" + struct.pack("<I", 12) + b"INFOISFT" + struct.pack("<I", 0)
        with_list = bytearray(plain + note)
        with_list[4:8] = struct.pack("<I", len(with_list) - 8)
        self.assertEqual(self.assert_same(bytes(with_list)).size, RATE)
        # A streamed WAV says its samples run on without an end: ffmpeg reads to the file's end.
        for length in (0, 0xFFFFFFFF):
            streamed = bytearray(plain)
            streamed[40:44] = struct.pack("<I", length)
            self.assertIsNone(openai_api.decode_wav(bytes(streamed)))
        # A header that claims fewer samples than the file holds.
        short = bytearray(plain)
        short[40:44] = struct.pack("<I", 2 * 100)
        self.assertIsNone(openai_api.decode_wav(bytes(short)))
        # A header that claims more samples than the file holds.
        long = bytearray(plain)
        long[40:44] = struct.pack("<I", 2 * RATE + 2)
        self.assertIsNone(openai_api.decode_wav(bytes(long)))

    def test_what_is_not_a_wav(self):
        for data in (b"", b"RIFF", b"\0" * 64, b"RIFF" + bytes(4) + b"AVI " + bytes(64), wav(noise(RATE))[:40]):
            self.assertIsNone(openai_api.decode_wav(data))
        self.assertIsNone(openai_api.decode_wav(wav(np.zeros(0, dtype=np.int16))))
        with self.assertRaises(ValueError):
            openai_api.decode(b"not audio at all")
        # A WAV cut off in its samples is not read directly.
        self.assertIsNone(openai_api.decode_wav(wav(noise(RATE))[:-101]))

    def test_the_length_limit_holds_on_both_paths(self):
        data = wav(noise(2 * RATE + 1))
        with patch.object(openai_api, "MAX_STREAM_SECONDS", 2):
            with self.assertRaisesRegex(ValueError, "exceeds 2 seconds"):
                openai_api.decode(data)
            with self.assertRaisesRegex(ValueError, "exceeds 2 seconds"):
                through_ffmpeg(data)
            self.assertEqual(openai_api.decode(wav(noise(2 * RATE))).size, 2 * RATE)

    def test_soundfile_missing_falls_back(self):
        with patch.dict("sys.modules", {"soundfile": None}):
            self.assertIsNone(openai_api.decode_wav(wav(noise(RATE))))


if __name__ == "__main__":
    unittest.main(verbosity=2)
