#import "OperatorWordEngine.h"
#include "dictus_trie.h"
#include "dictus_trie_format.h"
#include "dictus_scorer.h"
#include "dictus_proximity.h"
#include "dictus_ngram.h"
#include <algorithm>
#include <cmath>
#include <cstring>
#include <string>
#include <vector>

using namespace dictus;

namespace {

std::vector<uint16_t> utf16(NSString *s) {
    std::vector<uint16_t> out(s.length);
    [s getCharacters:(unichar *)out.data() range:NSMakeRange(0, s.length)];
    return out;
}

NSString *string(const std::vector<uint16_t> &chars) {
    return [NSString stringWithCharacters:(const unichar *)chars.data() length:chars.size()];
}

uint32_t nodeSize(const TrieNode &n) {
    uint32_t size = 1 + ((n.flags & FLAG_MULTI_CHAR) ? 1 : 0) + n.charCount * 2 + ((n.flags & FLAG_TERMINAL) ? 2 : 0);
    int p = childrenPtrSize(n.flags);
    return size + (p ? 1 + p : 0);
}

struct Hit { std::vector<uint16_t> word; uint16_t frequency; };

// Keep the highest frequencies in order. Equal scores retain trie traversal order.
void consider(std::vector<Hit> &hits, size_t limit, const std::vector<uint16_t> &word, uint16_t frequency) {
    if (hits.size() == limit && frequency <= hits.back().frequency) return;
    if (hits.size() == limit) hits.pop_back();
    auto position = std::upper_bound(hits.begin(), hits.end(), frequency,
        [](uint16_t score, const Hit &hit) { return score > hit.frequency; });
    hits.insert(position, Hit{word, frequency});
}

void collect(const Trie &t, uint32_t offset, int count, std::vector<uint16_t> &buf, std::vector<Hit> &hits, size_t limit) {
    for (int i = 0; i < count; i++) {
        TrieNode n = t.readNode(offset);
        if (!n.charCount) return;
        size_t mark = buf.size();
        for (int k = 0; k < n.charCount; k++) { uint16_t c; memcpy(&c, &n.chars[k], 2); buf.push_back(c); }
        if (n.flags & FLAG_TERMINAL) consider(hits, limit, buf, n.frequency);
        if (childrenPtrSize(n.flags) && n.childCount) collect(t, n.childrenOffset, n.childCount, buf, hits, limit);
        buf.resize(mark);
        offset += nodeSize(n);
    }
}

} // namespace

@implementation OperatorWordEngine {
    Trie _trie;
    NgramEngine _ngrams;
    NSString *_pendingNgramPath;
    ProximityMap _proximity;
    AccentCostTable _accents;
    Scorer _scorer;
}

- (nullable instancetype)initWithWordsPath:(NSString *)wordsPath ngramsPath:(NSString *)ngramsPath {
    if (!(self = [super init])) return nil;
    if (!_trie.loadMmap(wordsPath.fileSystemRepresentation)) return nil;
    _pendingNgramPath = [ngramsPath copy];

    // QWERTY key distance: neighbouring keys are cheap substitutions.
    const char *rows[] = {"qwertyuiop", "asdfghjkl", "zxcvbnm"};
    const float shift[] = {0, 0.5f, 1.5f};
    std::vector<uint16_t> keys;
    std::vector<std::pair<float, float>> at;
    for (int r = 0; r < 3; r++)
        for (int c = 0; rows[r][c]; c++) { keys.push_back(rows[r][c]); at.push_back({c + shift[r], (float)r}); }
    std::vector<float> distances(keys.size() * keys.size());
    for (size_t i = 0; i < keys.size(); i++)
        for (size_t j = 0; j < keys.size(); j++) {
            float d = std::hypot(at[i].first - at[j].first, at[i].second - at[j].second);
            distances[i * keys.size() + j] = i == j ? 0 : (d < 1.3f ? 0.4f : 1.0f);
        }
    _proximity.setTable(keys.data(), (int)keys.size(), distances.data());

    // A missing accent is nearly free: cafe → café, ideeen → ideeën.
    const char16_t *accented[] = {u"aàáâäã", u"eèéêë", u"iìíîï", u"oòóôöõ", u"uùúûü", u"cç", u"nñ"};
    std::vector<uint16_t> from, to;
    std::vector<float> costs;
    for (auto group : accented) {
        for (int i = 1; group[i]; i++) {
            from.push_back(group[0]); to.push_back(group[i]); costs.push_back(0.1f);
            from.push_back(group[i]); to.push_back(group[0]); costs.push_back(0.3f);
        }
    }
    _accents.setPairs(from.data(), to.data(), costs.data(), (int)costs.size());
    _scorer.setProximityMap(&_proximity);
    _scorer.setAccentCostTable(&_accents);
    return self;
}

