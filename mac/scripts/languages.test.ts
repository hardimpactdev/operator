import { expect, test } from "bun:test";
import { languageChoices, languageName, languageSetting } from "../src/languages";
import { languageLabel } from "../src/transcripts";

test("detection comes first, then all 100 Whisper languages sorted by English name", () => {
  expect(languageChoices[0]).toEqual(["auto", "Detect language"]);
  const names = languageChoices.slice(1).map(([, name]) => name);
  expect(names).toHaveLength(100);
  expect(names).toEqual([...names].sort((a, b) => a.localeCompare(b, "en")));
});

test("saved settings: existing en and nl keep working; unknown values mean detection", () => {
  for (const code of ["auto", "en", "nl", "de", "haw", "yue"]) expect(languageSetting(code)).toBe(code);
  for (const value of ["xx", "toString", "", null, 3]) expect(languageSetting(value)).toBe("auto");
});

test("transcript tags name every detected language except English", () => {
  expect(languageLabel("en")).toBeUndefined();
  expect(languageLabel("auto")).toBeUndefined();
  expect(languageLabel(undefined)).toBeUndefined();
  expect(languageLabel("nl")).toBe("Dutch");
  expect(languageLabel("ja")).toBe("Japanese");
  expect(languageLabel("jw")).toBe("Javanese");
  expect(languageName("zu")).toBe("Zulu"); // outside Whisper's list: the system's name
  expect(languageName("x1")).toBe("X1");
});
