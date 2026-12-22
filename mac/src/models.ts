import manifest from "../whisper/Resources/models.json";

export type Model = {
  id: string;
  name: string;
  engine: "native" | "speech";
};
/** Cohere Transcribe is the speech model, with Whisper Turbo loaded beside it
 *  to detect the language (whisper/…/Text/SpeechRoute.swift). */
export const models: Model[] = [{ id: "cohere-transcribe", name: "Cohere Transcribe", engine: "speech" }];
/** Speech models that stored transcripts name. */
const speechNames: Record<string, string> = { "whisper-turbo": "Whisper large-v3 Turbo", "cohere-transcribe": "Cohere Transcribe" };
export const modelName = (id: string) => speechNames[id] ?? id;

/** A model's download size from the pinned model list (whisper/Resources/models.json), e.g. "1.6 GB". */
export function modelSize(key: string, unit = 1e9, name = "GB"): string {
  const bytes = sizeBytes(key);
  return bytes ? `${(bytes / unit).toFixed(unit >= 1e9 ? 1 : 0)} ${name}` : "";
}
function sizeBytes(key: string) {
  const model = manifest.models.find(m => m.key === key);
  return model ? model.files.reduce((sum, file) => sum + file.size, 0) : 0;
}

/** The language detector, sent with `load` as `detector`: always Whisper Turbo's own detection. */
export const languageDetector = "whisper";
/** Detectors that transcripts' routes name (SpeechBrain and AmberNet were removed). */
const detectorNames: Record<string, string> = { whisper: "Whisper Turbo", speechbrain: "SpeechBrain", ambernet: "AmberNet", off: "Off" };
export const detectorName = (id?: string) => (id && detectorNames[id]) ?? id ?? "";
