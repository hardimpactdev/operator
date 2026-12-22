/** The dictation shortcut (Settings → General), recorded and stored in
 *  `operator.shortcut`; keyboard.rs reads the same strings (`Shortcut::parse`): "off", `double:<mod>`
 *  or `hold:<mod>` for one modifier key alone, `press:<combo>` or `hold:<combo>` for a key
 *  combination such as `press:control+option+key49` (⌃⌥Space). The former fixed list's names
 *  ("rightOption", "holdFn", …) read as `double:`/`hold:`. */
export type Shortcut = string;
/** Operator: double-tap right Option. */
export const defaultShortcut: Shortcut = "double:rightOption";

/** Modifier keys that work alone, with their labels. */
export const modifierKeys: Record<string, string> = {
  leftControl: "left ⌃", rightControl: "right ⌃", leftShift: "left ⇧", rightShift: "right ⇧",
  leftOption: "left ⌥", rightOption: "right ⌥", leftCommand: "left ⌘", rightCommand: "right ⌘", fn: "fn",
};
/** Modifiers of a combination, in macOS's order. */
const comboModifiers: [string, string][] = [["control", "⌃"], ["option", "⌥"], ["shift", "⇧"], ["command", "⌘"]];
/** Key labels by macOS key code (ANSI positions; other layouts show the US key). */
const keyNames: Record<number, string> = {
  0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 10: "§", 11: "B", 12: "Q", 13: "W",
  14: "E", 15: "R", 16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7",
  27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 36: "Return", 37: "L", 38: "J",
  39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".", 48: "Tab", 49: "Space", 50: "`",
  51: "Delete", 53: "Esc", 65: "Keypad .", 67: "Keypad *", 69: "Keypad +", 71: "Clear", 75: "Keypad /", 76: "Enter",
  78: "Keypad -", 81: "Keypad =", 82: "Keypad 0", 83: "Keypad 1", 84: "Keypad 2", 85: "Keypad 3", 86: "Keypad 4",
  87: "Keypad 5", 88: "Keypad 6", 89: "Keypad 7", 91: "Keypad 8", 92: "Keypad 9", 114: "Help", 115: "Home",
  116: "Page Up", 117: "⌦", 119: "End", 121: "Page Down", 123: "←", 124: "→", 125: "↓", 126: "↑",
  122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10",
  103: "F11", 111: "F12", 105: "F13", 107: "F14", 113: "F15", 106: "F16", 64: "F17", 79: "F18", 80: "F19", 90: "F20",
};
const legacy: Record<string, Shortcut> = {
  rightOption: "double:rightOption", leftOption: "double:leftOption", rightCommand: "double:rightCommand", fn: "double:fn",
  holdRightOption: "hold:rightOption", holdLeftOption: "hold:leftOption", holdFn: "hold:fn",
};

type Parsed = { mode: "double" | "hold" | "press"; modifier?: string; modifiers?: string[]; key?: number };
/** A recorded shortcut's parts, or undefined for "off" and anything malformed. */
export function parseShortcut(value: Shortcut): Parsed | undefined {
  const [mode, keys] = (legacy[value] ?? value).split(":");
  if (!keys || !["double", "hold", "press"].includes(mode)) return undefined;
  if (keys in modifierKeys) return mode === "press" ? undefined : { mode: mode as Parsed["mode"], modifier: keys };
  const parts = keys.split("+");
  const code = /^key(\d+)$/.exec(parts.pop() ?? "")?.[1];
  const modifiers = comboModifiers.map(([name]) => name).filter(name => parts.includes(name));
  if (code === undefined || mode === "double" || modifiers.length !== parts.length) return undefined;
  if (!modifiers.length && !/^F\d+$/.test(keyNames[Number(code)] ?? "")) return undefined;
  return { mode: mode as Parsed["mode"], modifiers, key: Number(code) };
}

/** A valid stored shortcut (former names converted) or "off"; nothing stored means the default. */
export function shortcutSetting(value: unknown): Shortcut {
  if (value === undefined || value === null) return defaultShortcut;
  if (typeof value !== "string" || value === "off") return "off";
  const shortcut = legacy[value] ?? value;
  return parseShortcut(shortcut) ? shortcut : "off";
}

/** The keys as macOS writes them: "right ⌥", "⌃⌥Space", "F5". */
export function shortcutKeys(shortcut: Shortcut): string {
  const parsed = parseShortcut(shortcut);
  if (!parsed) return "";
  if (parsed.modifier) return modifierKeys[parsed.modifier];
  const symbols = comboModifiers.filter(([name]) => parsed.modifiers!.includes(name)).map(([, symbol]) => symbol).join("");
  return symbols + (keyNames[parsed.key!] ?? `Key ${parsed.key}`);
}
/** The same shortcut with another way to start: double-tap or hold a modifier, press or hold a combination. */
export function withMode(shortcut: Shortcut, mode: "double" | "hold" | "press"): Shortcut {
  const keys = (legacy[shortcut] ?? shortcut).split(":")[1];
  return keys ? `${mode}:${keys}` : shortcut;
}

/** How to start and finish, for hints: "Double-tap" + "right ⌥", then "Tap once more to finish." */
export function shortcutParts(shortcut: Shortcut): { start: "Double-tap" | "Hold" | "Press"; key: string; finish: string } | undefined {
  const parsed = parseShortcut(shortcut);
  if (!parsed) return undefined;
  const key = shortcutKeys(shortcut);
  if (parsed.mode === "hold") return { start: "Hold", key, finish: "Release it to finish." };
  if (parsed.mode === "press") return { start: "Press", key, finish: "Press it again to finish." };
  return { start: "Double-tap", key, finish: "Tap once more to finish." };
}
