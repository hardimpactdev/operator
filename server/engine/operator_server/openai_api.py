"""OpenAI-compatible transcription for other dictation apps (Diction's iPhone app, and Diction's
gateway for streaming): `POST /v1/audio/transcriptions` with a multipart `file` in any format
ffmpeg reads, optional `language` (else Cohere writes the language token itself, in the same pass), `prompt`
and `model` ignored, `response_format` json (default), text or verbose_json (adds language and
duration). Cohere Transcribe only: Operator's Dictionary decisions run in Operator itself. Also
`GET /v1/models` and `GET /health`. Operator's notes (notes.py) share this port. Requires a client's token as `Authorization: Bearer`
(Diction's API Key field; clients.py) unless OPERATOR_SERVER_OPENAI_AUTH=off. Each request counts
toward its client's usage.

`GET /v1/stream` (WebSocket; Operator's iPhone app streams while recording, so the
stop does not wait for an upload): binary messages are the recording's samples in order (16 kHz
mono, int16 little-endian), as they are captured. Before the samples, the app may send
`{"type": "start", "pause": <seconds>, "language"?, "layout"?, "style"?}`: how long a silence must last before a phrase is sent
(0.2 to 3 s; omitted or invalid stays 0.8), an optional fixed language for live phrases, and
`layout: true` to lay the final text (and the tail) out in paragraphs and lists at the stop
(mobile_layout.py; `style` "note" makes a list of every enumeration, the default "message" only
of announced lists). The result and the upload JSON carry `"layoutRequested"` (the layout ran) and
`"layout"` (it changed the text); the upload takes `layout` and `style` form fields, and
`POST /v1/layout` lays text out after typed context.
Then the text message `{"type": "stop",
"samples": <how many were sent>, "language"?}`. While you talk, that pause after
speech sends `{"type": "partial", "text", "language", "seq", "samples"}` (the words since the
previous pause; the socket stays open). The final answer is still `{"type": "result", "text",
"language", "duration", "seconds", "tail", "partials"}`: `text` is the whole recording in one
pass (a pause is not a cut; Cohere hears what follows), `partials` is how many partials were
sent, and `tail` is the speech after the last one. When partials were sent, the stop first sends
`{"type": "tail", "tail", "language", "partials", "seconds", "layout", "layoutRequested"}`: the
same tail (cleaned and laid out after the partials), before the passes over the whole recording,
so a keyboard that typed the partials can type the rest at once. The socket
stays open for the `result`, whose `tail` is the same text. Clients ignore message types they do
not know. With no partial there is no `tail` message. A start with `"live": false` (the iPhone
with Stream text off, and its notes: what is typed or saved is the whole-recording text) gets no partials and no `tail` message: only the `result`, whose `text` is the
whole-recording pass. When the app leaves during the stop, the remaining passes are skipped. A
trailing closing ("thank you", "thanks", "dank u", "doei") is dropped when it is much quieter
than the speech before it. Audio reaches Cohere only with 0.15 s above 3× the recording's quiet
tenth (the Mac's `SpeechActivity`), unless speech was already heard in it (a phrase sent, held or
pending): then it is always transcribed. A phrase that is one word or a closing in under 1 s of
speech since the last held part (Cohere's text for a breath) is not sent: it joins the next
phrase or the tail, which is transcribed on its own. `{"type": "error", "code", "message"}` closes.
`{"type": "cancel"}` closes without a result. Codes: `audio-missing` (fewer samples arrived than
sent: the app uploads the recording instead), `too-long` (over MAX_STREAM_SECONDS),
`bad-request`, `failed`. Clients and signed-in devices (`drd_` tokens, platform.py) are accepted
on every route.
"""
from __future__ import annotations

import asyncio
import io
import json
import math
import re
import subprocess
import tempfile

import numpy as np
from aiohttp import web

from .environment import env
from . import dictionary, notes, mobile_cleanup, mobile_layout
from .store_scope import owner_for
from .common import MAX_STREAM_SECONDS, RATE, Cancelled, log, pcm_audio
from .platform import DeviceClient
from .server import user_key

class Gone(Exception):
    """The app left the stream during the stop's passes."""


class SpeechGate:
    """Whether a frame is speech, against the noise of the last two seconds.

    The floor is the quiet tenth of that window. Until two seconds have been heard, the
    unknown part counts as silence, so a whisper at the start still clears −60 dBFS.
    A frame is speech when it is at least 3× the floor (about 10 dB) and at least −60 dBFS.
    Steady room noise rises into the floor and then stops counting; a voice above that floor
    still counts. The same rule feeds the iPhone and Mac waveforms (`SpeechGate.swift`):
    non-speech shows as 0. Speech is drawn against the recent voice, inside the range the
    bars actually use (they are already full around 0.06), so a louder moment is taller
    and a softer one is shorter.
    """

    MIN_RMS = 0.001       # −60 dBFS
    RATIO = 3.0           # about 10 dB above the floor
    WINDOW = 2.0          # seconds

    def __init__(self) -> None:
        self.frames: list[tuple[float, float]] = []
        self.heard = 0.0
        self.peak = 0.0

    def observe(self, rms: float, dt: float) -> tuple[bool, float]:
        """One frame. Returns whether it is speech, and the threshold that decided it."""
        if rms != rms or rms in (float("inf"), float("-inf")) or rms < 0:
            rms = 0.0
        if dt == dt and dt not in (float("inf"), float("-inf")) and dt > 0:
            self.frames.append((float(rms), float(dt)))
            self.heard += float(dt)
            while len(self.frames) > 1 and self.heard - self.frames[0][1] >= self.WINDOW:
                self.heard -= self.frames.pop(0)[1]
        threshold = self.threshold
        return rms >= threshold, threshold

    @property
    def threshold(self) -> float:
        seed = max(0.0, self.WINDOW - self.heard)
        total = seed + self.heard
        if total <= 0:
            return self.MIN_RMS
        floor = self._percentile(0.10 * total, seed)
        return max(self.MIN_RMS, floor * self.RATIO)

    def _percentile(self, mark: float, seed: float) -> float:
        items = [(0.0, seed)] if seed > 0 else []
        items.extend(self.frames)
        items.sort(key=lambda item: item[0])
        acc = 0.0
        for level, dt in items:
            acc += dt
            if acc >= mark:
                return level
        return items[-1][0]

    def meter(self, rms: float, dt: float, speech: bool, threshold: float) -> float:
        """Level for the waveform. 0 when this frame is not speech.

        The bars are full at about 0.06, so the value stays under that. Height follows this
        frame against the recent speech peak, and a voice far above the floor can reach
        higher than one that only just clears it."""
        dt = 0.02 if dt != dt or dt <= 0 or dt == float("inf") else float(dt)
        if not speech or threshold <= 0 or rms != rms or rms <= 0:
            self.peak += (0.0 - self.peak) * (1.0 - math.exp(-dt / 0.8))
            return 0.0
        if rms >= self.peak:
            self.peak = rms
        else:
            self.peak += (rms - self.peak) * (1.0 - math.exp(-dt / 0.35))
        loud = min(1.0, math.log(max(rms / threshold, 1.0), 2) / 5.0)
        shape = min(1.0, rms / self.peak)
        full = 0.016 + 0.040 * loud
        return 0.008 + (full - 0.008) * shape


