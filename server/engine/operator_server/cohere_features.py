"""Cohere Transcribe's chunks and log-mel features, as its feature extractor makes them.

`chunk_spans` gives the sample ranges the extractor cuts long audio into, so each chunk can be
handled on its own: a recording over 35 s is cut at the quietest 0.1 s of each 35 s stretch's last
5 s. A chunk before the last depends only on samples up to its stretch's end, so it stays the
same while the recording grows (`Models.transcribe_auto` keeps such chunks per stream).

`GpuFeatures` is the extractor's arithmetic on the GPU: the same dither values (drawn on the CPU
with the extractor's seed), pre-emphasis, STFT, mel filters, log and normalization, in float32.
The values differ from the CPU's in the last bits (other FFT and matrix kernels), which bf16
rounds away in all but about 1 in 1,400 values; `OPERATOR_SERVER_MEL` (models.py) chooses.
"""
from __future__ import annotations

import numpy as np
import torch

RATE = 16000


def chunk_spans(audio: np.ndarray, extractor) -> list[tuple[int, int]]:
    """The (start, end) samples of the chunks `extractor` makes of `audio`."""
    total = len(audio)
    if total / extractor.sampling_rate <= max(0.0, extractor.max_audio_clip_s - extractor.overlap_chunk_second):
        return [(0, total)]
    size = max(1, int(round(extractor.max_audio_clip_s * extractor.sampling_rate)))
    context = max(1, int(round(extractor.overlap_chunk_second * extractor.sampling_rate)))
    if total <= size:
        return [(0, total)]
    wave = torch.from_numpy(np.ascontiguousarray(audio, dtype=np.float32))
    spans: list[tuple[int, int]] = []
    at = 0
    while at < total:
        if at + size >= total:
            spans.append((at, total))
            break
        start, end = max(at, at + size - context), min(at + size, total)
        split = at + size if end <= start else extractor._find_split_point_energy(wave, start, end)
        split = max(at + 1, min(split, total))
        spans.append((at, split))
        at = split
    return [(start, end) for start, end in spans if end > start]


class GpuFeatures:
    """One chunk's features on the GPU: ([1, frames + 1, mels] float32, [1, frames + 1] mask), the
    shapes the extractor returns for one chunk."""

    def __init__(self, extractor, device):
        from transformers.models.cohere_asr.feature_extraction_cohere_asr import EPSILON, LOG_ZERO_GUARD_VALUE
        self.extractor, self.device = extractor, device
        self.window = torch.hann_window(extractor.win_length, periodic=False, device=device)
        self.mel = extractor.mel_filters.to(device)
        self.guard, self.epsilon = LOG_ZERO_GUARD_VALUE, EPSILON

    @torch.inference_mode()
    def __call__(self, chunk: np.ndarray) -> tuple[torch.Tensor, torch.Tensor]:
        fe = self.extractor
        wave = torch.from_numpy(np.array(chunk, dtype=np.float32))
        n = wave.shape[0]
        if fe.dither > 0:
            # The extractor's own noise: a CPU generator seeded with the chunk's length.
            generator = torch.Generator()
            generator.manual_seed(n)
            wave += fe.dither * torch.randn(n, dtype=wave.dtype, generator=generator)
        w = wave.to(self.device, non_blocking=True)
        if fe.preemphasis is not None:
            w = torch.cat([w[:1], w[1:] - fe.preemphasis * w[:-1]])
        stft = torch.stft(w[None], fe.n_fft, hop_length=fe.hop_length, win_length=fe.win_length, window=self.window,
                          return_complex=True, pad_mode="constant")
        power = torch.view_as_real(stft)
        power = torch.sqrt(power.pow(2).sum(-1)).pow(2)
        spec = torch.log(self.mel @ power + self.guard).permute(0, 2, 1)
        length = (n + fe.n_fft // 2 * 2 - fe.n_fft) // fe.hop_length
        mask = torch.arange(spec.shape[1], device=self.device)[None] < length
        keep = mask.unsqueeze(-1)
        masked = spec * keep
        mean = (masked.sum(1) / length).unsqueeze(1)
        variance = ((masked - mean) ** 2 * keep).sum(1) / (length - 1)
        spec = (spec - mean) / (torch.sqrt(variance).unsqueeze(1) + self.epsilon) * keep
        return spec, mask.long()
