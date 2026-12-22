// Queries Dictus's engine (vendored C++) with the Dutch dictionaries: corrections with QWERTY
// proximity, prefix completions (by frequency) and next-word predictions.
#include "dictus_trie.h"
#include "dictus_trie_format.h"
#include "dictus_scorer.h"
#include "dictus_proximity.h"
#include "dictus_ngram.h"
#include <algorithm>
#include <cmath>
#include <cstdio>
#include <cstring>
#include <string>
#include <vector>
using namespace dictus;

static std::vector<uint16_t> u16(const std::string& s) {
  std::vector<uint16_t> out;
  for (size_t i = 0; i < s.size();) {
    unsigned char c = s[i];
    if (c < 0x80) { out.push_back(c); i++; }
    else if ((c >> 5) == 6) { out.push_back(((c & 0x1F) << 6) | (s[i + 1] & 0x3F)); i += 2; }
    else { out.push_back(((c & 0x0F) << 12) | ((s[i + 1] & 0x3F) << 6) | (s[i + 2] & 0x3F)); i += 3; }
  }
  return out;
}
static std::string u8(const std::vector<uint16_t>& v) {
  std::string s;
  for (uint16_t c : v) {
    if (c < 0x80) s += (char)c;
    else if (c < 0x800) { s += (char)(0xC0 | (c >> 6)); s += (char)(0x80 | (c & 0x3F)); }
    else { s += (char)(0xE0 | (c >> 12)); s += (char)(0x80 | ((c >> 6) & 0x3F)); s += (char)(0x80 | (c & 0x3F)); }
  }
  return s;
}
static uint32_t nodeSize(const TrieNode& n) {
  uint32_t size = 1 + ((n.flags & FLAG_MULTI_CHAR) ? 1 : 0) + n.charCount * 2 + ((n.flags & FLAG_TERMINAL) ? 2 : 0);
  int p = childrenPtrSize(n.flags);
  return size + (p ? 1 + p : 0);
}
struct Hit { std::string word; uint16_t freq; };
static void collect(const Trie& t, uint32_t offset, int count, std::vector<uint16_t>& buf, std::vector<Hit>& hits) {
  for (int i = 0; i < count; i++) {
    TrieNode n = t.readNode(offset);
    if (!n.charCount) return;
    size_t mark = buf.size();
    for (int k = 0; k < n.charCount; k++) { uint16_t c; memcpy(&c, &n.chars[k], 2); buf.push_back(c); }
    if (n.flags & FLAG_TERMINAL) hits.push_back({u8(buf), n.frequency});
    if (childrenPtrSize(n.flags) && n.childCount) collect(t, n.childrenOffset, n.childCount, buf, hits);
    buf.resize(mark);
    offset += nodeSize(n);
  }
}
// Completions: find the node covering the prefix, then every word below it, most frequent first.
static std::vector<Hit> complete(const Trie& t, const std::string& prefix, size_t max) {
  std::vector<uint16_t> p = u16(prefix), buf;
  uint32_t offset = HEADER_SIZE; int count = t.rootChildCount(); size_t pos = 0;
  std::vector<Hit> hits;
  while (true) {
    bool moved = false;
    uint32_t o = offset;
    for (int i = 0; i < count; i++) {
      TrieNode n = t.readNode(o);
      uint16_t first; memcpy(&first, &n.chars[0], 2);
      if (first == p[pos]) {
        std::vector<uint16_t> chars;
        for (int k = 0; k < n.charCount; k++) { uint16_t c; memcpy(&c, &n.chars[k], 2); chars.push_back(c); }
        size_t k = 0;
        while (k < chars.size() && pos + k < p.size() && chars[k] == p[pos + k]) k++;
        if (pos + k == p.size()) {  // prefix ends inside or at the end of this node
          buf.insert(buf.end(), chars.begin(), chars.end());
          if (n.flags & FLAG_TERMINAL) hits.push_back({u8(buf), n.frequency});
          if (childrenPtrSize(n.flags) && n.childCount) collect(t, n.childrenOffset, n.childCount, buf, hits);
          std::sort(hits.begin(), hits.end(), [](auto& a, auto& b) { return a.freq > b.freq; });
          if (hits.size() > max) hits.resize(max);
          return hits;
        }
        if (k < chars.size()) return hits;
        buf.insert(buf.end(), chars.begin(), chars.end());
        pos += k; offset = n.childrenOffset; count = n.childCount; moved = true;
        break;
      }
      o += nodeSize(n);
    }
    if (!moved) return hits;
  }
}

int main(int argc, char** argv) {
  Trie trie; NgramEngine ngrams;
  if (!trie.loadMmap(argv[1]) || !ngrams.load(argv[2])) { fprintf(stderr, "load failed\n"); return 1; }
  // QWERTY proximity: neighbouring keys cost 0.4, others 1.
  const char* rows[] = {"qwertyuiop", "asdfghjkl", "zxcvbnm"};
  const float shift[] = {0, 0.5f, 1.5f};
  std::vector<uint16_t> keys; std::vector<std::pair<float, float>> at;
  for (int r = 0; r < 3; r++) for (int c = 0; rows[r][c]; c++) { keys.push_back(rows[r][c]); at.push_back({c + shift[r], (float)r}); }
  std::vector<float> dist(keys.size() * keys.size());
  for (size_t i = 0; i < keys.size(); i++) for (size_t j = 0; j < keys.size(); j++) {
    float d = std::hypot(at[i].first - at[j].first, at[i].second - at[j].second);
    dist[i * keys.size() + j] = i == j ? 0 : (d < 1.3f ? 0.4f : 1.0f);
  }
  ProximityMap proximity; proximity.setTable(keys.data(), (int)keys.size(), dist.data());
  Scorer scorer; scorer.setProximityMap(&proximity);
  if (argc > 3 && std::string(argv[3]) == "--dump-next") {  // words on stdin → word<TAB>next,next,next
    char line[256];
    while (fgets(line, sizeof line, stdin)) {
      line[strcspn(line, "\n")] = 0;
      auto r = ngrams.predictAfterWord(line, 3);
      if (r.empty()) continue;
      printf("%s\t", line);
      for (size_t i = 0; i < r.size(); i++) printf(i ? ",%s" : "%s", r[i].word.c_str());
      printf("\n");
    }
    return 0;
  }
  printf("words: %u\n", trie.wordCount());
  for (int i = 3; i < argc; i++) {
    std::string arg = argv[i];
    std::string mode = arg.substr(0, arg.find(':')), text = arg.substr(arg.find(':') + 1);
    std::string line;
    if (mode == "fix") {
      auto in = u16(text);
      bool known = trie.wordExists(in.data(), (int)in.size());
      for (auto& c : scorer.correct(trie, in.data(), (int)in.size(), 2.0f, 4)) line += std::string(c.word) + "  ";
      printf("%-22s %s→ %s\n", ("fix " + text).c_str(), known ? "(known) " : "", line.c_str());
    } else if (mode == "complete") {
      for (auto& h : complete(trie, text, 4)) line += h.word + "  ";
      printf("%-22s → %s\n", ("complete " + text).c_str(), line.c_str());
    } else {
      std::vector<NgramResult> r;
      auto space = text.find(' ');
      r = space == std::string::npos ? ngrams.predictAfterWord(text.c_str(), 5)
                                     : ngrams.predictAfterWords(text.substr(0, space).c_str(), text.substr(space + 1).c_str(), 5);
      for (auto& x : r) line += x.word + "  ";
      printf("%-22s → %s\n", ("next '" + text + "'").c_str(), line.c_str());
    }
  }
}