class Utterances:
    """Pauses in a growing 16 kHz int16 recording.

    A pause is 0.8 s quieter than speech after at least 0.16 s of speech, unless the dictation
    asked for another pause (`set_pause`). Speech is a frame about 10 dB above the noise floor
    of the last two seconds (`SpeechGate`), so a night whisper still counts and a noisy room
    does not hold the phrase open. A single word is enough. Shorter than that stays buffered,
    so a click is not a phrase, and saying the word again used to send both copies at once.
    That silence is the moment the words so far can go to the phone, so a pause is also when
    you can type. The quiet stretch is consumed with the phrase, and the next phrase starts
    after it. The final `result` still transcribes the whole recording in one pass; these
    slices are only the live text.
    """

    FRAME = 320           # 20 ms
    PAUSE_SECONDS = 0.8
    PAUSE_FRAMES = 40     # 0.8 s, the default
    MIN_FRAMES = 8        # 0.16 s: one short word, not a click
    TRAIL = 1600          # 0.1 s kept after the last loud frame, so the last word is not cut

    def __init__(self, pause: float = PAUSE_SECONDS) -> None:
        self.pcm = bytearray()
        self.scanned = 0
        self.gate_at = 0
        self.committed = 0
        self.voiced = 0
        self.quiet = 0
        self.last_voice = 0
        self.armed = False
        # A phrase was heard at some point (speech, then a pause): the recording has speech, even
        # if steady sound later raises its floor over the voice.
        self.spoke = False
        self.held_at = 0
        self.peeked = 0
        self.levels: list[float] = []  # every 20 ms frame of the recording, from sample 0
        self.gate = SpeechGate()
        self.speech_threshold = SpeechGate.MIN_RMS
        self.pause_frames = self.PAUSE_FRAMES
        self.set_pause(pause)

    def set_pause(self, seconds: float) -> None:
        """How long a silence must last before the phrase so far is sent. Kept inside 0.2–3 s."""
        try:
            seconds = float(seconds)
        except (TypeError, ValueError):
            seconds = self.PAUSE_SECONDS
        if seconds != seconds or seconds in (float("inf"), float("-inf")):  # NaN or infinite
            seconds = self.PAUSE_SECONDS
        seconds = min(3.0, max(0.2, seconds))
        self.pause_frames = max(1, round(seconds / (self.FRAME / RATE)))
        if not self.armed and self._ready():
            self.armed = True
        self.spoke = self.spoke or self.armed

    def _ready(self) -> bool:
        return self.voiced >= self.MIN_FRAMES and self.quiet >= self.pause_frames

    def floor(self) -> float:
        """The Mac's speech threshold (`SpeechActivity.swift`): 3× the recording's quiet tenth
        (10th percentile of its 20 ms frames), at least −60 dBFS. A phrase is measured against
        the whole recording so far: a slice alone has its floor inside the speech. Until two
        seconds have been heard the rest counts as silence, as in `SpeechGate`."""
        return recording_floor(np.asarray(self.levels, dtype=np.float64))

    def add(self, data: bytes) -> bool:
        """Append samples. True when a phrase just became ready."""
        if not data:
            return False
        was = self.armed
        self.pcm += data
        frame = self.FRAME
        have = len(self.levels) * frame
        total = len(self.pcm) // 2
        if total - have >= frame:
            usable = (total - have) // frame * frame
            samples = pcm_audio(self.pcm, have, have + usable, dtype=np.float64)
            self.levels.extend(np.sqrt(np.mean(np.square(samples.reshape(-1, frame)), axis=1)).tolist())
        self._scan()
        self.spoke = self.spoke or self.armed
        return self.armed and not was

    def peek(self) -> tuple[np.ndarray, int] | None:
        """The phrase that just paused, and how many samples (including the pause) it consumes.
        Disarms. The caller commits only after the transcription succeeds."""
        if not self.armed:
            return None
        self.armed = False
        total = len(self.pcm) // 2
        end = min(self.last_voice + self.TRAIL, total)
        self.peeked = end
        if end <= self.committed:
            self.committed = total
            self._reset(total)
            return None
        return pcm_audio(self.pcm, self.committed, end), total

    def hold(self) -> None:
        """Keep the phrase just peeked for the next one: it was too little to send alone (the Mac
        transcribes such a part with the audio around it). New speech and a new pause are needed
        before the next phrase, which then starts where this one did. Audio after the held
        phrase (some arrived during its transcription) is scanned again, as after `commit`."""
        at = max(self.committed, self.peeked)
        self.armed = False
        self.voiced = 0
        self.quiet = 0
        self.held_at = at
        self.scanned = at
        self._scan()

    def commit(self, consumed: int) -> None:
        """The phrase up to `consumed` is sent. Audio that arrived during the transcription is
        scanned again, so a pause in that stretch is not lost and not counted twice."""
        if consumed < self.committed:
            return
        self.committed = consumed
        self._reset(consumed)

    def tail(self) -> np.ndarray:
        """Samples after the last committed phrase."""
        return pcm_audio(self.pcm, self.committed)

    def _reset(self, at: int) -> None:
        self.scanned = at
        self.held_at = at
        self.voiced = 0
        self.quiet = 0
        self.last_voice = at
        self.armed = False
        self._scan()

    def _scan(self) -> None:
        total = len(self.pcm) // 2
        frame = self.FRAME
        while self.scanned + frame <= total:
            start = self.scanned * 2
            samples = np.frombuffer(self.pcm, dtype="<i2", count=frame, offset=start)
            rms = float(np.sqrt(np.mean(samples.astype(np.float32) ** 2))) / 32768
            self.scanned += frame
            if self.scanned > self.gate_at:
                speech, threshold = self.gate.observe(rms, frame / RATE)
                self.gate_at = self.scanned
                # The floor just caught up with sustained noise. Recount against it, or the
                # noise that looked like speech while the floor was still learning becomes a phrase.
                jumped = threshold > self.speech_threshold * 1.5 and not speech
                self.speech_threshold = threshold
                if jumped:
                    self._reclassify(threshold)
                    continue
            else:
                speech = rms >= self.speech_threshold
            if speech:
                self.voiced += 1
                self.quiet = 0
                self.last_voice = self.scanned
            else:
                self.quiet += 1
                if not self.armed and self._ready():
                    self.armed = True

    def _reclassify(self, threshold: float) -> None:
        """Count the open window again against a floor that just rose."""
        frame = self.FRAME
        frames = self.gate.frames
        end = self.gate_at - frame * len(frames)
        voiced = 0
        quiet = 0
        last = self.last_voice if self.held_at > self.committed else self.committed
        since = max(self.committed, self.held_at)  # a held phrase does not count twice
        for rms, _dt in frames:
            end += frame
            if end <= since:
                continue
            if rms >= threshold:
                voiced += 1
                quiet = 0
                last = end
            else:
                quiet += 1
        self.voiced = voiced
        self.quiet = quiet
        self.last_voice = last
        self.armed = self._ready()


