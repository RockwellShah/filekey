import { describe, expect, test } from "bun:test";
import type { Made, Step, Trouble, Why } from "../web/flow.js";
import { bytes, screenOf, type Where } from "../web/words.js";

const NAME = "tax return.pdf";
const WHYS: Why[] = [{ to: "encrypt", name: NAME }, { to: "decrypt", name: NAME }, { to: "code" }, { to: "link" }];
const PLACES = [undefined, { n: 1, of: 1 }, { n: 1, of: 3 }, { n: 3, of: 3 }];
const STUCK: Trouble[] = ["noPasskeys", "notSecure", "badLink"];
const TROUBLES: Trouble[] = [
  "wrongPasskey", "oldFile", "unknownFile", "otherSite", "noSpace", "unreadable", "failed",
  "noPrf", "newPasskeyNoPrf", "passkeyNoPrf", "otherPasskey", "notCreated", ...STUCK,
];
const both = [true, false];

/** Every step there is, in every form. */
const STEPS: Step[] = [
  { at: "start" }, { at: "first" }, { at: "sent" }, { at: "how" }, { at: "works" }, { at: "code", code: "abandon ".repeat(23) + "art" },
  ...both.map((send): Step => ({ at: "link", link: "https://filekey.app/web/#to=abc", send })),
  ...both.map((keepOpen): Step => ({ at: "offer", keepOpen })),
  ...WHYS.flatMap((why) => [...both.flatMap((make) => both.map((press): Step => ({ at: "ask", why, make, press }))), { at: "shutout", why } as Step]),
  ...PLACES.flatMap((place) => [
    ...(["reading", "encrypting", "decrypting", "saving"] as const).map((doing): Step => ({ at: "work", doing, name: NAME, done: 0, total: 0, place })),
    ...(["encrypted", "forThem", "decrypted"] as Made[]).map((made): Step => ({ at: "ready", made, name: NAME, place, send: made === "forThem" })),
    ...WHYS.flatMap((why) => TROUBLES.map((what): Step => ({
      at: "trouble", what, why, place, site: what === "oldFile" ? "v1.filekey.app" : undefined, passkey: what === "newPasskeyNoPrf" ? "FileKey" : undefined,
    }))),
  ]),
  ...(["encrypted", "forThem", "decrypted"] as Made[]).flatMap((made) => (["saved", "handed"] as const).flatMap((how) =>
    both.flatMap((many) => both.map((keepOpen): Step => ({ at: "saved", made, name: NAME, how, many, keepOpen }))))),
];
const PLACES_TO_BE: Where[] = both.flatMap((guest) => both.flatMap((touch) => both.map((folders) => ({ guest, touch, folders }))));
const screens = STEPS.flatMap((step) => PLACES_TO_BE.map((where) => ({ step, where, screen: screenOf(step, where) })));

describe("every step", () => {
  test("has its words, and none that are left over from the code", () => {
    for (const { screen } of screens) {
      expect(screen.title).toBeTruthy();
      const { title, text = [], facts = [], name, part, list = [], steps = [], note, buttons, low = [] } = screen;
      const all = [title, ...text, ...facts, name?.before?.trim(), part, ...list, ...steps, note?.before.trim(), note?.link, note?.after, ...[...buttons, ...low].map((b) => b.label)];
      for (const words of all) if (words) expect(words).not.toMatch(/undefined|null|NaN|\[object|'|—| $/);
    }
  });

  test("has one blue button at most, and room for the others", () => {
    for (const { screen } of screens) {
      expect(screen.buttons.filter((b) => b.main).length).toBeLessThanOrEqual(1);
      expect(screen.buttons.length).toBeLessThanOrEqual(2);
      expect(screen.low?.filter((b) => b.main) ?? []).toHaveLength(0);
      const does = [...screen.buttons, ...(screen.low ?? [])].map((b) => b.does);
      expect(new Set(does).size).toBe(does.length);
    }
  });

  test("has a way on, or a way out", () => {
    for (const { step, screen } of screens) {
      if (step.at === "trouble" && STUCK.includes(step.what)) continue; // there's nothing to be done on this page
      expect(screen.buttons.length + (screen.low?.length ?? 0) + (screen.x ? 1 : 0)).toBeGreaterThan(0);
    }
  });

  test("says encrypt and decrypt, and leaves lock and unlock to the pictures", () => {
    for (const { screen } of screens) expect(JSON.stringify({ ...screen, icon: "" })).not.toMatch(/\b(un)?lock/i);
  });
});

describe("what it says", () => {
  const here: Where = { guest: false, touch: false, folders: true };

  test("on a phone, nothing gets dropped", () => {
    for (const { where, screen } of screens) if (where.touch) expect(JSON.stringify(screen)).not.toMatch(/drop/i);
  });

  test("a browser that can't choose folders isn't asked to", () => {
    for (const { where, screen } of screens) if (!where.folders) expect(screen.buttons.map((b) => b.does)).not.toContain("folder");
  });

  test("what the passkey is for", () => {
    const [encrypt, decrypt, code, link] = WHYS.map((why) => screenOf({ at: "ask", why, make: false, press: false }, here));
    expect(encrypt!.name).toEqual({ before: "to encrypt ", name: NAME });
    expect(decrypt!.name).toEqual({ before: "to decrypt ", name: NAME });
    expect(code!.text).toEqual(["to show your recovery code"]);
    expect(link!.text).toEqual(["to make your link"]);
  });

  test("a new passkey is never offered for a file that needs an old one", () => {
    const { buttons } = screenOf({ at: "shutout", why: { to: "decrypt", name: NAME } }, here);
    expect(buttons.map((b) => b.does)).toEqual(["use"]);
  });

  test("which file it is, only when there are several", () => {
    const part = (place?: { n: number; of: number }) => screenOf({ at: "ready", made: "decrypted", name: NAME, place, send: false }, here).part;
    expect(PLACES.map(part)).toEqual([undefined, undefined, "1 of 3", "3 of 3"]);
  });

  test("how far it is", () => {
    const { bar, part } = screenOf({ at: "work", doing: "encrypting", name: NAME, done: 512 * 1024 ** 2, total: 2 * 1024 ** 3, place: { n: 2, of: 3 } }, here);
    expect(bar).toBe(0.25);
    expect(part).toBe("512 MB of 2.0 GB, file 2 of 3");
  });

  test("sizes", () => {
    expect([0, 1, 1024, 1025, 5 * 1024 ** 2, 1.25 * 1024 ** 3].map(bytes)).toEqual(["0 KB", "1 KB", "1 KB", "2 KB", "5 MB", "1.3 GB"]);
  });
});
