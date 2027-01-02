import { afterAll, beforeAll, describe, expect, spyOn, test } from "bun:test";
import {
  deriveIdentityFromPrf, decodeShareKey, encodeRecoveryBech32m, encodeShareKey, encryptToSelf, encryptToShareKey, equalCT, FileKeyError, Namespace, NamespaceSet, te,
  type Identity,
} from "../src/index.js";
import type { BundleItem } from "../web/bundle.js";
import { BIG, decrypt, encrypt, kindOf } from "../web/crypt.js";
import { Flow, type Action, type Keys, type Outside, type Step } from "../web/flow.js";
import { keysIn, makeRecoveryFile, RECOVERY_FILE } from "../web/recovery-file.js";
import type { Saved } from "../web/save.js";
import { PasskeyWithoutPrf } from "../web/webauthn.js";
import { screenOf } from "../web/words.js";

// One box from start to finish, with real encryption. Only the browser is played: its passkey window, saving and sharing.

const NS = new Namespace("filekey.app");
const SET = new NamespaceSet(["filekey.app"]);
const passkey = async (n: number): Promise<Keys> => ({ ...(await deriveIdentityFromPrf(new Uint8Array(32).fill(n), NS)), id: `passkey ${n}` });
let mine: Keys, another: Keys, spare: Keys;
const quiet = spyOn(console, "error").mockImplementation(() => {}); // what goes wrong here is meant to
beforeAll(async () => {
  [mine, another, spare] = [await passkey(1), await passkey(2), await passkey(3)];
});
afterAll(() => quiet.mockRestore());

const file = (name: string, text = name) => new File([text], name);
const loose = (...files: File[]): BundleItem[] => files.map((f) => ({ path: f.name, file: f, fromFolder: false }));
const inFolder = (path: string): BundleItem => ({ path, file: file(path.split("/").pop()!), fromFolder: true });
const refusal = (name = "NotAllowedError") => Object.assign(new Error("no"), { name });
const locked = async (name: string, by: Identity, text = name) =>
  new File([await encrypt({ items: loose(file(name, text)), zip: false, name, shown: name, size: text.length }, { self: by }, () => {}).result], `${name}.filekey`);

type Answer = Keys | Error;
/** Every time a passkey is used, its keys come anew, and the page wipes them when it's done with them. */
const fresh = (keys: Keys): Keys => ({ ...keys, masterPrk: keys.masterPrk!.slice() });
const wiped = ({ masterPrk }: Identity) => masterPrk!.every((byte) => !byte);

/**
 * A page to play with. Whatever the browser is asked for waits for its next answer in the lists: the passkey that's used, and in
 * `creations` the one that comes into being. `always`: the passkey that's used whenever there's none left for it.
 */
function open(settings: { known?: boolean; number?: number; link?: Identity; home?: Step; always?: Keys } & Partial<Outside> = {}) {
  const { known = false, number = 0, link, home, always, ...more } = settings;
  const notes = { used: known, passkey: number, backup: 0 }, backups: string[] = [];
  const saved: { name: string; blob: Blob }[] = [];
  const passkeys: Answer[] = [], creations: Answer[] = [];
  const asked: string[] = [], names: string[] = [], nots: (string | undefined)[] = [], seen: string[] = [];
  const handedOut: Identity[] = [];
  let clock = 0;
  let going = 0;
  /** Real reading and encrypting takes as long as it takes, so settle() waits for it. */
  const counted = <T>(work: Promise<T>): Promise<T> => {
    going++;
    return work.finally(() => going--);
  };
  const codeOf = ({ staticPkRaw }: Identity) => `the code of ${equalCT(staticPkRaw, mine.staticPkRaw) ? "mine" : "another"}`;
  /** Takes the next answer. With none left, the window stays open until it's closed from here. */
  const next = (answers: Answer[], signal: AbortSignal, otherwise?: Keys) => new Promise<Keys>((resolve, reject) => {
    if (signal.aborted) return reject(refusal("AbortError"));
    clock += 3000; // somebody reads it and touches the sensor
    const answer = answers.shift() ?? otherwise;
    if (answer === undefined) return signal.addEventListener("abort", () => { asked.push("closed"); reject(refusal("AbortError")); });
    answer instanceof Error ? reject(answer) : resolve(answer);
  });
  const o: Outside = {
    canPrf: async () => true,
    touch: false,
    focused: async () => true,
    createPasskey: async (name, signal, not) => {
      asked.push("create");
      names.push(name);
      nots.push(not);
      const { id } = await next(creations, signal);
      return { id, descriptor: { type: "public-key", id: new ArrayBuffer(16) } };
    },
    unlock: async (signal, only) => {
      asked.push(only ? "use the new one" : "use");
      const keys = fresh(await next(passkeys, signal, always));
      if (only) expect(keys.id).toBe(only.id); // the browser offers no other one then
      handedOut.push(keys);
      return keys;
    },
    recoveryCode: async (signal, own, backups) => {
      asked.push("use for the code");
      const keys = await next(passkeys, signal, always);
      return backups.includes(keys.id) || (own && own.staticPkRaw !== keys.staticPkRaw) ? null : codeOf(keys);
    },
    codeOf: (keys) => (expect(wiped(keys)).toBe(false), codeOf(keys)),
    makeRecoveryFile: (...these) => counted(makeRecoveryFile(...these)),
    keysIn: (...these) => counted(keysIn(...these)).then((held) => {
      if (held) handedOut.push(held);
      return held;
    }),
    linkOf: ({ staticPkRaw }) => encodeShareKey(staticPkRaw, NS),
    kindOf: (file) => counted(kindOf(file)),
    encrypt: (...job) => ({ result: counted(encrypt(...job).result), cancel: () => {} }),
    decrypt: (...job) => ({ result: counted(decrypt(...job).result), cancel: () => {} }),
    saveFile: async (blob, name) => { saved.push({ name, blob }); return { how: "saved" }; },
    canSend: () => false,
    sendFile: async () => "sent",
    canSendLink: () => false,
    tooBigFor: async () => false,
    oldSite: "v1.filekey.app",
    notes: {
      number: (kind) => notes[kind],
      setNumber: (kind, n) => void (notes[kind] = n),
      backups: () => backups,
      addBackup: (id) => void backups.push(id),
      used: () => notes.used,
      setUsed: () => void (notes.used = true),
    },
    now: () => clock,
    ...more,
  };
  const flow = new Flow(o, link ? decodeShareKey(encodeShareKey(link.staticPkRaw, NS), SET) : null, () => {
    const { at } = flow.step;
    if (seen.at(-1) !== at) seen.push(at);
  }, home);
  const page = {
    flow, o, saved, passkeys, creations, asked, names, nots, notes, seen, handedOut,
    /** The person leaves the page open and does something else. */
    wait(minutes: number) { clock += minutes * 60_000; },
    /** Keys that the page has and hasn't wiped yet. */
    get held() { return handedOut.filter((identity) => !wiped(identity)); },
    get at() { return flow.step.at; },
    /** What's ready has been saved or shared, and it's still there. */
    get out() { return flow.step.at === "ready" && !flow.unsaved; },
    get screen() { return screenOf(flow.step, { guest: !!link, touch: false, folders: true }); },
    /** Everything that has an answer has happened. */
    async settle() {
      for (let quiet = 0, last = flow.step; quiet < 4; quiet++) {
        await new Promise((r) => setTimeout(r, 2));
        if (going || flow.step !== last) [last, quiet] = [flow.step, 0];
      }
      // Whatever a test is about: there are only keys while a file is being worked on, or while more files are in line. And there
      // are the ones that get a backup key, but only until there's a recovery file.
      const { step } = flow, before: Step[] = flow["before"], own = before[0] ?? step, here = step.at === "works" ? before.at(-1)! : step;
      const files = step.at === "work" || own.at === "opened" || flow["n"] + 1 < flow["jobs"].length;
      const backup = here.at === "name" ? !!here.backup : "why" in here && here.why.to === "backup";
      expect(page.held.length).toBeLessThanOrEqual(Number(files) + Number(backup));
    },
    async drop(...items: BundleItem[]) { void flow.add(Promise.resolve(items)); await page.settle(); },
    /** Presses a button that's really there. */
    async press(label: string) {
      const { buttons, low = [], x } = page.screen;
      const button = [...buttons, ...low].find((b) => b.label === label);
      const action: Action | undefined = button?.does ?? (x === label ? "close" : undefined);
      if (!action) throw new Error(`there's no "${label}" on "${page.screen.title}"`);
      flow.act(action);
      await page.settle();
    },
    /** Creates a passkey, with the name that's in the field already. */
    async create(label = "Create New Passkey") {
      await page.press(label);
      expect(page.screen.title).toBe("Name your passkey");
      await page.press("Create Passkey");
    },
    /** Starts over, although what's ready hasn't been saved. */
    async giveUp() {
      await page.press("Start Over");
      expect(page.at).toBe("sure");
      await page.press("Start Over");
    },
  };
  return page;
}
/** What the menu has for the box: the link, and then what's under Recovery. (Decrypt with Recovery Code… opens a page of its own.) */
const MENU = ["link", "backup", "showCode", "bring"] as const;
const menu = async (page: ReturnType<typeof open>, what: (typeof MENU)[number]) => {
  page.flow.act(what);
  await page.settle();
};
const textOf = async (saved: { blob: Blob }, by: Identity) => new TextDecoder().decode(await (await decrypt(saved.blob, by, () => {}).result).blob.arrayBuffer());

describe("encrypting for the first time", () => {
  test("create a passkey, use it and save, and nothing else comes up", async () => {
    const page = open();
    page.creations.push(mine);
    page.passkeys.push(mine);
    await page.drop(...loose(file("tax.pdf", "numbers")));
    expect(page.screen.title).toBe("Encrypt with a passkey");
    await page.create();
    expect(page.asked).toEqual(["create", "use the new one"]);
    expect(page.names).toEqual(["FileKey"]);
    const { screen } = page;
    expect(screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "tax.pdf.filekey" }, icon: "locked", text: [] });
    await page.press("Save");
    expect(page.saved.map((s) => s.name)).toEqual(["tax.pdf.filekey"]);
    expect(await textOf(page.saved[0]!, mine)).toBe("numbers");
    expect(page.screen).toEqual(screen);
    expect(page.seen).toEqual(["work", "which", "name", "ask", "work", "ready"]);
  });

  test("somebody who has a passkey uses it", async () => {
    const page = open();
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Use Existing Passkey");
    expect(page.asked).toEqual(["use"]);
    expect(page.at).toBe("ready");
    // And next time FileKey knows.
    expect(page.notes.used).toBe(true);
  });
});

describe("a new passkey's name", () => {
  /** On the page that asks for it. */
  const naming = async (settings: Parameters<typeof open>[0] = {}) => {
    const page = open(settings);
    await page.drop(...loose(file("a.txt")));
    await page.press("Create New Passkey");
    return page;
  };
  test("is what they type", async () => {
    const page = await naming({ touch: true });
    expect(page.screen).toMatchObject({ title: "Name your passkey", called: { name: "FileKey", usual: "FileKey" }, buttons: [{ label: "Create Passkey", main: true }], x: "Cancel" });
    page.creations.push(mine);
    page.passkeys.push(mine);
    page.flow.type("W");
    page.flow.type("Work laptop");
    await page.press("Create Passkey");
    expect(page.names).toEqual(["Work laptop"]);
    expect(page.at).toBe("ready");
    // The next one doesn't start with it, but it has been counted.
    await page.press("Save");
    await page.drop(...loose(file("b.txt")));
    await page.press("Create New Passkey");
    expect(page.screen.called).toMatchObject({ name: "FileKey 2", usual: "FileKey 2" });
  });

  test("is the usual one if they leave it as it is, or leave it empty", async () => {
    for (const typed of [undefined, "FileKey", "", "  ", "\u202e"]) {
      const page = await naming();
      page.creations.push(mine);
      page.passkeys.push(mine);
      if (typed !== undefined) page.flow.type(typed);
      await page.press("Create Passkey");
      expect(page.names).toEqual(["FileKey"]);
    }
  });

  test("has no spaces around it, and nothing that turns it around", async () => {
    const page = await naming();
    page.flow.type("  My \u202eMac  ");
    await page.press("Create Passkey");
    expect(page.names).toEqual(["My Mac"]);
  });

  test("stays in the field until there's a passkey with it", async () => {
    const page = await naming({ touch: true });
    page.flow.type("Work");
    page.creations.push(refusal(), new Error("the browser is confused"), new PasskeyWithoutPrf("no"));
    await page.press("Create Passkey");
    expect(page.screen).toMatchObject({ title: "Name your passkey", called: { name: "Work", usual: "FileKey" } }); // they closed the browser's window
    await page.press("Create Passkey");
    expect(page.screen.title).toBe("Your passkey wasn’t saved");
    await page.press("Try Again");
    await page.press("Create New Passkey");
    expect(page.screen.called?.name).toBe("Work");
    page.flow.type("Work laptop");
    void page.flow.add(new Promise(() => {}));
    await page.press("Cancel"); // these files took too long
    expect(page.screen.called?.name).toBe("Work laptop");
    await page.drop(...loose(file("b.txt")));
    expect(page.screen.called?.name).toBe("Work laptop");
    await menu(page, "backup");
    await page.press("Cancel");
    expect(page.screen.called?.name).toBe("Work laptop");
    await page.press("Create Passkey");
    expect(page.screen).toMatchObject({ title: "This passkey won’t work", part: "1 of 2" });
    await page.press("Try Another Passkey");
    await page.press("Create New Passkey");
    expect(page.screen.called?.name).toBe("FileKey 2"); // there's one with that name now, although it's no good
    expect(page.names).toEqual(["Work", "Work", "Work laptop"]);
  });

  test("Cancel leads back to where it was asked for", async () => {
    const page = open({ known: true, touch: true });
    await page.drop(...loose(file("a.txt")));
    await page.drop(...loose(file("b.txt")));
    page.passkeys.push(new Error("the browser is confused"), new Error("the browser is confused"));
    const thereAndBack = async (label: string) => {
      const { screen } = page;
      await page.press(label);
      expect(page.screen.title).toBe("Name your passkey");
      await page.press("Cancel");
      expect(page.screen).toEqual(screen);
    };
    await thereAndBack("Create New Passkey");
    await page.press("Use Existing Passkey");
    expect(page.screen).toMatchObject({ title: "Try your passkey again?", low: [{ label: "Skip This File" }] });
    await thereAndBack("Create a New Passkey");
    // The link has nothing to do with the files.
    await menu(page, "link");
    expect(page.screen).toMatchObject({ title: "Try your passkey again?", low: [] });
    await thereAndBack("Create a New Passkey");
  });

  test("the one for the link gets it in the same way, and then the usual one is another", async () => {
    const page = await naming();
    page.creations.push(mine);
    page.passkeys.push(mine);
    await menu(page, "link");
    await page.create();
    expect(page.at).toBe("link");
    await page.press("Done");
    expect(page.screen).toMatchObject({ title: "Name your passkey", called: { name: "FileKey 2" } });
    await page.press("Cancel");
    expect(page.flow.step).toMatchObject({ at: "which", why: { name: "a.txt" }, known: true });
  });

  test("a passkey that comes too late doesn't take away what they're typing for the next one", async () => {
    let answer = () => {};
    const page = open({
      createPasskey: (name) => new Promise((yes) => {
        page.names.push(name);
        answer = () => yes({ id: "late", descriptor: { type: "public-key", id: new ArrayBuffer(16) } });
      }),
    });
    await page.drop(...loose(file("a.txt")));
    await page.create();
    await page.press("Cancel");
    await page.drop(...loose(file("a.txt")));
    await page.press("Create New Passkey");
    page.flow.type("Work");
    answer();
    await page.settle();
    await page.press("Cancel");
    await page.press("Create New Passkey");
    expect(page.screen.called?.name).toBe("Work");
    await page.press("Create Passkey");
    expect(page.names).toEqual(["FileKey", "Work"]);
  });

  test("starting over forgets it", async () => {
    const page = await naming();
    page.flow.type("Work");
    await page.press("Cancel");
    await page.press("Cancel");
    expect(page.at).toBe("start");
    await page.drop(...loose(file("b.txt")));
    await page.press("Create New Passkey");
    expect(page.screen.called?.name).toBe("FileKey");
  });
});