# The Mac's minimum speech (`SpeechActivity.minimumSpeech`): less than this is no speech at all.
MIN_SPEECH = 0.15
# A phrase whose whole text is one word or a closing, heard in under this much speech, is
# not sent alone (the Mac transcribes a tail with under 1 s of speech together with the audio
# before it: Cohere writes "Thank you." for a breath or a click heard on its own).
SHORT_SPEECH = 1.0


def recording_floor(levels: np.ndarray) -> float:
    """The Mac's threshold (`SpeechActivity.swift`) for 20 ms frame `levels`: 3× their 10th
    percentile, at least −60 dBFS. A clip under two seconds counts the rest as silence, as
    `SpeechGate` does, so a tight upload of one word is not measured against itself."""
    seed = max(0, round(SpeechGate.WINDOW * RATE / Utterances.FRAME) - levels.size)
    if levels.size == 0:
        return SpeechGate.MIN_RMS
    if seed:
        levels = np.concatenate([np.zeros(seed), levels])
    return max(SpeechGate.MIN_RMS, float(np.percentile(levels, 10)) * SpeechGate.RATIO)


def has_speech(audio: np.ndarray, threshold: float | None = None) -> bool:
    """The Mac's energy gate (`SpeechActivity.hasSpeech`): at least 0.15 s above the threshold,
    by default the clip's own floor. Audio without it never reaches Cohere."""
    if threshold is None:
        threshold = recording_floor(_frame_rms(audio))
    return speech_seconds(audio, threshold) >= MIN_SPEECH


def lone_word(text: str) -> bool:
    """The whole text is one word or one closing ("Thank you.", "Shalom.", "Bye.")."""
    words = _words(text)
    return len(words) == 1 or (len(words) > 1 and _closing_length(words) == len(words))


def speech_seconds(audio: np.ndarray, threshold: float = SpeechGate.MIN_RMS) -> float:
    """How much of `audio` is speech at `threshold`. The tail is transcribed only when this is
    real speech, so the quiet after the last phrase does not become a second phrase."""
    rms = _frame_rms(audio)
    if rms.size == 0:
        return 0.0
    return float(np.count_nonzero(rms >= threshold) * Utterances.FRAME) / RATE


# Closings Cohere and Whisper write for a breath or the quiet after a sentence.
# Measured on Cohere: "Thank you.", "Dank u wel.",
# "Doei!", "...opnieuw...", and "you" for a breath. Whisper's silence set adds the subtitle
# lines ("thanks for watching", "bye", "subscribe"). Longest first.
# A bare "you" is not listed: it is a normal last word, and the breath that becomes "you"
# is already covered when the line is "thank you".
_CLOSINGS = (
    ("subtitles", "by", "the", "amara", "org", "community"),
    ("don", "t", "forget", "to", "subscribe"),
    ("see", "you", "in", "the", "next", "video"),
    ("thank", "you", "for", "watching"),
    ("thanks", "for", "watching"),
    ("thank", "you", "very", "much"),
    ("thanks", "for", "listening"),
    ("bedankt", "voor", "het", "kijken"),
    ("see", "you", "next", "time"),
    ("like", "and", "subscribe"),
    ("please", "subscribe"),
    ("dank", "u", "wel"),
    ("dank", "je", "wel"),
    ("dankje", "wel"),
    ("thank", "you"),
    ("dankjewel",),
    ("dank", "u"),
    ("dank", "je"),
    ("goodbye",),
    ("bye", "bye"),
    ("tot", "ziens"),
    ("bedankt",),
    ("doei", "doei"),
    ("thanks",),
    ("doei",),
    ("opnieuw",),
    ("bye",),
)
# The ending was not said when it is this much quieter than the speech before it.
_QUIET_ENDING = 0.4


def _frame_rms(audio: np.ndarray) -> np.ndarray:
    frame = Utterances.FRAME
    if audio.size < frame:
        return np.zeros(0, dtype=np.float64)
    usable = audio.size - (audio.size % frame)
    return np.sqrt(np.mean(np.square(audio[:usable].reshape(-1, frame)), axis=1))


def _words(text: str) -> list[str]:
    return re.findall(r"[^\W_]+", text.casefold())


def _closing_length(words: list[str]) -> int:
    """How many words at the end are a closing phrase. 0 when there is none."""
    for phrase in _CLOSINGS:
        n = len(phrase)
        if n <= len(words) and words[-n:] == list(phrase):
            return n
    return 0


def _strip_words(text: str, count: int) -> str:
    found = list(re.finditer(r"[^\W_]+", text))
    if count <= 0 or count > len(found):
        return text.strip()
    if count == len(found):
        return ""
    # Keep the sentence's own stop. Drop marks that only belonged to the closing ("...opnieuw...").
    kept = text[:found[-count].start()].rstrip()
    return re.sub(r"([.!?…])(?:\s*[.!?…])+$", r"\1", kept)


