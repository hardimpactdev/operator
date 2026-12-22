# Voice commands

The app calls these **commands**; older code and storage still say routine.

Right Option + right Command records a command. Double-right-Option dictation goes straight from local Whisper to paste and never reaches command routing. Commands run on this Mac: a saved command or the local phrases below, and otherwise the text is pasted as dictation. The optional online planner is the only exception (see Try it). The Laya and Jev command models were removed on 2026-09-30; git tag `laya-jev-last` marks the last version with them.

The home screen has Transcriptions, Commands and Saved. Commands show the original request, outcome, linked saved routine/version or ad hoc actions, and expandable steps and diagnostics. New routine recordings carry mode metadata and do not appear in the main dictation list. Older entries are separated when their matching command-history record still exists; no stored transcriptions are deleted. Saved routines provides the same management and verification controls as Settings.

## Try it

- Say “Open T3 and open its browser,” or “Open T3 on the right and then show its terminal.” The complete plan must be supported before anything runs.
- Saved → Try a command offers a preview of the steps (no action) and a run of that preview (real actions). Use explicit app names; “this app” uses the last recording context.
- Expand a completed command in Command history and select Save as routine. Rename it, for example, “Prepare my coding workspace.” Say that exact unique name in command mode to reuse it.
- Run and verify tests a saved or edited procedure. Wrong interpretation records explicit feedback and suspends reuse. Forget only removes that routine, not transcriptions or command history.
- Plan multi-step commands online is optional and defaults off. When enabled, compound or control phrasing and saved-command names that the local phrases cannot plan use the existing configured CLI Proxy API credential and the evaluated `gpt-5.6-luna` endpoint (Try a command uses it for anything unplanned). It sends the command, installed app names/IDs/aliases, and recording app ID. It never sends screenshots, OCR, HTML, or history. A request has a 15-second deadline. Known local plans and compatible routines make no planner call.

Supported typed actions are activate app, position window (a layout, a display, or both), ensure T3 integrated browser/terminal visible, close a window, quit an app, kill an app, switch room, open a custom link, and open a spoken web address. The online planner is restricted to the first three operations and T3/registered controls. It does not plan websites, typing, scripts, specific displays, or lifecycle actions.

## Local phrases

Every phrase also chains with “and” or “then”. “It” is the previous step's app; “this app” and bare verbs mean the app in front when recording started. Anything else, including ambiguous names, gets no plan.

- **Apps**: an installed app's name, a unique whole word of it (“T3” for “T3 Code (Alpha)”, “Chrome”), a built-in alias (T3, D3, T3 Code, D3 Code) or your own app trigger, alone or after open, launch, activate or focus. Letters and digits are compared, and number words count as digits: “T three.”, “D three code” and “t3-code” all open T3 Code. An exact name wins; a phrase that fits two apps does nothing.
- **Window placement**: “T3 left”, “Chrome top right”, “Open T3 on the right”, “Move Claude to the bottom half”, or a bare “Left”, “Top-right”, “Full screen”, “Maximize” for the app you were in. Left/right are half width and full height, top/bottom full width and half height, plus the four corners and full screen (the usable area, not a full-screen Space). The window goes to the display with the pointer.
- **Displays**: “T3 to the Studio”, “Chrome left on the LG”, “Move T3 to the laptop”. Operator knows no display names; say a whole word of a connected display's name, or laptop/built-in/MacBook, main/primary, external (if there is one), “the other screen” (exactly two displays: the one the window is not on), or left/right/upper/lower screen (a display wholly on that side of the others). Unknown, disconnected or ambiguous words do nothing. A move without a layout keeps the window's size.
- **Close, quit, force quit**: “Close T3”, “Close window”, “Quit Spotify”, “Force quit Chrome”, “Kill T3”. Bare “Close”, “Quit” and “Kill” act on the app you were in. These never open an app and never escalate a quit to a force quit.
- **Web addresses**: “Open github dot com”, “Go to example.com”, “Visit github.com in Safari”. Operator lists the addresses in the transcript without inventing or correcting any; it opens one only when it is the only candidate and you said it whole. The browser must be installed. Success means the browser is in front; the page load is not verified.

While a command is being transcribed, planned, or executed, the processing pill stays active. Press Escape to cancel and hide it. No later steps or instruction paste should occur. An action already sent to macOS may finish; cancellation does not undo completed actions. Settings routine tests use the same feedback and cancellation path.

## Switching rooms

