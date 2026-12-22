// Suggestions and language detection for the mockup. `data/words.json` and `data/next.json` hold a
// small hand-written sample of common Dutch and English words and next words, enough to show the
// design. The real keyboard uses the dictionaries described in ../Keyboard/Dictionaries/NOTICE.md,
// which you generate yourself. Completions here are by frequency only; the real engine also
// corrects typos, and the real detector is Apple's NaturalLanguage.
import data from "./data/words.json";
import nextWords from "./data/next.json";

export type Language = "nl" | "en";
/** The space bar's label per language, as on Apple's keyboards. */
export const SPACE_LABELS: Record<Language, string> = { nl: "spatie", en: "space" };

const NEXT = nextWords as Record<Language, Record<string, string[]>>;
const RANK: Record<Language, Map<string, number>> = {
  nl: new Map(data.nl.map((w, i) => [w, i])),
  en: new Map(data.en.map((w, i) => [w, i])),
};
const START: Record<Language, string[]> = { nl: ["Ik", "Hoi", "Ja"], en: ["I", "Hey", "Sure"] };
const other = (language: Language): Language => (language === "nl" ? "en" : "nl");

/** Three suggestions for the text before the cursor: [as typed, best, other] while typing a word;
 *  next words after a space. The current language's words come first, the other's after. */
export function suggest(before: string, language: Language): { typed?: string; words: string[] } {
  const partial = before.match(/[\p{L}']*$/u)?.[0] ?? "";
  if (!partial) {
    if (!before.trim()) return { words: START[language] };
    const last = lastWords(before, 1)[0] ?? "";
    return { words: (NEXT[language][last] ?? NEXT[other(language)][last] ?? START[language]).slice(0, 3) };
  }
  const lower = partial.toLowerCase();
  const capital = partial[0] !== partial[0].toLowerCase();
  const matches: string[] = [];
  for (const list of [language, other(language)].map((l) => (l === "nl" ? data.nl : data.en))) {
    for (const word of list) {
      if (matches.length === 2) break;
      if (word !== lower && word.startsWith(lower) && !matches.includes(word)) matches.push(word);
    }
  }
  return { typed: partial, words: matches.map((w) => (capital ? w[0].toUpperCase() + w.slice(1) : w)) };
}

/** The language of the last five words, or null when unsure. A word counts for a language when
 *  that language knows it and the other does not use it often (`is`, `in`, `me`, `die` count for
 *  neither). Sure means at least three such words for one language and at most one for the other. */
export function detectLanguage(before: string): Language | null {
  const words = lastWords(before, 5);
  const votes = { nl: 0, en: 0 };
  for (const word of words) {
    const nl = RANK.nl.get(word), en = RANK.en.get(word);
    if (nl !== undefined && (en === undefined || en > 3000)) votes.nl++;
    else if (en !== undefined && (nl === undefined || nl > 3000)) votes.en++;
  }
  if (votes.nl >= 3 && votes.en <= 1) return "nl";
  if (votes.en >= 3 && votes.nl <= 1) return "en";
  return null;
}

/** The language a chosen suggestion belongs to, when only one of the two knows it. Choosing a
 *  word is deliberate, so one such word is enough to switch. */
export function languageOfWord(word: string): Language | null {
  const w = word.toLowerCase();
  const nl = RANK.nl.has(w), en = RANK.en.has(w);
  return nl && !en ? "nl" : en && !nl ? "en" : null;
}

function lastWords(text: string, count: number): string[] {
  return (text.toLowerCase().match(/[\p{L}']+/gu) ?? []).slice(-count);
}
