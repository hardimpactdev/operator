import { describe, expect, test } from "bun:test";
import { addTerms, appScopes, dictionaryFile, mergeDictionary, mergeSummary, STORED_LIMIT, noApps, readApps, removeTerm, renameTerm, RECORDING_LIMIT, setWordApps, termsIn, wordsFor, type DictionaryApps } from "../src/dictionary";

const t3 = { id: "com.t3tools.t3code", name: "T3 Code" };
const mail = { id: "com.apple.mail", name: "Mail" };
function change(text: string, apps: DictionaryApps, scope: typeof t3 | null, values: string[]) {
  const result = addTerms(text, apps, scope, values);
  if ("error" in result) throw new Error(result.error);
  return result;
}

describe("app dictionaries", () => {
  test("existing words stay global and old data reads safely", () => {
    expect(wordsFor("Orbit\nRooms", readApps(null))).toEqual(["Orbit", "Rooms"]);
    expect(readApps({ names: { x: 1 }, words: { a: "x", b: [2, "id"] } })).toEqual({ names: {}, words: { b: ["id"] } });
  });

  test("app words come first and only in their app", () => {
    let d = change("Orbit", noApps, t3, ["Forksmith", "pgbouncer"]);
    d = change(d.text, d.apps, mail, ["Acme"]);
    expect(wordsFor(d.text, d.apps, t3.id)).toEqual(["Forksmith", "pgbouncer", "Orbit"]);
    expect(wordsFor(d.text, d.apps, mail.id)).toEqual(["Acme", "Orbit"]);
    expect(wordsFor(d.text, d.apps, "com.other")).toEqual(["Orbit"]);
    expect(wordsFor(d.text, d.apps)).toEqual(["Orbit"]);
    expect(appScopes(d.text, d.apps)).toEqual([{ ...mail, count: 1 }, { ...t3, count: 2 }]);
  });

  test("a word can belong to several apps; removing the last app deletes it", () => {
    let d = change("", noApps, t3, ["Forksmith"]);
    d = change(d.text, d.apps, mail, ["forksmith"]);
    expect(d.apps.words.forksmith).toEqual([t3.id, mail.id]);
    let r = removeTerm(d.text, d.apps, t3.id, "Forksmith");
    expect(termsIn(r.text, r.apps, null)).toEqual([]);
    expect(termsIn(r.text, r.apps, mail.id)).toEqual(["Forksmith"]);
    r = removeTerm(r.text, r.apps, mail.id, "Forksmith");
    expect(r.text).toBe("");
    expect(r.apps).toEqual({ names: {}, words: {} });
  });

  test("global words stay global; adding to all apps drops app tags", () => {
    const d = change("Orbit", noApps, t3, ["orbit"]);
    expect(d.note).toBe("“Orbit” is already used in all apps.");
    expect(termsIn(d.text, d.apps, null)).toEqual(["Orbit"]);
    const scoped = change("", noApps, t3, ["Kafka"]);
    const global = change(scoped.text, scoped.apps, null, ["Kafka"]);
    expect(termsIn(global.text, global.apps, null)).toEqual(["Kafka"]);
    expect(global.apps.names).toEqual({});
  });

  test("a recording gets every stored word in Operator, app words first", () => {
    // Cohere takes no prompt; all stored terms reach post-processing.
    expect(RECORDING_LIMIT).toBe(STORED_LIMIT);
    const globals = Array.from({ length: 299 }, (_, i) => `global${i}`);
    let d = change("", noApps, null, globals);
    d = change(d.text, d.apps, t3, ["Forksmith"]);
    const words = wordsFor(d.text, d.apps, t3.id);
    expect(words.length).toBe(300);
    expect(words[0]).toBe("Forksmith");
  });

  test("setting a word's apps replaces them; none means every app", () => {
    const d = change("Orbit", noApps, t3, ["Kafka"]);
    let r = setWordApps(d.text, d.apps, "kafka", [mail, t3]);
    expect(r.apps.words.kafka).toEqual([mail.id, t3.id]);
    r = setWordApps(r.text, r.apps, "Kafka", []);
    expect(termsIn(r.text, r.apps, null)).toEqual(["Orbit", "Kafka"]);
    expect(r.apps).toEqual({ names: {}, words: {} });
  });

  test("renaming keeps the word's place and apps; clashes and empty names are refused", () => {
    const d = change("Orbit\nT3\nQwen", noApps, t3, ["DLF"]);
    const tagged = setWordApps(d.text, d.apps, "T3", [t3]);
    const r = renameTerm(tagged.text, tagged.apps, "T3", "  T3   Code ");
    if ("error" in r) throw new Error(r.error);
    expect(r.name).toBe("T3 Code");
    expect(r.text).toBe("Orbit\nT3 Code\nQwen\nDLF");
    expect(r.apps.words["t3 code"]).toEqual([t3.id]);
    expect(r.apps.words.t3).toBeUndefined();
    const cased = renameTerm(r.text, r.apps, "qwen", "QWEN");
    expect("error" in cased ? cased.error : cased.text).toBe("Orbit\nT3 Code\nQWEN\nDLF");
    expect(renameTerm(r.text, r.apps, "Qwen", "orbit")).toEqual({ error: "“orbit” is already in the dictionary." });
    expect(renameTerm(r.text, r.apps, "Qwen", "   ")).toEqual({ error: "Type a word, or use Delete word." });
    expect(renameTerm(r.text, r.apps, "Qwen", "a, b")).toEqual({ error: "A word can't contain a comma." });
  });

  test("storage is bounded", () => {
    const many = Array.from({ length: 301 }, (_, i) => `w${i}`);
    expect(addTerms("", noApps, null, many)).toEqual({ error: "The dictionary holds up to 300 words." });
  });
});

