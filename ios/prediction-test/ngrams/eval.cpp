// How often is the right next word among the keyboard's suggestions? Uses the keyboard's own
// n-gram engine (Keyboard/Engine/AOSPTrie) with the lookup of OperatorWordEngine.nextAfter: the last
// two words (trigram, Stupid Backoff), filled up from the last word (bigram).
//   eval <ngrams.bin> <test.tok> [max_sentences]
// test.tok: "<s> word word ..." per line (tokenize.py). <s> is not used as a context here, as the
// keyboard does not pass it yet (unless --sentence-start).
#include "dictus_ngram.h"
#include <cstdio>
#include <cstring>
#include <fstream>
#include <sstream>
#include <string>
#include <vector>
using namespace dictus;

int main(int argc, char** argv) {
    if (argc < 3) { fprintf(stderr, "eval ngrams.bin test.tok [max] [--sentence-start]\n"); return 1; }
    NgramEngine ngrams;
    if (!ngrams.load(argv[1])) { fprintf(stderr, "cannot load %s\n", argv[1]); return 1; }
    long max = argc > 3 && argv[3][0] != '-' ? atol(argv[3]) : 20000;
    bool start = false;
    for (int i = 3; i < argc; i++) if (!strcmp(argv[i], "--sentence-start")) start = true;
    std::ifstream in(argv[2]);
    std::string line;
    long sentences = 0, total = 0, top1 = 0, top3 = 0, none = 0;
    while (sentences < max && std::getline(in, line)) {
        std::istringstream ss(line);
        std::vector<std::string> w; std::string t;
        while (ss >> t) w.push_back(t);
        sentences++;
        for (size_t i = 1; i + 1 < w.size(); i++) {  // predict w[i+1] after w[i] (and w[i-1])
            if (w[i] == "<s>") continue;
            std::string prev = w[i], before = (i >= 1) ? w[i - 1] : "";
            if (before == "<s>" && !start) before = "";
            std::vector<std::string> out;
            auto add = [&](const std::vector<NgramResult>& rs) {
                for (auto& r : rs) {
                    if (out.size() == 3) break;
                    bool dup = false; for (auto& o : out) if (o == r.word) dup = true;
                    if (!dup) out.push_back(r.word);
                }
            };
            if (!before.empty()) add(ngrams.predictAfterWords(before.c_str(), prev.c_str(), 3));
            if (out.size() < 3) add(ngrams.predictAfterWord(prev.c_str(), 3));
            const std::string& target = w[i + 1];
            total++;
            if (out.empty()) none++;
            for (size_t k = 0; k < out.size(); k++) if (out[k] == target) { if (k == 0) top1++; top3++; break; }
        }
    }
    printf("%ld sentences, %ld next words: right first %.1f%%, among three %.1f%%, nothing suggested %.1f%%\n",
           sentences, total, 100.0 * top1 / total, 100.0 * top3 / total, 100.0 * none / total);
}
