import { describe, expect, test } from "bun:test";
import type { Made, Step, Trouble, Why } from "../web/flow.js";
import { bytes, screenOf, type Where } from "../web/words.js";

const NAME = "tax return.pdf";
const WHYS: Why[] = [{ to: "encrypt", name: NAME }, { to: "decrypt", name: NAME }, { to: "code" }, { to: "link" }];
const PLACES = [undefined, { n: 1, of: 1 }, { n: 1, of: 3 }, { n: 3, of: 3 }];
const STUCK: Trouble[] = ["noPasskeys", "notSecure", "badLink"];
const TROUBLES: Trouble[] = [
  "wrongPasskey", "oldFile", "unknownFile", "otherSite", "noSpace", "unreadable", "failed",
  "noPrf", "passkeyNoPrf", "otherPasskey", "notCreated", ...STUCK,
];
const ABOUT_A_FILE = TROUBLES.slice(0, 7);
const HOWS = ["saved", "handed"] as const;
const both = [true, false];
const MADE: Made[] = ["encrypted", "forThem", "decrypted"];
const savedAs = (made: Made) => (made === "decrypted" ? NAME : `${NAME}.filekey`);

/** Every step there is, in every form. */
const STEPS: Step[] = [
  { at: "start" }, { at: "start", keepOpen: true }, { at: "how" }, { at: "works" }, { at: "offer" },
  ...PLACES.flatMap((place) => both.flatMap((known) => [WHYS[0]!, WHYS[3]!].map((why): Step => ({ at: "which", why, known, place })))),
  ...MADE.flatMap((made) => both.flatMap((many) => both.flatMap((original) => both.map((keepOpen): Step => ({ at: "sent", made, name: savedAs(made), many, original, keepOpen }))))),
  ...both.map((several): Step => ({ at: "code", code: "abandon ".repeat(23) + "art", several })),
  ...both.map((send): Step => ({ at: "link", link: "https://filekey.app/web/#to=abc", send })),
  ...[...HOWS, "sent" as const].flatMap((how) => both.flatMap((keepOpen) => both.map((more): Step => ({ at: "offer", after: { how, keepOpen, more } })))),
  ...WHYS.flatMap((why) => [
    ...PLACES.flatMap((place) => [
      ...both.flatMap((make) => both.map((press): Step => ({ at: "ask", why, make, press, place }))),
      { at: "shutout", why, place } as Step,
    ]),
  ]),
  ...PLACES.flatMap((place) => [
    ...(["reading", "encrypting", "decrypting", "saving"] as const).map((doing): Step => ({ at: "work", doing, name: NAME, done: 0, total: 0, place })),
    ...MADE.flatMap((made) => both.map((send): Step => ({ at: "ready", made, name: NAME, place, send }))),
    ...MADE.flatMap((made) => both.flatMap((emptied) => [
      ...both.map((send): Step => ({ at: "ready", made, name: NAME, place, send, failed: "save", emptied })),
      { at: "ready", made, name: NAME, place, send: false, failed: "send", emptied } as Step,
      { at: "ready", made, name: NAME, place, send: true, emptied } as Step,
      { at: "sure", made, name: NAME, place, emptied } as Step,
    ])),
    ...WHYS.flatMap((why) => TROUBLES.map((what): Step => ({
      at: "trouble", what, why, place, over: !("name" in why),
      site: what === "oldFile" ? "v1.filekey.app" : undefined,
    }))),
  ]),
  ...MADE.flatMap((made) => HOWS.flatMap((how) =>
    both.flatMap((many) => both.flatMap((original) => both.map((keepOpen): Step => ({ at: "saved", made, name: savedAs(made), how, many, original, keepOpen })))))),
];
const PLACES_TO_BE: Where[] = both.flatMap((guest) => both.flatMap((touch) => both.map((folders) => ({ guest, touch, folders }))));
const screens = STEPS.flatMap((step) => PLACES_TO_BE.map((where) => ({ step, where, screen: screenOf(step, where) })));

