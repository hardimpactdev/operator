# Dictionaries

This repository does not ship the keyboard's spelling and next-word files (`nl_spellcheck.bin`,
`en_spellcheck.bin`, `nl_ngrams.bin`, `en_ngrams.bin`). They were built from OpenSubtitles-derived
word counts and corpora whose redistribution terms are unclear. Generate them yourself before you
build the keyboard; the Xcode project expects them in this folder.

- `nl_ngrams.bin`, `en_ngrams.bin` (next words): download the OpenSubtitles monolingual corpus for
  the language from OPUS (opus.nlpl.eu), then run the tools in `../../prediction-test/ngrams/`:
  `zcat <lang>.txt.gz | ngrams/tokenize.py <dir>/train.tok <dir>/test.tok`,
  `ngrams/count.sh <dir>`, and `ngrams/build.py <dir> <lang>_ngrams.bin 75000 125000 6`
  (75K one-word and 125K two-word contexts, six next words each). Optionally check the result with
  `ngrams/eval.cpp`. Cite P. Lison and J. Tiedemann, "OpenSubtitles2016", LREC 2016.
- `nl_spellcheck.bin`, `en_spellcheck.bin` (spelling and completions): build with Dictus's tools
  (github.com/getdictus/dictus-ios, MIT). For Dutch, put `../../prediction-test/curate_nl_dictionary.py`
  in Dictus's `scripts/` and apply `../../prediction-test/ngram_builder-nl.patch`; see
  `../../prediction-test/README.md`. Inputs such as HermitDave's FrequencyWords (CC BY-SA 4.0) and
  OpenTaal's word list (BSD / CC BY 3.0) keep their own licenses, and so do files built from them.
  For English, use Dictus's English build.

- `emoji_catalog.tsv`: every emoji with its section and its Dutch and English search words, from
  Unicode's `emoji-test.txt` (Emoji 17.0) and CLDR's emoji annotations (Unicode License), built by
  `tools/build_emoji_catalog.py`.
- `emoji_nl.tsv`, `emoji_en.tsv`: word → emojis, from Unicode CLDR's emoji annotations (Unicode
  License), built by `tools/build_emoji.py` (negations skipped, generic words dropped, the most-used
  emojis first).

## Unicode License V3 (the emoji files)

The three emoji files above are derived from Unicode data (`emoji-test.txt` and CLDR annotations).
This notice covers them:

```
UNICODE LICENSE V3

COPYRIGHT AND PERMISSION NOTICE

Copyright © 1991-2025 Unicode, Inc.

NOTICE TO USER: Carefully read the following legal agreement. BY
DOWNLOADING, INSTALLING, COPYING OR OTHERWISE USING DATA FILES, AND/OR
SOFTWARE, YOU UNEQUIVOCALLY ACCEPT, AND AGREE TO BE BOUND BY, ALL OF THE
TERMS AND CONDITIONS OF THIS AGREEMENT. IF YOU DO NOT AGREE, DO NOT
DOWNLOAD, INSTALL, COPY, DISTRIBUTE OR USE THE DATA FILES OR SOFTWARE.

Permission is hereby granted, free of charge, to any person obtaining a
copy of data files and any associated documentation (the "Data Files") or
software and any associated documentation (the "Software") to deal in the
Data Files or Software without restriction, including without limitation
the rights to use, copy, modify, merge, publish, distribute, and/or sell
copies of the Data Files or Software, and to permit persons to whom the
Data Files or Software are furnished to do so, provided that either (a)
this copyright and permission notice appear with all copies of the Data
Files or Software, or (b) this copyright and permission notice appear in
associated Documentation.

THE DATA FILES AND SOFTWARE ARE PROVIDED "AS IS", WITHOUT WARRANTY OF ANY
KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT OF
THIRD PARTY RIGHTS.

IN NO EVENT SHALL THE COPYRIGHT HOLDER OR HOLDERS INCLUDED IN THIS NOTICE
BE LIABLE FOR ANY CLAIM, OR ANY SPECIAL INDIRECT OR CONSEQUENTIAL DAMAGES,
OR ANY DAMAGES WHATSOEVER RESULTING FROM LOSS OF USE, DATA OR PROFITS,
WHETHER IN AN ACTION OF CONTRACT, NEGLIGENCE OR OTHER TORTIOUS ACTION,
ARISING OUT OF OR IN CONNECTION WITH THE USE OR PERFORMANCE OF THE DATA
FILES OR SOFTWARE.

Except as contained in this notice, the name of a copyright holder shall
not be used in advertising or otherwise to promote the sale, use or other
dealings in these Data Files or Software without prior written
authorization of the copyright holder.

SPDX-License-Identifier: Unicode-3.0
```
