# License

Operator is licensed under the MIT License (see `../../LICENSE`), copyright Hard Impact.

The MIT License covers Operator's own code. Vendored and downloaded third-party material keeps its
own license; `public/third-party-notices.txt` and `app/Resources/third-party-notices.txt` list it:

- MIT: Whisper weights, MLX and MLX Swift, Silero VAD, stopwords-iso, the SpeakoFlow component,
  Rectangle's window-placement code, VivaDicta's app scheme table and Dictus's host-app resolver
  (iPhone), most Rust and JavaScript packages.
- Apache-2.0: FluidAudio, metal-cpp, Dictus's AOSPTrie word engine (iPhone keyboard), the Qwen and
  Cohere Transcribe models, many Rust packages.
  Their notices are kept.
- Gemma Terms of Use: the optional Gemma 4 cleanup models. Operator downloads them at run time;
  they are not in this repository. The terms add use restrictions but no copyleft.
- CC BY-SA 4.0: the wordfreq word list (`whisper/Resources/vendor/common_words/` and
  `server/engine/operator_server/cleanup_data/common-words.json`). This list, and changes to it,
  stay CC BY-SA 4.0. It does not extend to Operator's code.
- MPL-2.0 (a few Rust packages under Tauri, and the `lightningcss` build tool): file-level
  copyleft. It does not extend to Operator's code.
- SIL Open Font License 1.1: the Inter, Instrument Sans and JetBrains Mono web fonts in
  `server/web/resources/fonts/` and `server/web/public/assets/fonts/` (license text next to the
  fonts).

No dependency that Operator bundles or links is GPL or AGPL. The PHP packages `nette/schema` and
`nette/utils` are dual-licensed (BSD-3-Clause or GPL); Operator uses them under BSD-3-Clause.

"Operator", its icon and the other brand artwork are not covered by this license; see `../../NOTICE`.