describe("one job, one passkey", () => {
  /** What the browser encrypts and decrypts, and whether the page had keys then. */
  const watched = () => {
    const during: number[] = [];
    const page: ReturnType<typeof open> = open({
      known: true, always: mine,
      encrypt: (...job) => (during.push(page.held.length), encrypt(...job)),
      decrypt: (...job) => (during.push(page.held.length), decrypt(...job)),
    });
    return { page, during };
  };

  test("the next job asks for it again, and it can be another one", async () => {
    const page = open({ known: true });
    for (const [n, by] of [mine, mine, another].entries()) {
      page.passkeys.push(by);
      await page.drop(...loose(file("a.txt", `${n}`)));
      expect(page.asked).toHaveLength(n + 1);
      await page.press("Save");
      expect(await textOf(page.saved.at(-1)!, by)).toBe(`${n}`);
    }
  });

  test("the keys go as soon as it's encrypted or decrypted, before it's saved", async () => {
    for (const which of ["encrypt", "decrypt"]) {
      const { page, during } = watched();
      await page.drop(...loose(which === "encrypt" ? file("a.txt") : await locked("a.txt", mine)));
      expect(during).toEqual([1]);
      expect(page.at).toBe("ready");
      expect(page.held).toEqual([]);
      expect(page.saved).toEqual([]);
    }
  });

  test("files that are dropped together are one job, and the keys stay until the last one is done", async () => {
    const { page, during } = watched();
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine), file("c.txt")));
    for (const [n, held] of [1, 1, 0].entries()) {
      expect(page.screen).toMatchObject({ part: `${n + 1} of 3` });
      expect(page.held).toHaveLength(held);
      await page.press("Save");
    }
    expect(during).toEqual([1, 1, 1]);
    expect(page.asked).toEqual(["use"]);
  });

  test("a file that takes no keys isn't worth keeping them for", async () => {
    const { page } = watched();
    await page.drop(...loose(await locked("a.txt", mine), file("old.pdf.shared_filekey")));
    expect(page.screen).toMatchObject({ title: "Decrypted", part: "1 of 2" });
    expect(page.held).toEqual([]);
  });

  test("files that come later are another job each time", async () => {
    const { page } = watched();
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    await page.drop(...loose(await locked("c.txt", mine)));
    await page.drop(...loose(file("d.txt")));
    expect(page.held).toHaveLength(1);
    for (const [n, name, asked] of [[2, "b.txt", 1], [3, "c.txt", 2], [4, "d.txt.filekey", 3]] as const) {
      await page.press("Save");
      expect(page.screen).toMatchObject({ name: { name }, part: `${n} of 4` });
      expect(page.held).toEqual([]);
      expect(page.asked).toHaveLength(asked);
    }
  });

  test("also if they came before there were any keys: what opens the first may not be what should encrypt the next", async () => {
    for (const joins of ["before", "after"]) {
      let focused = joins === "after";
      const page = open({ known: true, focused: async () => focused });
      if (focused) page.passkeys.push(refusal()); // they closed the browser's window
      await page.drop(...loose(await locked("a.txt", another)));
      expect(page.at).toBe(focused ? "shutout" : "ask"); // or it takes a click first
      await page.drop(...loose(file("b.txt")));
      focused = true;
      page.passkeys.push(another, mine);
      await page.press(joins === "after" ? "Try Again" : "Use My Passkey");
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, part: "1 of 2" });
      expect(page.held).toEqual([]);
      await page.press("Save");
      await page.press("Save");
      expect(await textOf(page.saved[1]!, mine)).toBe("b.txt");
    }
  });

  test("they still are if the passkey had to be asked for again before their turn", async () => {
    const { page } = watched();
    const pair = async () => loose(await locked("a.txt", mine), await locked("b.txt", mine));
    await page.drop(...(await pair()));
    await page.drop(...loose(file("later.txt")));
    page.wait(6);
    await page.press("Save");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" }, part: "2 of 3" });
    expect(page.asked).toHaveLength(2);
    expect(page.held).toEqual([]);
    await page.press("Save");
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "later.txt.filekey" } });
    expect(page.asked).toHaveLength(3);
    // How many files that job had doesn't matter any more once it's given up.
    await page.giveUp();
    await page.drop(...(await pair()));
    await page.giveUp();
    await page.drop(...(await pair()), ...loose(await locked("c.txt", mine), file("d.txt")));
    for (let n = 0; n < 3; n++) await page.press("Save");
    expect(page.screen).toMatchObject({ name: { name: "d.txt.filekey" }, part: "4 of 4" });
    expect(page.asked).toHaveLength(5);
  });

  test("cancelling ends it, whatever is on the way", async () => {
    const never = () => ({ result: new Promise<never>(() => {}), cancel() {} });
    const working = open({ known: true, always: mine, decrypt: never });
    await working.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    expect(working.held).toHaveLength(1);
    await working.press("Cancel");
    expect(working.held).toEqual([]);

    const { page } = watched();
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    await page.press("Start Over");
    expect(page.held).toHaveLength(1); // they may still want to save it and go on
    await page.press("Start Over");
    expect(page.held).toEqual([]);
  });

  test("so does saving that's given up or doesn't work, but not closing the browser's window for it", async () => {
    for (const [answer, held] of [
      [{ how: "cancelled" }, 1], [{ how: "cancelled", emptied: true }, 0], [{ how: "handed", emptied: true }, 0], [new Error("the disk is gone"), 0],
    ] as const) {
      const page = open({ known: true, always: mine, saveFile: async () => { if (answer instanceof Error) throw answer; return answer; } });
      await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
      await page.press("Save");
      expect(page.held).toHaveLength(held);
      expect(page.at).toBe("ready");
      await page.press("Skip This File");
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" } });
      expect(page.asked).toHaveLength(held ? 1 : 2);
    }
  });

  test("so does whatever doesn't work out, and the files behind it are another job", async () => {
    const broken = async (by: Identity) => new File([(await locked("a.txt", by)).slice(0, -3)], "a.txt.filekey");
    for (const [first, title, onward] of [
      [await locked("a.txt", another), "It didn’t open", "Skip This File"],
      [await broken(mine), "It didn’t open", "Skip This File"],
      [file("old.pdf.shared_filekey"), "This one needs the old FileKey", "Skip This File"],
    ] as const) {
      const { page } = watched();
      await page.drop(...loose(await locked("0.txt", mine), first, await locked("b.txt", mine), file("c.txt")));
      expect(page.held).toHaveLength(1);
      await page.press("Save");
      expect(page.screen).toMatchObject({ title, part: "2 of 4" });
      expect(page.held).toEqual([]);
      await page.press(onward);
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" } });
      await page.press("Save");
      expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "c.txt.filekey" } });
      expect(page.asked).toHaveLength(2); // a fresh start: this one was asked for, not tried on something
    }
    let fails = true;
    const page = open({ known: true, always: mine, encrypt: (...job) => (fails ? { result: Promise.reject(new Error("the worker is gone")), cancel() {} } : encrypt(...job)) });
    await page.drop(...loose(file("a.txt")));
    expect(page.screen.title).toBe("Something went wrong");
    fails = false;
    await page.press("Try Again");
    expect(page.at).toBe("ready");
    expect(page.asked).toHaveLength(2);
  });

  test("between two files, the keys wait for 5 minutes and no longer", async () => {
    for (const [minutes, ticks, asked] of [[4.99, true, 1], [5, true, 2], [5, false, 2]] as const) {
      const { page } = watched();
      await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
      page.wait(minutes);
      if (ticks) {
        page.flow.tick();
        expect(page.held).toHaveLength(asked === 1 ? 1 : 0);
        expect(page.at).toBe("ready"); // nothing else changes
      } // or the computer was asleep, and it's only now that anything happens here
      await page.press("Save");
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" } });
      expect(page.asked).toHaveLength(asked);
    }
  });

  test("every sign of life begins them anew, and the browser's save window isn't one", async () => {
    const files = async () => loose(await locked("a.txt", mine), await locked("b.txt", mine));
    const { page } = watched();
    await page.drop(...(await files()));
    for (const press of ["Start Over", "Cancel"]) {
      page.wait(4);
      await page.press(press);
    }
    page.wait(4);
    await menu(page, "link");
    page.wait(4);
    await page.press("Done");
    expect(page.held).toHaveLength(1);
    for (const [minutes, held, ticks] of [[4, 1, true], [6, 0, true], [6, 0, false]] as const) {
      let answer!: () => void;
      const slow = open({ known: true, always: mine, saveFile: () => new Promise((resolve) => (answer = () => resolve({ how: "saved" }))) });
      await slow.drop(...(await files()));
      slow.wait(4);
      await slow.press("Save");
      slow.wait(minutes);
      if (ticks) {
        slow.flow.tick();
        expect(slow.held).toHaveLength(held);
      }
      answer();
      await slow.settle();
      expect(slow.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" } });
      expect(slow.asked).toHaveLength(held ? 1 : 2);
    }
    // Nor is a button that does nothing just then.
    const waiting = open({ known: true, always: mine, saveFile: () => new Promise(() => {}) });
    await waiting.drop(...(await files()));
    await waiting.press("Save");
    for (const held of [1, 0]) {
      waiting.wait(3);
      await waiting.press("Skip This File");
      waiting.flow.tick();
      expect(waiting.held).toHaveLength(held);
    }
  });

  test("a file that takes longer than that comes out all the same", async () => {
    for (const progress of [true, false]) {
      let finish!: () => void;
      const page = open({
        known: true, always: mine,
        decrypt: (blob, by, onProgress) => {
          const going = decrypt(blob, by, () => {});
          for (let n = 1; n < 4; n++) {
            page.wait(4);
            if (progress) onProgress(n, 4);
            page.flow.tick();
          }
          return { ...going, result: new Promise<void>((resolve) => (finish = resolve)).then(() => going.result) };
        },
      });
      await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
      expect(page.held).toHaveLength(progress ? 1 : 0); // the file itself has what it needs
      finish();
      await page.settle();
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" } });
      await page.press("Save");
      expect(page.asked).toHaveLength(progress ? 1 : 2);
    }
  });

  test("a passkey that takes somebody a while is good all the same", async () => {
    let touch!: () => void;
    const page = open({ known: true, unlock: () => new Promise((resolve) => (touch = () => resolve(fresh(mine)))) });
    await page.drop(...loose(file("a.txt")));
    page.wait(10);
    page.flow.tick();
    touch();
    await page.settle();
    expect(page.at).toBe("ready");
  });

  test("a link and a recovery code are jobs of their own, and the files that are waiting keep their keys", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, mine, mine);
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    await menu(page, "link");
    expect(page.at).toBe("link");
    expect(page.handedOut.map(wiped)).toEqual([false, true]);
    await menu(page, "showCode");
    expect(page.at).toBe("code");
    expect(page.asked).toEqual(["use", "use", "use for the code"]);
    await page.press("Done");
    await page.press("Save");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" } });
    expect(page.asked).toHaveLength(3);
  });

  test("a page that's left doesn't take an answer from the passkey's window any more", async () => {
    for (const obeys of [true, false]) {
      // The browser closes the window, or its answer is on the way already.
      const answers: ((keys: Keys) => void)[] = [];
      const window = (signal: AbortSignal) => new Promise<Keys>((resolve, reject) => {
        answers.push(resolve);
        if (obeys) signal.addEventListener("abort", () => reject(refusal("AbortError")));
      });
      const page = open({
        known: true, unlock: window,
        createPasskey: async (_, signal) => ({ id: (await window(signal)).id, descriptor: { type: "public-key", id: new ArrayBuffer(16) } }),
        recoveryCode: async (signal) => (await window(signal), "secret"),
      });
      const leave = async () => {
        const before = answers.length;
        expect(page.at).toBe("ask");
        page.wait(0.1);
        page.flow.leave();
        const late = fresh(mine);
        answers.at(-1)!(late);
        await page.settle();
        expect(answers).toHaveLength(before); // and it doesn't ask again by itself
        return late;
      };
      await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
      expect(wiped(await leave())).toBe(!obeys); // or it never got here
      expect(page.screen).toMatchObject({ title: "Try your passkey again?", name: { name: "a.txt.filekey" } });
      await page.press("Cancel");

      await menu(page, "showCode");
      await leave();
      expect(page.screen).toMatchObject({ title: "Try your passkey again?", text: ["Your recovery code is made from it."] });
      await page.press("Cancel");

      await menu(page, "link");
      await leave();
      expect(page.screen.title).toBe("Your link needs a passkey");
      await page.create();
      await leave();
      expect(page.screen.title).toBe(obeys ? "Name your passkey" : "Your link needs a passkey");
      expect(page.notes.passkey).toBe(obeys ? 0 : 2); // it's there all the same
      if (obeys) await page.press("Cancel");
      expect(page.flow.step).toMatchObject({ at: "which", known: true });
      await page.press("Cancel");
      expect(page.at).toBe("start");
    }
  });

  test("a page that's left has none, and when it comes back it asks", async () => {
    const { page } = watched();
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    page.flow.leave();
    expect(page.held).toEqual([]);
    expect(page.at).toBe("ready");
    await page.press("Save");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" } });
    expect(page.asked).toHaveLength(2);
  });
});

