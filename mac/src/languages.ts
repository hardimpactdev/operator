/** Whisper large-v3 languages, from mlx-audio's Whisper tokenizer (LANGUAGES), with its
 *  English names. Detection chooses among all of them. */
const whisperLanguages: Record<string, string> = {
  en: "English", zh: "Chinese", de: "German", es: "Spanish", ru: "Russian", ko: "Korean", fr: "French",
  ja: "Japanese", pt: "Portuguese", tr: "Turkish", pl: "Polish", ca: "Catalan", nl: "Dutch", ar: "Arabic",
  sv: "Swedish", it: "Italian", id: "Indonesian", hi: "Hindi", fi: "Finnish", vi: "Vietnamese", he: "Hebrew",
  uk: "Ukrainian", el: "Greek", ms: "Malay", cs: "Czech", ro: "Romanian", da: "Danish", hu: "Hungarian",
  ta: "Tamil", "no": "Norwegian", th: "Thai", ur: "Urdu", hr: "Croatian", bg: "Bulgarian", lt: "Lithuanian",
  la: "Latin", mi: "Maori", ml: "Malayalam", cy: "Welsh", sk: "Slovak", te: "Telugu", fa: "Persian",
  lv: "Latvian", bn: "Bengali", sr: "Serbian", az: "Azerbaijani", sl: "Slovenian", kn: "Kannada",
  et: "Estonian", mk: "Macedonian", br: "Breton", eu: "Basque", "is": "Icelandic", hy: "Armenian",
  ne: "Nepali", mn: "Mongolian", bs: "Bosnian", kk: "Kazakh", sq: "Albanian", sw: "Swahili", gl: "Galician",
  mr: "Marathi", pa: "Punjabi", si: "Sinhala", km: "Khmer", sn: "Shona", yo: "Yoruba", so: "Somali",
  af: "Afrikaans", oc: "Occitan", ka: "Georgian", be: "Belarusian", tg: "Tajik", sd: "Sindhi",
  gu: "Gujarati", am: "Amharic", yi: "Yiddish", lo: "Lao", uz: "Uzbek", fo: "Faroese", ht: "Haitian Creole",
  ps: "Pashto", tk: "Turkmen", nn: "Nynorsk", mt: "Maltese", sa: "Sanskrit", lb: "Luxembourgish",
  my: "Myanmar", bo: "Tibetan", tl: "Tagalog", mg: "Malagasy", "as": "Assamese", tt: "Tatar",
  haw: "Hawaiian", ln: "Lingala", ha: "Hausa", ba: "Bashkir", jw: "Javanese", su: "Sundanese",
  yue: "Cantonese",
};

/** Whisper's language codes. */
export const whisperLanguageCodes = Object.keys(whisperLanguages);

const known = (code: string) => Object.prototype.hasOwnProperty.call(whisperLanguages, code);

/** The stored setting for automatic detection (`operator.language`). */
export const DETECT_LANGUAGE = "auto";

/** Settings choices: detection first, then every language by English name. */
export const languageChoices: [string, string][] = [
  [DETECT_LANGUAGE, "Detect language"],
  ...Object.entries(whisperLanguages).sort(([, a], [, b]) => a.localeCompare(b, "en")),
];

/** A saved `operator.language` value Whisper accepts; anything else means detection. */
export function languageSetting(value: unknown): string {
  return typeof value === "string" && known(value) ? value : DETECT_LANGUAGE;
}

let displayNames: Intl.DisplayNames | undefined;
/** English name for any language code: Whisper's own name, else the system's, else the code. */
export function languageName(code: string): string {
  const key = code.toLowerCase();
  if (known(key)) return whisperLanguages[key];
  try {
    displayNames ??= new Intl.DisplayNames(["en"], { type: "language" });
    const name = displayNames.of(key);
    if (name && name.toLowerCase() !== key) return name;
  } catch { /* Not a well-formed language tag. */ }
  return code.toUpperCase();
}