def _ending_levels(audio: np.ndarray) -> tuple[float | None, float | None]:
    """Median loudness of the speech before the last gap, and of the speech after it.

    None when the clip is one run, so a dictation that is only "thank you" is not an ending
    stuck on after something else. The floor is the clip's own quiet tenth, at least −60 dBFS.
    """
    rms = _frame_rms(audio)
    if rms.size == 0:
        return None, None
    floor = max(SpeechGate.MIN_RMS, float(np.percentile(rms, 10)) * SpeechGate.RATIO)
    speech = rms >= floor
    if not speech.any():
        return None, None
    last = int(np.flatnonzero(speech)[-1])
    start = last
    while start > 0 and speech[start - 1]:
        start -= 1
    gap = start - 1
    while gap >= 0 and not speech[gap]:
        gap -= 1
    if gap < 0:
        return None, None
    earlier = rms[:gap + 1]
    earlier = earlier[earlier >= floor]
    ending = rms[start:last + 1]
    if earlier.size == 0 or ending.size == 0:
        return None, None
    return float(np.median(earlier)), float(np.median(ending))


def drop_unsaid_closing(text: str, audio: np.ndarray) -> str:
    """Drop a trailing closing when that ending is much quieter than the speech before it.
    A closing said at the same loudness stays, and so does a dictation that is only that closing.
    `audio` is the whole recording, even when `text` is only the tail."""
    words = _words(text)
    count = _closing_length(words)
    if count == 0:
        return text
    # A silent clip has no earlier/ending runs to compare. A click or breath shorter
    # than the existing 150 ms tail gate is also not evidence for a whole closing.
    voiced = speech_seconds(audio)
    if voiced == 0 or (count == len(words) and voiced < 0.15):
        return _strip_words(text, count)
    earlier, ending = _ending_levels(audio)
    if earlier is None or ending is None or ending >= earlier * _QUIET_ENDING:
        return text
    return _strip_words(text, count)


# WAV sample formats that libsndfile and ffmpeg turn into the same float32 values (test_wav_decode.py).
WAV_SUBTYPES = ("PCM_16",)


def wav_data_bytes(data: bytes) -> int | None:
    """How many bytes of samples a WAV's header says it has. None when the file is not exactly
    its chunks: no samples named, more than the file holds (a streamed WAV says 0 or
    0xFFFFFFFF, a cut-off one too many), or bytes left over that are no chunk. Readers differ on
    such files, so ffmpeg alone reads them."""
    at, samples = 12, None
    while at + 8 <= len(data):
        size = int.from_bytes(data[at + 4:at + 8], "little")
        if data[at:at + 4] == b"data":
            if samples is not None:
                return None
            samples = size
        at += 8 + size + (size & 1)
    # A last chunk of odd length may go without its padding byte.
    return samples if at in (len(data), len(data) + 1) else None


def decode_wav(data: bytes) -> np.ndarray | None:
    """A 16 kHz mono 16-bit PCM WAV (what Operator's iPhone app uploads) → float32, read in
    process by libsndfile: the samples ffmpeg gives, without starting ffmpeg (about 70 ms).
    None for anything else, which goes to ffmpeg: another rate or channel count (ffmpeg
    resamples and mixes), another sample format or container, a header whose length is not the
    file's (a streamed or cut-off WAV), or a file libsndfile does not read."""
    if len(data) < 44 or data[:4] != b"RIFF" or data[8:12] != b"WAVE":
        return None
    try:
        import soundfile
        with soundfile.SoundFile(io.BytesIO(data)) as f:
            if f.format != "WAV" or f.subtype not in WAV_SUBTYPES or f.samplerate != RATE or f.channels != 1:
                return None
            frames = f.frames
            if frames <= 0 or wav_data_bytes(data) != 2 * frames:
                return None
            audio = f.read(dtype="float32", always_2d=False)
    except Exception:
        return None
    return audio if audio.shape == (frames,) else None


def decode(data: bytes) -> np.ndarray:
    """Any audio ffmpeg reads → 16 kHz mono float32. A plain 16 kHz mono 16-bit WAV is read
    directly (`decode_wav`). The rest goes through ffmpeg, from a file, not a pipe: MP4/M4A
    (iPhone recordings) needs seeking."""
    audio = decode_wav(data)
    if audio is None:
        with tempfile.NamedTemporaryFile(suffix=".audio") as f:
            f.write(data)
            f.flush()
            run = subprocess.run(["ffmpeg", "-nostdin", "-hide_banner", "-loglevel", "error", "-i", f.name, "-ac", "1", "-ar", str(RATE), "-t", str(MAX_STREAM_SECONDS + 1 / RATE), "-f", "f32le", "pipe:1"],
                                 capture_output=True, timeout=60)
        if run.returncode != 0:
            raise ValueError(run.stderr.decode(errors="replace").strip() or "ffmpeg could not read the audio")
        audio = np.frombuffer(run.stdout, dtype="<f4")
    if audio.size > MAX_STREAM_SECONDS * RATE:
        raise ValueError(f"audio exceeds {MAX_STREAM_SECONDS} seconds")
    return audio


def decode_upload(upload) -> np.ndarray:
    return decode(upload.read())