describe("when the passkey doesn't come", () => {
  test("changing your mind about creating one, or about using one, goes back to the question", async () => {
    const page = open();
    await page.drop(...loose(file("a.txt")));
    await page.create();
    expect(page.screen).toMatchObject({ title: "Save your new passkey", name: { name: "a.txt" }, buttons: [], x: "Cancel" }); // under the browser's window
    await page.press("Cancel");
    await page.drop(...loose(file("a.txt")));
    page.creations.push(refusal());
    page.passkeys.push(refusal());
    await page.create();
    expect(page.screen.title).toBe("Name your passkey");
    await page.press("Cancel");
    expect(page.flow.step).toMatchObject({ at: "which", known: false });
    expect(page.names).toEqual(["FileKey", "FileKey"]); // nobody has the name yet
    await page.press("Use Existing Passkey");
    expect(page.at).toBe("which");
  });

  test("created but not used: it isn't forgotten, and trying again is enough", async () => {
    const page = open();
    page.creations.push(mine);
    page.passkeys.push(refusal(), mine);
    await page.drop(...loose(file("a.txt")));
    await page.create();
    expect(page.flow.step).toMatchObject({ at: "which", known: true });
    await page.press("Use Existing Passkey");
    expect(page.at).toBe("ready");
    expect(page.asked).toEqual(["create", "use the new one", "use"]); // now it can be any of them
  });

  test("later passkeys count up, as in the desktop apps", async () => {
    for (const [settings, names] of [
      [{}, ["FileKey", "FileKey 2", "FileKey 3"]],
      [{ known: true }, ["FileKey 2", "FileKey 3", "FileKey 4"]], // there's one from somewhere else
      [{ known: true, number: 1 }, ["FileKey 2", "FileKey 3", "FileKey 4"]],
      [{ number: 9 }, ["FileKey 10", "FileKey 11", "FileKey 12"]],
    ] as [Parameters<typeof open>[0], string[]][]) {
      const page = open({ touch: true, always: mine, ...settings });
      page.creations.push(mine, mine, mine);
      for (const _ of names) {
        await page.drop(...loose(file("a.txt")));
        await page.create();
        expect(page.at).toBe("ready");
        page.flow.reset();
      }
      expect(page.names).toEqual(names);
    }
  });

  test("after an error, trying again is still for the new one, and closing its window leads to the choice", async () => {
    const page = open({ known: true, touch: true });
    page.creations.push(mine);
    page.passkeys.push(new Error("the browser is confused"), refusal(), mine);
    await page.drop(...loose(file("a.txt")));
    await page.create();
    expect(page.screen).toMatchObject({ title: "Try your passkey again?", name: { name: "a.txt" } });
    await page.press("Try Again");
    expect(page.at).toBe("which");
    await page.press("Use Existing Passkey");
    expect(page.at).toBe("ready");
    expect(page.asked).toEqual(["create", "use the new one", "use the new one", "use"]);
  });

  test("the one that was created for a file encrypts it, whatever was done with another one in the meantime", async () => {
    for (const meanwhile of ["the code", "the link", "the link, and another file"]) for (const closed of [false, true]) {
      const page = open({ known: true, touch: true, focused: async () => closed });
      page.creations.push(another);
      page.passkeys.push(...(closed ? [refusal()] : []), mine, another);
      await page.drop(...loose(file("a.txt")));
      await page.create();
      // Its own window hasn't come yet, or they've closed it.
      const waits = { name: { name: "a.txt" }, buttons: closed ? [{ label: "Create New Passkey" }, { label: "Use Existing Passkey" }] : [{ label: "Use My Passkey" }] };
      expect(page.screen).toMatchObject(waits);
      await menu(page, meanwhile === "the code" ? "showCode" : "link");
      expect(page.at).toBe(meanwhile === "the code" ? "code" : "link");
      if (meanwhile.endsWith("file")) await page.drop(...loose(file("b.txt")));
      else await page.press("Done");
      expect(page.screen).toMatchObject(waits);
      await page.press(closed ? "Use Existing Passkey" : "Use My Passkey");
      expect(page.asked.at(-1)).toBe(closed ? "use" : "use the new one");
      await page.press("Save");
      expect(await textOf(page.saved[0]!, another)).toBe("a.txt");
    }
  });

  test("a locked file never offers a new passkey, which couldn't open it", async () => {
    const page = open();
    page.passkeys.push(refusal());
    await page.drop(...loose(await locked("a.txt", mine)));
    expect(page.screen.title).toBe("Try your passkey again?");
    expect(page.screen.buttons.map((b) => b.label)).toEqual(["Try Again"]);
    expect(page.screen.note).toMatchObject({ link: "recovery tool" }); // the passkey may be lost
  });

  test("the X closes the browser's window, and its answer isn't waited for", async () => {
    const page = open({ known: true });
    await page.drop(...loose(file("a.txt")));
    expect(page.at).toBe("ask");
    await page.press("Cancel");
    expect(page.asked).toEqual(["use", "closed"]);
    expect(page.at).toBe("start");
  });

  test("a page without the keyboard's attention asks for a click first", async () => {
    let front = false;
    const page = open({ known: true, focused: async () => front });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    expect(page.asked).toEqual([]);
    expect(page.at).toBe("which");
    front = true;
    await page.press("Use Existing Passkey");
    expect(page.at).toBe("ready");

    const waits = open({ focused: async () => false });
    await waits.drop(...loose(await locked("a.txt", mine)));
    expect(waits.flow.step).toMatchObject({ at: "ask", press: true });
    waits.passkeys.push(mine);
    await waits.press("Use My Passkey");
    expect(waits.screen.title).toBe("Decrypted");
  });

  test("so does a browser that turns it down at once", async () => {
    let calls = 0;
    const page = open({ known: true, now: () => 1e12, unlock: async () => { if (!calls++) throw refusal(); return fresh(mine); } });
    await page.drop(...loose(file("a.txt")));
    expect(page.at).toBe("which");
    await page.press("Use Existing Passkey");
    expect(page.at).toBe("ready");

    calls = 0;
    const waits = open({ now: () => 1e12, unlock: page.o.unlock });
    await waits.drop(...loose(await locked("a.txt", mine)));
    expect(waits.screen).toMatchObject({ title: "Decrypt with your passkey", buttons: [{ label: "Use My Passkey" }] });
    await waits.press("Use My Passkey");
    expect(waits.screen.title).toBe("Decrypted");
  });

  test("after an odd error, a new passkey that's called off again leads back to the same page", async () => {
    const page = open({ known: true });
    page.passkeys.push(new Error("the browser is confused"));
    page.creations.push(refusal());
    await page.drop(...loose(file("a.txt")));
    expect(page.screen).toMatchObject({ title: "Try your passkey again?", buttons: [{ label: "Create a New Passkey" }, { label: "Try Again" }] });
    await page.create("Create a New Passkey");
    expect(page.asked).toEqual(["use", "create"]);
    expect(page.screen.title).toBe("Name your passkey");
    await page.press("Cancel");
    expect(page.screen.title).toBe("Try your passkey again?");
    page.passkeys.push(mine);
    await page.press("Try Again");
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "a.txt.filekey" } });
  });

  test("a click that's turned down at once isn't asked for again and again", async () => {
    let calls = 0;
    const page = open({ known: true, now: () => 1e12, unlock: async () => { calls++; throw refusal(); } });
    await page.drop(...loose(file("a.txt")));
    await page.press("Use Existing Passkey");
    expect(page.at).toBe("which");
    await page.press("Cancel");
    await page.drop(...loose(await locked("a.txt", mine)));
    await page.press("Use My Passkey");
    expect(page.screen.title).toBe("Try your passkey again?");
    expect(calls).toBe(4);
  });

  test("on a phone, they say which one first, and then the tap opens the window", async () => {
    const page = open({ known: true, touch: true });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    expect(page.flow.step).toEqual({ at: "which", why: { to: "encrypt", name: "a.txt" }, known: true, place: { n: 1, of: 1 } });
    expect(page.asked).toEqual([]);
    await page.press("Use Existing Passkey");
    expect(page.asked).toEqual(["use"]);
    expect(page.at).toBe("ready");
    // And the same way for the next one.
    await page.giveUp();
    await page.drop(...loose(file("b.txt")));
    expect(page.flow.step).toMatchObject({ at: "which", why: { name: "b.txt" } });
  });

  test("a locked file has just one way there: the window opens by itself, or with the button that's under it", async () => {
    const page = open({ touch: true });
    await page.drop(...loose(await locked("a.txt", mine)));
    expect(page.asked).toEqual(["use"]);
    expect(page.screen).toMatchObject({ title: "Decrypt with your passkey", name: { name: "a.txt.filekey" }, buttons: [{ label: "Use My Passkey" }] });
    expect(page.flow.free).toBe(true); // if the window never came, nothing else may wait for it
    page.passkeys.push(mine);
    await page.press("Use My Passkey");
    expect(page.asked).toEqual(["use", "closed", "use"]);
    expect(page.screen.title).toBe("Decrypted");
  });

  test("so does a passkey that was created on the phone just now", async () => {
    const page = open({ touch: true, focused: async () => false });
    page.creations.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.create();
    expect(page.asked).toEqual(["create"]);
    expect(page.screen).toMatchObject({ title: "Encrypt with your passkey", name: { name: "a.txt" }, buttons: [{ label: "Use My Passkey" }] });
    await page.drop(...loose(file("b.txt")));
    page.passkeys.push(mine);
    await page.press("Use My Passkey");
    expect(page.at).toBe("ready");
    expect(page.asked).toEqual(["create", "use the new one"]);
  });

  test("a browser that can't do it says so before it leaves a passkey behind", async () => {
    const page = open({ canPrf: async () => false });
    await page.drop(...loose(file("a.txt")));
    await page.press("Create New Passkey");
    expect(page.asked).toEqual([]);
    expect(page.screen.title).toBe("This browser can’t do it yet");
    await page.press("See What Works");
    expect(page.at).toBe("works");
    await page.press("Done");
    expect(page.screen.title).toBe("This browser can’t do it yet");
  });

  test("a new passkey that can't encrypt says so, and the next one has another name", async () => {
    const page = open();
    page.creations.push(new PasskeyWithoutPrf("no"), mine);
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.create();
    // It doesn't say that it can be deleted. Another device may have one that's called the same, and files would be lost with it.
    expect(page.screen).toMatchObject({ title: "This passkey won’t work", text: ["It can’t encrypt files.", "Try another one."] });
    await page.press("Try Another Passkey");
    expect(page.flow.step).toMatchObject({ at: "which", known: false, why: { name: "a.txt" } });
    await page.create();
    expect(page.at).toBe("ready");
    expect(page.names).toEqual(["FileKey", "FileKey 2"]);
  });

  test("also when it was given up before it said so", async () => {
    let answer = () => {};
    const page = open({ createPasskey: (name) => new Promise((_, reject) => { page.names.push(name); answer = () => reject(new PasskeyWithoutPrf("no")); }) });
    for (let n = 0; n < 2; n++) {
      await page.drop(...loose(file("a.txt")));
      await page.create();
      await page.press("Cancel");
      expect(page.at).toBe("start");
      answer();
      await page.settle();
    }
    expect(new Set(page.names).size).toBe(2);
  });

  test("one that can't encrypt, or couldn't be created, leads to both ways again, and nothing is lost", async () => {
    for (const wrong of [new PasskeyWithoutPrf("no"), new Error("the browser is confused")]) for (const detour of [false, true]) {
      const page = open({ known: true, touch: true });
      page.creations.push(wrong);
      page.passkeys.push(...(detour ? [another] : []), mine);
      await page.drop(...loose(file("a.txt")));
      await page.create();
      const { title } = page.screen;
      expect(title).toBe(wrong instanceof PasskeyWithoutPrf ? "This passkey won’t work" : "Your passkey wasn’t saved");
      if (detour) {
        await menu(page, "link");
        await page.press("Done");
        expect(page.screen.title).toBe(title);
      }
      await page.press(wrong instanceof PasskeyWithoutPrf ? "Try Another Passkey" : "Try Again");
      expect(page.screen).toMatchObject({ name: { name: "a.txt" }, buttons: [{ label: "Create New Passkey" }, { label: "Use Existing Passkey" }] });
      await page.press("Use Existing Passkey");
      await page.press("Save");
      expect(await textOf(page.saved[0]!, mine)).toBe("a.txt");
    }
  });

  test("what only an old one can do is asked of another one right away", async () => {
    const page = open({ known: true });
    page.passkeys.push(new PasskeyWithoutPrf("no"), mine, new PasskeyWithoutPrf("no"), mine);
    await page.drop(...loose(await locked("a.txt", mine)));
    expect(page.screen.title).toBe("This passkey won’t work");
    await page.press("Try Another Passkey");
    expect(page.screen.title).toBe("Decrypted");
    await menu(page, "showCode");
    expect(page.screen.title).toBe("This passkey won’t work");
    await page.press("Try Another Passkey");
    expect(page.at).toBe("code");
  });
});

