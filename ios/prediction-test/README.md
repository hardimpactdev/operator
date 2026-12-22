# Dutch word prediction test (2026-10-03)

Can Dictus's prediction engine (github.com/getdictus/dictus-ios, MIT; C++ in
`DictusKeyboard/Vendored/AOSPTrie`) do Dutch? Built in a scratch clone at `~/.cache/dictus-nl`.

- `curate_nl_dictionary.py` (goes in Dictus's `scripts/`): HermitDave's OpenSubtitles frequencies
  (CC BY-SA 4.0), filtered by OpenTaal's word list (BSD / CC BY 3.0) plus a few chat words; every
  other OpenTaal word at frequency 1, so compounds are known. 352K words, 4.6 MB trie.
- `ngram_builder-nl.patch`: adds `nl` to Dictus's `tools/ngram_builder.py` (OpenSubtitles top
  sentences + Dutch Wikinews/Wikiquote/Wikibooks/Wikivoyage; Google Books has no Dutch).
  50K bigram and 30K trigram keys, 3.5 MB.
- `nltest.cpp`: queries the engine directly (corrections with QWERTY proximity, prefix completions,
  next word). Build: `clang++ -std=c++17 -O2 -I$V/include nltest.cpp $V/src/*.cpp` with
  `V=dictus-ios/DictusKeyboard/Vendored/AOSPTrie`; run `nltest nl_spellcheck.dict nl_ngrams.dict
  fix:morgne complete:afspr "next:tot"`.

Result: most typos, completions and next words are right (morgne → morgen, eigelijk → eigenlijk,
afspr → afspraak, "tot" → ziens/straks/morgen, "hoe gaat" → het); compounds are kept. Weak
without Dictus's Swift layer: swapped letters (vandaga misses vandaag; afsrpaak puts afspraak
third) and accents (cafe → care before café: no Dutch accent cost table yet).
