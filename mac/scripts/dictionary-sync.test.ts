import { describe, expect, test } from "bun:test";
import { addTerms, noApps, setWordApps, type DictionaryApps } from "../src/dictionary";
import { applyRemote, emptySync, noteDeleted, notePut, pendingPutWords, readSync, track, type RemoteWord } from "../src/dictionarySync";

const t3 = { id: "com.t3tools.t3code", name: "T3 Code" };
let n = 0;
const uuid = () => `00000000-0000-4000-8000-${String(++n).padStart(12, "0")}`;

function scoped(text: string, apps: DictionaryApps, scope: typeof t3 | null, values: string[]) {
  const result = addTerms(text, apps, scope, values);
  if ("error" in result) throw new Error(result.error);
  return result;
}

describe("generic dictionary sync", () => {
  test("generic words are pushed and app words stay local", () => {
    n = 0;
    const local = scoped("Orbit", noApps, t3, ["Forksmith"]);
    const state = track(local.text, local.apps, emptySync, uuid);
    expect(pendingPutWords(local.text, state).map(item => item.word)).toEqual(["Orbit"]);
    expect(state.ids.forksmith).toBeUndefined();
    const removed = track("", local.apps, state, uuid);
    expect(removed.pendingDeletes).toEqual([state.ids["orbit"]]);
    expect(removed.ids["orbit"]).toBeUndefined();
  });

  test("a word that gains an app leaves the shared list", () => {
    n = 0;
    const first = track("Orbit", noApps, emptySync, uuid);
    const scopedWord = setWordApps("Orbit", noApps, "Orbit", [t3]);
    const next = track(scopedWord.text, scopedWord.apps, first, uuid);
    expect(next.pendingDeletes).toEqual([first.ids["orbit"]]);
    expect(pendingPutWords(scopedWord.text, next)).toEqual([]);
  });

  test("a server generic word arrives, an app word does not, and a delete does", () => {
    n = 0;
    const withApp = scoped("", noApps, t3, ["Forksmith"]);
    const added = addTerms(withApp.text, withApp.apps, null, ["Orbit"]);
    if ("error" in added) throw new Error(added.error);
    const local = added;
    let state = track(local.text, local.apps, emptySync, uuid);
    const page: RemoteWord[] = [
      { id: "server-orbit", word: "Orbit", apps: [] },
      { id: "server-qwen", word: "Qwen", apps: [] },
      { id: "server-mail", word: "MailWord", apps: [t3] },
    ];
    let applied = applyRemote(local.text, local.apps, state, page, 10);
    expect(applied.text.split("\n").sort()).toEqual(["Forksmith", "Orbit", "Qwen"]);
    expect(applied.state.ids["orbit"]).toBe("server-orbit");
    expect(applied.state.ids.qwen).toBe("server-qwen");
    expect(applied.state.pendingPuts).toEqual([]);
    expect(applied.text.includes("MailWord")).toBe(false);
    state = applied.state;
    applied = applyRemote(applied.text, applied.apps, { ...state, since: 10 }, [{ id: "server-qwen", word: "", deleted_at: 11 }], 12);
    expect(applied.text.split("\n").filter(Boolean).sort()).toEqual(["Forksmith", "Orbit"]);
    expect(applied.state.ids.qwen).toBeUndefined();
  });

  test("a delete on the server does not remove an app word of the same spelling", () => {
    const local = scoped("", noApps, t3, ["Orbit"]);
    const applied = applyRemote(local.text, local.apps, { ...emptySync, since: 1 }, [{ id: "server-orbit", word: "", apps: [], deleted_at: 2 }], 3);
    expect(applied.text).toBe("Orbit");
  });

  test("the first pull keeps a generic word that has not reached the server yet", () => {
    n = 0;
    const state = track("LocalOnly", noApps, emptySync, uuid);
    const applied = applyRemote("LocalOnly", noApps, state, [], 4);
    expect(applied.text).toBe("LocalOnly");
    expect(notePut(state, state.pendingPuts[0]).pendingPuts).toEqual([]);
    expect(noteDeleted(state, "missing").pendingDeletes).toEqual([]);
  });

  test("stored sync state ignores junk", () => {
    expect(readSync(null)).toEqual(emptySync);
    expect(readSync({ since: 3, ids: { Orbit: "abc", bad: 1 }, pendingPuts: ["abc", 2], pendingDeletes: [] }).ids).toEqual({ orbit: "abc" });
  });
});