def app(server) -> web.Application:
    open_access = env("OPERATOR_SERVER_OPENAI_AUTH", "on") == "off"

    async def authorized(request: web.Request):
        """The request's client or signed-in device; True without one when OPERATOR_SERVER_OPENAI_AUTH=off; else None."""
        client = await server.identify(request.headers.get("Authorization", ""))
        return client or (True if open_access else None)

    def count(client, address: str | None, duration: float) -> None:
        if client is not True:
            server.seen(client, address, request=True, audio_seconds=duration, dictation=True)

    def remember(client, text: str, language: str, duration: float, seconds: float) -> None:
        if isinstance(client, DeviceClient) and server.platform is not None:
            server.platform.add_transcript(client.device_id, text, language=language,
                                           audio_seconds=duration, transcription_seconds=seconds)

    def error(status: int, message: str) -> web.Response:
        return web.json_response({"error": {"message": message}}, status=status)

    def cleanup_enabled(client, value=None) -> bool:
        # Signed-in devices get Operator cleanup. Other API clients retain raw transcription
        # unless they explicitly opt in; the Mac model-call WebSocket is unaffected.
        if value is None:
            return isinstance(client, DeviceClient)
        if value is True or value in ("true", "1"):
            return True
        if value is False or value in ("false", "0"):
            return False
        raise ValueError("cleanup must be true or false")

    def punctuation_enabled(value) -> bool:
        # Spoken punctuation ("base colon 5" → base:5, "feature slash login" → feature/login,
        # "0 dot 5 dot 6" → 0.5.6): on unless the app asks otherwise (Operator's iPhone app:
        # Settings → Spoken punctuation sends false when it is off).
        if value is None:
            return True
        if value is True or value in ("true", "1"):
            return True
        if value is False or value in ("false", "0"):
            return False
        raise ValueError("punctuation must be true or false")

    def cleanup_settings(client, punctuation: bool = True) -> mobile_cleanup.Settings:
        # Never merge owners or infer an account from a device name. App-scoped Mac words
        # have no reliable iOS destination mapping and remain excluded, like iOS DictionaryStore.
        # All of them reach the Dictionary proposals and the guard; the Reference line takes 60
        # (mobile_cleanup.Settings, as the Mac).
        terms = [row['word'] for row in words.list(owner_for(words, client)) if not row['apps']][:dictionary.STORED_LIMIT]
        return mobile_cleanup.Settings(terms, profanity=mobile_cleanup.PROFANITY, spoken_punctuation=punctuation)

    async def polish(text, language, settings, before='', cache=None, cancelled=None):
        if settings is None or not text.strip():
            return text, 0.0
        return await server.run(mobile_cleanup.clean, server.models, text, language, settings, before, cache, cancelled)

    def finish(text, language, settings):
        return mobile_cleanup.finish(text, True, language, settings) if settings is not None else text

    def layout_enabled(value) -> bool:
        # Paragraphs and lists only when the app asks (Operator's iPhone app: Settings → Paragraphs
        # and lists, by the app it types into); off for every other client.
        if value is None:
            return False
        if value is True or value in ("true", "1"):
            return True
        if value is False or value in ("false", "0"):
            return False
        raise ValueError("layout must be true or false")

    def layout_style(value) -> str:
        # "note" for the notes dictated in Operator (eager lists), "message" (the default, the
        # Mac's conservative layout) for text typed into other apps.
        if value is None or value == "":
            return "message"
        if value in mobile_layout.STYLES:
            return value
        raise ValueError("style must be note or message")

    async def lay(text, language, enabled, before='', style='message', cache=None, cancelled=None):
        """`text` laid out, the seconds it took, and whether the layout changed it."""
        if not enabled or not text.strip():
            return text, 0.0, False
        laid, seconds = await server.run(mobile_layout.lay, server.models, text, language, before, style, cache, cancelled)
        return laid, seconds, laid.strip() != text.strip()

    async def transcriptions(request: web.Request) -> web.Response:
        client = await authorized(request)
        if client is None:
            return error(401, "wrong, revoked or missing API key (an Operator server client token)")
        form = await request.post()
        try:
            cleanup = cleanup_enabled(client, form.get('cleanup'))
            layout = cleanup and layout_enabled(form.get('layout'))
            style = layout_style(form.get('style'))
            punctuation = punctuation_enabled(form.get('punctuation'))
        except ValueError as exc:
            return error(400, str(exc))
        settings = cleanup_settings(client, punctuation) if cleanup else None
        upload = form.get("file")
        if upload is None or not hasattr(upload, "file"):
            return error(400, "multipart field 'file' is missing")
        response_format = str(form.get("response_format") or "json")
        if response_format not in ("json", "text", "verbose_json"):
            return error(400, f"response_format {response_format!r} is not supported (json, text, verbose_json)")
        try:
            audio = await asyncio.get_running_loop().run_in_executor(None, decode_upload, upload.file)
        except Exception as e:
            log(f"openai: could not decode the audio: {e}")
            return error(400, f"could not decode the audio: {e}")
        if not has_speech(audio):
            text, language, seconds = "", str(form.get("language") or "en"), 0.0
        else:
            (text, language), seconds = await server.run(server.models.transcribe_auto, audio, str(form.get("language") or "") or None)
            kept = drop_unsaid_closing(text or "", audio)
            if kept != (text or ""):
                log("openai: dropped an unsaid closing")
            text = kept
        text, cleanup_seconds = await polish(text, language, settings)
        seconds += cleanup_seconds
        text, layout_seconds, laid = await lay(text, language, layout, style=style)
        seconds += layout_seconds
        text = finish(text, language, settings)
        duration = audio.size / RATE
        count(client, request.remote, duration)
        remember(client, text, language, duration, seconds)
        log(f"openai: {duration:.1f} s of audio, {language}, {seconds * 1000:.0f} ms" + layout_note(layout, laid, style))
        # "layout": whether the layout changed the text; "layoutRequested": whether it ran.
        if response_format == "text":
            return web.Response(text=text, content_type="text/plain")
        if response_format == "verbose_json":
            return web.json_response({"task": "transcribe", "language": language, "duration": duration, "text": text, "segments": [],
                                      "layout": laid, "layoutRequested": layout})
        return web.json_response({"text": text, "layout": laid, "layoutRequested": layout})

    def layout_note(requested, laid, style):
        if not requested:
            return ""
        return f", {style} layout " + ("changed the text" if laid else "left the text as it was")

    async def layout_route(request: web.Request) -> web.Response:
        """`POST /v1/layout` `{"text", "context"?, "language"?, "style"?}`: `text` laid out in paragraphs and
        lists after `context`, text already typed that stays as it is (read-only, as the stream's
        tail has the streamed phrases). The app's upload recovery uses it: after a failed stream,
        the whole recording is transcribed again, and only what follows the phrases the keyboard
        typed may be laid out. With the cleanup off for the client the text comes back as it is.
        The answer carries `"layout"` (the layout changed the text) and `"layoutRequested"` (it ran)."""
        client = await authorized(request)
        if client is None:
            return error(401, "wrong, revoked or missing API key (an Operator server client token)")
        try:
            body = await request.json()
        except Exception:
            return error(400, "the body must be JSON")
        text = body.get("text") if isinstance(body, dict) else None
        context = body.get("context", "") if isinstance(body, dict) else None
        if not isinstance(text, str) or not isinstance(context, str) or len(text) + len(context) > 200_000:
            return error(400, "text (and context) must be strings")
        language = str(body.get("language") or "en")
        try:
            style = layout_style(body.get("style"))
            punctuation = punctuation_enabled(body.get("punctuation"))
        except ValueError as exc:
            return error(400, str(exc))
        enabled = cleanup_enabled(client)
        settings = cleanup_settings(client, punctuation) if enabled else None
        result, seconds, laid = await lay(text, language, enabled, context, style)
        result = finish(result, language, settings)
        if enabled:
            log(f"openai: {len(text)} chars after {len(context)} typed, {seconds * 1000:.0f} ms" + layout_note(True, laid, style))
        return web.json_response({"text": result, "language": language, "layout": laid, "layoutRequested": enabled})

    async def models(request: web.Request) -> web.Response:
        if await authorized(request) is None:
            return error(401, "wrong, revoked or missing API key (an Operator server client token)")
        return web.json_response({"object": "list", "data": [{"id": "cohere-transcribe", "object": "model", "owned_by": "operator-server"}]})

    async def stream(request: web.Request) -> web.StreamResponse:
        client = await authorized(request)
        if client is None:
            return error(401, "wrong, revoked or missing token (an Operator server client token)")
        socket = web.WebSocketResponse(heartbeat=20, max_msg_size=4 << 20)
        await socket.prepare(request)
        utterances = Utterances()
        # One dictation at a time per user (server.Dictations), held from the first partial until
        # the result, as on the WebSocket port. Audio keeps arriving while the turn is waited for.
        user = None if client is True else user_key(client)
        holding = False
        ended = False
        # The stream is over for the app (see `watch` and `answer`): no model call is started
        # for it any more, and one that runs ends at its next chunk, sentence or layout window.
        left = False
        seq = 0
        known: str | None = None
        partial_task: asyncio.Task | None = None
        watcher: asyncio.Task | None = None
        cleanup = cleanup_enabled(client)
        layout = False
        style = 'message'
        punctuation = True
        settings = None
        earlier = ''
        # `live: false` (Stream text off, and notes): the app types or saves the
        # whole-recording text, so no phrase is cut, and there is no early tail.
        live = True
        # A held phrase had words (a lone word waiting for more speech): it is transcribed at the
        # stop whatever the floor, so it is never lost.
        held_words = False

        async def answer(**fields) -> None:
            """The last message (none: only close), then close."""
            nonlocal ended, left
            ended = True
            # Before the close: it waits for the app's own close frame, and a model call still
            # running for this stream must not go on meanwhile.
            left = True
            if fields.get("type") == "error" and fields.get("code") != "failed":  # failures are logged with their cause
                log(f"stream: {fields.get('code')}: {fields.get('message')} ({len(utterances.pcm) / 2 / RATE:.1f} s of audio)")
            if socket.closed:
                return  # the app left (cancelled, or uploads the recording instead)
            try:
                if fields:
                    await socket.send_str(json.dumps(fields))
                await socket.close()
            except ConnectionError:
                pass

        async def send(**fields) -> None:
            """A message that does not end the stream (the early `tail`)."""
            if socket.closed:
                return
            try:
                await socket.send_str(json.dumps(fields))
            except ConnectionError:
                pass

        def gone() -> bool:
            """The app left: its close frame, or a dropped connection (aiohttp leaves `closed`
            False until the socket is read again, so the transport is checked too)."""
            transport = request.transport
            return left or socket.closed or transport is None or transport.is_closing()

        async def hold() -> None:
            nonlocal holding
            if user is None or holding:
                return
            await server.dictations.enter(user, socket, "stream")
            holding = True

        def touch() -> None:
            if holding and user is not None:
                server.dictations.touch(user, socket, "stream")

        async def transcribe(audio: np.ndarray, language: str | None, threshold: float | None = None, heard: bool = False,
                             session=None):
            """Cohere on `audio`, or empty text without speech: at least 0.15 s above the
            recording's floor (`threshold`; by default the clip's own), as on the Mac. `heard`:
            speech was already heard in it, so the floor is not asked again (steady sound after
            the voice can raise it over the voice). `session`: the whole recording's earlier
            passes on this stream (`whole_pass`). A live phrase, a tail and a live stream's
            whole recording have none to use again; they get a session of their own, for its
            other half: Cohere asks it before each 35 s chunk whether the stream is over."""
            await hold()
            touch()
            if not heard and not has_speech(audio, threshold):
                return ("", language or "en"), 0.0
            if session is None and new_session is not None:
                session = new_session(lambda: left)
            if session is None:
                return await server.run(server.models.transcribe_auto, audio, language)
            return await server.run(server.models.transcribe_auto, audio, language, "clean", session)

        # What this socket's pauses prepared, for its next pass over the whole recording. Nothing
        # here is shared with another stream, a partial phrase or a tail (other audio, other
        # context). Dictionary, layout and punctuation are fixed before the first sample. Each
        # entry is used again only for the exact input it was made from:
        # - `recognition`, `polished`: the last pass's text, for the same number of samples (the
        #   buffer only grows: even a few more samples may hold a quiet word) and language.
        # - `chunks`: Cohere's work per 35 s chunk (models.TranscribeSession): a complete chunk
        #   with the same samples, language and limits is not decoded again; the last chunk's
        #   tokens are only a draft, checked token by token against the final audio.
        # - `sentences`, `layouts`: the cleanup's sentences and the layout's model calls by
        #   their exact input.
        # `recognition` and `polished` end with the seconds their work took, so a result made of
        # prepared work still reports its processing time (to the app and the transcript history).
        recognition: tuple[int, str | None, str, str, float] | None = None
        polished: tuple[str, str, str, bool, float] | None = None
        sentences: mobile_cleanup.SentenceCache = {}
        layouts: mobile_layout.LayoutCache = {}
        stopping = False
        # The pause pass in flight covers this many samples (None: none runs). `obsolete`: the
        # stop came with other audio or another language, so that pass's remaining model calls
        # are dropped: the call in flight ends at its next chunk, sentence or layout window
        # (what it finished stays prepared for the stop). `left` (above): the stream ended
        # (cancelled, an error, the app gone), which drops any pass's remaining calls the same
        # way, the stop's own too.
        preparing_samples: int | None = None
        obsolete = False
        new_session = getattr(server.models, "transcribe_session", None)
        chunks = new_session(lambda: obsolete or left) if new_session is not None else None

        async def watch() -> None:
            """During the stop nobody reads the socket, so a close frame would go unseen until
            the result is sent. The app sends nothing after its stop but its leaving (a close,
            a lost connection, a cancel): this reads for that and sets `left` at once."""
            nonlocal left
            while not left:
                try:
                    message = await socket.receive()
                except Exception:
                    left = True  # the socket cannot be read any more
                    return
                if message.type in (web.WSMsgType.CLOSE, web.WSMsgType.CLOSING, web.WSMsgType.CLOSED, web.WSMsgType.ERROR):
                    left = True
                elif message.type == web.WSMsgType.TEXT:
                    try:
                        left = json.loads(message.data).get("type") == "cancel"
                    except (ValueError, AttributeError):
                        pass

        async def whole_pass(audio: np.ndarray, requested: str | None, preparing: bool = False):
            nonlocal recognition, polished
            seconds = 0.0
            cancelled = (lambda: obsolete or left) if preparing else (lambda: left)
            if gone():
                raise Gone()
            # The buffer is append-only. Even a few extra samples may contain a quiet word.
            if recognition is not None and recognition[:2] == (audio.size, requested):
                _, _, source, language, seconds = recognition
            else:
                (raw, language), seconds = await transcribe(
                    audio, requested, heard=seq > 0 or held_words or utterances.spoke, session=None if live else chunks)
                raw = (raw or "").strip()
                source = drop_unsaid_closing(raw, audio)
                if source != raw:
                    log("stream: dropped an unsaid closing")
                recognition = (audio.size, requested, source, language, seconds)
            if gone():
                raise Gone()
            if polished is not None and polished[:2] == (source, language):
                return polished[2], language, polished[3], seconds + polished[4]
            if preparing and obsolete:
                return
            cache = None if live else sentences
            text, cleanup_seconds = await polish(source, language, settings, cache=cache, cancelled=cancelled)
            if gone():
                raise Gone()
            if preparing and obsolete:
                return
            text, layout_seconds, laid = await lay(text, language, layout, style=style, cache=None if live else layouts, cancelled=cancelled)
            if gone():
                # The app left during the last model call (none follows that could end the pass):
                # no result is sent and nothing goes to the transcript history.
                raise Gone()
            text = finish(text, language, settings)
            polished = (source, language, text, laid, cleanup_seconds + layout_seconds)
            return text, language, laid, seconds + cleanup_seconds + layout_seconds

        async def prepare_pause() -> None:
            # A pass over the whole recording at a pause, so the stop finds its work done. It
            # never publishes text and never fixes the language. On a long note only the last
            # 35 s chunk, the new sentences and the layout windows after them reach the models.
            nonlocal preparing_samples
            while utterances.armed and not stopping and not gone():
                samples = len(utterances.pcm) // 2
                # Advance only the pause detector. The complete PCM remains available at Stop.
                utterances.commit(samples)
                preparing_samples = samples
                try:
                    await whole_pass(pcm_audio(utterances.pcm, 0, samples), known, preparing=True)
                except (Gone, Cancelled):
                    return
                except Exception as exc:
                    # Optional work cannot prevent the final pass or expose private text in logs.
                    log(f"stream: pause preparation failed ({type(exc).__name__})")
                    return
                finally:
                    preparing_samples = None

        async def emit_partials() -> None:
            """Send every phrase that has paused. One task at a time; audio that arrives during a
            transcription is scanned when that phrase is committed."""
            nonlocal seq, known, earlier, held_words
            while True:
                item = utterances.peek()
                if item is None:
                    return
                audio, consumed = item
                start = utterances.committed
                try:
                    # Measured on the samples that are transcribed, against the recording's floor.
                    floor = utterances.floor()
                    voiced = speech_seconds(audio, floor)
                    # Speech since the last held part: held breaths add up, but are no evidence.
                    fresh = speech_seconds(audio[max(0, utterances.held_at - start):], floor)
                    (text, found), seconds = await transcribe(audio, known, floor)
                    text = drop_unsaid_closing((text or '').strip(), audio)
                    # Too little to send alone: no speech, or one word or a closing ("Thank you.",
                    # "Bye.", "Shalom.") in under 1 s of new speech, which is what Cohere writes for
                    # a breath. The audio joins the next phrase (or the tail), as on the Mac,
                    # so a short word that was said still arrives, with context.
                    if voiced < MIN_SPEECH or not text or (lone_word(text) and fresh < SHORT_SPEECH):
                        if text:
                            held_words = True
                            log(f"stream: held a short phrase for the next one ({audio.size / RATE:.1f} s, {voiced:.2f} s of speech)")
                        utterances.hold()
                        continue
                    known = found
                    text, cleanup_seconds = await polish(text, known, settings, earlier)
                    seconds += cleanup_seconds
                except Exception as e:
                    log(f"stream: partial failed: {e}")
                    utterances.quiet = 0  # the same pause must not spin; the words stay for the tail
                    return
                utterances.commit(consumed)
                held_words = False  # the held part was sent with this phrase
                text = (text or "").strip()
                if not text or socket.closed:
                    continue
                earlier = ' '.join((earlier + ' ' + text).split()[-60:])
                seq += 1
                log(f"stream: partial {seq} ({audio.size / RATE:.1f} s, {seconds * 1000:.0f} ms)")
                try:
                    await socket.send_str(json.dumps({"type": "partial", "text": finish(text, known, settings), "language": known, "seq": seq,
                                                      "samples": consumed}))
                except ConnectionError:
                    return

        def schedule() -> None:
            nonlocal partial_task
            if partial_task is not None and not partial_task.done():
                return
            if live:
                partial_task = asyncio.create_task(emit_partials())
            elif settings is not None:
                partial_task = asyncio.create_task(prepare_pause())

        try:
            await socket.send_str(json.dumps({"type": "ready"}))
            async for message in socket:
                if message.type == web.WSMsgType.BINARY:
                    if cleanup and settings is None and message.data:
                        settings = cleanup_settings(client, punctuation)
                    if utterances.add(message.data):
                        schedule()
                    touch()
                    if len(utterances.pcm) > MAX_STREAM_SECONDS * RATE * 2:
                        await answer(type="error", code="too-long", message=f"a recording may last {MAX_STREAM_SECONDS // 60} minutes")
                        break
                    continue
                if message.type != web.WSMsgType.TEXT:
                    break
                try:
                    command = json.loads(message.data)
                    kind = command["type"]
                except (ValueError, KeyError, TypeError):
                    await answer(type="error", code="bad-request", message="expected JSON with a type")
                    break
                if kind == "start":
                    # A fixed language must apply to the live phrases too, before any audio.
                    if not utterances.pcm:
                        known = str(command.get("language") or "") or None
                        try:
                            cleanup = cleanup_enabled(client, command.get('cleanup'))
                            layout = cleanup and layout_enabled(command.get('layout'))
                            style = layout_style(command.get('style'))
                            punctuation = punctuation_enabled(command.get('punctuation'))
                        except ValueError as exc:
                            await answer(type='error', code='bad-request', message=str(exc))
                            break
                        live = command.get('live', True) is not False
                    was = utterances.armed
                    try:
                        pause = float(command.get("pause", Utterances.PAUSE_SECONDS))
                    except (TypeError, ValueError):
                        pause = Utterances.PAUSE_SECONDS
                    utterances.set_pause(pause)
                    log(f"stream: pause {utterances.pause_frames * Utterances.FRAME / RATE:.2f} s" + ("" if live else ", not live"))
                    if utterances.armed and not was:
                        schedule()
                    continue
                if kind == "cancel":
                    ended = True
                    left = True  # before the close, which waits for the app's close frame
                    await socket.close()
                    break
                if kind != "stop" or not isinstance(command.get("samples"), int):
                    await answer(type="error", code="bad-request", message="expected {type: stop, samples} or {type: cancel}")
                    break
                if len(utterances.pcm) % 2 or len(utterances.pcm) // 2 != command["samples"]:
                    await answer(type="error", code="audio-missing", message=f"{len(utterances.pcm) // 2} of {command['samples']} samples arrived")
                    break
                stopping = True
                watcher = asyncio.create_task(watch())
                asked = str(command.get("language") or "") or None
                if partial_task is not None and not partial_task.done():
                    # A pause pass over exactly this audio and language is the stop's own work:
                    # wait for it. Any other is obsolete: its model call in flight finishes, the
                    # rest is dropped, and the stop's pass uses what it left.
                    if not live and (preparing_samples != len(utterances.pcm) // 2 or asked not in (None, known)):
                        obsolete = True
                    await partial_task
                    obsolete = False
                if gone():
                    # The app left while the pause's work was awaited: nothing more is started.
                    ended = True
                    log(f"stream: the app left during the stop after {len(utterances.pcm) / 2 / RATE:.1f} s of audio; stopped early")
                    break
                if utterances.armed and live:
                    await emit_partials()
                # Only now: a live phrase that was still being transcribed sets `known`. The
                # stop's own language wins; else the phrases' (or the start's).
                language = asked or known
                whole = pcm_audio(utterances.pcm)
                seconds = 0.0
                tail_laid = False
                try:
                    if seq:
                        # Phrases were already typed: the keyboard types only the tail, so it goes
                        # out first, before the passes over the whole recording (which grow with
                        # its length). `known` is the phrases' language.
                        # Measured once, on the samples that are transcribed, against the
                        # recording's floor.
                        floor = utterances.floor()
                        tail_audio = utterances.tail()
                        if held_words or speech_seconds(tail_audio, floor) >= MIN_SPEECH:
                            (tail, language), seconds = await transcribe(tail_audio, language, floor, heard=held_words)
                            tail = (tail or "").strip()
                        else:
                            tail = ""  # nothing new after the last phrase
                        # A closing much quieter than the speech before it was not said.
                        tail = drop_unsaid_closing(tail, whole)
                        if gone():
                            raise Gone()
                        # The phrases already typed are read-only context for the cleanup and
                        # the layout (the keyboard cannot change them).
                        tail, cleanup_seconds = await polish(tail, language, settings, earlier)
                        seconds += cleanup_seconds
                        if gone():
                            raise Gone()
                        tail, layout_seconds, tail_laid = await lay(tail, language, layout, earlier, style)
                        seconds += layout_seconds
                        tail = finish(tail, language, settings)
                        log(f"stream: tail after {seq} partials, {seconds * 1000:.0f} ms")
                        await send(type="tail", tail=tail, language=language, partials=seq, seconds=seconds,
                                   layout=tail_laid, layoutRequested=layout)
                        if gone():
                            raise Gone()
                    text, language, laid, elapsed = await whole_pass(whole, language)
                    seconds += elapsed
                    # With no phrase yet, `tail` repeats `text` so a client that only appends the
                    # tail still gets the words.
                    if seq:
                        laid = laid or tail_laid
                    else:
                        tail = text
                except (Gone, Cancelled):
                    # The app left (cancelled, or uploads the recording instead): no more GPU work.
                    ended = True
                    log(f"stream: the app left during the stop after {len(utterances.pcm) / 2 / RATE:.1f} s of audio; stopped early")
                    break
                except Exception as e:
                    log(f"stream: transcription failed: {e}")
                    await answer(type="error", code="failed", message="the transcription failed")
                    break
                duration = whole.size / RATE
                count(client, request.remote, duration)
                log(f"stream: {duration:.1f} s of audio, {language}, {seconds * 1000:.0f} ms, {seq} partials" + layout_note(layout, laid, style))
                ended = True
                await send(type="result", text=text, language=language, duration=duration, seconds=seconds, tail=tail, partials=seq,
                           layout=laid, layoutRequested=layout)
                # After the answer is sent: the history write is a synchronous SQLite commit.
                remember(client, text, language, duration, seconds)
                await answer()
                break
        finally:
            # Every end (result, cancel, error, the app gone): a model call still running for
            # this stream ends at its next chunk, sentence or window instead of using the GPU
            # thread for work nobody reads.
            left = True
            if watcher is not None and not watcher.done():
                watcher.cancel()
            if partial_task is not None and not partial_task.done():
                partial_task.cancel()
                try:
                    await partial_task
                except (asyncio.CancelledError, Exception):
                    pass
            if holding and user is not None:
                server.dictations.leave(user, socket, "stream")
        if not ended:
            # The app went away mid-dictation (lost network, the app suspended or killed).
            log(f"stream: closed without a stop after {len(utterances.pcm) / 2 / RATE:.1f} s of audio ({socket.close_code})")
        return socket

    async def health(request: web.Request) -> web.Response:
        return web.Response(text="ok\n")

    application = web.Application(client_max_size=64 << 20)
    application.router.add_post("/v1/audio/transcriptions", transcriptions)
    application.router.add_post("/v1/layout", layout_route)
    application.router.add_get("/v1/models", models)
    application.router.add_get("/v1/stream", stream)
    application.router.add_get("/health", health)
    notes.add_routes(application, server, authorized, error)
    words = dictionary.add_routes(application, server, authorized, error)
    return application


async def start(server, host: str, port: int) -> web.AppRunner:
    runner = web.AppRunner(app(server), access_log=None)
    await runner.setup()
    await web.TCPSite(runner, host, port).start()
    log(f"OpenAI-compatible transcription on {host}:{port}")
    return runner