describe("dictionary files", () => {
  const merge = (text: string, apps: DictionaryApps, file: string) => {
    const result = mergeDictionary(text, apps, file);
    if ("error" in result) throw new Error(result.error);
    return result;
  };
  test("an export imports into an empty dictionary as it was", () => {
    const d = change("Qwen", noApps, t3, ["Forksmith"]);
    const file = dictionaryFile(d.text, d.apps, "Operator Dev", new Date("2026-10-02T08:00:00Z"));
    expect(JSON.parse(file)).toMatchObject({ format: "operator-dictionary", version: 1, app: "Operator Dev", exported: "2026-10-02T08:00:00.000Z" });
    const back = merge("", noApps, file);
    expect([back.text, back.apps, back.added, back.present]).toEqual([d.text, d.apps, 2, 0]);
  });
  test("merging never removes, reorders or narrows", () => {
    let d = change("Orbit\nRooms", noApps, t3, ["Forksmith"]);
    const file = JSON.stringify({ format: "operator-dictionary", version: 1, words: [
      { word: "ORBIT", apps: [mail] },        // global stays global
      { word: "forksmith" },                   // keeps T3 Code (never widened by dropping tags)
      { word: "Forksmith", apps: [mail] },     // gains Mail
      { word: " Statamic ,  CMS " },           // cleaned like the editor; commas would split words
      { word: 3 }, { nope: true }, null,       // ignored
    ] });
    const r = merge(d.text, d.apps, file);
    expect(r.text).toBe("Orbit\nRooms\nForksmith\nStatamic CMS");
    expect(r.apps.words).toEqual({ forksmith: [t3.id, mail.id] });
    expect(r.apps.names).toEqual({ [t3.id]: t3.name, [mail.id]: mail.name });
    expect([r.added, r.present]).toEqual([1, 3]);
    expect(mergeSummary(r)).toBe("Added 1 word, 3 already there.");
  });
  test("full dictionaries and foreign files", () => {
    const full = Array.from({ length: STORED_LIMIT - 1 }, (_, i) => `w${i}`).join("\n");
    const r = merge(full, noApps, JSON.stringify({ format: "operator-dictionary", version: 1, words: [{ word: "a" }, { word: "b" }] }));
    expect([r.added, r.full]).toEqual([1, 1]);
    expect(mergeSummary(r)).toBe(`Added 1 word, 1 word not added: the dictionary holds up to ${STORED_LIMIT}.`);
    for (const bad of ["", "not json", "[]", '{"format":"other","version":1,"words":[]}', '{"format":"operator-dictionary","words":[]}'])
      expect(mergeDictionary("", noApps, bad)).toEqual({ error: "This file is not an Operator dictionary. Choose a file made with Export." });
    expect(mergeDictionary("", noApps, '{"format":"operator-dictionary","version":2,"words":[]}')).toEqual({ error: "This dictionary comes from a newer Operator. Update Operator to import it." });
  });
});
