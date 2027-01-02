import { describe, expect, test } from "bun:test";
import type { Made, Step, Trouble, Why } from "../web/flow.js";
import { bytes, screenOf, type Where } from "../web/words.js";

const NAME = "tax return.pdf";
const WHYS: Why[] = [
  { to: "encrypt", name: NAME }, { to: "decrypt", name: NAME }, { to: "code" }, { to: "link" },
  { to: "decrypt", name: NAME, backup: true }, { to: "setUp" }, { to: "backup" },
];
const PLACES = [undefined, { n: 1, of: 1 }, { n: 1, of: 3 }, { n: 3, of: 3 }];
const STUCK: Trouble[] = ["noPasskeys", "notSecure", "badLink"];
const TROUBLES: Trouble[] = [
  "wrongPasskey", "oldFile", "unknownFile", "otherSite", "noSpace", "unreadable", "failed",
  "noRecoveryFile", "noPrf", "passkeyNoPrf", "otherPasskey", "notCreated", "samePlace", ...STUCK,
];
const ABOUT_A_FILE = TROUBLES.slice(0, 8);
const both = [true, false];
const MADE: Made[] = ["encrypted", "forThem", "decrypted"];

/** A backup key that was going to where the passkey is. */
const naming = { at: "name", name: "FileKey Backup", usual: "FileKey Backup", from: { at: "backup" }, backup: true } as const;

/** Every step there is, in every form. */
const STEPS: Step[] = [
  { at: "start" }, { at: "works" }, { at: "backup" }, { at: "bring" }, { at: "opened", by: new File([], "FileKey recovery code.txt.filekey") },
  ...PLACES.flatMap((place) => both.flatMap((known) => [WHYS[0]!, WHYS[3]!].map((why): Step => ({ at: "which", why, known, place })))),
  ...["FileKey", ""].flatMap((name) => both.map((backup): Step => ({ at: "name", name, usual: "FileKey", from: { at: "start" }, backup }))),
  ...both.map((several): Step => ({ at: "code", code: "abandon ".repeat(23) + "art", several })),
  ...both.map((send): Step => ({ at: "link", link: "https://filekey.app/web/#to=abc", send })),
  ...WHYS.flatMap((why) => [
    ...PLACES.flatMap((place) => [
      ...both.flatMap((make) => both.map((press): Step => ({ at: "ask", why, make, press, place }))),
      { at: "shutout", why, place } as Step,
    ]),
  ]),
  ...both.flatMap((send) => both.map((failed): Step => ({ at: "ready", made: "recoveryFile", name: NAME, send, failed }))),
  { at: "sure", made: "recoveryFile", name: NAME },
  { at: "trouble", what: "samePlace", why: { to: "backup" }, over: true, naming }, { at: "ask", why: { to: "backup" }, make: true, press: false, anyway: true },
  ...PLACES.flatMap((place) => [
    ...(["reading", "encrypting", "decrypting", "saving"] as const).map((doing): Step => ({ at: "work", doing, name: NAME, done: 0, total: 0, place })),
    ...MADE.flatMap((made): Step[] => [
      ...both.map((send): Step => ({ at: "ready", made, name: NAME, place, send })),
      { at: "ready", made, name: NAME, place, send: false, failed: true },
      { at: "sure", made, name: NAME, place },
    ]),
    ...WHYS.flatMap((why) => TROUBLES.map((what): Step => ({
      at: "trouble", what, why, place, over: !("name" in why),
      site: what === "oldFile" ? "v1.filekey.app" : undefined,
    }))),
  ]),
];
const PLACES_TO_BE: Where[] = both.flatMap((guest) => both.flatMap((touch) => both.map((folders) => ({ guest, touch, folders }))));
const screens = STEPS.flatMap((step) => PLACES_TO_BE.map((where) => ({ step, where, screen: screenOf(step, where) })));