describe("decrypting", () => {
  test("a .filekey is decrypted, whatever it's called", async () => {
    const page = open();
    page.passkeys.push(mine);
    await page.drop(...loose(new File([await locked("tax.pdf", mine, "numbers")], "renamed.bin")));
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "tax.pdf" }, icon: "unlocked" });
    await page.press("Save");
    expect(await page.saved[0]!.blob.text()).toBe("numbers");
  });

  test("another passkey opens what this one doesn't", async () => {
    const page = open({ known: true });
    page.passkeys.push(await passkey(3), another);
    await page.drop(...loose(await locked("a.txt", another)));
    expect(page.screen.title).toBe("It didn’t open");
    await page.press("Try Another Passkey");
    expect(page.at).toBe("ready");
    await page.press("Save");
    expect(await page.saved[0]!.blob.text()).toBe("a.txt");
  });

  test("a passkey that was tried on one file doesn't quietly encrypt the others", async () => {
    // Whether it helped or not: after that, it's asked for again before anything is encrypted.
    for (const helps of [true, false]) {
      const page = open({ known: true });
      const theirs = await locked("b.txt", another);
      page.passkeys.push(mine, another, mine);
      await page.drop(...loose(await locked("a.txt", mine), helps ? theirs : new File([theirs.slice(0, theirs.size - 1)], "b.txt.filekey"), file("c.txt")));
      await page.press("Save");
      expect(page.screen).toMatchObject({ title: "It didn’t open", name: { name: "b.txt.filekey" }, part: "2 of 3" });
      await page.press("Try Another Passkey");
      await page.press(helps ? "Save" : "Skip This File");
      expect(page.asked).toEqual(["use", "use", "use"]);
      expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "c.txt.filekey" } });
      await page.press("Save");
      expect(await textOf(page.saved.at(-1)!, mine)).toBe("c.txt");
    }
  });

  test("it's still good for the locked ones behind that file", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, another, mine);
    await page.drop(...loose(await locked("a.txt", another), await locked("b.txt", another), file("c.txt")));
    await page.press("Try Another Passkey");
    await page.press("Save");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" } });
    expect(page.asked).toHaveLength(2);
    expect(page.held).toEqual([]);
    await page.press("Save");
    expect(page.asked).toHaveLength(3);
    await page.press("Save");
    expect(await textOf(page.saved.at(-1)!, mine)).toBe("c.txt");
  });

  test("once that file is given up, it doesn't count any more", async () => {
    for (const how of ["Cancel", "the logo", "other files"]) {
      const page = open({ known: true, always: mine });
      await page.drop(...loose(await locked("a.txt", another)));
      expect(page.screen.title).toBe("It didn’t open");
      if (how === "Cancel") await page.press(how);
      if (how === "the logo") page.flow.reset();
      await page.drop(...loose(await locked("b.txt", mine), file("c.txt")));
      await page.press("Save");
      expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "c.txt.filekey" } });
      expect(page.asked).toHaveLength(2);
    }
  });

  test("nor does it make the link, and the one that does doesn't encrypt them either", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, another, mine, another);
    await page.drop(...loose(await locked("a.txt", another), file("b.txt")));
    await page.press("Try Another Passkey");
    page.flow.act("link");
    await page.settle();
    expect(page.asked).toHaveLength(3);
    expect(page.screen.link?.url).toBe(encodeShareKey(mine.staticPkRaw, NS));
    await page.press("Done");
    await page.press("Save");
    expect(page.asked).toHaveLength(4);
    await page.press("Save");
    expect(await textOf(page.saved.at(-1)!, another)).toBe("b.txt");
  });

  test("a passkey that opened nothing doesn't quietly encrypt either, whatever the reason was", async () => {
    const elsewhere = await deriveIdentityFromPrf(new Uint8Array(32).fill(1), new Namespace("example.com"));
    const page = open({ known: true });
    page.passkeys.push(another, mine);
    await page.drop(...loose(await locked("a.txt", elsewhere), file("b.txt")));
    expect(page.screen).toMatchObject({ title: "It’s from another site", name: { name: "a.txt.filekey" } });
    await page.press("Next File");
    expect(page.asked).toEqual(["use", "use"]);
    await page.press("Save");
    expect(await textOf(page.saved[0]!, mine)).toBe("b.txt");
  });

  test("nor does one whose file was cancelled before it was open", async () => {
    const page = open({ known: true, decrypt: () => ({ result: new Promise(() => {}), cancel: () => {} }) });
    page.passkeys.push(another, mine);
    await page.drop(...loose(await locked("a.txt", mine)));
    expect(page.flow.step).toMatchObject({ at: "work", doing: "decrypting" });
    await page.press("Cancel");
    await page.drop(...loose(file("b.txt")));
    expect(page.asked).toEqual(["use", "use"]);
    await page.press("Save");
    expect(await textOf(page.saved[0]!, mine)).toBe("b.txt");
  });

  test("a damaged file doesn't open", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    const whole = await locked("a.txt", mine);
    await page.drop(...loose(new File([whole.slice(0, whole.size - 3)], "a.txt.filekey")));
    expect(page.screen.title).toBe("It didn’t open");
  });

  test("one of which there's hardly anything isn't taken for an old one", async () => {
    const page = open({ known: true });
    const whole = await locked("a.txt", mine);
    await page.drop(...loose(new File([whole.slice(0, 8)], "a.txt.filekey"), new File([], "b.txt.filekey")));
    for (const name of ["a.txt.filekey", "b.txt.filekey"]) {
      expect(page.screen).toMatchObject({ title: "This file can’t be opened", name: { name } });
      if (name.startsWith("a")) await page.press("Next File");
    }
  });

  test("files that only the first FileKey opens, and files of a kind that isn't known", async () => {
    const page = open({ known: true });
    await page.drop(...loose(file("old.pdf.shared_filekey"), new File([new TextEncoder().encode("FKEY"), new Uint8Array(20).fill(9)], "new.filekey")));
    expect(page.screen.title).toBe("This one needs the old FileKey");
    expect(page.screen.buttons).toMatchObject([{ label: "Open v1.filekey.app", href: "https://v1.filekey.app" }]);
    await page.press("Skip This File");
    expect(page.screen.title).toBe("This file can’t be opened");
    expect(page.screen.buttons.map((b) => b.label)).toEqual(["Choose Files"]);
    await page.press("Cancel");
    expect(page.at).toBe("start");
    expect(page.asked).toEqual([]);
  });
});

describe("several at once", () => {
  test("locked ones one by one, everything else together", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt"), await locked("b.txt", mine), file("c.txt"), await locked("d.txt", mine)));
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" }, part: "1 of 3" });
    await page.press("Save");
    expect(page.screen).toMatchObject({ name: { name: "d.txt" }, part: "2 of 3" });
    await page.press("Save");
    expect(page.screen).toMatchObject({ name: { name: "filekey-bundle.zip.filekey" }, part: "3 of 3" });
    await page.press("Save");
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", part: "3 of 3" }); // the last one stays
    expect(page.out).toBe(true);
    expect(page.saved.map((s) => s.name)).toEqual(["b.txt", "d.txt", "filekey-bundle.zip.filekey"]);
    expect(page.asked).toEqual(["use"]);
  });

  test("a folder goes by its name, and several files by how many there are", async () => {
    const page = open({ known: true });
    await page.drop(inFolder("Photos/a.jpg"), inFolder("Photos/more/b.jpg"));
    expect(page.screen.name).toEqual({ name: "Photos" });
    await page.press("Cancel");
    await page.drop(...loose(file("a.txt"), file("b.txt")));
    expect(page.screen.name).toEqual({ name: "2 files" });
    await page.press("Cancel");
    await page.drop(inFolder("Photos/a.jpg"), inFolder("Taxes/b.pdf"));
    expect(page.screen.name).toEqual({ name: "2 files" });
  });

  test("a FileKey file inside a folder stays as it is", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop({ path: "Safe/a.txt.filekey", file: await locked("a.txt", mine), fromFolder: true });
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "Safe.zip.filekey" } });
  });

  test("one that doesn't open doesn't hold up the next, and it says which one it is", async () => {
    const page = open({ known: true, always: mine });
    await page.drop(...loose(await locked("a.txt", another), await locked("b.txt", mine)));
    expect(page.screen).toMatchObject({ title: "It didn’t open", name: { name: "a.txt.filekey" }, part: "1 of 2" });
    await page.press("Skip This File");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" }, part: "2 of 2" });
  });

  test("nor does one that can't be read, also on the page that somebody's link opens", async () => {
    for (const link of [undefined, mine]) {
      const page = open({ known: true, link, kindOf: (f) => ((f as File).name === "gone.txt" ? Promise.reject(refusal("NotFoundError")) : kindOf(f)) });
      page.passkeys.push(mine);
      await page.drop(...loose(file("a.txt"), file("gone.txt"), file("b.txt")));
      expect(page.screen).toMatchObject({ title: "FileKey can’t read it", name: { name: "gone.txt" }, part: "1 of 2" });
      await page.press("Next File");
      expect(page.screen.name).toEqual({ name: `filekey-bundle.zip${link ? ".shared" : ""}.filekey` });
      expect(page.asked).toHaveLength(link ? 0 : 1);
    }
  });

  test("one in a folder that can't be read is named", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    const gone = Object.assign(file("b.jpg"), { slice: () => ({ arrayBuffer: () => Promise.reject(refusal("NotReadableError")) }) });
    await page.drop(inFolder("Photos/a.jpg"), { path: "Photos/more/b.jpg", file: gone, fromFolder: true });
    expect(page.screen).toMatchObject({ title: "FileKey can’t read it", name: { name: "Photos/more/b.jpg" } });
  });

  test("one that isn't wanted can be skipped: once it's done, and when its passkey isn't there", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, refusal(), another);
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    await page.press("Skip This File");
    expect(page.screen).toMatchObject({ name: { name: "b.txt" }, part: "2 of 2", low: [] });
    page.flow.reset();
    await page.drop(...loose(await locked("c.txt", mine), await locked("d.txt", another)));
    expect(page.screen.title).toBe("Try your passkey again?");
    await page.press("Skip This File");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "d.txt" }, part: "2 of 2" });
  });

  test("that also closes the window that's on its way for it, which would answer for the next one", async () => {
    let answer!: (keys: Keys) => void, closed = false;
    const page = open({ touch: true, unlock: (signal) => new Promise((resolve) => { answer = resolve; signal.addEventListener("abort", () => (closed = true)); }) });
    await page.drop(...loose(await locked("a.txt", another), file("b.txt")));
    expect(page.flow.step).toMatchObject({ at: "ask", press: true, why: { name: "a.txt.filekey" } });
    await page.press("Skip This File");
    expect(closed).toBe(true);
    const late = fresh(another);
    answer(late);
    await page.settle();
    expect(page.screen).toMatchObject({ title: "Encrypt with a passkey", name: { name: "b.txt" }, part: "2 of 2" });
    expect(wiped(late)).toBe(true);
  });

  test("also before there's a passkey for it", async () => {
    let focused = true;
    const page = open({ focused: async () => focused });
    await page.drop(...loose(file("a.txt")));
    expect(page.screen).toMatchObject({ title: "Encrypt with a passkey", name: { name: "a.txt" }, low: [] });
    await page.drop(...loose(file("b.txt")));
    await page.drop(...loose(file("c.txt")));
    page.creations.push(mine);
    focused = false;
    await page.create();
    expect(page.screen).toMatchObject({ title: "Encrypt with your passkey", name: { name: "a.txt" }, part: "1 of 3", buttons: [{ label: "Use My Passkey" }] });
    await page.press("Skip This File");
    expect(page.screen).toMatchObject({ title: "Encrypt with your passkey", name: { name: "b.txt" }, part: "2 of 3" });
    await page.press("Skip This File");
    expect(page.screen).toMatchObject({ title: "Encrypt with your passkey", name: { name: "c.txt" }, low: [] });
  });

  test("a folder that can't be read is named, and the others go on without it", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop({ path: "Photos", file: new File([], "Photos"), fromFolder: false, unreadable: true }, ...loose(file("a.txt")));
    expect(page.screen).toMatchObject({ title: "FileKey can’t read it", name: { name: "Photos" }, part: "1 of 2" });
    await page.press("Next File");
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "a.txt.filekey" } });
  });

  test("a bundle that was given up leaves its name to the next, and one that was saved doesn't", async () => {
    const page = open({ known: true, always: mine });
    const two = () => page.drop(...loose(file("a"), file("b")));
    await two();
    await page.giveUp();
    for (const name of ["filekey-bundle.zip.filekey", "filekey-bundle-2.zip.filekey"]) {
      await two();
      expect(page.screen.name).toEqual({ name });
      await page.press("Save");
    }
  });
});

describe("files that come later", () => {
  test("join the ones that aren't done yet, so that nothing gets lost", async () => {
    const page = open({ known: true, always: mine });
    await page.drop(...loose(file("a.txt")));
    await page.drop(...loose(file("b.txt")));
    expect(page.screen).toMatchObject({ name: { name: "a.txt.filekey" }, part: "1 of 2" });
    await page.drop(...loose(await locked("c.txt", mine), file("d.txt")));
    expect(page.screen).toMatchObject({ name: { name: "a.txt.filekey" }, part: "1 of 4" });
    for (let i = 0; i < 4; i++) await page.press("Save");
    expect(page.saved.map((s) => s.name)).toEqual(["a.txt.filekey", "b.txt.filekey", "c.txt", "d.txt.filekey"]);
    // The next ones begin anew.
    await page.drop(...loose(file("e.txt")));
    expect(page.screen).toMatchObject({ name: { name: "e.txt.filekey" }, part: undefined });
  });

  test("wait for the passkey together with them", async () => {
    const page = open();
    page.creations.push(mine);
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.drop(...loose(file("b.txt")));
    expect(page.screen.title).toBe("Encrypt with a passkey");
    await page.create();
    page.passkeys.push(mine);
    await page.press("Save");
    await page.press("Save");
    expect(page.saved.map((s) => s.name)).toEqual(["a.txt.filekey", "b.txt.filekey"]);
  });

  test("take the place of one that didn't work out", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, mine);
    await page.drop(...loose(await locked("a.txt", another)));
    await page.drop(...loose(file("b.txt")));
    expect(page.screen).toMatchObject({ name: { name: "b.txt.filekey" }, part: undefined });
  });

  test("close what was opened from the menu, and the result under it stays", async () => {
    const page = open({ known: true, always: mine });
    await page.drop(...loose(file("a.txt")));
    for (const [n, what] of MENU.entries()) {
      await menu(page, what);
      expect(page.at).not.toBe("ready");
      await page.drop(...loose(file(what)));
      expect(page.screen).toMatchObject({ name: { name: "a.txt.filekey" }, part: `1 of ${n + 2}` });
    }
  });

  test("that can't be read, a folder say, cost nothing either", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    const broken = async () => {
      void page.flow.add(Promise.reject(refusal("NotFoundError")));
      await page.settle();
      expect(page.screen.title).toBe("FileKey can’t read it");
    };
    await broken();
    await page.press("Close");
    expect(page.at).toBe("start");
    await page.drop(...loose(file("a.txt")));
    page.flow.act("backup");
    await broken();
    await broken();
    expect(page.flow.unsaved).toBe(true);
    await page.drop(...loose(file("b.txt")));
    expect(page.screen).toMatchObject({ name: { name: "a.txt.filekey" }, part: "1 of 2" });
    await broken();
    await page.press("Close");
    expect(page.screen).toMatchObject({ name: { name: "a.txt.filekey" }, part: "1 of 2" });
  });

  test("aren't taken while something is under way", async () => {
    const page = open({ known: true });
    await page.drop(...loose(file("a.txt")));
    expect(page.at).toBe("ask");
    expect(page.flow.free).toBe(false);
    await page.drop(...loose(file("b.txt")));
    expect(page.screen.name).toEqual({ name: "a.txt" });
  });
});

