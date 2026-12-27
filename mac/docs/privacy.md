# Privacy

Operator turns speech into text. Updated 27 December 2026.

- **Dictation runs on your Mac by default.** Choose a provider in Settings → Remote transcription to send audio off this Mac.
- **OpenAI GPT Transcribe.** Both modes send audio to OpenAI while you dictate, even if you later cancel or hide previews. Standard transcribes each phrase when you pause or stop. Live transcribes as you speak. Operator opens a new connection for each recording. It also receives active Dictionary spellings for the current app and the English preference if set. Your OpenAI API account pays for usage. Operator sends no screen text, clipboard contents, transcripts from other recordings, Dictionary notes or Operator account details to OpenAI. Cleanup runs locally. Commands and calibration do not use OpenAI.
- **Your OpenAI API key.** Operator stores the key separately in this Mac’s Keychain and uses it only with api.openai.com. Test connection checks session setup without audio or Dictionary terms. Removing the key switches dictation back to this Mac.
- **Remote failures.** Operator can use the recording for local speech recognition if the chosen provider fails. It never switches to a different remote provider.
- **Dictation recordings are retained locally.** New Mac dictations save the full original 16 kHz mono recording for playback and review. Commands and short cancelled recordings are excluded. Long cancelled dictations that finish into history retain their recording too. Audio uses about 115 MB per hour and stays until you delete its transcription.
- **A private review archive.** Transcriptions, original speech and cleanup model outputs, actual cleanup inputs, relevant settings, Dictionary and screen context, and your dated recognition and formatting corrections are saved locally. The archive has no 100-record cap; the quick-copy feed shows only recent text. Deleting an archived transcription removes its recording, evidence and corrections. Older records may lack originals or audio. When signed in with the self-hosted Operator server selected and enabled, final transcripts and Dictionary words still sync under the existing settings; review labels and archived audio are not uploaded.
- **Optional sign-in, no analytics.** Local dictation needs no account. You can sign in to your Operator server. It sends no usage data, crash reports or tracking of any kind.
- **Model downloads.** Operator downloads its speech model once, and the optional cleanup model if you use it. The files come from Operator's download server, or from Hugging Face if that fails. Like any web server, these see your IP address and which file you download. Later versions will also check for updates.
- **Permissions.** The microphone is on only while you dictate. Keyboard access (Accessibility) lets Operator notice your shortcut and paste the text.
- **Optional features, off until you turn them on.** Screen context reads text on your screen at the start of a dictation, on this Mac only, to spell names right; screenshots are never saved. The Local API answers only apps on this Mac and websites you approve.

- **Self-hosted Operator server.** When selected and enabled, recordings and text used for model cleanup go to your chosen server. Screen context can be included in correction prompts. The speech engine processes audio in memory; desktop transcript sync sends text and metadata, not audio. Use an encrypted connection such as WireGuard. This Mac takes over if the server cannot be reached.

The archive lives in `state/transcription-archive` under Operator's application data folder.
Directories are owner-only (0700); the database and recordings are owner-only (0600).
This is local storage, not application-level encryption. Your Mac's disk encryption and backups
apply. Storage grows with use; there is no automatic expiry. Save and playback failures appear
in the app. An interrupted recording is labelled incomplete rather than presented as complete.

Stage evidence includes successful, skipped, unavailable, failed and rejected calls, including
live drafts and fallbacks. It stays local and is not included in HTTP status, system logs or
transcript uploads. Screen context, when enabled, can contain sensitive text; its relevant text
and model prompts are now retained in this archive. Screenshots are never retained.

Reviewing does not paste text, run inference, or train a model. A prediction is not an approved
label until you explicitly save a correction or approve it unchanged. Recognition and formatting
labels are separate; each formatting label retains the input it was reviewed against.

Dictionary suggestions use saved recognition corrections on this Mac. Operator compares
the text locally without sending recordings or review labels to a service. Dismissing a
suggestion saves only a hash of the spelling pair and app scope in the local archive.
Accepting it adds an editable dictionary spelling or app-specific phrase. As with manual
entries, the selected cleanup model can use those spellings when you dictate, including
on your Operator server if you enabled it.

**Learn from corrections** is off until you turn it on in Dictionary. It then notices when you
fix a misheard word right after Operator pastes a dictation:

- **When it looks.** Shortly after the paste, then about 3, 7 and 12 seconds later, and once more 1.2 seconds after it sees an edit. Then it stops. It also stops when you start another dictation, or turn off this setting or the dictionary, or when the pasted text is gone, for example after Undo.
- **What it reads.** The pasted text and up to 40 characters on either side, through macOS Accessibility. If the paste replaces selected text, Operator also looks once at that text, up to 40 characters past the length of the paste, so that it does not mistake your own words for a correction after Undo. It does not record keystrokes or read window titles.
- **Where it looks.** Only the same text field that received the paste. Before every read Operator checks that the same app and the same field still have focus. If you switch to another field or app, even briefly and even within one app, it stops for good. It never reads password fields, or anything while macOS secure input is on. It skips terminals and Operator itself.
- **What it keeps.** Operator compares the text in memory and discards the surrounding text at once. Only a change of one or two words inside the pasted text is saved: the pasted words, your words, the app and the time. Other edits are ignored, including numbers, text you type before or after it, and replaced text that Undo brings back as it was. The surrounding text is never saved, logged or sent anywhere.
- **Where it goes.** The change is saved in the local archive as an observed edit, with what the recognizer heard. It is not uploaded. It is kept apart from your review corrections and is never treated as an approved label. Deleting the transcription deletes it too.
- **What it does.** The same fix in two dictations can appear as a suggestion in Dictionary. Nothing is added until you accept it.
