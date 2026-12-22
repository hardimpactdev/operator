# Speed measurements: origin/main against this branch

Measured on a GPU host (RTX PRO 4000 Blackwell, 24 GB) on 2026-12-14, in throwaway `operator-server:local`
containers on two CPU threads (as the live server has), with the code mounted read-only. The live
container was not touched. "main" is `origin/main` at `03c349a`.

The audio is 25 real dictations (2.5 s to 97 s, 10 English, 15 Dutch). Their text is private: the
scripts keep it in a folder outside the repository and print counts and times only.

## How to repeat it

```sh
server/engine/bench/sync.sh <gpu-host>       # the files git tracks (as they are here) and origin/main to the GPU host
ssh <gpu-host>
cd /var/tmp/op-server-verify                # or the folder given to sync.sh (then also OPV_ROOT for run.sh and test.sh)
./run.sh main 6 cohere_reference.py          # main's tokens and text per clip and pause (the parity reference)
./run.sh main 6 cohere_grid_reference.py     # the same for every 1 s prefix
./run.sh main 6 cohere.py && ./run.sh branch 7 cohere.py
./run.sh branch 7 cohere_grid.py             # every 1 s prefix against main; the tie guard's calibration
./run.sh main 1 wav.py && ./run.sh branch 1 wav.py
./run.sh main 8 gemma.py base && ./run.sh branch 8 gemma.py final clips corpus layout decide soak
./run.sh branch 8 gemma_calibrate.py         # the close-call guard's calibration
./run.sh main 8 stop_to_text.py final && ./run.sh branch 8 stop_to_text.py final
./test.sh branch gpu test_cohere_cuda.py     # one test file per container; `cpu` for the files without a GPU
```

`run.sh` refuses to start without enough free GPU memory, caps the process, and prints the card
memory the run took. Run one thing at a time: a second container on the host changes the times.
Cohere and Gemma do not fit together beside the live server, so they are measured in separate
containers. `stop_to_text.py` runs the real stream handler and the real Gemma, and replays Cohere:
the text main gave for exactly that audio, after a wait of the time that source tree's Cohere
took for that pass in `cohere.py`.

## What "the same output" means here

bf16 logits near 20 are 0.125 apart. On main, 1 Cohere decoder step in 600 has two equal best logits
and 1 in 60 a gap under 0.5 (6,861 steps). Which of two equal logits wins depends on the last bits of the sums before
them, and any pass of another shape (another padding, another batch, fused kernels) changes those
bits. So a change is only safe where a guard gives such a close call back to the pass main used:

| Change | Close calls | Measured against main |
| --- | --- | --- |
| Drafted decoding (Cohere verify passes) | Guarded: gap under 0.5 → the step graphs, replayed from the last position they decided | 25/25 clips, 95/95 pause passes, 568/569 passes of a pass-per-second stream (the one is the encoder item below). Without the guard 562/569. A verify pass's gap differs from the step graphs' by at most 0.375 over 22,282 positions; all 6 different tokens had a gap of 0.125 or less |
| One-pass rewrite (Gemma `tail`) | Guarded: gap under 1.0 → the passes from before decide that token | 25/25 clips (cleanup, both layouts, final text), 170/170 parity corpus, 35/35 and 35/35 layout eval. Without the guard 379/383 calls; the widest gap at a different token was 0.52 |
| Sliced output layer (`pick`) | None needed: the same passes, the same logits | 20/20 probability lists bit-identical; 821 logit comparisons bit-identical in the GPU test |
| WAV read by libsndfile | None: integers to float32 | 25/25 clips bit-identical to ffmpeg |
| Encoder: top bucket 3520, each chunk in its own bucket | **Not guarded** (the guard would need main's encoder pass again) | 25/25 clips, 95/95 pause passes, 543/544 one-second prefixes token-identical. The one: a 50 s prefix, two chunks |
| Log-mel on the GPU (`OPERATOR_SERVER_MEL=gpu`) | Not guarded: **off by default** | 24/25 clips (nl-14, a 0.0 gap) and 94/95 pause passes |
| `torch.compile`, Gemma `tail` (`OPERATOR_SERVER_COMPILE=gemma-tail`) | Guarded as `tail`: **off by default** for its start time | 25/25, 170/170, 35/35, 35/35. Without the guard 375/383; widest gap at a different token 0.69 |
| `torch.compile`, Cohere encoder and verify passes | Encoder not guarded: **left out** | Encoder: 24/25 clips, 117/120 passes. Verify alone: 120/120 |

## Cohere, 25 clips (ms per call)

| | n | main median | main p90 | branch median | branch p90 | sum, main → branch |
| --- | --- | --- | --- | --- | --- | --- |
| Cold, under 6 s | 8 | 43.5 | 46.8 | 46.6 | 49.8 | 334 → 350 |
| Cold, 6 to 20 s | 7 | 71.4 | 75.2 | 73.6 | 76.8 | 470 → 479 |
| Cold, 20 to 32 s | 4 | 173.5 | 194.9 | 168.1 | 193.3 | 688 → 671 |
| Cold, over 32 s | 6 | 349.3 | 524.1 | 361.3 | 453.5 | 2428 → 2281 |
| Cold, all | 25 | 73.8 | 378.8 | 75.7 | 441.3 | 3919 → 3781 (1.04x) |
| Stop after a pause, under 6 s | 2 | 40.2 | 45.6 | 24.9 | 26.9 | 80 → 50 |
| Stop after a pause, 6 to 20 s | 7 | 72.0 | 100.3 | 40.0 | 57.8 | 658 → 325 |
| Stop after a pause, 20 to 32 s | 4 | 173.1 | 195.0 | 99.8 | 144.2 | 691 → 399 |
| Stop after a pause, over 32 s | 6 | 352.5 | 514.6 | 69.6 | 211.7 | 2442 → 685 |
| Stop after a pause, all | 19 | 168.2 | 383.1 | 49.6 | 144.2 | 3872 → 1459 (2.65x) |

"Stop after a pause": the recording was streamed with a pass at every pause (19 of the 25 clips
have one), and the row is the pass at the stop. On main that pass decodes the whole recording;
its pause passes only help when the stop brings no new samples.

Other work on the host moves these times: three pairs of runs gave 1.04x, 1.08x and 1.12x for
the cold sum and 2.42x, 2.57x and 2.65x for the stops. The pair in the table is the one the
stop-to-text replay below used.

The cold pass gains only from the encoder sizes (a recording over 35 s no longer pads its last
chunk to the first one's length, and a 35 s chunk runs in 3520 frames instead of 3584). At a stop
after a pause, a complete chunk is not decoded again and the last chunk's tokens are verified in
a pass or two. The tie guard sent 7 positions of the 19 stops to the step graphs (417 decoder passes in all,
7 chunks not decoded again, 21 decoded).

## Gemma, the 25 clips' text (ms, sum over the clips; passes through the model)

| | main | branch | |
| --- | --- | --- | --- |
| Cleanup | 4059 ms, 410 passes | 3299 ms, 185 passes | 1.23x |
| Message layout | 2454 ms, 209 passes | 1429 ms, 56 passes | 1.72x |
| Note layout | 2647 ms, 212 passes | 1612 ms, 82 passes | 1.64x |
| Parity corpus cleanup (170 texts) | 10975 ms, 1006 passes | 10620 ms, 676 passes | 1.03x |
| Layout eval, message (35 notes) | 4078 ms, 320 passes | 3731 ms, 225 passes | 1.09x |
| Layout eval, note | 6502 ms, 433 passes | 5876 ms, 353 passes | 1.11x |
| Decisions (20 prompts) | 519 ms | 484 ms | 1.07x |

`layout_eval` scores are the same on both (the text is identical): message exact 19/35, list
items 7/21, plain kept 12/14, false lists 0/14; note exact 26/35, list items 15/21, plain kept
12/14, false lists 0/14. Soak: 10 rounds of cleanup, message layout and note layout over the 25
clips gave the first round's text 250/250 times, with 131 graphs before and after, 6.04 GiB
reserved before and after, and no pass without a graph.

A pass through Gemma's 35 layers costs about 15 ms whatever its size (some 3,300 kernel launches),
so the gain is in the number of passes. About 1 rewrite in 8 meets a close call and pays main's
passes up to that token as well; that is why the short sentences of the parity corpus gain
nothing. `OPERATOR_SERVER_GEMMA_TIE_GAP=0` would give 1.27x over all calls (1.37x, 1.86x, 1.68x
on the clips) and 4 of 383 calls with another token.

## WAV upload (decode step, 25 clips)

| | median | p90 | max |
| --- | --- | --- | --- |
| ffmpeg (main, and the fallback) | 85 ms | 102 ms | 116 ms |
| direct | 0.27 ms | 1.3 ms | 2.5 ms |

## Stop to text on the stream route (`live: false`), 25 clips (ms)

| | n | main median | main p90 | branch median | branch p90 | sum, main → branch |
| --- | --- | --- | --- | --- | --- | --- |
| Cleanup, under 6 s | 8 | 74.4 | 78.0 | 69.1 | 73.9 | 568 → 493 (1.15x) |
| Cleanup, 6 to 20 s | 7 | 124.6 | 152.1 | 73.5 | 100.9 | 904 → 528 (1.71x) |
| Cleanup, 20 to 32 s | 4 | 221.1 | 311.4 | 130.0 | 171.9 | 906 → 492 (1.84x) |
| Cleanup, over 32 s | 6 | 703.5 | 861.3 | 85.9 | 271.7 | 4471 → 899 (4.97x) |
| Cleanup, all | 25 | 138.4 | 725.0 | 73.9 | 171.9 | 6850 → 2412 (2.84x) |
| + message layout, under 6 s | 8 | 72.2 | 77.7 | 64.6 | 80.4 | 592 → 523 (1.13x) |
| + message layout, 6 to 20 s | 7 | 148.9 | 264.0 | 71.7 | 152.6 | 1147 → 780 (1.47x) |
| + message layout, 20 to 32 s | 4 | 331.1 | 417.0 | 162.1 | 203.4 | 1231 → 587 (2.10x) |
| + message layout, over 32 s | 6 | 958.3 | 1137.0 | 133.4 | 347.1 | 5988 → 1284 (4.66x) |
| + message layout, all | 25 | 151.9 | 992.6 | 80.4 | 289.1 | 8957 → 3174 (2.82x) |
| + note layout, under 6 s | 8 | 72.8 | 78.5 | 67.6 | 81.0 | 595 → 521 (1.14x) |
| + note layout, 6 to 20 s | 7 | 149.4 | 174.0 | 64.8 | 125.9 | 979 → 581 (1.69x) |
| + note layout, 20 to 32 s | 4 | 358.7 | 427.9 | 169.4 | 244.9 | 1297 → 647 (2.00x) |
| + note layout, over 32 s | 6 | 1038.9 | 1200.4 | 158.6 | 374.2 | 6355 → 1266 (5.02x) |
| + note layout, all | 25 | 151.9 | 1080.3 | 81.0 | 244.9 | 9226 → 3014 (3.06x) |

The final text is main's for 25/25 clips in each of the three. The time runs from the stop message
to the result. Each clip was streamed up to every pause, the server got the time to finish its
work for that pause, and the rest of the audio and the stop were sent together.

Recordings over 30 s gain most: main prepares nothing past 30 s, so its stop decodes, cleans and
lays out the whole recording.

## Memory and start

| | main | branch |
| --- | --- | --- |
| Cohere alone: graphs, card memory | 35 graphs, 6103 MiB | 57 graphs, 6415 MiB (+312) |
| Gemma alone: graphs, card memory at the end of the runs | 84 graphs, 7107 MiB | 131 graphs, 7721 MiB (+614) |
| PyTorch's reserved memory, Gemma (after warm-up / after the runs) | 5.60 / 5.90 GiB | 5.73 / 6.04 GiB |
| Graph warm-up, Cohere | 2.2 s | 3.7 s |
| Warm-up, Gemma (two sessions) | 5.9 s, 17.2 s | 9.7 s, 19.4 s |

A CUDA graph of the 35 Gemma layers holds about 10 MB on the card that PyTorch does not count
(216 more graphs took 2.6 GiB in a first version), so the `tail` passes come in 11 sizes. The live
server (both models) uses 12.5 GiB today; the branch would use about 0.9 GiB more. Loading the
weights took 20 s to 90 s in these runs on both trees (the page cache decides).

## torch.compile

| Gemma `tail` (11 shapes) | plain | compiled |
| --- | --- | --- |
| Warm-up, first start with new code | 9.7 s | 590 s |
| Warm-up, later starts (210 MB in `OPERATOR_SERVER_COMPILE_CACHE`) | 9.7 s | 78 s and 155 s in two runs |
| Card memory | 7721 MiB | 7593 to 7751 MiB |
| Clips: cleanup / message layout / note layout against main | 1.23x / 1.72x / 1.64x | 1.61x / 2.26x / 2.06x |
| Stop to text, sum over the clips (cleanup / + message / + note) | 2412 / 3174 / 3014 ms | 2403 / 2957 / 2774 ms |

It stays opt-in: the stop already finds most of Gemma's work done at the pauses, so the faster
passes change stop-to-text by 0 to 8 %, for 1 to 2.5 minutes more at every start and 10 minutes
at the first one (over the image's 600 s health check start period).

Cohere: compiling the encoder and the verify passes took 603 s at the first start and 105 s
later. The verify passes alone (38 s per start) changed the stops by 3 % (1361 against 1402 ms).
The compiled encoder gave another token in 1 of 25 clips and 3 of 120 passes, and nothing guards
the encoder. Compiled step graphs (0.88 against 1.71 ms per token in an earlier probe) would need
the tie guard to replay the plain steps up to each close call, which a cold pass meets in most
chunks over 100 tokens. None of the three is in the code.