describe("saving", () => {
  const ready = async (more: Partial<Outside>) => {
    const page = open({ known: true, always: mine, ...more });
    await page.drop(...loose(file("a.txt")));
    return page;
  };

  test("changing your mind keeps the result", async () => {
    const page = await ready({ saveFile: async () => ({ how: "cancelled" }) });
    await page.press("Save");
    expect(page.at).toBe("ready");
  });

  test("giving up halfway keeps it too", async () => {
    const page = await ready({
      saveFile: (_blob, _name, onProgress, signal) => new Promise((resolve) => {
        onProgress(1, 2);
        signal.addEventListener("abort", () => resolve({ how: "cancelled" }));
      }),
    });
    await page.press("Save");
    expect(page.flow.step).toMatchObject({ at: "work", doing: "saving", done: 1, total: 2 });
    await page.press("Cancel");
    expect(page.at).toBe("ready");
    expect(page.flow.free).toBe(true);
  });

  test("it stays where it is, and nothing changes that anybody would see", async () => {
    for (const how of ["saved", "handed"] as const) for (const [name, by] of [["a.txt", undefined], ["b.txt", mine]] as const) {
      const page = open({ known: true, always: mine, saveFile: async () => ({ how }) });
      await page.drop(...loose(by ? await locked(name, by) : file(name)));
      const { screen } = page;
      expect(page.flow).toMatchObject({ unsaved: true, idle: false });
      for (let n = 0; n < 2; n++) {
        await page.press("Save");
        expect(page.screen).toEqual(screen);
        expect(page.flow).toMatchObject({ unsaved: false, idle: true, free: true });
      }
      await page.press("Start Over");
      expect(page.at).toBe("start"); // without asking
    }
  });

  test("where the browser downloads at once, a double click is only one", async () => {
    let downloads = 0;
    const page = await ready({ saveFile: async () => (downloads++, { how: "handed" }) });
    for (const [seconds, all] of [[0, 1], [0.9, 1], [0.2, 2], [0.9, 2], [60, 3]] as const) {
      page.wait(seconds / 60);
      await page.press("Save");
      expect(downloads).toBe(all);
    }
    // The next file has nothing to do with that.
    const next = open({ known: true, always: mine, saveFile: async () => (downloads++, { how: "handed" }) });
    await next.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    for (let n = 0; n < 2; n++) await next.press("Save");
    expect(downloads).toBe(5);
  });

  test("giving it up the second time, the first one may be gone, so the page has the only one again", async () => {
    const answers: Saved[] = [{ how: "saved" }, { how: "cancelled" }, { how: "cancelled", emptied: true }, { how: "handed" }, { how: "saved" }];
    const page = await ready({ saveFile: async () => answers.shift()! });
    for (const out of [true, true, false, false, true]) { // the second time, they only close the browser's window
      page.wait(1);
      await page.press("Save");
      expect([page.at, page.out]).toEqual(["ready", out]);
      expect(page.flow).toMatchObject({ unsaved: !out, idle: out });
    }
  });

  test("if it can't be saved where they wanted it, it's downloaded, and it stays on the page until it's known to be somewhere", async () => {
    // Whatever was there before is gone. And the browser doesn't say how a download went, or somebody else's app.
    const answers: Saved[] = [{ how: "handed", emptied: true }, { how: "handed" }, { how: "saved" }];
    const page = open({ known: true, always: mine, canSend: () => true, sendFile: async () => "sent", saveFile: async () => answers.shift()! });
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    const { screen } = page;
    for (const press of ["Save", "Share", "Save"]) {
      await page.press(press);
      expect(page.screen).toEqual(screen);
      expect(page.flow).toMatchObject({ unsaved: true, idle: false });
      page.wait(1);
    }
    await page.press("Start Over");
    expect(page.screen.title).toBe("Start over without saving?");
    await page.press("Save");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" }, part: "2 of 2" });
  });

  test("while the browser asks where to save it once more, the page doesn't go, and starting over asks first", async () => {
    let answer!: (saved: Saved) => void, calledOff = false;
    const page = await ready({
      saveFile: (_blob, _name, _onProgress, signal) => new Promise((resolve) => {
        signal.addEventListener("abort", () => (calledOff = true));
        answer = resolve;
      }),
    });
    const chosen = async () => (answer({ how: "saved" }), page.settle());
    await page.press("Save");
    await chosen();
    expect(page.flow.idle).toBe(true);
    await page.press("Save");
    expect(page.flow).toMatchObject({ idle: false, free: false, unsaved: true }); // or the page could be loaded again
    await chosen();
    expect(page.flow).toMatchObject({ idle: true, free: true, unsaved: false });
    // The second one may be on its way to where the first one is. Then that's empty by now.
    await page.press("Save");
    expect(calledOff).toBe(false);
    await page.press("Start Over");
    expect(calledOff).toBe(true);
    expect(page.screen.title).toBe("Start over without saving?");
    await page.press("Cancel");
    expect(page.flow).toMatchObject({ idle: false, unsaved: true });
    await page.press("Save");
    await chosen();
    expect(page.out).toBe(true);
    await page.press("Start Over");
    expect(page.at).toBe("start");
  });

  test("files that are dropped once it's out take its place, and before that they get in line", async () => {
    const page = await ready({});
    await page.drop(...loose(file("b.txt")));
    expect(page.screen).toMatchObject({ name: { name: "a.txt.filekey" }, part: "1 of 2" });
    await page.press("Save");
    expect(page.screen).toMatchObject({ name: { name: "b.txt.filekey" }, part: "2 of 2" });
    await page.press("Save");
    await page.drop(...loose(file("c.txt")));
    expect(page.screen).toMatchObject({ name: { name: "c.txt.filekey" }, part: undefined });
    expect(page.flow.unsaved).toBe(true);
    // Something from the menu doesn't change that.
    await page.press("Save");
    await menu(page, "link");
    await page.press("Done");
    expect(page.screen.name).toEqual({ name: "c.txt.filekey" });
    expect(page.out).toBe(true);
    await menu(page, "link");
    await page.drop(...loose(file("d.txt")));
    expect(page.screen).toMatchObject({ name: { name: "d.txt.filekey" }, part: undefined });
  });

  test("a download that can't even begin leaves it there", async () => {
    const page = await ready({ saveFile: () => Promise.reject(new Error("no")) });
    await page.press("Save");
    expect(page.at).toBe("ready");
    expect(page.flow.free).toBe(true);
  });

  test("starting over asks first, and every answer does what it says", async () => {
    const page = await ready({});
    await page.press("Start Over");
    expect(page.screen).toMatchObject({ title: "Start over without saving?", name: { name: "a.txt.filekey" } });
    expect(page.flow.unsaved).toBe(true);
    await page.press("Cancel");
    expect(page.at).toBe("ready");
    await page.press("Start Over");
    await page.press("Save");
    expect(page.out).toBe(true);
    expect(page.saved).toHaveLength(1);
    await page.drop(...loose(file("b.txt")));
    await page.giveUp();
    expect(page.at).toBe("start");
    expect(page.flow.unsaved).toBe(false);
    expect(page.saved).toHaveLength(1);
  });

  test("whatever comes instead of an answer leads back to the result", async () => {
    const page = await ready({ saveFile: async () => ({ how: "cancelled" }) });
    await page.press("Start Over");
    await page.press("Save");
    expect(page.at).toBe("ready");
    await page.press("Start Over");
    page.flow.act("link");
    await page.settle();
    await page.press("Done");
    expect(page.at).toBe("ready");
    await page.press("Start Over");
    await page.drop(...loose(file("b.txt")));
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "a.txt.filekey" }, part: "1 of 2" });
  });

  test("while the browser asks where to save it, the page shows the result again, with a Start Over that works", async () => {
    const page = await ready({ saveFile: (_blob, _name, _onProgress, signal) => new Promise((done) => signal.addEventListener("abort", () => done({ how: "cancelled" }))) });
    await page.press("Start Over");
    await page.press("Save");
    expect(page.seen.slice(-2)).toEqual(["sure", "ready"]);
    await page.giveUp();
    expect(page.at).toBe("start");
  });

  test("leaving while the file is still being opened doesn't hold up the page", async () => {
    let quit = false;
    const page = await ready({ saveFile: (_blob, _name, _onProgress, signal) => new Promise(() => signal.addEventListener("abort", () => (quit = true))) });
    await page.press("Save");
    expect(page.at).toBe("ready");
    expect(page.flow.busy).toBe(true);
    await page.giveUp();
    expect(quit).toBe(true);
    expect(page.at).toBe("start");
    expect(page.flow.free).toBe(true);
    await page.drop(...loose(file("b.txt")));
    expect(page.at).toBe("ready");
  });

  test("then Start Over goes back to the start, where there's room for the next one", async () => {
    const page = await ready({});
    await page.press("Save");
    await page.press("Start Over");
    expect(page.at).toBe("start");
    await page.drop(...loose(file("b.txt")));
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "b.txt.filekey" }, part: undefined });
  });

  test("as long as the disk hasn't answered, a place may have been chosen, so giving up then leaves the only copy on the page", async () => {
    for (const early of [true, false]) {
      let answer!: (saved: Saved) => void;
      const page = open({ known: true, always: mine, saveFile: () => new Promise((resolve) => (answer = resolve)) });
      await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
      await page.press("Save");
      expect(page.held).toHaveLength(1);
      await page.press("Start Over");
      expect(page.screen.title).toBe("Start over without saving?");
      expect(page.held).toEqual([]); // it may take them a while to find another place
      if (early) answer({ how: "cancelled", emptied: true });
      await page.settle();
      await page.press("Cancel");
      if (!early) answer({ how: "cancelled", emptied: true });
      await page.settle();
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" } });
      await page.press("Save");
      answer({ how: "handed" }); // which doesn't say that it's there
      await page.settle();
      expect(page.screen.name).toEqual({ name: "a.txt" });
      expect(page.flow.unsaved).toBe(true);
    }
  });

  test("the page isn't loaded again as long as a big download may need it, also when that isn't the last file", async () => {
    const big = { size: BIG } as Blob;
    const page = open({
      known: true, always: mine, saveFile: async () => ({ how: "handed" }),
      decrypt: (blob, by, onProgress) => {
        const { result, cancel } = decrypt(blob, by, onProgress);
        return { result: result.then((got) => (got.metadata.filename === "big" ? { ...got, blob: big } : got)), cancel };
      },
    });
    for (const at of ["ready", "start"] as const) {
      await page.drop(...loose(await locked("big", mine), await locked("small", mine)));
      for (let n = 0; n < 2; n++) await page.press("Save");
      if (at === "start") await page.press("Start Over");
      expect(page.at).toBe(at);
      for (const [minutes, idle] of [[0.5, false], [2, true]] as const) { // it doesn't take forever
        page.wait(minutes);
        expect(page.flow).toMatchObject({ unsaved: false, idle });
      }
    }
  });

  test("a file that has changed can't be read", async () => {
    const page = await ready({ encrypt: () => ({ result: Promise.reject(refusal("NotReadableError")), cancel() {} }) });
    expect(page.screen.title).toBe("FileKey can’t read it");
  });

  test("it says when there isn't enough space, and otherwise lets you try again", async () => {
    const failing = () => ({ result: Promise.reject(new Error("?")), cancel() {} });
    expect((await ready({ encrypt: failing, tooBigFor: async () => true })).screen.title).toBe("There isn’t enough space");
    const full = () => ({ result: Promise.reject(new FileKeyError("?", "out_of_space")), cancel() {} });
    expect((await ready({ encrypt: full })).screen.title).toBe("There isn’t enough space");
    let times = 0;
    const page = await ready({ encrypt: (...args) => (times++ ? encrypt(...args) : failing()) });
    expect(page.screen.title).toBe("Something went wrong");
    await page.press("Try Again");
    expect(page.at).toBe("ready");
  });
});

describe("cancelling", () => {
  test("encryption that's under way stops, and nothing of it comes back", async () => {
    let stopped = 0;
    const page = open({ known: true, encrypt: () => ({ result: new Promise(() => {}), cancel: () => void stopped++ }) });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    expect(page.at).toBe("work");
    await page.press("Cancel");
    expect(stopped).toBe(1);
    expect(page.at).toBe("start");
  });

  test("reading a folder stops too, and what was there before stays", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    let found!: (items: BundleItem[]) => void;
    void page.flow.add(new Promise((resolve) => (found = resolve)));
    expect(page.flow.step).toMatchObject({ at: "work", doing: "reading" });
    await page.press("Cancel");
    expect(page.at).toBe("ready");
    found([inFolder("Photos/a.jpg")]);
    await page.settle();
    expect(page.at).toBe("ready");
  });

  test("dropping something that isn't a file changes nothing", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.drop();
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "a.txt.filekey" } });
    await page.press("Save");
    expect(page.saved).toHaveLength(1);
  });

  test("what comes in after that is too late", async () => {
    let finish!: () => void;
    const page = open({
      known: true,
      encrypt: (...job) => ({ result: new Promise<void>((resolve) => (finish = resolve)).then(() => encrypt(...job).result), cancel() {} }),
    });
    page.passkeys.push(mine, mine);
    await page.drop(...loose(file("a.txt")));
    const first = finish;
    await page.press("Cancel");
    await page.drop(...loose(file("b.txt")));
    first();
    await page.settle();
    await new Promise((r) => setTimeout(r, 20));
    expect(page.screen).toMatchObject({ title: "Encrypting…", name: { name: "b.txt" } });
    finish();
    await new Promise((r) => setTimeout(r, 20));
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "b.txt.filekey" } });
  });
});

