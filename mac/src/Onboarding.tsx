import { useEffect, useState } from "react";
import { invoke, isTauri } from "@tauri-apps/api/core";
import { Group, Progress, Row, StatusIcon } from "./ui";
import { shortcutParts, type Shortcut } from "./shortcut";
import { productName } from "./product";
import type { Run } from "./transcripts";
import { modelSize } from "./models";
import { postProcessingChoices, type CleanupState, type PostProcessing } from "./postProcessing";

type SystemInfo = { appleSilicon: boolean; translated: boolean; memoryBytes?: number };
export type ModelState = { loaded: boolean; loading: boolean; progress?: number; message: string; error?: string };

/** First-run setup in the main window: this Mac, the two permissions, the speech model (required)
 * and the cleanup model (optional; it downloads after the speech model), one practice dictation. */
export function Onboarding({ permissions, model, cleanup, shortcut, runs, since, allowMicrophone, allowKeyboard, retryModel, retryCleanup, finish }: {
  permissions: { microphone: boolean; hotkey: boolean; accessibility: boolean };
  model: ModelState;
  /** Settings → Post-processing and the cleanup model's state. */
  cleanup: { setting: PostProcessing; state?: CleanupState };
  shortcut: Shortcut;
  runs: Run[];
  /** When setup started: a dictation after it counts as practice. */
  since: number;
  allowMicrophone: () => void;
  allowKeyboard: () => void;
  retryModel: () => void;
  retryCleanup: () => void;
  finish: () => void;
}) {
  const [system, setSystem] = useState<SystemInfo>();
  useEffect(() => { if (isTauri()) void invoke<SystemInfo>("system_info").then(setSystem).catch(() => {}); }, []);
  const gigabytes = system?.memoryBytes ? Math.round(system.memoryBytes / 2 ** 30) : undefined;
  const macOk = !system || (system.appleSilicon && !system.translated);
  const macDetail = !system ? "Checking…"
    : !system.appleSilicon ? `${productName} needs a Mac with Apple silicon (M1 or later).`
    : system.translated ? `Open ${productName} without Rosetta: Finder → Get Info → turn off “Open using Rosetta”.`
    : gigabytes !== undefined && gigabytes <= 8 ? `Apple silicon · ${gigabytes} GB memory. This works, but other apps may slow down while ${productName} writes.`
    : `Apple silicon${gigabytes ? ` · ${gigabytes} GB memory` : ""}`;
  const parts = shortcutParts(shortcut);
  const practiced = runs.some(run => Date.parse(run.created) >= since);
  const settings = (pane: string) => void invoke("open_privacy_settings", { pane }).catch(() => {});
  const ready = macOk && permissions.microphone && permissions.hotkey && model.loaded;
  // Cohere Transcribe writes, Whisper Turbo detects the language; both download once.
  const speechName = "Cohere Transcribe and Whisper large-v3 Turbo";
  const speechSize = `${modelSize("cohere-transcribe")} + ${modelSize("whisper-turbo")}`;
  const percent = model.progress !== undefined ? ` · ${Math.floor(model.progress * 100)}%` : "";
  const speechDetail = model.loaded ? `${speechName} are ready.`
    : model.error && !model.loading ? model.error
    : model.loading && model.progress !== undefined ? `Downloading ${speechName} (${speechSize})${percent}. This happens once.`
    : model.loading ? model.message
    : `Required. ${speechName}, ${speechSize}, downloaded once.`;
  const cleanupModel = postProcessingChoices.find(choice => choice.id === cleanup.setting);
  const state = cleanup.state?.model === cleanup.setting ? cleanup.state : undefined;
  const cleanupDetail = cleanup.setting === "none" || !cleanupModel
    ? "Off on this Mac: Qwen3.5 4B needs about 4 GB of memory, so it runs only on Macs with 16 GB or more. Dictation works without it; Dictionary words are not checked."
    : state?.state === "ready" ? `${cleanupModel.name} is ready.`
    : state?.state === "error" ? state.message || `${cleanupModel.name} could not load.`
    : state?.state === "downloading" ? `Downloading ${cleanupModel.name} (${cleanupModel.size}) in the background${state.percent !== undefined ? ` · ${Math.floor(state.percent)}%` : ""}. You can dictate meanwhile.`
    : !model.loaded ? `${cleanupModel.name} (${cleanupModel.size}) checks words that sound like your Dictionary words. It downloads after the speech model and turns on when it is ready.`
    : `Loading ${cleanupModel.name}…`;
  return <div className="onboarding">
    <p className="lead">{productName} writes what you say into any app. Speech stays on this Mac. Set up these things once.</p>
    <Group title="Set up">
      <Row as="div" title="This Mac" detail={macDetail}>{system && <StatusIcon tone={macOk ? "success" : "failed"} label={macOk ? "Supported" : "Not supported"}/>}</Row>
      <Row as="div" title="Microphone" detail={permissions.microphone ? `Allowed. ${productName} listens only while you dictate.` : <>{productName} listens only while you dictate. If no prompt appears, turn on {productName} in System Settings → Privacy &amp; Security → Microphone.</>}>
        {permissions.microphone ? <StatusIcon tone="success" label="Allowed"/> : <><button onClick={() => settings("microphone")}>Open Settings</button><button className="primary" aria-label="Allow microphone" onClick={allowMicrophone}>Allow</button></>}
      </Row>
      <Row as="div" title="Keyboard" detail={permissions.hotkey ? (permissions.accessibility ? `Allowed. Your shortcut works and ${productName} can paste.` : "Your shortcut works. To paste, also allow Accessibility.") : <>Lets {productName} notice your shortcut and paste the text. Turn on {productName} under Accessibility, then come back here.</>}>
        {permissions.hotkey && permissions.accessibility ? <StatusIcon tone="success" label="Allowed"/> : <><button onClick={() => settings("accessibility")}>Open Settings</button><button className="primary" aria-label="Allow keyboard" onClick={allowKeyboard}>Allow</button></>}
      </Row>
      <Row as="div" title="Speech model" detail={speechDetail}>
        {model.loaded ? <StatusIcon tone="success" label="Ready"/> : model.error && !model.loading ? <button aria-label="Retry download" onClick={retryModel}>Retry</button> : <Progress label="Preparing the speech model" value={model.progress}/>}
      </Row>
      <Row as="div" title="Cleanup model" detail={cleanupDetail}>
        {cleanup.setting === "none" ? null
          : state?.state === "ready" ? <StatusIcon tone="success" label="Ready"/>
          : state?.state === "error" ? <button aria-label="Retry cleanup model download" onClick={retryCleanup}>Retry</button>
          : state?.state === "downloading" ? <Progress label="Downloading the cleanup model" value={state.percent !== undefined ? state.percent / 100 : undefined}/>
          : model.loaded ? <Progress label="Loading the cleanup model"/> : null}
      </Row>
    </Group>
    <Group title="Try it">
      <Row as="div" title="Dictate once" detail={practiced ? "Done. Your text is in the list of transcriptions."
        : parts ? <>Click in any text field. {parts.start} <kbd>{parts.key}</kbd>, say a sentence, then {parts.start === "Hold" ? "release it" : parts.start === "Press" ? <>press <kbd>{parts.key}</kbd> again</> : <>tap <kbd>{parts.key}</kbd> once more</>}.</>
        : "Choose a dictation shortcut in Settings → General first."}>
        {practiced && <StatusIcon tone="success" label="Done"/>}
      </Row>
    </Group>
    <div className="button-row onboarding-actions"><button className={ready ? "primary" : undefined} onClick={finish}>{ready ? `Start using ${productName}` : "Skip for now"}</button></div>
  </div>;
}
