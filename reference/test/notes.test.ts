import { describe, expect, test } from "bun:test";
import { remember } from "../web/notes.js";

// What the browser remembers between visits. Only its storage is played.

/** A browser, with what's in its storage. A visit gives what the page remembers then. */
function browser(before: Record<string, unknown> = {}) {
  const inside = new Map(Object.entries(before).map(([key, value]) => [key, typeof value === "string" ? value : JSON.stringify(value)]));
  const storage = {
    getItem: (key) => inside.get(key) ?? null,
    setItem: (key, value) => void inside.set(key, value),
    removeItem: (key) => void inside.delete(key),
  } as Pick<Storage, "getItem" | "setItem" | "removeItem"> as Storage;
  return { visit: () => remember(() => storage), get inside() { return Object.fromEntries(inside); } };
}
const all = ({ notes }: ReturnType<typeof remember>) => ({
  passkeys: notes.number("passkey"), backupKeys: notes.number("backup"), backups: notes.backups(), used: notes.used(),
});
const NOTHING = { passkeys: 0, backupKeys: 0, backups: [], used: false };

test("a first visit leaves nothing behind", () => {
  const page = browser();
  expect(all(page.visit())).toEqual(NOTHING);
  expect(page.inside).toEqual({});
});

test("what's noted is there on the next visit", () => {
  const { visit } = browser();
  const { notes, note } = visit();
  notes.setNumber("passkey", 2);
  notes.setNumber("backup", 1);
  notes.addBackup("a");
  notes.addBackup("b");
  notes.setUsed();
  note("filekey-other", "1.16");
  expect(all(visit())).toEqual({ passkeys: 2, backupKeys: 1, backups: ["a", "b"], used: true });
  expect(visit().recall("filekey-other")).toBe("1.16");
});

test("where the browser keeps nothing, it's remembered for as long as the page is open", () => {
  for (const storage of [
    () => { throw new Error("no"); },
    () => undefined as unknown as Storage,
    () => ({ getItem: () => null, setItem() { throw new Error("full"); }, removeItem() { throw new Error("no"); } }) as unknown as Storage,
  ]) {
    const page = remember(storage);
    expect(all(page)).toEqual(NOTHING);
    page.notes.setNumber("passkey", 1);
    page.notes.addBackup("a");
    page.notes.addBackup("b");
    page.notes.setUsed();
    expect(all(page)).toEqual({ passkeys: 1, backupKeys: 0, backups: ["a", "b"], used: true });
    expect(all(remember(storage))).toEqual(NOTHING);
  }
});

test("what makes no sense counts for nothing", () => {
  for (const number of ["", "many", "-1", "1.5", "1e999", "[2]x"])
    for (const list of ["", "oops", "{}", "7", "null"]) {
      const { visit } = browser({ "filekey.passkeys": number, "filekey.created": list, "filekey.names": list, "filekey.backups": list });
      expect(all(visit())).toEqual(NOTHING);
    }
});

describe("up to 1.16, it was dates and names", () => {
  const FIRST = Date.UTC(2026, 10, 30), LATER = Date.UTC(2026, 11, 28);

  test("they're counted once, and then they're gone", () => {
    for (const [before, after] of [
      // 1.13 didn't note the names, nor whether a passkey had worked.
      [{ created: [FIRST] }, { passkeys: 1, used: true }],
      [{ created: [FIRST, LATER] }, { passkeys: 2, used: true }],
      [{ created: [FIRST, LATER], names: ["FileKey · Dec 28, 2026"], used: "1" }, { passkeys: 2, used: true }],
      // One that they had named themselves.
      [{ created: [LATER], used: "1" }, { passkeys: 1, used: true }],
      // One that can't encrypt. It has the first name, but there's still none to use.
      [{ names: ["FileKey"] }, { passkeys: 1 }],
      [{ names: ["FileKey", "FileKey · Dec 28, 2026"], created: [LATER], used: "1" }, { passkeys: 2, used: true }],
      // Only one from somewhere else.
      [{ used: "1" }, { used: true }],
      [
        { created: [FIRST], names: ["FileKey", "FileKey Backup", "FileKey Backup · Dec 29, 2026"], backups: ["a", "b"], used: "1" },
        { passkeys: 1, backupKeys: 2, backups: ["a", "b"], used: true },
      ],
    ] as [Record<string, unknown>, Partial<ReturnType<typeof all>>][]) {
      const page = browser(Object.fromEntries(Object.entries(before).map(([key, value]) => [`filekey.${key}`, value])));
      for (let n = 0; n < 2; n++) {
        expect(all(page.visit())).toEqual({ ...NOTHING, ...after });
        expect(JSON.stringify(page.inside)).not.toMatch(/created|names|FileKey|\d{13}/);
      }
    }
  });

  test("a page that's still open with such a version may note them again, and that doesn't count back", () => {
    const page = browser({ "filekey.passkeys": "3", "filekey.created": [LATER], "filekey.names": ["FileKey · Dec 28, 2026"] });
    expect(all(page.visit())).toMatchObject({ passkeys: 3 });
    expect(page.inside).toEqual({ "filekey.passkeys": "3", "filekey.used": "1" });
  });
});