describe("from the menu", () => {
  test("the link to get files with, and back to the result that's still waiting", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, mine);
    await page.drop(...loose(file("a.txt")));
    await menu(page, "link");
    expect(page.screen).toMatchObject({ title: "Get files from someone", link: { url: encodeShareKey(mine.staticPkRaw, NS) } });
    await page.press("Done");
    expect(page.screen.title).toBe("Encrypted with your passkey");
    await page.press("Save");
    expect(page.saved).toHaveLength(1);
  });

  test("one thing after the other, and still back to the result", async () => {
    const page = open({ known: true, always: mine });
    await page.drop(...loose(file("a.txt")));
    const { screen } = page;
    for (const [first, then] of MENU.flatMap((first) => MENU.map((then) => [first, then] as const))) {
      await menu(page, first);
      await menu(page, then);
      expect(page.at).toBe(({ link: "link", backup: "backup", showCode: "code", bring: "bring" } as const)[then]);
      await page.press(page.screen.x ?? "Done");
      expect(page.screen).toEqual(screen);
    }
  });

  test("the code only comes from the passkey that the files are for", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, another, mine);
    await page.drop(...loose(file("a.txt")));
    await menu(page, "showCode");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.at).toBe("code");
    expect(page.asked).toEqual(["use", "use for the code", "use for the code"]);
    await page.press("Done");
    expect(page.at).toBe("ready");
  });

  test("however late it's asked for, and it's the one that was used last", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, another, mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Save");
    page.wait(16);
    await menu(page, "showCode");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
    page.passkeys.push(another, mine, another);
    await page.drop(...loose(await locked("b.txt", another)));
    await menu(page, "showCode");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of another" });
    // The logo forgets that too: now it may be anybody's.
    page.passkeys.push(mine);
    page.flow.reset();
    await menu(page, "showCode");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
  });

  test("as long as there's no file, it's the code of the passkey that has made the last link", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, another, mine, another);
    for (const maker of [mine, another]) {
      await menu(page, "link");
      expect(page.screen.link?.url).toBe(encodeShareKey(maker.staticPkRaw, NS));
      await page.press("Done");
      page.wait(16);
    }
    await menu(page, "showCode");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of another" });
  });

  test("once there is one, it doesn't matter which passkey has made a link since", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, another, another, mine);
    await page.drop(...loose(file("a.txt")));
    await menu(page, "link");
    await menu(page, "showCode");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
  });

  test("whoever has created several passkeys hears that each has a code of its own", async () => {
    for (const [number, several] of [[0, false], [1, false], [2, true]] as [number, boolean][]) {
      const page = open({ known: true, number, always: mine });
      await menu(page, "showCode");
      expect(page.flow.step).toEqual({ at: "code", code: "the code of mine", several });
      expect(page.screen.text!.includes("Each of your passkeys has its own.")).toBe(several);
    }
  });

  test("whoever doesn't want the code just now hears what it takes, and then it goes back to the file", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, refusal());
    await page.drop(...loose(file("a.txt")));
    await menu(page, "showCode");
    expect(page.screen).toMatchObject({ title: "Try your passkey again?", text: ["Your recovery code is made from it."], buttons: [{ label: "Try Again" }] });
    await page.press("Cancel");
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "a.txt.filekey" } });
    expect(page.flow.unsaved).toBe(true);
  });

  test("a file that doesn't open changes nothing about whose code it is", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, mine, another, mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Save");
    await page.drop(...loose(await locked("b.txt", another)));
    expect(page.at).toBe("trouble");
    await menu(page, "showCode");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
    // A passkey that nothing has come out right with yet isn't the one that it has to be.
    const nothingYet = open({ known: true });
    nothingYet.passkeys.push(mine, another);
    await nothingYet.drop(...loose(await locked("b.txt", another)));
    expect(nothingYet.at).toBe("trouble");
    await menu(nothingYet, "showCode");
    expect(nothingYet.flow.step).toMatchObject({ at: "code", code: "the code of another" });
  });

  test("a code doesn't stay open for long, also when files are on top of it, and can be shown again", async () => {
    for (const covered of [false, true]) for (const [minutes, then] of [[14, "code"], [15, "ask"]] as const) {
      const page = open({ known: true });
      page.passkeys.push(mine, mine);
      await page.drop(...loose(file("a.txt")));
      await menu(page, "showCode");
      page.wait(minutes);
      if (covered) void page.flow.add(new Promise(() => {})); // a folder that takes its time
      page.flow.tick();
      if (covered) await page.press("Cancel");
      expect(page.at).toBe(then);
      if (then === "ask") {
        expect(page.screen).toMatchObject({ title: "Use your passkey", text: ["to show your recovery code"], x: "Cancel" });
        page.passkeys.push(mine);
        await page.press("Use My Passkey");
        expect(page.at).toBe("code");
      }
      await page.press("Done");
      expect(page.at).toBe("ready"); // nothing that isn't saved went with it
    }
  });

  test("nor does it come back with a page that was left, also when files are on top of it", async () => {
    for (const reading of [false, true]) {
      const page = open({ known: true, always: mine });
      await menu(page, "showCode");
      expect(page.at).toBe("code");
      if (reading) void page.flow.add(new Promise(() => {}));
      page.flow.leave();
      if (reading) await page.press("Cancel");
      expect(page.at).toBe("ask");
      expect(page.asked).toHaveLength(1); // and it doesn't ask again by itself
      await page.press("Use My Passkey");
      expect(page.at).toBe("code");
    }
  });

  test("a new passkey has no code yet that's worth anything, so nobody is given one for that", async () => {
    const page = open();
    for (const answer of [refusal(), new Error("the browser is confused")]) {
      page.passkeys.push(answer);
      if (page.at === "start") await menu(page, "showCode");
      else await page.press("Try Again");
      expect(page.screen).toMatchObject({ title: "Try your passkey again?", buttons: [{ label: "Try Again" }], low: [] });
    }
    page.passkeys.push(mine);
    await page.press("Try Again");
    expect(page.at).toBe("code");
    await page.press("Done");
    expect(page.at).toBe("start");
  });

  test("a locked file that has been waiting for a passkey goes on waiting, also when the link has had one", async () => {
    const page = open({ known: true });
    page.passkeys.push(refusal(), mine, mine);
    await page.drop(...loose(await locked("a.txt", mine)));
    expect(page.at).toBe("shutout");
    await menu(page, "link");
    await page.press("Done");
    expect(page.at).toBe("shutout");
    await page.press("Try Again");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" } });
    expect(page.asked).toEqual(["use", "use", "use"]);
  });

  test("the one that makes the link doesn't say which one encrypts a file, so that's asked again", async () => {
    const page = open();
    page.creations.push(mine);
    page.passkeys.push(mine, another);
    await page.drop(...loose(file("a.txt")));
    expect(page.at).toBe("which");
    await menu(page, "link");
    await page.create();
    expect(page.at).toBe("link");
    await page.press("Done");
    expect(page.flow.step).toMatchObject({ at: "which", why: { name: "a.txt" }, known: true });
    await page.press("Use Existing Passkey");
    await page.press("Save");
    expect(await textOf(page.saved[0]!, another)).toBe("a.txt");
  });

  test("nor for one that's tried again, for the next one, or for the same one again", async () => {
    for (const then of ["Try Again", "Skip This File", "Cancel"]) for (const from of ["showCode", "link"] as const) {
      let fails = then === "Try Again";
      const failing = () => { fails = false; return { result: Promise.reject(new Error("the worker is gone")), cancel() {} }; };
      const page = open({ known: true, encrypt: (...job) => (fails ? failing() : encrypt(...job)) });
      page.passkeys.push(then === "Try Again" ? mine : refusal(), another, mine);
      await page.drop(...loose(file("a.txt")));
      if (then === "Skip This File") await page.drop(...loose(file("b.txt")));
      page.wait(16);
      await menu(page, from);
      await page.press("Done");
      expect(page.saved).toHaveLength(0);
      await page.press(then);
      if (then === "Cancel") await page.drop(...loose(file("a.txt")));
      expect(page.screen.title).toBe("Encrypted with your passkey");
      await page.press("Save");
      expect(await textOf(page.saved[0]!, mine)).toBe(then === "Skip This File" ? "b.txt" : "a.txt");
    }
  });

  test("nor for those behind one that's done", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, another, mine);
    await page.drop(...loose(file("a.txt")));
    await page.drop(...loose(file("b.txt")));
    page.wait(16);
    await menu(page, "link");
    await page.press("Done");
    await page.press("Save");
    await page.press("Save");
    expect(await Promise.all(page.saved.map((one) => textOf(one, mine)))).toEqual(["a.txt", "b.txt"]);
  });

  test("without one, they go on waiting, and the browser isn't asked again", async () => {
    const page = open({ known: true });
    page.passkeys.push(refusal(), refusal());
    await page.drop(...loose(file("a.txt")));
    await menu(page, "link");
    expect(page.screen.title).toBe("Your link needs a passkey");
    await page.press("Cancel");
    expect(page.flow.step).toMatchObject({ at: "which", why: { name: "a.txt" } });
    expect(page.asked).toEqual(["use", "use"]);
  });

  test("somebody new creates a passkey on the way", async () => {
    const page = open();
    page.creations.push(mine);
    page.passkeys.push(mine);
    await menu(page, "link");
    expect(page.at).toBe("which");
    await page.create();
    expect(page.at).toBe("link");
    await page.press("Done");
    expect(page.at).toBe("start");
  });

  test("files can be dropped on it, and then it's done with", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, mine);
    await menu(page, "link");
    await page.drop(...loose(file("a.txt")));
    await page.giveUp();
    expect(page.at).toBe("start");
  });

  test("the list of what works doesn't lose what's under it", async () => {
    let can = true;
    const page = open({ known: true, canPrf: async () => can });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    can = false;
    await menu(page, "showCode");
    await page.press("See What Works");
    await page.press("Done");
    await page.press("Close");
    expect(page.at).toBe("ready");
  });

  test("it has to wait for what's under way", async () => {
    const page = open({ known: true });
    await page.drop(...loose(file("a.txt")));
    expect(page.flow.busy).toBe(true);
    const { step } = page.flow;
    for (const what of MENU) await menu(page, what);
    expect(page.flow.step).toBe(step);
  });
});

describe("sharing a file of one's own", () => {
  const sharing = (more: Parameters<typeof open>[0] = {}) => {
    const shared: string[] = [];
    return { shared, page: open({ known: true, canSend: () => true, sendFile: async (_, name) => (shared.push(name), "sent"), ...more }) };
  };

  test("goes for what was encrypted and for what was decrypted, in place of saving it", async () => {
    const { page, shared } = sharing();
    page.passkeys.push(mine, mine);
    await page.drop(...loose(file("a.txt")));
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", text: [] });
    const { screen } = page;
    for (let n = 0; n < 2; n++) {
      await page.press("Share");
      expect(page.screen).toEqual(screen); // it stays where it is
      expect(page.out).toBe(true);
    }
    await page.press("Start Over");
    expect(page.at).toBe("start");
    await page.drop(...loose(await locked("b.txt", mine)));
    await page.press("Share");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" }, text: [] });
    expect(page.out).toBe(true);
    expect(shared).toEqual(["a.txt.filekey", "a.txt.filekey", "b.txt"]);
    expect(page.saved).toEqual([]);
  });

  test("the next archive doesn't get the name of one that was shared", async () => {
    const { page, shared } = sharing();
    page.passkeys.push(mine, mine);
    for (const name of ["a.jpg", "b.jpg"]) {
      await page.drop(inFolder(`Photos/${name}`));
      await page.press("Share");
    }
    expect(shared).toEqual(["Photos.zip.filekey", "Photos-2.zip.filekey"]);
  });

  test("someone who thinks better of it can still save it, and if it doesn't work, it isn't saved without being asked", async () => {
    let how: "cancelled" | "failed" = "cancelled";
    const { page } = sharing({ sendFile: async () => how });
    page.passkeys.push(mine);
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    const labels = () => page.screen.buttons.map(({ label }) => label);
    for (let n = 0; n < 2; n++) await page.press("Share"); // right again, too
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, text: [] });
    expect(labels()).toEqual(["Share", "Save"]);
    how = "failed";
    await page.press("Share");
    for (const press of ["Start Over", "Cancel", ""]) {
      if (press) await page.press(press);
      if (page.at === "sure") continue;
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, text: ["Sharing didn’t work.", "You can save it instead."], part: "1 of 2" });
      expect(labels()).toEqual(["Save"]);
    }
    expect(page.saved).toEqual([]);
    await page.press("Save");
    expect(page.saved.map(({ name }) => name)).toEqual(["a.txt"]);
    expect(page.screen).toMatchObject({ name: { name: "b.txt" }, text: [] });
    expect(labels()).toEqual(["Share", "Save"]);
  });

  /** Two files, and the first one's share sheet is open. It only answers when it's told to. */
  const openSheet = async () => {
    const answers: ((how: "sent" | "cancelled" | "failed") => void)[] = [];
    const { page } = sharing({ always: mine, sendFile: () => new Promise((resolve) => void answers.push(resolve)) });
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    await page.press("Share");
    return { page, answers };
  };

  test("a share sheet that stays open, or never answers, holds up nothing", async () => {
    type Page = ReturnType<typeof open>;
    for (const [does, then] of [
      [(page: Page) => page.press("Save"), { name: { name: "b.txt" }, part: "2 of 2" }],
      [(page: Page) => page.press("Skip This File"), { name: { name: "b.txt" }, part: "2 of 2" }],
      [(page: Page) => page.press("Start Over"), { title: "Start over without saving?", name: { name: "a.txt" } }],
      [(page: Page) => page.drop(...loose(file("c.txt"))), { name: { name: "a.txt" }, part: "1 of 3" }],
      [(page: Page) => menu(page, "backup"), { title: "Set up a backup" }],
    ] as const) {
      const { page, answers } = await openSheet();
      expect(page.flow.free).toBe(true);
      await does(page);
      expect(page.screen).toMatchObject(then);
      // By now, its answer is about something that's over.
      const { step } = page.flow;
      answers[0]!("sent");
      await page.settle();
      expect(page.flow.step).toBe(step);
      expect(answers).toHaveLength(1);
    }
  });

  test("it only opens once, however often the button is pressed, and only much later that's another try", async () => {
    const { page, answers } = await openSheet();
    await page.press("Share");
    await page.press("Share");
    expect(answers).toHaveLength(1);
    page.wait(0.1);
    await page.press("Share");
    expect(answers).toHaveLength(2);
    answers[1]!("failed"); // the browser says that there's one already
    await page.settle();
    expect(page.screen).toMatchObject({ name: { name: "a.txt" }, text: ["Sharing didn’t work.", "You can save it instead."] });
    answers[0]!("sent");
    await page.settle();
    expect(page.screen.name).toEqual({ name: "a.txt" });
  });

  test("but a save window that's open holds up the buttons, also when sharing it was called off before", async () => {
    let windows = 0, sheets = 0;
    const { page } = sharing({
      always: mine,
      sendFile: async () => (sheets++, "cancelled"),
      saveFile: () => (windows++, new Promise(() => {})),
    });
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
    for (const label of ["Share", "Save", "Save", "Skip This File", "Share"]) await page.press(label);
    expect([sheets, windows]).toEqual([1, 1]);
    expect(page.screen).toMatchObject({ name: { name: "a.txt" }, part: "1 of 2" });
  });

  test("of several locked files, each can be shared or saved before the next", async () => {
    const { page, shared } = sharing();
    page.passkeys.push(mine);
    await page.drop(...loose(...await Promise.all(["a.txt", "b.txt", "c.txt"].map((name) => locked(name, mine)))));
    await page.press("Share");
    expect(page.screen).toMatchObject({ name: { name: "b.txt" }, part: "2 of 3" });
    await page.press("Save");
    expect(page.screen).toMatchObject({ name: { name: "c.txt" }, part: "3 of 3" });
    await page.press("Share");
    expect(page.out).toBe(true);
    expect(shared).toEqual(["a.txt", "c.txt"]);
    expect(page.saved.map(({ name }) => name)).toEqual(["b.txt"]);
    expect(page.asked).toEqual(["use"]);
  });
});

describe("the page that somebody's link opens", () => {
  test("encrypts for them, without a passkey", async () => {
    const page = open({ link: mine });
    await page.drop(...loose(file("a.txt", "for you")));
    expect(page.asked).toEqual([]);
    const { screen } = page;
    expect(screen).toMatchObject({ title: "Encrypted", name: { name: "a.txt.shared.filekey" }, text: [] });
    await page.press("Save");
    expect(page.screen).toEqual(screen); // it stays where it is
    expect(page.out).toBe(true);
    expect(await textOf(page.saved[0]!, mine)).toBe("for you");
    await expect(textOf(page.saved[0]!, another)).rejects.toThrow();
  });

  test("a FileKey file is a file like any other there", async () => {
    const page = open({ link: mine });
    await page.drop(...loose(await locked("a.txt", another)));
    expect(page.screen.name).toEqual({ name: "a.txt.filekey.shared.filekey" });
  });

  test("phones send it on, and it can be saved if that doesn't work", async () => {
    let how: "cancelled" | "failed" | "sent" = "cancelled";
    const page = open({ link: mine, canSend: () => true, sendFile: async () => how });
    await page.drop(...loose(file("a.txt")));
    await page.press("Send…");
    expect(page.at).toBe("ready");
    how = "sent";
    await page.press("Send…");
    expect(page.screen).toMatchObject({ title: "Encrypted", text: [] });
    expect(page.out).toBe(true);
    how = "failed";
    await page.press("Send…");
    expect(page.screen).toMatchObject({ title: "Encrypted", text: ["Sending didn’t work.", "You can save it instead."], buttons: [{ label: "Save", main: true }] });
    expect(page.saved).toEqual([]);
    await page.press("Save");
    expect(page.screen).toMatchObject({ title: "Encrypted", text: [] });
    expect(page.out).toBe(true);
  });

  test("then it goes back to the start, where there's room for the next one", async () => {
    const page = open({ link: mine, canSend: () => true });
    for (const way of ["Send…", "Save"]) {
      await page.drop(...loose(file("a.txt")));
      await page.press(way);
      await page.press("Start Over");
      expect(page.screen.title).toBe("Drop files in to encrypt them");
    }
  });

  test("a file that joined later gets its turn after the first was sent", async () => {
    const sent: string[] = [];
    const page = open({ link: mine, canSend: () => true, sendFile: async (_, name) => (sent.push(name), "sent") });
    await page.drop(...loose(file("a.txt")));
    await page.drop(...loose(file("b.txt")));
    await page.press("Send…");
    expect(page.screen).toMatchObject({ name: { name: "b.txt.shared.filekey" }, part: "2 of 2" });
    await page.press("Send…");
    expect(page.out).toBe(true);
    expect(sent).toEqual(["a.txt.shared.filekey", "b.txt.shared.filekey"]);
  });
});