describe("every step", () => {
  test("has its words, and none that are left over from the code", () => {
    for (const { screen } of screens) {
      expect(screen.title).toBeTruthy();
      const { title, text = [], facts = [], name, part, link, list = [], rows = [], note, buttons, low = [] } = screen;
      const all = [title, ...text, ...facts, name?.before?.trim(), part, link?.lead, link?.button.label, ...list, ...rows.flatMap(({ title, text }) => [title, text]), note?.before.trim(), note?.link, note?.after, ...[...buttons, ...low].map((b) => b.label)];
      for (const words of all) if (words) expect(words).not.toMatch(/undefined|null|NaN|\[object|'|—| $/);
    }
  });

  test("has one blue button at most, and room for the others", () => {
    for (const { screen: { link, buttons, low = [] } } of screens) {
      const inside = link ? [link.button] : [];
      expect([...inside, ...buttons].filter((b) => b.main).length).toBeLessThanOrEqual(1);
      expect(buttons.length).toBeLessThanOrEqual(2);
      expect(low.filter((b) => b.main)).toHaveLength(0);
      const does = [...inside, ...buttons, ...low].map((b) => b.does);
      expect(new Set(does).size).toBe(does.length);
    }
  });

  test("has a way on, or a way out", () => {
    for (const { step, screen } of screens) {
      if (step.at === "trouble" && STUCK.includes(step.what)) continue; // there's nothing to be done on this page
      expect(screen.buttons.length + (screen.low?.length ?? 0) + (screen.x ? 1 : 0)).toBeGreaterThan(0);
    }
  });

  test("waits for files to be dropped at the start and for a backup key, and only where something can be", () => {
    for (const { step, where, screen } of screens) expect(!!screen.waits).toBe(["start", "bring", "opened"].includes(step.at) && !where.touch);
  });

  // On a phone, it stands right under the buttons, in words.
  test("the X says Start Over where something is ready, and Cancel before that", () => {
    for (const { step, screen: { x } } of screens) {
      if (step.at === "ready") expect(x).toBe(step.made === "recoveryFile" ? undefined : "Start Over"); // that one has a Done
      else if (step.at === "trouble" && step.over) expect(x).toBe(STUCK.includes(step.what) ? undefined : "Close");
      else if (x) expect(x).toBe("Cancel");
    }
  });

  test("with more files behind this one, there's a way to them that doesn't go through this one", () => {
    const ways = (step: Step) => {
      const { buttons, low = [] } = screenOf(step, PLACES_TO_BE[0]!);
      return [...buttons, ...low].map((b) => b.does);
    };
    for (const step of STEPS) {
      if (!("place" in step && step.place) || step.at === "work" || step.at === "sure" || (step.at === "ask" && !step.press)) continue; // these have a Cancel
      expect(ways(step).includes("skip")).toBe(step.place.n === 1 && step.place.of === 3);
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
    const [encrypt, decrypt, code, link, withBackup, setUp, backup] = WHYS.map((why) => screenOf({ at: "ask", why, make: false, press: false }, here));
    expect(encrypt).toMatchObject({ title: "Encrypt with your passkey", name: { name: NAME } });
    expect(decrypt).toMatchObject({ title: "Decrypt with your passkey", name: { name: NAME } });
    expect(code).toMatchObject({ title: "Use your passkey", text: ["to show your recovery code"] });
    expect(link).toMatchObject({ title: "Use your passkey", text: ["to make your link"] });
    expect(screenOf({ at: "ask", why: WHYS[0]!, make: true, press: false }, here)).toMatchObject({ title: "Save your new passkey", name: { before: "to encrypt ", name: NAME } });
    expect(withBackup).toMatchObject({ title: "Decrypt with your backup key", name: { name: NAME } });
    expect(setUp).toMatchObject({ title: "Use your passkey", text: ["It’s the one you’re backing up."] });
    expect(backup).toMatchObject({ title: "Use your backup key", text: ["once, to make sure it works"] });
    expect(screenOf({ at: "ask", why: { to: "backup" }, make: true, press: false }, here)).toMatchObject({ title: "Save your backup key", text: ["on a security key, or in another password manager"] });
  });

  test("which key it takes, on the button too", () => {
    const labels = WHYS.map((why) => screenOf({ at: "ask", why, make: false, press: true }, here).buttons[0]!.label);
    const [mine, backup] = ["Use My Passkey", "Use My Backup Key"];
    expect(labels).toEqual([mine, mine, mine, mine, backup, mine, backup]);
    const titles = WHYS.map((why) => screenOf({ at: "shutout", why }, here).title);
    expect(titles).toEqual(labels.map((label) => `Try your ${label === backup ? "backup key" : "passkey"} again?`));
  });

  test("a new passkey or one they have: the blue one is what most people need", () => {
    for (const why of [WHYS[0]!, WHYS[3]!]) {
      const blue = (known: boolean) => screenOf({ at: "which", why, known }, here).buttons.map((b) => (b.main ? `[${b.label}]` : b.label));
      expect(blue(false)).toEqual(["Use Existing Passkey", "[Create New Passkey]"]);
      expect(blue(true)).toEqual(["Create New Passkey", "[Use Existing Passkey]"]);
    }
  });

  test("the name of a new one can be typed right away, but on a phone the keyboard waits for a tap", () => {
    const called = (touch: boolean) => screenOf({ at: "name", name: "", usual: "FileKey", from: { at: "start" } }, { ...here, touch }).called;
    expect(called(false)).toEqual({ name: "", usual: "FileKey", ready: true });
    expect(called(true)).toEqual({ name: "", usual: "FileKey", ready: false });
  });

  test("a new passkey is never offered for what needs an old one", () => {
    for (const why of WHYS.filter(({ to }) => !["encrypt", "link"].includes(to))) {
      const { buttons } = screenOf({ at: "shutout", why }, here);
      expect(buttons.map((b) => b.does)).toEqual(["use"]);
    }
  });

  test("asking again, it says which file it's for", () => {
    for (const why of WHYS) expect(screenOf({ at: "shutout", why }, here).name?.name).toBe("name" in why ? NAME : undefined);
  });

  test("whoever has lost the passkey hears where the recovery code goes", () => {
    for (const step of [
      { at: "shutout", why: { to: "decrypt", name: NAME } }, { at: "shutout", why: { to: "decrypt", name: NAME, backup: true } },
      { at: "code", code: "a b", several: false },
    ] as Step[]) expect(screenOf(step, here).note).toMatchObject({ link: "recovery tool", href: "/recover.html" });
  });

  test("before a backup is set up, it says what it's made of", () => {
    const { rows, buttons, x } = screenOf({ at: "backup" }, here);
    expect(rows!.map(({ title }) => title)).toEqual(["Backup key", "Encrypted recovery file"]);
    expect(buttons).toEqual([{ does: "setUp", label: "Set Up", main: true }]);
    expect(x).toBe("Cancel");
  });

  test("a new backup key says what it is, and where it goes", () => {
    const [backup, passkey] = both.map((backup) => screenOf({ at: "name", name: "", usual: "FileKey", from: { at: "start" }, backup }, here));
    expect(backup).toMatchObject({ title: "Name your backup key", text: ["Then save it somewhere other than your main passkey."], buttons: [{ does: "make", label: "Create Backup Key" }] });
    expect(passkey).toMatchObject({ title: "Name your passkey", text: [], buttons: [{ does: "make", label: "Create Passkey" }] });
  });

  test("if that's where the passkey is, it warns them, and they can still save it there", () => {
    const warning = (more: { naming?: typeof naming }) => screenOf({ at: "trouble", what: "samePlace", why: { to: "backup" }, over: true, ...more }, here);
    const again = { does: "other", label: "Try Again", main: true } as const;
    expect(warning({ naming })).toMatchObject({
      title: "Your passkey is already there",
      text: ["If you lose one, you’d lose both.", "Save your backup key somewhere else, like a security key or another password manager."],
      buttons: [{ does: "anyway", label: "Save Anyway" }, again],
    });
    expect(warning({}).buttons).toEqual([again]); // it was saved, but what comes back is the passkey
    expect(screenOf({ at: "ask", why: { to: "backup" }, make: true, press: false, anyway: true }, here)).toMatchObject({ title: "Save your backup key", text: [] });
  });

  test("the recovery file comes with what it's for, and Done asks if it hasn't been saved", () => {
    const ready = (touch: boolean, send: boolean, failed = false) => screenOf({ at: "ready", made: "recoveryFile", name: NAME, send, failed }, { ...here, touch });
    // The words of "Set up a backup", which are Rockwell's.
    const text = ["Save a copy of this file somewhere you can always access.", "It contains your recovery code, encrypted with your backup key."];
    expect(screenOf({ at: "backup" }, here).rows![1].text).toBe(text.join(" "));
    expect(ready(false, false)).toMatchObject({
      title: "Save your recovery file", name: { name: NAME },
      text,
      buttons: [{ does: "save", main: true }], low: [{ does: "close", label: "Done" }],
    });
    expect(ready(true, true).text).toEqual(text);
    expect(ready(true, true).buttons.map((b) => (b.main ? `[${b.label}]` : b.label))).toEqual(["Share", "[Save]"]);
    expect(ready(true, false, true).text).toEqual(["Sharing didn’t work.", "You can save it instead."]);
    expect(screenOf({ at: "sure", made: "recoveryFile", name: NAME }, here)).toMatchObject({
      title: "Leave without saving it?", text: ["Your backup key doesn’t work without this file."],
      buttons: [{ does: "restart", label: "Leave" }, { does: "save", label: "Save", main: true }], x: "Cancel",
    });
  });

  test("next to Save there's a way to share it, which is the blue one for somebody else's file", () => {
    const labels = (made: Made, send: boolean) => screenOf({ at: "ready", made, name: NAME, send }, here).buttons.map((b) => (b.main ? `[${b.label}]` : b.label));
    expect(MADE.map((made) => labels(made, true))).toEqual([["Share", "[Save]"], ["Save", "[Send…]"], ["Share", "[Save]"]]);
    expect(MADE.map((made) => labels(made, false))).toEqual([["[Save]"], ["[Save]"], ["[Save]"]]);
  });

  test("a finished file comes with its name and nothing more to read", () => {
    for (const made of MADE) for (const send of [true, false]) expect(screenOf({ at: "ready", made, name: NAME, send }, here).text).toEqual([]);
  });

  test("if sharing doesn't work, it says what they can do instead", () => {
    const text = (made: Made) => screenOf({ at: "ready", made, name: NAME, send: false, failed: true }, here).text;
    expect(MADE.map(text)).toEqual(["Sharing", "Sending", "Sharing"].map((it) => [`${it} didn’t work.`, "You can save it instead."]));
  });

  test("the page with the link is the same everywhere: a computer's blue button copies it, a phone's sends it on", () => {
    const [phone, computer] = both.map((send) => screenOf({ at: "link", link: "l", send }, here));
    const copy = { does: "copy", label: "Copy", icon: "copy" } as const;
    expect(phone!.link).toEqual({ url: "l", lead: "Send them this link.", button: { ...copy, main: false } });
    expect(phone!.buttons).toEqual([{ does: "sendLink", label: "Send Link…", icon: "share", main: true }]);
    expect(computer).toEqual({ ...phone!, link: { ...phone!.link!, button: { ...copy, main: true } }, buttons: [] });
  });

  test("how many files there are, only when there are several", () => {
    const part = (place?: { n: number; of: number }) => screenOf({ at: "ready", made: "decrypted", name: NAME, place, send: false }, here).part;
    expect(PLACES.map(part)).toEqual([undefined, undefined, "1 of 3", "3 of 3"]);
  });

  test("which file it's about, since it may just be the wrong one", () => {
    for (const what of ABOUT_A_FILE) {
      const name = (place?: { n: number; of: number }) => screenOf({ at: "trouble", what, why: { to: "decrypt", name: NAME }, place }, here).name;
      expect(PLACES.map(name)).toEqual(PLACES.map(() => ({ name: NAME })));
    }
    // With a folder, it's the one in there.
    expect(screenOf({ at: "trouble", what: "unreadable", why: { to: "encrypt", name: "Photos" }, file: "Photos/a.jpg" }, here).name).toEqual({ name: "Photos/a.jpg" });
    // Something that was dropped couldn't be read at all, so there's no name.
    expect(screenOf({ at: "trouble", what: "unreadable", why: { to: "encrypt", name: "" } }, here).name).toBeUndefined();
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
