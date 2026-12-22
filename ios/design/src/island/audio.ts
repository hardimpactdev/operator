// The microphone as the iPhone recorder measures it (Recorder.swift `receive`): RMS over 25 ms
// windows of samples, each stamped with the audio-clock time its last sample ends. The iPhone
// converts to 16 kHz first; here the windows run at the context's rate (RMS is the same for
// speech). Replay plays the samples kept from the last microphone run, and Synthetic a built-in
// speech-like clip, both through the same worklet.
export type Source = "mic" | "replay" | "synthetic";
export type Window = { end: number; rms: number };

const WORKLET = `
class Loudness25 extends AudioWorkletProcessor {
  constructor() { super(); this.size = Math.round(sampleRate * 0.025); this.sum = 0; this.count = 0; }
  process(inputs) {
    const channel = inputs[0] && inputs[0][0];
    if (!channel) return true;
    const windows = [];
    for (let i = 0; i < channel.length; i++) {
      const v = channel[i];
      this.sum += v * v;
      this.count += 1;
      if (this.count === this.size) {
        windows.push({ end: currentTime + (i + 1) / sampleRate, rms: Math.sqrt(this.sum / this.count) });
        this.sum = 0; this.count = 0;
      }
    }
    const copy = new Float32Array(channel);
    this.port.postMessage({ windows, samples: copy }, [copy.buffer]);
    return true;
  }
}
registerProcessor("loudness25", Loudness25);
`;

/** Seconds of microphone audio kept for Replay. */
const KEEP_SECONDS = 60;
/** Windows kept until drained (about 10 s); older ones are dropped. */
const PENDING_LIMIT = 400;

export class AudioInput {
  ctx: AudioContext | null = null;
  private node: AudioWorkletNode | null = null;
  private stream: MediaStream | null = null;
  private chain: AudioNode[] = [];
  private pending: Window[] = [];
  private recording: Float32Array[] = [];
  private recordedSamples = 0;
  private recordingRate = 48000;
  private keptRecording: { chunks: Float32Array[]; rate: number } | null = null;
  source: Source | null = null;
  /** What the browser really applied to the microphone track (`MediaStreamTrack.getSettings`). */
  trackSettings: MediaTrackSettings | null = null;
  /** Called when a clip ends (Replay and Synthetic). */
  onEnded: (() => void) | null = null;

  /** The page's clock: `performance.now()` in seconds (the publisher and the motion). */
  now(): number { return performance.now() / 1000; }
  /** The audio clock the window ends are on. The loudness windows live on this clock only; a
   *  browser without a device renders audio in bursts, so mapping it to wall time breaks. */
  audioNow(): number { return this.ctx?.currentTime ?? 0; }

  get hasRecording(): boolean { return (this.keptRecording?.chunks.length ?? 0) > 0 || this.recordedSamples > 0; }

  private async context(): Promise<AudioContext> {
    if (!this.ctx) {
      this.ctx = new AudioContext();
      const url = URL.createObjectURL(new Blob([WORKLET], { type: "application/javascript" }));
      await this.ctx.audioWorklet.addModule(url);
      URL.revokeObjectURL(url);
    }
    if (this.ctx.state !== "running") await this.ctx.resume();
    return this.ctx;
  }

  private attach(ctx: AudioContext, input: AudioNode, record: boolean) {
    const node = new AudioWorkletNode(ctx, "loudness25", { numberOfInputs: 1, numberOfOutputs: 1, outputChannelCount: [1] });
    node.port.onmessage = (e: MessageEvent<{ windows: Window[]; samples: Float32Array }>) => {
      this.pending.push(...e.data.windows);
      if (this.pending.length > PENDING_LIMIT) this.pending.splice(0, this.pending.length - PENDING_LIMIT);
      if (record) {
        this.recording.push(e.data.samples);
        this.recordedSamples += e.data.samples.length;
        while (this.recordedSamples > KEEP_SECONDS * ctx.sampleRate && this.recording.length > 1) {
          this.recordedSamples -= this.recording.shift()!.length;
        }
      }
    };
    const mute = ctx.createGain();
    mute.gain.value = 0;
    input.connect(node);
    node.connect(mute);
    mute.connect(ctx.destination);
    this.node = node;
    this.chain = [input, node, mute];
  }

