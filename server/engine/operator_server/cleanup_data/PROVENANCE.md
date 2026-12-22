Prompt copied from mac/whisper/Sources/OperatorWhisper/Text/CleanupPrompt.swift; tests compare the system
instructions and examples. Filler rules (cleanup_rules.json) copied from mac/whisper/Resources/cleanup_rules.json.
Common words copied from mac/whisper/Resources/vendor/common_words/common-words.json (English and Dutch
first 20,000 entries); see COMMON-WORDS-UPSTREAM.md. Stop words (stopwords.json) are the English and
Dutch lists of mac/whisper/Resources/vendor/stopwords_iso/stopwords-iso.json (stopwords-iso, commit
6e8e9a2d1c019ad2a885bcbe157628dea624dfb6, MIT, STOPWORDS-LICENSE). Change them together with the Mac's
copies; engine/parity/run.sh compares the server's cleanup with the Swift code.
