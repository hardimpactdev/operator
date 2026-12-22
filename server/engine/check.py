"""Checks a running Operator server: python3 check.py ws://host:12330 <token> <wav>… [--language en]

Streams each 16 kHz mono 16-bit WAV in 8,000-sample frames (as operator-native does), then asks for
language detection (10 s window), a transcription, and one Qwen decision; prints times.
Needs `websockets` and `numpy`.
"""
import argparse
import asyncio
import json
import struct
import time
import wave

import numpy as np
from websockets.asyncio.client import connect


def frame(sid: str, offset: int, samples: np.ndarray) -> bytes:
    name = sid.encode()
    return bytes([1, len(name)]) + name + struct.pack("<II", offset, len(samples)) + samples.astype("<i2").tobytes()


async def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("url")
    parser.add_argument("token")
    parser.add_argument("wavs", nargs="+")
    parser.add_argument("--language", default="en")
    args = parser.parse_args()
    started = time.perf_counter()
    async with connect(args.url.rstrip("/") + "/v1", additional_headers={"Authorization": f"Bearer {args.token}"}, max_size=16 << 20) as ws:
        ready = json.loads(await ws.recv())
        print(f"ready in {(time.perf_counter() - started) * 1000:.0f} ms: {ready}")
        rid = 0

        async def ask(body: dict) -> dict:
            nonlocal rid
            rid += 1
            sent = time.perf_counter()
            await ws.send(json.dumps({"id": rid, **body}))
            while True:
                reply = json.loads(await ws.recv())
                if reply.get("id") == rid:
                    reply["roundTrip"] = time.perf_counter() - sent
                    return reply

        print(await ask({"type": "ping"}))
        for path in args.wavs:
            with wave.open(path) as w:
                assert w.getframerate() == 16000 and w.getnchannels() == 1 and w.getsampwidth() == 2
                samples = np.frombuffer(w.readframes(w.getnframes()), dtype="<i2")
            sid = f"check-{rid}"
            for offset in range(0, len(samples), 8000):
                await ws.send(frame(sid, offset, samples[offset : offset + 8000]))
            ref = {"session": sid, "start": 0, "end": len(samples)}
            detected = await ask({"type": "detect", "audio": ref, "frames": 1000})
            if detected.get("probabilities"):
                top = sorted(detected["probabilities"].items(), key=lambda kv: -kv[1])[:2]
                detected["probabilities"] = top
            print(f"{path}: detect {detected}")
            print(f"{path}: transcribe {await ask({'type': 'transcribe', 'audio': ref, 'language': args.language})}")
        # A decision with a toy prefix: token ids only, as the worker sends them.
        print(await ask({"type": "decide", "prefix": "missing", "input": [1], "items": []}))


asyncio.run(main())