describe("every step", () => {
  test("has its words, and none that are left over from the code", () => {
    for (const { screen } of screens) {
      expect(screen.title).toBeTruthy();
      const { title, text = [], facts = [], name, part, link, list = [], steps = [], note, buttons, low = [] } = screen;
      const all = [title, ...text, ...facts, name?.before?.trim(), part, link?.lead, link?.button.label, ...list, ...steps, note?.before.trim(), note?.link, note?.after, ...[...buttons, ...low].map((b) => b.label)];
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

  test("waits for files to be dropped at the start, and only where something can be", () => {
    for (const { step, where, screen } of screens) expect(!!screen.waits).toBe(step.at === "start" && !where.touch);
  });

  // On a phone, it stands right under the buttons, in words.
  test("the X says Start Over where something is ready, and Cancel before that", () => {
    for (const { step, screen: { x } } of screens) {
      if (step.at === "ready") expect(x).toBe("Start Over");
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
      if (!("place" in step) || step.at === "work" || step.at === "sure" || (step.at === "ask" && !step.press)) continue; // these have a Cancel
      expect(ways(step).includes("skip")).toBe(step.place?.n === 1 && step.place.of === 3);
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
    expect(encrypt).toMatchObject({ title: "Encrypt with your passkey", name: { name: NAME } });
    expect(decrypt).toMatchObject({ title: "Decrypt with your passkey", name: { name: NAME } });
    expect(code).toMatchObject({ title: "Use your passkey", text: ["to show your recovery code"] });
    expect(link).toMatchObject({ title: "Use your passkey", text: ["to make your link"] });
    expect(screenOf({ at: "ask", why: WHYS[0]!, make: true, press: false }, here)).toMatchObject({ title: "Save your new passkey", name: { before: "to encrypt ", name: NAME } });
  });

  test("a new passkey or one they have: the blue one is what most people need", () => {
    for (const why of [WHYS[0]!, WHYS[3]!]) {
      const blue = (known: boolean) => screenOf({ at: "which", why, known }, here).buttons.map((b) => (b.main ? `[${b.label}]` : b.label));
      expect(blue(false)).toEqual(["Use Existing Passkey", "[Create New Passkey]"]);
      expect(blue(true)).toEqual(["Create New Passkey", "[Use Existing Passkey]"]);
    }
  });

  test("a new passkey is never offered for what needs an old one", () => {
    for (const why of [{ to: "decrypt", name: NAME }, { to: "code" }] as Why[]) {
      const { buttons } = screenOf({ at: "shutout", why }, here);
      expect(buttons.map((b) => b.does)).toEqual(["use"]);
    }
  });

  test("asking again, it says which file it's for", () => {
    const names = WHYS.map((why) => screenOf({ at: "shutout", why }, here).name?.name);
    expect(names).toEqual([NAME, NAME, undefined, undefined]);
  });

  test("whoever has lost the passkey hears where the recovery code goes", () => {
    for (const step of [{ at: "offer" }, { at: "shutout", why: { to: "decrypt", name: NAME } }, { at: "code", code: "a b", several: false }] as Step[]) {
      expect(screenOf(step, here).note).toMatchObject({ link: "recovery tool", href: "/recover.html" });
    }
  });

  test("next to Save there's a way to share it, which is the blue one for somebody else's file", () => {
    const labels = (made: Made, send: boolean) => screenOf({ at: "ready", made, name: NAME, send }, here).buttons.map((b) => (b.main ? `[${b.label}]` : b.label));
    expect(MADE.map((made) => labels(made, true))).toEqual([["Share", "[Save]"], ["Save", "[Send…]"], ["Share", "[Save]"]]);
    expect(MADE.map((made) => labels(made, false))).toEqual([["[Save]"], ["[Save]"], ["[Save]"]]);
  });

  test("before an encrypted file is shared, it says who can open it", () => {
    const text = (made: Made, send: boolean) => screenOf({ at: "ready", made, name: NAME, send }, here).text;
    expect(MADE.map((made) => text(made, true))).toEqual([["Only you can open it."], [], []]);
    expect(MADE.map((made) => text(made, false))).toEqual([[], [], []]);
  });

  test("if sharing doesn't work, it says what they can do instead", () => {
    const text = (made: Made) => screenOf({ at: "ready", made, name: NAME, send: false, failed: "send" }, here).text;
    expect(MADE.map(text)).toEqual(["Sharing", "Sending", "Sharing"].map((it) => [`${it} didn’t work.`, "You can save it instead."]));
  });

  test("if saving doesn't work, they can choose another place, or their downloads", () => {
    for (const made of MADE) {
      const { text, low } = screenOf({ at: "ready", made, name: NAME, send: true, failed: "save" }, here);
      expect(text).toEqual(["It couldn’t be saved there.", "Try another place."]);
      expect(low).toEqual([{ does: "download", label: "Save to Downloads" }]);
      expect(screenOf({ at: "ready", made, name: NAME, send: true }, here).low).toEqual([]);
    }
  });

  test("once it's shared", () => {
    const say = (made: Made, many = false, original = true) => {
      const { title, name, text, low } = screenOf({ at: "sent", made, name: savedAs(made), many, original, keepOpen: false }, here);
      return [title, name?.name, ...text!, low![0]!.label];
    };
    expect(say("encrypted")).toEqual(["All set", undefined, "Your original is still there, not encrypted.", "Share Again"]);
    expect(say("encrypted", true)).toEqual(["All set", undefined, "Your originals are still there, not encrypted.", "Share Again"]);
    expect(say("encrypted", false, false)).toEqual(["All set", undefined, "Share Again"]);
    expect(say("decrypted")).toEqual(["All set", NAME, "Share Again"]);
    expect(say("forThem")).toEqual(["All set", undefined, "Only they can open it.", "Send Again…"]);
  });

  test("the page with the link is the same everywhere: a computer's blue button copies it, a phone's sends it on", () => {
    const [phone, computer] = both.map((send) => screenOf({ at: "link", link: "l", send }, here));
    const copy = { does: "copy", label: "Copy", icon: "copy" } as const;
    expect(phone!.link).toEqual({ url: "l", lead: "Send them this link.", button: { ...copy, main: false } });
    expect(phone!.buttons).toEqual([{ does: "sendLink", label: "Send Link…", icon: "share", main: true }]);
    expect(computer).toEqual({ ...phone!, link: { ...phone!.link!, button: { ...copy, main: true } }, buttons: [] });
  });

  test("where the file went", () => {
    const say = (made: Made, how: (typeof HOWS)[number], { original = true, many = false } = {}) => {
      const { title, name, text } = screenOf({ at: "saved", made, name: savedAs(made), how, many, original, keepOpen: false }, here);
      return [title, name?.name, ...text!];
    };
    expect(say("encrypted", "saved")).toEqual(["Saved", undefined, "Your original is still there, not encrypted."]);
    expect(say("encrypted", "saved", { original: false })).toEqual(["Saved", undefined]);
    expect(say("decrypted", "saved")).toEqual(["Saved", NAME]);
    expect(say("forThem", "saved")).toEqual(["Now send it to them", undefined, "Any way you like.", "Only they can open it."]);
    // The browser doesn't say how a download went.
    expect(say("encrypted", "handed")).toEqual(["Check your downloads", `${NAME}.filekey`, "Make sure it’s there before you delete your original."]);
    expect(say("encrypted", "handed", { many: true })).toEqual(["Check your downloads", `${NAME}.filekey`, "Make sure it’s there before you delete your originals."]);
    expect(say("encrypted", "handed", { original: false })).toEqual(["Check your downloads", `${NAME}.filekey`]);
    expect(say("decrypted", "handed")).toEqual(["Check your downloads", NAME]);
    expect(say("forThem", "handed")).toEqual(["Now send it to them", undefined, "Look for it in your downloads.", "Only they can open it."]);
    for (const { step, screen } of screens) if (step.at === "saved" && step.how === "handed") expect(JSON.stringify(screen)).not.toMatch(/saved/i);
  });

  test("when a file was saved or sent, the blue button says that it's done", () => {
    for (const { step, screen } of screens) {
      if (step.at !== "saved" && step.at !== "sent") continue;
      expect(screen.buttons).toEqual([{ does: "close", label: "Done", main: true }]);
      expect(screen.title).not.toBe("Done");
    }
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