describe("a page where nothing works", () => {
  test("takes no files, and stays at that", async () => {
    const page = open({ home: { at: "trouble", what: "noPasskeys", why: { to: "encrypt", name: "" } } });
    expect(page.flow.free).toBe(false);
    await page.drop(...loose(file("a.txt")));
    page.flow.close();
    page.flow.act("link");
    await page.settle();
    expect(page.screen.title).toBe("This browser can’t use passkeys");
    await page.press("See What Works");
    await page.press("Done");
    expect(page.screen.title).toBe("This browser can’t use passkeys");
  });
});

describe("a backup key", () => {
  type Page = ReturnType<typeof open>;
  /** The recovery file for `mine`, which `spare` opens. */
  const recoveryFile = async (name = RECOVERY_FILE) => new File([await makeRecoveryFile(mine, spare)], name);
  const setUp = async (page: Page) => {
    await menu(page, "backup");
    await page.press("Set Up");
  };
  /** There's a new recovery file. */
  const withFile = async (settings: Parameters<typeof open>[0] = {}) => {
    const page = open({ known: true, ...settings });
    page.passkeys.push(mine, spare);
    page.creations.push(spare);
    await setUp(page);
    await page.press("Create Backup Key");
    expect(page.screen.title).toBe("Save your recovery file");
    return page;
  };
  /** Saves one file after the other. */
  const saveAll = async (page: Page) => {
    for (let n = 0; n < 9 && page.at === "ready" && !page.out; n++) await page.press("Save");
    return page.saved.map(({ name }) => name);
  };

  describe("is set up", () => {
    test("with the passkey, a name, the new one, and the recovery file", async () => {
      const page = open({ known: true });
      page.passkeys.push(mine);
      await setUp(page);
      expect(page.screen).toMatchObject({ title: "Name your backup key", called: { name: "FileKey Backup", usual: "FileKey Backup" } });
      page.creations.push(spare);
      page.passkeys.push(spare);
      await page.press("Create Backup Key");
      expect(page.asked).toEqual(["use", "create", "use the new one"]);
      expect([page.names, page.nots]).toEqual([["FileKey Backup"], [mine.id]]); // the browser won't save it where that one is
      expect(page.screen).toMatchObject({ title: "Save your recovery file", name: { name: RECOVERY_FILE } });
      expect(page.held).toEqual([]);
      const { screen } = page;
      await page.press("Save");
      expect(page.screen).toEqual(screen);
      expect(page.out).toBe(true);
      await page.press("Done");
      expect(page.at).toBe("start");
      const [{ name, blob }] = page.saved as [Page["saved"][0]];
      expect(name).toBe(RECOVERY_FILE);
      expect((await keysIn(await decrypt(blob, spare, () => {}).result, NS))!.masterPrk).toEqual(mine.masterPrk!);
      // It's no passkey to encrypt with, and it's never taken for one that gets a backup.
      expect([page.notes.passkey, page.o.notes.backups()]).toEqual([0, [spare.id]]);
    });

    test("under the browser's windows, it says which one it wants", async () => {
      const page = open({ known: true });
      await setUp(page);
      expect(page.screen).toMatchObject({ title: "Use your passkey", text: ["It’s the one you’re backing up."], buttons: [], x: "Cancel" });
      await page.press("Cancel");
      page.passkeys.push(mine);
      await setUp(page);
      await page.press("Create Backup Key");
      expect(page.screen).toMatchObject({ title: "Save your backup key", buttons: [], x: "Cancel" });
      await page.press("Cancel");
      page.passkeys.push(mine);
      page.creations.push(spare);
      await setUp(page);
      await page.press("Create Backup Key");
      expect(page.screen).toMatchObject({ title: "Use your backup key", text: ["once, to make sure it works"], buttons: [], x: "Cancel" });
      await page.press("Cancel");
      expect(page.at).toBe("start");
      expect(page.held).toEqual([]);
    });

    test("for the passkey that encrypts here, and never for another one or for a backup key", async () => {
      const page = open({ known: true });
      page.passkeys.push(mine, another, mine);
      await page.drop(...loose(file("a.txt")));
      await setUp(page);
      expect(page.screen.title).toBe("That’s a different passkey");
      await page.press("Try Again");
      expect(page.screen.title).toBe("Name your backup key");
      // On a page where none has been used yet, any of them will do, but for the backup keys that it knows of.
      const fresh = open({ known: true });
      fresh.o.notes.addBackup(spare.id);
      fresh.passkeys.push(spare, another);
      await setUp(fresh);
      expect(fresh.screen.title).toBe("That’s a different passkey");
      expect(fresh.held).toEqual([]);
      await fresh.press("Try Again");
      expect(fresh.screen.title).toBe("Name your backup key");
    });

    test("somewhere else than the passkey", async () => {
      const page = open({ known: true });
      // A password manager may also give the same one again, whichever one it's asked for.
      page.passkeys.push(mine, { ...mine, id: spare.id }, spare);
      page.creations.push(refusal("InvalidStateError"), spare, spare);
      await setUp(page);
      for (let n = 0; n < 2; n++) {
        await page.press("Create Backup Key");
        expect(page.screen).toMatchObject({ title: "Your passkey is already there", x: "Close" });
        expect(page.screen.buttons.map(({ label }) => label)).toEqual(n ? ["Try Again"] : ["Save Anyway", "Try Again"]); // the second one has been saved
        await page.press("Try Again");
        expect(page.screen.title).toBe("Name your backup key");
      }
      await page.press("Create Backup Key");
      expect(page.screen.title).toBe("Save your recovery file");
      expect(page.asked.filter((what) => what === "use")).toHaveLength(1); // the passkey isn't asked for again
      expect(page.nots).toEqual([mine.id, mine.id, mine.id]);
    });

    test("or right where the passkey is, if they say so", async () => {
      const page = open({ known: true });
      page.passkeys.push(mine, spare);
      page.creations.push(refusal("InvalidStateError"), refusal(), spare);
      await setUp(page);
      page.flow.type("Drawer");
      await page.press("Create Backup Key");
      const { screen } = page;
      await page.press("Save Anyway");
      expect(page.screen).toEqual(screen); // they closed the browser's window
      expect(page.o.notes.backups()).toEqual([]);
      await page.press("Save Anyway");
      expect(page.screen.title).toBe("Save your recovery file");
      expect(page.asked).toEqual(["use", "create", "create", "create", "use the new one"]);
      expect([page.names, page.nots]).toEqual([["Drawer", "Drawer", "Drawer"], [mine.id, undefined, undefined]]); // now the browser may save it there
      expect(page.o.notes.backups()).toEqual([spare.id]);
      await page.press("Save");
      expect((await keysIn(await decrypt(page.saved[0]!.blob, spare, () => {}).result, NS))!.masterPrk).toEqual(mine.masterPrk!);
    });

    test("and if that doesn't work either, it says so", async () => {
      const page = open({ known: true });
      page.passkeys.push(mine, mine);
      const there = refusal("InvalidStateError");
      page.creations.push(there, there, there, mine, there);
      await setUp(page);
      const anyway = async () => {
        await page.press("Create Backup Key");
        await page.press("Save Anyway");
      };
      await anyway();
      expect(page.screen.title).toBe("Your passkey wasn’t saved");
      await page.press("Try Again");
      await anyway();
      expect(page.screen).toMatchObject({ title: "Your passkey is already there", buttons: [{ label: "Try Again" }] }); // what came back is the passkey itself
      expect(page.o.notes.backups()).toEqual([]);
      await page.press("Try Again");
      await anyway();
      expect(page.screen).toMatchObject({ title: "Save your backup key", text: [], buttons: [], x: "Cancel" });
      await page.press("Cancel");
      expect(page.at).toBe("start");
      expect(page.held).toEqual([]);
    });

    test("whoever changes their mind is back where they were, and nothing stays behind", async () => {
      const page = open({ known: true });
      page.passkeys.push(refusal(), mine, mine, refusal(), spare);
      await setUp(page);
      expect(page.at).toBe("backup"); // they closed the browser's window
      await page.press("Set Up");
      await page.press("Cancel");
      expect(page.at).toBe("backup");
      expect(page.held).toEqual([]);
      await page.press("Set Up");
      page.creations.push(refusal(), spare);
      await page.press("Create Backup Key");
      expect(page.screen.title).toBe("Name your backup key");
      await page.press("Create Backup Key");
      // It's there now, but it hasn't been used. So that's all that's left to do.
      expect(page.screen).toMatchObject({ title: "Use your backup key", buttons: [{ label: "Use My Backup Key" }] });
      await page.press("Use My Backup Key");
      expect(page.screen.title).toBe("Save your recovery file");
      expect(page.asked.filter((what) => what === "create")).toHaveLength(2);
    });

    test("a phone asks for a tap where the browser wants one", async () => {
      const page = open({ known: true, touch: true });
      page.passkeys.push(mine);
      page.creations.push(spare);
      await setUp(page);
      await page.press("Create Backup Key");
      expect(page.screen).toMatchObject({ title: "Use your backup key", buttons: [{ label: "Use My Backup Key", main: true }] });
      page.passkeys.push(spare);
      await page.press("Use My Backup Key");
      expect(page.screen.title).toBe("Save your recovery file");
      expect(page.asked).toEqual(["use", "create", "use the new one", "closed", "use the new one"]);
    });

    test("one that's no good, or a browser that isn't, says so, and another one can be made", async () => {
      const page = open({ known: true });
      page.passkeys.push(mine);
      page.creations.push(new PasskeyWithoutPrf("no"), new Error("the browser is confused"));
      await setUp(page);
      await page.press("Create Backup Key");
      expect(page.screen.title).toBe("This passkey won’t work");
      await page.press("See What Works");
      await page.press("Done");
      await page.press("Try Another Passkey");
      expect(page.screen).toMatchObject({ title: "Name your backup key", called: { usual: "FileKey Backup 2" } }); // there's one with the first name
      await page.press("Create Backup Key");
      expect(page.screen.title).toBe("Your passkey wasn’t saved");
      await page.press("Try Again");
      expect(page.screen.title).toBe("Name your backup key");
      const old = open({ known: true, canPrf: async () => false });
      await setUp(old);
      expect(old.screen.title).toBe("This browser can’t do it yet");
      expect(old.asked).toEqual([]);
    });

    test("if there's no recovery file in the end, the same backup key is tried once more", async () => {
      let fails = true;
      const page = open({ known: true, makeRecoveryFile: (...these) => (fails ? Promise.reject(new Error("it doesn't hold the right code")) : makeRecoveryFile(...these)) });
      page.passkeys.push(mine, spare, spare);
      page.creations.push(spare);
      await setUp(page);
      await page.press("Create Backup Key");
      expect(page.screen).toMatchObject({ title: "Try your backup key again?", buttons: [{ label: "Try Again" }] });
      fails = false;
      await page.press("Try Again");
      expect(page.screen.title).toBe("Save your recovery file");
      expect(page.asked).toEqual(["use", "create", "use the new one", "use the new one"]);
    });

    test("the passkey's keys don't wait for more than five minutes, unless the browser's window is open", async () => {
      for (const then of ["nothing", "Create Backup Key", "Save Anyway"]) {
        const page = open({ known: true });
        page.passkeys.push(mine);
        page.creations.push(refusal("InvalidStateError"));
        await setUp(page);
        if (then === "Save Anyway") await page.press("Create Backup Key");
        const asked = [...page.asked];
        page.wait(6);
        if (then === "nothing") page.flow.tick();
        else await page.press(then);
        expect(page.at).toBe("backup");
        expect(page.held).toEqual([]);
        expect(page.asked).toEqual(asked);
      }
      let create = () => {};
      const page = open({
        known: true,
        createPasskey: () => new Promise((yes) => (create = () => yes({ id: spare.id, descriptor: { type: "public-key", id: new ArrayBuffer(16) } }))),
      });
      page.passkeys.push(mine, spare);
      await setUp(page);
      page.flow.type("Drawer"); // while they type, somebody is there
      await page.press("Create Backup Key");
      page.wait(10); // they had to look for the security key
      page.flow.tick();
      create();
      await page.settle();
      expect(page.screen.title).toBe("Save your recovery file");
    });

    test("a page that's left, or put to sleep, has none, and goes back to where it began", async () => {
      for (const what of ["leave", "forget"] as const) for (const where of ["name", "create", "use"]) {
        const page = open({ known: true });
        page.passkeys.push(mine);
        await setUp(page);
        if (where === "use") page.creations.push(spare);
        if (where !== "name") await page.press("Create Backup Key");
        expect(page.held).toHaveLength(1);
        page.flow[what]();
        expect(page.held).toEqual([]);
        page.flow.tick();
        await page.settle();
        expect(page.at).toBe("backup");
        expect(page.o.notes.backups()).toEqual(where === "use" ? [spare.id] : []);
      }
    });

    test("one that comes into being too late is still known as a backup key", async () => {
      let create = () => {};
      const page = open({
        known: true,
        createPasskey: () => new Promise((yes) => (create = () => yes({ id: spare.id, descriptor: { type: "public-key", id: new ArrayBuffer(16) } }))),
      });
      page.passkeys.push(mine, spare);
      await setUp(page);
      await page.press("Create Backup Key");
      page.flow.forget();
      create();
      await page.settle();
      expect(page.at).toBe("backup");
      await page.press("Set Up");
      expect(page.screen.title).toBe("That’s a different passkey");
    });

    test("its name is its own: it isn't suggested for another passkey, and backup keys are counted on their own", async () => {
      const page = open();
      page.passkeys.push(mine, mine);
      await setUp(page);
      page.flow.type("Drawer");
      await page.press("Cancel");
      await page.press("Set Up");
      expect(page.screen.called?.name).toBe("Drawer");
      await page.press("Cancel");
      await page.press("Cancel");
      const other = open();
      await other.drop(...loose(file("a.txt")));
      await other.press("Create New Passkey");
      other.flow.type("Work");
      other.passkeys.push(mine);
      await setUp(other);
      expect(other.screen.called?.name).toBe("FileKey Backup");
      other.flow.type("Drawer");
      await other.press("Cancel");
      await other.press("Cancel");
      expect(other.screen).toMatchObject({ title: "Name your passkey", called: { name: "FileKey 2" } });
      const again = await withFile();
      await again.press("Save");
      again.passkeys.push(mine);
      await setUp(again);
      expect(again.screen.called?.usual).toBe("FileKey Backup 2");
    });
  });

  describe("has a recovery file that", () => {
    test("comes first: nothing takes its place before it's saved, or they say so", async () => {
      const page = await withFile();
      expect([page.flow.free, page.flow.unsaved, page.flow.idle]).toEqual([false, true, false]);
      const { step } = page.flow;
      await page.drop(...loose(file("a.txt")));
      for (const what of MENU) await menu(page, what);
      expect(page.flow.step).toBe(step);
      await page.press("Done");
      expect(page.screen).toMatchObject({ title: "Leave without saving it?", x: "Cancel" });
      await page.press("Cancel");
      expect(page.screen.title).toBe("Save your recovery file");
      await page.press("Done");
      await page.press("Save");
      expect(page.out).toBe(true);
      expect([page.flow.free, page.flow.unsaved, page.flow.idle]).toEqual([true, false, true]);
      await page.press("Done");
      expect(page.at).toBe("start");
      const left = await withFile();
      await left.press("Done");
      await left.press("Leave");
      expect(left.at).toBe("start");
      expect(left.flow.unsaved).toBe(false);
    });

    test("leaves the files as they are, saved or not, and what's asked for them", async () => {
      for (const way of ["Save", "Leave"]) {
        const page = open({ known: true });
        page.passkeys.push(mine, mine, spare);
        page.creations.push(spare);
        await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
        const { screen } = page;
        await setUp(page);
        await page.press("Create Backup Key");
        await page.press("Done");
        await page.press(way);
        if (way === "Save") await page.press("Done");
        expect(page.screen).toEqual(screen);
        expect(page.flow.unsaved).toBe(true);
        expect(await saveAll(page)).toEqual([...(way === "Save" ? [RECOVERY_FILE] : []), "a.txt", "b.txt"]);
        expect(page.asked).toEqual(["use", "use", "create", "use the new one"]);
      }
    });

    test("can be shared, and if that doesn't work, it can be saved", async () => {
      let how: "sent" | "failed" = "failed";
      const page = await withFile({ canSend: () => true, sendFile: async () => how });
      await page.press("Share");
      expect(page.screen).toMatchObject({ title: "Save your recovery file", text: ["Sharing didn’t work.", "You can save it instead."], buttons: [{ label: "Save" }] });
      await page.press("Done");
      await page.press("Cancel");
      await page.press("Save");
      how = "sent";
      const other = await withFile({ canSend: () => true, sendFile: async () => how });
      await other.press("Share");
      expect(other.out).toBe(true);
    });

    test("stays when it couldn't be written in the place that was chosen", async () => {
      let emptied = true;
      const page = await withFile({ saveFile: async () => ({ how: "cancelled", emptied }) });
      await page.press("Save");
      expect(page.screen.title).toBe("Save your recovery file");
      expect(page.flow.unsaved).toBe(true);
      emptied = false;
    });
  });

  describe("gets them back in", () => {
    test("from beginning to end: with the files, one touch, and nothing but the files comes out", async () => {
      const made = await withFile();
      await made.press("Save");
      const saved = new File([made.saved[0]!.blob], RECOVERY_FILE);
      const [a, b] = [await locked("a.txt", mine), await locked("b.txt", mine)];
      for (const these of [[saved, a, b], [a, saved, b], [a, b, saved]]) {
        const page = open();
        await menu(page, "bring");
        expect(page.screen).toMatchObject({ title: "Decrypt with your backup key", waits: true, buttons: [{ label: "Choose Files" }], x: "Cancel" });
        void page.flow.add(Promise.resolve(loose(...these)));
        await page.settle();
        expect(page.screen).toMatchObject({ title: "Decrypt with your backup key", name: { name: "a.txt.filekey" }, part: "1 of 2" });
        await page.press("Cancel");
        page.passkeys.push(spare);
        await page.drop(...loose(...these));
        expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, part: "1 of 2" });
        expect(await saveAll(page)).toEqual(["a.txt", "b.txt"]);
        expect(page.asked).toEqual(["use", "closed", "use"]);
        expect(new TextDecoder().decode(await page.saved[1]!.blob.arrayBuffer())).toBe("b.txt");
        expect(page.held).toEqual([]);
      }
    });

    test("also without coming through the menu, and when the recovery file is dropped after the files", async () => {
      const page = open({ known: true });
      page.passkeys.push(spare, spare);
      await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
      expect(page.screen).toMatchObject({ title: "It didn’t open", text: ["It was encrypted with a different passkey, or it’s damaged."] });
      await page.drop(...loose(await recoveryFile("FileKey recovery code (2).txt.filekey")));
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, part: "1 of 2" });
      expect(await saveAll(page)).toEqual(["a.txt", "b.txt"]);
      expect(page.asked).toHaveLength(2);
      // The same from the menu, for one that they didn't have the passkey for.
      const other = open({ known: true });
      other.passkeys.push(refusal(), spare);
      await other.drop(...loose(await locked("a.txt", mine)));
      expect(other.screen.title).toBe("Try your passkey again?");
      await menu(other, "bring");
      await other.drop(...loose(await recoveryFile("Emergency.filekey")));
      expect(other.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" } });
    });

    test("the recovery file alone comes first, and then the files, without another touch", async () => {
      for (const name of [RECOVERY_FILE, "Emergency.filekey"]) {
        const page = open();
        page.passkeys.push(spare);
        await page.drop(...loose(await recoveryFile(name)));
        expect(page.screen).toMatchObject({ title: "Your backup key works", waits: true, buttons: [{ label: "Show Recovery Code" }, { label: "Choose Files" }], x: "Cancel" });
        expect(page.flow.unsaved).toBe(false);
        await page.press("Show Recovery Code");
        expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
        await page.press("Done");
        expect(page.screen.title).toBe("Your backup key works");
        await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
        expect(await saveAll(page)).toEqual(["a.txt", "b.txt"]);
        expect(page.asked).toEqual(["use"]);
        expect(page.held).toEqual([]);
        // What comes later is a job of its own, as always.
        await page.drop(...loose(await locked("c.txt", mine)));
        expect(page.screen.title).toBe("Decrypt with your passkey");
      }
    });

    test("the recovery file may come along once more with the files, and it's still nothing but the files that come out", async () => {
      for (const name of [RECOVERY_FILE, "Emergency.filekey"]) for (const late of [false, true]) {
        const page = open(), saved = await recoveryFile(name);
        const again = () => new File([saved], name, { lastModified: saved.lastModified }); // each time, the browser makes a new object for it
        page.passkeys.push(spare, spare);
        await page.drop(...loose(again()));
        if (late) page.wait(6); // the backup key is asked for again then
        await page.drop(...loose(again(), await locked("a.txt", mine), await locked("b.txt", mine)));
        expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, part: "1 of 2" });
        expect(await saveAll(page)).toEqual(["a.txt", "b.txt"]);
        expect(page.asked).toEqual(late ? ["use", "use"] : ["use"]);
        expect(page.held).toEqual([]);
      }
    });

    test("another recovery file is another job: it asks for the backup key that opens it", async () => {
      const page = open();
      page.passkeys.push(spare, another);
      await page.drop(...loose(await recoveryFile()));
      const theirs = new File([await makeRecoveryFile(spare, another)], "FileKey recovery code (2).txt.filekey");
      await page.drop(...loose(theirs));
      expect(page.screen.title).toBe("Your backup key works");
      expect(page.asked).toEqual(["use", "use"]);
      await page.press("Show Recovery Code");
      expect(page.flow.step).toMatchObject({ at: "code", code: "the code of another" }); // and not mine any more
    });

    test("the code in it doesn't stay for long either, or with a page that was left, and the passkey isn't asked for", async () => {
      for (const what of ["wait", "leave"] as const) {
        const page = open();
        page.passkeys.push(spare, spare);
        await page.drop(...loose(await recoveryFile()));
        await page.press("Show Recovery Code");
        expect(page.at).toBe("code");
        if (what === "wait") page.wait(15);
        else page.flow.leave();
        page.flow.tick();
        expect(page.screen.title).toBe("Decrypt with your backup key");
        expect(page.held).toEqual([]);
        await page.drop(...loose(await locked("a.txt", mine)));
        expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, part: undefined });
        expect(page.asked).toEqual(["use", "use"]);
      }
    });

    test("after five minutes, or once the page was left, it's asked for again, and the recovery file isn't", async () => {
      for (const what of ["wait", "leave", "forget"] as const) for (const over of [false, true]) {
        const page = open();
        page.passkeys.push(spare, spare);
        await page.drop(...loose(await recoveryFile()));
        if (over) await menu(page, "backup");
        if (what === "wait") page.wait(6);
        else page.flow[what]();
        page.flow.tick();
        expect(page.held).toEqual([]);
        if (over) await page.press("Cancel");
        expect(page.screen.title).toBe("Decrypt with your backup key");
        await page.drop(...loose(await locked("a.txt", mine)));
        expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, part: undefined });
        expect(page.asked).toEqual(["use", "use"]);
      }
    });

    test("Cancel leaves it, and the keys go", async () => {
      const page = open();
      page.passkeys.push(spare);
      await page.drop(...loose(await recoveryFile()));
      expect(page.held).toHaveLength(1);
      await page.press("Cancel");
      expect(page.at).toBe("start");
      expect(page.held).toEqual([]);
      await menu(page, "bring");
      await page.press("Cancel");
      expect(page.at).toBe("start");
    });

    test("without the recovery file, it says that this is what's missing", async () => {
      const page = open();
      page.passkeys.push(spare, spare);
      await menu(page, "bring");
      await page.drop(...loose(await locked("a.txt", mine)));
      expect(page.screen).toMatchObject({ title: "It didn’t open", name: { name: "a.txt.filekey" }, text: ["Your backup key needs its recovery file, too."], buttons: [{ label: "Choose Files" }] });
      await page.drop(...loose(await recoveryFile()));
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" } });
    });

    test("if they have the passkey after all, that opens the files as always, and they come first", async () => {
      const page = open();
      page.passkeys.push(mine);
      await page.drop(...loose(await recoveryFile(), await locked("a.txt", mine)));
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, part: "1 of 2" });
      await page.press("Save");
      expect(page.screen).toMatchObject({ title: "It didn’t open", name: { name: RECOVERY_FILE }, part: "2 of 2" });
      expect(page.asked).toEqual(["use"]);
    });

    test("whoever shuts the browser's window is asked again for the backup key", async () => {
      const page = open();
      page.passkeys.push(refusal(), spare);
      await page.drop(...loose(await recoveryFile(), await locked("a.txt", mine)));
      // The recovery file isn't one to skip to, and doesn't count.
      expect(page.screen).toMatchObject({ title: "Try your backup key again?", name: { name: "a.txt.filekey" }, low: [] });
      expect(page.flow.step).toMatchObject({ at: "shutout", place: { n: 1, of: 1 } });
      await page.press("Try Again");
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, low: [] });
    });

    test("a file that the backup key itself has encrypted opens with it, too", async () => {
      const page = open();
      page.passkeys.push(spare, spare, spare);
      await page.drop(...loose(await locked("b.txt", spare), await recoveryFile(), await locked("a.txt", mine)));
      expect(page.screen).toMatchObject({ title: "It didn’t open", name: { name: "b.txt.filekey" }, part: "1 of 2" });
      await page.press("Try Another Passkey");
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" } });
      await page.press("Save");
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" } });
      expect(page.asked).toHaveLength(3);
    });

    test("nothing is encrypted with what came out of it: that asks for a passkey", async () => {
      const page = open({ known: true });
      page.passkeys.push(spare);
      await page.drop(...loose(await locked("a.txt", mine), file("c.txt"), await recoveryFile()));
      expect(page.screen).toMatchObject({ name: { name: "a.txt" }, part: "1 of 2" });
      await page.press("Save");
      expect(page.screen).toMatchObject({ title: "Encrypt with your passkey", name: { name: "c.txt" }, part: "2 of 2" });
      expect(page.held).toEqual([]);
      // The same if it took another try to open the recovery file.
      const again = open({ known: true });
      again.passkeys.push(another, spare, mine);
      await again.drop(...loose(await recoveryFile(), file("c.txt")));
      expect(again.screen).toMatchObject({ title: "It didn’t open", name: { name: RECOVERY_FILE } });
      await again.press("Try Another Passkey");
      expect(again.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "c.txt.filekey" } });
      expect(again.asked).toHaveLength(3);
      // And if the recovery file was there before.
      const other = open({ known: true });
      other.passkeys.push(spare);
      await other.drop(...loose(await recoveryFile()));
      await other.drop(...loose(file("c.txt")));
      expect(other.screen).toMatchObject({ title: "Encrypt with your passkey", name: { name: "c.txt" } });
      expect(other.held).toEqual([]);
    });

    test("other files that came with it say what's wrong with them, and the rest goes on", async () => {
      const page = open({ known: true });
      page.passkeys.push(spare, spare);
      await page.drop(...loose(await locked("a.txt", mine), file("old.shared_filekey"), await recoveryFile(), await locked("b.txt", mine)));
      await page.press("Save");
      expect(page.at).toBe("trouble");
      await page.press(page.screen.buttons.some((b) => b.label === "Next File") ? "Next File" : "Skip This File");
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" } });
      expect(page.asked).toHaveLength(2);
    });

    const marked = async (text: string, by: { self: Keys } | { from: Keys }) => {
      const metadata = { filename: "FileKey recovery code.txt", mimeType: "text/plain", createdAtUnixMs: 0, extras: new Map([["filekey.recovery-code", te.encode(encodeRecoveryBech32m(another.masterPrk!, NS))]]) };
      const plaintext = te.encode(text);
      return new File([("self" in by
        ? await encryptToSelf({ identity: by.self, plaintext, metadata })
        : await encryptToShareKey({ senderIdentity: by.from, recipientShareKey: encodeShareKey(spare.staticPkRaw, NS), namespaces: SET, plaintext, metadata })) as BlobPart], RECOVERY_FILE);
    };

    test("a damaged recovery file doesn't open, and its words never come out as a file", async () => {
      const page = open();
      page.passkeys.push(spare);
      await page.drop(...loose(await marked("something else", { self: spare })));
      expect(page.screen).toMatchObject({ title: "It didn’t open", name: { name: RECOVERY_FILE } });
      expect(page.saved).toEqual([]);
    });

    test("next to a file that's broken, it's the next one", async () => {
      const page = open();
      page.passkeys.push(spare);
      const broken = new File([(await locked("a.txt", mine)).slice(0, 5)], "a.txt.filekey");
      await page.drop(...loose(await recoveryFile(), broken));
      expect(page.screen).toMatchObject({ title: "This file can’t be opened", part: "1 of 2", buttons: [{ label: "Next File" }] });
      await page.press("Next File");
      expect(page.screen.title).toBe("Your backup key works");
    });

    test("one that somebody else has sent is a file like any other", async () => {
      const page = open();
      page.passkeys.push(spare, spare);
      const theirs = await marked("hello", { from: another });
      await page.drop(...loose(theirs, await locked("a.txt", another)));
      expect(page.screen).toMatchObject({ title: "It didn’t open", name: { name: "a.txt.filekey" } }); // their keys aren't used for anything
      await page.press("Skip This File");
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "FileKey recovery code.txt" }, part: "2 of 2" });
    });

    test("its own recovery code isn't shown, since that opens none of their files", async () => {
      const page = open({ known: true });
      page.o.notes.addBackup(spare.id);
      page.passkeys.push(spare, mine);
      await menu(page, "showCode");
      expect(page.screen.title).toBe("That’s a different passkey");
      await page.press("Try Again");
      expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
    });
  });
});