- (NSArray<NSString *> *)completionsForPrefix:(NSString *)prefix max:(NSUInteger)max {
    std::vector<uint16_t> p = utf16(prefix), buf;
    if (p.empty() || max == 0) return @[];
    uint32_t offset = HEADER_SIZE;
    int count = _trie.rootChildCount();
    size_t pos = 0;
    std::vector<Hit> hits;
    while (true) {
        bool moved = false;
        uint32_t o = offset;
        for (int i = 0; i < count; i++) {
            TrieNode n = _trie.readNode(o);
            if (!n.charCount) break;
            uint16_t first;
            memcpy(&first, &n.chars[0], 2);
            if (first == p[pos]) {
                std::vector<uint16_t> chars(n.charCount);
                memcpy(chars.data(), n.chars, n.charCount * 2);
                size_t k = 0;
                while (k < chars.size() && pos + k < p.size() && chars[k] == p[pos + k]) k++;
                if (pos + k == p.size()) {  // the prefix ends inside or at the end of this node
                    buf.insert(buf.end(), chars.begin(), chars.end());
                    if ((n.flags & FLAG_TERMINAL) && buf != p) consider(hits, max, buf, n.frequency);
                    if (childrenPtrSize(n.flags) && n.childCount) collect(_trie, n.childrenOffset, n.childCount, buf, hits, max);
                    goto done;
                }
                if (k < chars.size()) goto done;
                buf.insert(buf.end(), chars.begin(), chars.end());
                pos += k;
                offset = n.childrenOffset;
                count = n.childCount;
                moved = true;
                break;
            }
            o += nodeSize(n);
        }
        if (!moved) break;
    }
done:
    NSMutableArray<NSString *> *out = [NSMutableArray arrayWithCapacity:hits.size()];
    for (const Hit &hit : hits) [out addObject:string(hit.word)];
    return out;
}

- (NSArray<NSString *> *)correctionsFor:(NSString *)word max:(NSUInteger)max {
    std::vector<uint16_t> w = utf16(word);
    if (w.empty()) return @[];
    float maxEdit = w.size() <= 3 ? 1.0f : 2.0f;
    NSMutableOrderedSet<NSString *> *out = [NSMutableOrderedSet orderedSet];
    // Swapped neighbours (vandaga → vandaag, thnaks → thanks) cost two substitutions in the
    // scorer and lose to unrelated words, so known swaps come first, most frequent first.
    std::vector<Hit> swaps;
    for (size_t i = 0; i + 1 < w.size(); i++) {
        if (w[i] == w[i + 1]) continue;
        std::vector<uint16_t> t = w;
        std::swap(t[i], t[i + 1]);
        uint16_t f = _trie.getFrequency(t.data(), (int)t.size());
        if (f) swaps.push_back({t, f});
    }
    std::sort(swaps.begin(), swaps.end(), [](const Hit &a, const Hit &b) { return a.frequency > b.frequency; });
    for (const Hit &h : swaps) if (out.count < max) [out addObject:string(h.word)];
    for (const Candidate &c : _scorer.correct(_trie, w.data(), (int)w.size(), maxEdit, (int)max * 3)) {
        NSString *s = [NSString stringWithUTF8String:c.word];
        if (s && ![s isEqualToString:word]) [out addObject:s];
        if (out.count == max) break;
    }
    return out.array;
}

- (NSArray<NSString *> *)nextAfter:(NSString *)previous before:(nullable NSString *)beforePrevious max:(NSUInteger)max {
    NSMutableOrderedSet<NSString *> *out = [NSMutableOrderedSet orderedSet];
    if (_pendingNgramPath) {
        _ngrams.load(_pendingNgramPath.fileSystemRepresentation);
        _pendingNgramPath = nil;
    }
    if (beforePrevious.length) {
        for (const NgramResult &r : _ngrams.predictAfterWords(beforePrevious.UTF8String, previous.UTF8String, max))
            [out addObject:[NSString stringWithUTF8String:r.word.c_str()]];
    }
    if (out.count < max) {
        for (const NgramResult &r : _ngrams.predictAfterWord(previous.UTF8String, max)) {
            [out addObject:[NSString stringWithUTF8String:r.word.c_str()]];
            if (out.count == max) break;
        }
    }
    return out.array;
}

- (NSInteger)frequencyOf:(NSString *)word {
    std::vector<uint16_t> w = utf16(word);
    return w.empty() ? 0 : _trie.getFrequency(w.data(), (int)w.size());
}

@end