  async start(source: Source): Promise<void> {
    await this.stop();
    const ctx = await this.context();
    this.pending = [];
    this.trackSettings = null;
    if (source === "mic") {
      // Browsers default echo cancellation, noise suppression and gain control on, which lifts
      // room noise over the speech threshold; the iPhone recorder measures the raw microphone.
      this.stream = await navigator.mediaDevices.getUserMedia({
        audio: { echoCancellation: false, noiseSuppression: false, autoGainControl: false, channelCount: 1 }, video: false });
      this.trackSettings = this.stream.getAudioTracks()[0]?.getSettings() ?? null;
      this.recording = [];
      this.recordedSamples = 0;
      this.recordingRate = ctx.sampleRate;
      this.attach(ctx, ctx.createMediaStreamSource(this.stream), true);
    } else {
      const buffer = source === "replay" ? this.recordingBuffer(ctx) : syntheticClip(ctx);
      if (!buffer) throw new Error("Nothing recorded yet: run the microphone first.");
      const player = ctx.createBufferSource();
      player.buffer = buffer;
      player.onended = () => { if (this.source === source) this.onEnded?.(); };
      this.attach(ctx, player, false);
      player.start();
    }
    this.source = source;
  }

  async stop(): Promise<void> {
    if (this.source === "mic" && this.recording.length) {
      this.keptRecording = { chunks: this.recording, rate: this.recordingRate };
      this.recording = [];
      this.recordedSamples = 0;
    }
    for (const node of this.chain) {
      try { node.disconnect(); } catch { /* already gone */ }
      if (node instanceof AudioBufferSourceNode) { try { node.stop(); } catch { /* not started */ } }
    }
    this.chain = [];
    if (this.node) { this.node.port.onmessage = null; this.node = null; }
    this.stream?.getTracks().forEach((t) => t.stop());
    this.stream = null;
    this.source = null;
  }

  /** Stops the capture and suspends the context: nothing renders until the next `start`. */
  async suspend(): Promise<void> {
    await this.stop();
    this.pending = [];
    if (this.ctx && this.ctx.state === "running") await this.ctx.suspend();
  }

  /** The 25 ms windows measured since the last call, oldest first. */
  drain(): Window[] {
    const out = this.pending;
    this.pending = [];
    return out;
  }

  private recordingBuffer(ctx: AudioContext): AudioBuffer | null {
    const kept = this.keptRecording;
    if (!kept || !kept.chunks.length) return null;
    const length = kept.chunks.reduce((n, c) => n + c.length, 0);
    const buffer = ctx.createBuffer(1, length, kept.rate);
    const data = buffer.getChannelData(0);
    let offset = 0;
    for (const chunk of kept.chunks) { data.set(chunk, offset); offset += chunk.length; }
    return buffer;
  }
}

/** A deterministic speech-like clip (no words, no copyright): syllable bursts of a pitched buzz
 *  plus noise, in phrases with pauses, at −34 to −14 dBFS. About 9 s. */
export function syntheticClip(ctx: AudioContext): AudioBuffer {
  const rate = ctx.sampleRate;
  const seconds = 9;
  const buffer = ctx.createBuffer(1, Math.round(rate * seconds), rate);
  const data = buffer.getChannelData(0);
  let seed = 0x2545F491;
  const random = () => { seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0; return seed / 2 ** 32; };
  // Syllables: [start, length, peak] in seconds and linear amplitude.
  const syllables: [number, number, number][] = [];
  let t = 0.4;
  while (t < seconds - 0.5) {
    const phrase = 3 + Math.floor(random() * 6);
    for (let i = 0; i < phrase && t < seconds - 0.5; i++) {
      const length = 0.08 + random() * 0.18;
      const db = -34 + random() * 20 + (i === 1 ? 3 : 0);
      syllables.push([t, length, 10 ** (db / 20)]);
      t += length + 0.02 + random() * 0.08;
    }
    t += 0.35 + random() * 0.6;
  }
  let phase = 0;
  let noise = 0;
  for (const [start, length, peak] of syllables) {
    const from = Math.round(start * rate), to = Math.min(data.length, Math.round((start + length) * rate));
    const pitch = 95 + random() * 70;
    for (let i = from; i < to; i++) {
      const u = (i - from) / (to - from);
      const envelope = Math.sin(Math.PI * u) ** 0.7;
      phase += (pitch * (1 + 0.04 * Math.sin(i / rate * 6 * Math.PI * 2))) / rate;
      const buzz = (phase % 1) * 2 - 1;
      const white = random() * 2 - 1;
      noise += (white - noise) * 0.25;
      // The buzz's crest is about 1.7× its RMS; scale so the window RMS lands near `peak`.
      data[i] += envelope * peak * 1.7 * (0.75 * buzz + 0.6 * noise);
    }
  }
  return buffer;
}