[Rooms](https://github.com/nckrtl/rooms) is a separate app that lays out a project's windows and restores their state, such as the T3 Code thread pinned to the room (`rooms t3 pin <room>`). In Routine mode, say a room's name (“Orbit”), alone or after a switching verb: “Switch Orbit,” “Switch to DLF,” “Go to Orbit,” “Back to Orbit,” “Enter DLF.” These work when the words name exactly one room: Operator reads Rooms' room list (`rooms list --json`, with the app inventory) and compares slug, name and aliases the way Rooms does. With the word “room,” any name goes to Rooms, known or not: “Room DLF,” “Switch to room DLF,” “Open the DLF room.” A room name wins over an app of the same name; “Open Orbit” still opens the app. A room switch chains like any other step: “Room DLF and open T3 on the right.” A room name with “and” or “then” in it must be a known room; otherwise the words split into steps. After a room switch, “it” has nothing to refer to, because the switch changed which apps are in front.

The `switch_room` step carries only the spoken room words (1–80 letters, digits, spaces and `. ' & -`). Operator runs the fixed program `~/.local/bin/rooms switch <words> --json` without a shell, and Rooms owns the lookup (slug, name or alias). Rooms verifies its own switch and answers with a versioned result: `completed` is success, `partial` (for example a missing window) stops the routine with Rooms' message, and `failed` (such as an unknown room) stops it before anything changed. The step card shows Rooms' message. A switch that has started finishes when you press Escape; later steps don't run. Saved routines can switch rooms, and a `room` parameter makes the room explicit: for a routine named “Morning” with `{"name":"room","kind":"room","steps":[0]}`, say “Morning with room DLF.” Room steps are never promoted to deterministic mode. The online planner does not plan room switches.

## Parameters and revisions

The advanced editor accepts semantic JSON, never arbitrary scripts or coordinates. A parameter has a name, a kind (`app`, `layout` or `room`), and zero-based step indexes. Example for an activate-and-position plan:

```json
[
  {"name":"app","kind":"app","steps":[0,1]},
  {"name":"side","kind":"layout","steps":[1]}
]
```

For a routine named “Arrange an app,” say “Arrange an app with app Claude and side left.” Values must be explicit and complete. App names resolve uniquely against installed apps; layouts are the supported halves, corners, or maximize. The test editor also accepts installed bundle IDs and layout enum values. There is no implicit parameter guessing. Edits increment the version and suspend reuse until an explicit successful verification. Historical run plans remain unchanged.

## How selection and execution work

1. Rank enabled verified routine titles locally. Scores are lexical retrieval scores, not calibrated probabilities.
2. Validate the full stored plan against the current inventory and recording context. A parsed request must match every resolved step in order. Otherwise only a unique exact name, exact previously verified request, or explicit typed parameter invocation qualifies.
3. Try the local whole-command grammar. AND/THEN are not unconditional separators: a full installed app name is checked first. Unrecognized suffixes never become partial plans.
4. If enabled, ask the constrained planner for the complete typed plan. Validate it independently, including preservation of explicit recording-start references. Otherwise fall back to dictation before actions.
5. Execute sequentially with per-step IDs, deadlines, cancellation and native verification. Stop on the first failed postcondition. Never paste the instruction after any routine action may have been dispatched. Late results cannot restart cancelled work.

“This app” stays bound to the recording-start app. “It” and “its” refer to the previous step's app. The pointer display is captured when recording starts. Missing/ambiguous apps, disconnected displays, or unsupported control adapters reject the complete plan.

T3's narrow control adapter uses fresh macOS Accessibility observations of the selected thread/window. It checks terminal toggle state or presence of the browser address field. It presses a semantic control at most once while waiting for state change. It never uses the unvalidated generic AX/OCR classifier. Window placement is verified against actual bounds with six-point tolerance. App activation means running and frontmost, not proof of a particular document.

## History and reliability

Command history stores up to 100 runs / 2 MB in `operator.commandHistory.v1`. Large diagnostic details are shortened. It records original request, context, schema/plan, inference questions/choices/scores where available, step IDs/targets, timing, errors, evidence, outcome, selected routine version, and local/remote inference attempt counts. Attempts include unavailable or timed-out planner calls and are not billable API usage. Copy request and Copy diagnostic log export a run. Clear/delete affect only command logs. Known credential formats are masked, but arbitrary dictated secrets cannot reliably be detected. No history is automatically uploaded for training.

Routines are stored separately in `operator.routines.v1`, up to 100 entries / 1 MB. Save requires all plan steps to have verified successful outcomes. Explicit corrections and failures suspend reuse. A confidence score is not execution evidence, and completed execution is not proof that interpretation matched the user's intent.

The deterministic path is a bounded internal interpreter over existing verified native operations, not generated AppleScript. All currently supported routine controls already execute without per-step model calls. Promotion requires three verified runs, at least two observed initial states, no failures/corrections, and app-version evidence. App-version mismatch rejects a promoted path; explicit re-verification resets evidence after a version change. Lifecycle plans cannot be promoted. This label adds evidence gating; it does not promise further speedup over an already deterministic interpreted plan. Reuse avoids the decomposition call.

## Evaluation and limits

:

- Runtime serialization audit found alphabetized schema fields changed target choices. Planner v2 preserves discriminator-first schema order. The controlled comparison passed 3/3 affirmative plans with preserved order versus 0/3 sorted; both negative cases abstained. This is a small development sample, not a reliability guarantee.
- Planner development audit: 18/18 expected action sequences/refusals, about 1.3–3.6 seconds.
- Fresh full-plan audit: 15/16 exact semantic plans, zero actions on negative cases. One “this app” target was wrong; an independent validator now rejects that output. Preserve this failure rather than count it as a successful plan. This audit becomes development evidence for that guard.
- Retrieval currently favors exact names/requests and locally parsed paraphrases. Arbitrary semantic paraphrases may require another planner call.
- Parameter/step editing is an advanced JSON UI in this first trial. Generic app controls and browser planning remain deferred.

Passing tests or signing a bundle is not proof of live control behavior.

## Step cards and context checks

Routine prompt history shows the complete planned sequence as a vertical stack of expandable cards. Each card identifies its action/target and whether it completed, was already complete, is running, failed, was cancelled, is waiting or did not run. Unattempted steps remain visible after a stop. Expand a card for its result/reason and timing; raw JSON stays under Run details → Decisions and diagnostics. Legacy combined thread-change errors remain labeled as ambiguous rather than rewritten as new evidence.

Native action context uses same / changed / unavailable, with application, window and content dimensions. Adapters supply identity observations and human details. T3 controls require all three; window placement does not depend on selected content. T3 incomplete snapshots retry twice at 150-ms intervals without action, rechecking app/window each time. Complete differing content means context_changed; missing/incomplete evidence means context_unavailable. App/window changes stop immediately. Contracts are operator-native-contracts-v2, adapters t3-controls-v3 and window-placement-v2; promoted routines with old contracts require re-verification.

The menu-bar panel has Transcriptions and Routines tabs. It opens on the last recording mode you used, even when you cancelled that recording. You can switch tabs manually. Routine step cards show app icons; hover an icon for its application name. Main and menu-bar history share the same persisted runs and expandable outcomes.

Routine history initially shows 20 collapsed run cards. Unsuccessful and no-trigger prompts use the same cards with an unsuccessful indicator. Open a run for its steps, reason and actions; open Decisions and diagnostics for labeled decision/input/answer/evidence cards. Nested data loads on expansion, with large collections capped at 40 visible fields per node; Copy diagnostic log retains the full sanitized export. Show more loads older runs. Closed cards do not load app icons or stringify diagnostics.

## Registered app controls trial

Enable **App controls trial** and **Plan multi-step commands online** in Settings → Commands to try:

- “Open Clock and select Stopwatch.”
- “Open Calculator and show its sidebar.”
- “Open Activity Monitor and select Network.”
- “Open Dictionary and switch to English Thesaurus.”

Use the usual routine shortcut (right Option + right Command). Preview steps also supports standalone control requests. Select/click requests use the recording-start app and window. Open requests keep application routing. A rejected local plan can try the constrained planner before any action; native dispatch failures never trigger blind alternative actions. The complete instruction is validated before any step starts. Escape cancels remaining work; an action already dispatched may remain applied.

Only these registered controls are supported. Grok panels, arbitrary buttons, text entry and browsing are not enabled. The trial defaults off and can be disabled without removing existing routines or history. Trial plans remain subject to the switch even when saved; deterministic promotion is unavailable for them. An online planner call sends the request, app names and generic capability labels to the existing configured proxy. No AX text, screenshots or OCR are sent by this trial.

 Roll back this build by quitting idle Operator, restoring `.work/Operator-before-controls.app` to `~/Applications/Operator.app`, verifying its signature, and reopening it. Preserve app data and permissions; no reset is required.


## Inventory and custom triggers

Settings → Triggers shows the command inventory (apps, rooms, displays, links) with **Sync now**, which rescans app folders instead of using the five-minute cache (`routine_inventory` with `refresh: true`). **Custom triggers** (`operator.customTriggers.v1`, `src/routines/triggers.ts`) are a spoken name plus optional extra phrases and one action: open a link, or act as an alias of an installed app. They work immediately, with no verification run. Matching compares letters and digits only, so “T3 DLF”, “T3DLF.” and “open t3-dlf” match the same trigger; extra phrases absorb transcription quirks such as “D3 DLF”. A trigger name wins over a room or app of the same name. App aliases merge into the inventory's app aliases. **What you can say** lists triggers, saved routines, rooms, apps and layouts with a filter.

Link steps (`open_link`) run only a URL stored as a custom trigger: `resolvePlan` rejects any other URL, including from saved routines or planners. `file:`, `javascript:`, `data:`, `about:`, `blob:` and `vbscript:` are blocked in TypeScript and again in Swift (`openCustomLink`, separate from the http(s)-only `openNavigationURL` used by spoken web addresses). Success means the handling app is running and frontmost; whether it acted on the URL is not verified. After a link step, “it” has no target. Link steps are never promoted to deterministic mode.
