// Operator's bridge to Dictus's word engine (AOSPTrie/, vendored C++): one language's dictionary
// (a frequency trie) and next-word data (n-grams). No C++ in this header, so Swift can import it.
#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface OperatorWordEngine : NSObject

/// Opens `<dictionaries>/<language>_spellcheck.bin` and `<language>_ngrams.bin` (memory-mapped; renamed from Dictus's .dict, which Xcode reads as a property list).
- (nullable instancetype)initWithWordsPath:(NSString *)wordsPath ngramsPath:(NSString *)ngramsPath;

/// Most frequent words starting with `prefix` (lowercase), excluding the prefix itself.
- (NSArray<NSString *> *)completionsForPrefix:(NSString *)prefix max:(NSUInteger)max;
/// Likely intended words for a typo: swapped neighbours first, then edit distance with QWERTY key
/// distance and accents.
- (NSArray<NSString *> *)correctionsFor:(NSString *)word max:(NSUInteger)max;
/// Next words after one or two words (two first, then one).
- (NSArray<NSString *> *)nextAfter:(NSString *)previous before:(nullable NSString *)beforePrevious max:(NSUInteger)max;
/// Frequency (0–65535, log-scaled) or 0 for an unknown word.
- (NSInteger)frequencyOf:(NSString *)word;

@end

NS_ASSUME_NONNULL_END
