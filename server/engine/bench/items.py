"""The test bed: the 25 clips and every prefix that ends at a pause (0.8 s, the stream's default)."""
from h import *
from operator_server import openai_api as O


def pauses(audio, pause=0.8, message=1024):
    pcm = (np.clip(audio, -1, 1) * 32767).astype("<i2").tobytes()
    u = O.Utterances(pause)
    points = []
    for at in range(0, len(pcm), message * 2):
        if u.add(pcm[at:at + message * 2]):
            samples = len(u.pcm) // 2
            points.append(samples); u.commit(samples)
    return [p for p in points if p < len(audio)]


def items():
    """[(clip, language, audio, [pause points])]. The audio is what a stream carries: int16 samples as float32."""
    out = []
    for name, lang, audio in clips():
        pcm = (np.clip(audio, -1, 1) * 32767).astype("<i2")
        stream = pcm.astype(np.float32) * (1 / 32768)
        out.append((name, lang, stream, pauses(audio)))
    return out


def grid(audio, step=1.0, first=1.0):
    """Prefix lengths every `step` seconds, without the full length."""
    return [int(t * RATE) for t in np.arange(first, len(audio) / RATE, step) if int(t * RATE) < len(audio)]
