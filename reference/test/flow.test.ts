import { afterAll, beforeAll, describe, expect, spyOn, test } from "bun:test";
import { deriveIdentityFromPrf, decodeShareKey, encodeShareKey, FileKeyError, Namespace, NamespaceSet, type Identity } from "../src/index.js";
import type { BundleItem } from "../web/bundle.js";
import { BIG, decrypt, encrypt, kindOf } from "../web/crypt.js";
import { Flow, type Action, type Keys, type Outside, type Step } from "../web/flow.js";
import type { Saved } from "../web/save.js";
import { PasskeyWithoutPrf } from "../web/webauthn.js";
import { screenOf } from "../web/words.js";

// One box from start to finish, with real encryption. Only the browser is played: its passkey window, saving and sharing.

const NS = new Namespace("filekey.app");
const SET = new NamespaceSet(["filekey.app"]);
const passkey = async (n: number): Promise<Keys> => ({ ...(await deriveIdentityFromPrf(new Uint8Array(32).fill(n), NS)), id: `passkey ${n}` });
let mine: Keys, another: Keys;
const quiet = spyOn(console, "error").mockImplementation(() => {}); // what goes wrong here is meant to
beforeAll(async () => {
  [mine, another] = [await passkey(1), await passkey(2)];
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
function open(settings: { known?: boolean; created?: number[]; owed?: string[]; link?: Identity; home?: Step; always?: Keys } & Partial<Outside> = {}) {
  let { owed = [] } = settings;
  const { known, created = [], link, home, always, ...more } = settings;
  const notes = new Set<string>(known ? ["used"] : []), given: string[] = [];
  const saved: { name: string; blob: Blob }[] = [];
  const passkeys: Answer[] = [], creations: Answer[] = [];
  const asked: string[] = [], names: string[] = [], seen: string[] = [];
  const handedOut: Keys[] = [];
  let clock = 0;
  let going = 0;
  /** Real reading and encrypting takes as long as it takes, so settle() waits for it. */
  const counted = <T>(work: Promise<T>): Promise<T> => {
    going++;
    return work.finally(() => going--);
  };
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
    createPasskey: async (name, signal) => {
      asked.push("create");
      names.push(name);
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
    recoveryCode: async (signal, own) => {
      asked.push("use for the code");
      const { staticPkRaw, namespace, id } = await next(passkeys, signal, always);
      if (own && own.staticPkRaw !== staticPkRaw) return null;
      return { code: `the code of ${id === mine.id ? "mine" : "another"}`, of: { staticPkRaw, namespace, id } };
    },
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
      created: () => created,
      addCreated: (at) => void created.push(at),
      names: () => given,
      addName: (name) => void given.push(name),
      owed: () => owed,
      setOwed: (ids) => void (owed = ids),
      has: (note) => notes.has(note),
      set: (note, to) => void (to ? notes.add(note) : notes.delete(note)),
    },
    now: () => clock,
    ...more,
  };
  const flow = new Flow(o, link ? decodeShareKey(encodeShareKey(link.staticPkRaw, NS), SET) : null, () => {
    const { at } = flow.step;
    if (seen.at(-1) !== at) seen.push(at);
  }, home);
  const page = {
    flow, o, saved, passkeys, creations, asked, names, notes, seen, handedOut,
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
      // Whatever a test is about: there are only keys while a file is being worked on, or while more files are in line.
      const inUse = flow.step.at === "work" || flow["n"] + 1 < flow["jobs"].length;
      expect(page.held.length).toBeLessThanOrEqual(inUse ? 1 : 0);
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
    /** Starts over, although what's ready hasn't been saved. */
    async giveUp() {
      await page.press("Start Over");
      expect(page.at).toBe("sure");
      await page.press("Start Over");
    },
  };
  return page;
}
const menu = async (page: ReturnType<typeof open>, what: "code" | "link") => {
  page.flow.act(what);
  await page.settle();
};
const textOf = async (saved: { blob: Blob }, by: Identity) => new TextDecoder().decode(await (await decrypt(saved.blob, by, () => {}).result).blob.arrayBuffer());

describe("encrypting for the first time", () => {
  test("create a passkey, use it, save, and get the recovery code", async () => {
    const page = open();
    page.creations.push(mine);
    page.passkeys.push(mine, mine);
    await page.drop(...loose(file("tax.pdf", "numbers")));
    expect(page.screen.title).toBe("Encrypt with a passkey");
    await page.press("Create New Passkey");
    expect(page.asked).toEqual(["create", "use the new one"]);
    expect(page.names).toEqual(["FileKey"]);
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "tax.pdf.filekey" }, icon: "locked" });
    await page.press("Save");
    expect(page.saved.map((s) => s.name)).toEqual(["tax.pdf.filekey"]);
    expect(await textOf(page.saved[0]!, mine)).toBe("numbers");
    expect(page.screen.title).toBe("Saved. One last thing");
    await page.press("Get My Recovery Code");
    expect(page.flow.step).toEqual({ at: "code", code: "the code of mine", several: false });
    // Then what was encrypted is back, and can be saved once more.
    await page.press("Done");
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "tax.pdf.filekey" }, text: [] });
    await page.press("Save");
    expect(page.saved).toHaveLength(2);
    expect(page.seen).toEqual(["work", "which", "ask", "work", "ready", "offer", "ask", "code", "ready"]);
  });

  test("the code is only offered once, and not at all where no passkey was created", async () => {
    const page = open({ created: [1] });
    page.passkeys.push(mine, mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Save");
    expect(page.at).toBe("offer");
    await page.press("Not Now");
    expect(page.out).toBe(true);
    await page.drop(...loose(file("b.txt")));
    await page.press("Save");
    expect(page.out).toBe(true);

    const elsewhere = open({ known: true });
    elsewhere.passkeys.push(mine);
    await elsewhere.drop(...loose(file("a.txt")));
    await elsewhere.press("Save");
    expect(elsewhere.out).toBe(true);
  });

  test("after a download, the offer doesn't say that it's saved", async () => {
    const page = open({ created: [1], saveFile: async () => ({ how: "handed" }) });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Save");
    expect(page.screen.title).toBe("One last thing");
    await page.press("Not Now");
    expect(page.out).toBe(true);
  });

  test("not wanting the code just now goes back to what it's for", async () => {
    const page = open({ created: [1] });
    page.passkeys.push(mine, refusal());
    await page.drop(...loose(file("a.txt")));
    await page.press("Save");
    await page.press("Get My Recovery Code");
    expect(page.screen.title).toBe("Your recovery code");
    await page.press("Done");
    expect(page.out).toBe(true);
  });

  test("it's the code of the passkey that has just been used, however late it's asked for", async () => {
    const page = open({ created: [1, 2] });
    page.passkeys.push(mine, another, mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Save");
    page.wait(16);
    await page.press("Get My Recovery Code");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
    // The logo forgets that too: now it may be anybody's.
    page.passkeys.push(another);
    page.flow.reset();
    page.flow.act("code");
    await page.press("Show My Code");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of another" });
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
    await menu(page, "code");
    await page.press("Show My Code");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of another" });
  });

  test("also when another passkey has made the link in between", async () => {
    const page = open({ created: [1] });
    page.passkeys.push(mine, another, another, mine);
    await page.drop(...loose(file("a.txt")));
    page.wait(16);
    await menu(page, "link");
    await page.press("Done");
    await page.press("Save");
    await page.press("Get My Recovery Code");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
  });

  test("as long as the file isn't saved, there's no offer", async () => {
    const answers: Saved[] = [{ how: "failed" }, { how: "cancelled", emptied: true }, { how: "cancelled" }];
    const page = open({ created: [1], always: mine, saveFile: async () => answers.shift() ?? { how: "saved" } });
    await page.drop(...loose(file("a.txt")));
    while (answers.length) {
      await page.press("Save");
      expect([page.at, page.out]).toEqual(["ready", false]);
    }
    await page.press("Save");
    expect(page.screen.title).toBe("Saved. One last thing");
    await page.press("Not Now");
    await page.press("Save");
    expect(page.out).toBe(true); // it's only offered once
  });

  test("a second passkey has a code of its own, which is offered too", async () => {
    const page = open({ created: [1] });
    page.notes.add("recovery_acked");
    page.passkeys.push(refusal(), another, another);
    page.creations.push(another);
    await page.drop(...loose(file("a.txt")));
    await page.press("Create New Passkey");
    await page.press("Save");
    expect(page.at).toBe("offer");
    await page.press("Get My Recovery Code");
    expect(page.flow.step).toEqual({ at: "code", code: "the code of another", several: true });
    expect(page.screen.text).toContain("Each of your passkeys has its own.");
  });

  test("a code that was shown before that counts if it's from the same one, and says that each has its own", async () => {
    for (const shown of ["another", "mine"]) {
      const page = open({ touch: true });
      page.creations.push(mine);
      page.passkeys.push(refusal(), shown === "mine" ? mine : another, mine, mine);
      await page.drop(...loose(file("a.txt")));
      await page.press("Create New Passkey"); // and closes the window that uses it
      await menu(page, "code");
      await page.press("Show My Code");
      expect(page.flow.step).toEqual({ at: "code", code: `the code of ${shown}`, several: shown === "another" });
      await page.press("Done");
      await page.press("Use Existing Passkey");
      await page.press("Save");
      expect(page.at).toBe(shown === "mine" ? "ready" : "offer");
      if (shown === "mine") continue;
      await page.press("Get My Recovery Code");
      expect(page.flow.step).toEqual({ at: "code", code: "the code of mine", several: false });
    }
  });

  test("a new passkey's code is offered right after its first file, before the next one in line", async () => {
    for (const closed of [false, true]) for (const then of ["Get My Recovery Code", "Not Now"]) {
      const page = open({ known: true });
      page.creations.push(mine);
      page.passkeys.push(refusal(), ...(closed ? [refusal()] : []), mine);
      await page.drop(...loose(file("a.txt")));
      await page.press("Create New Passkey");
      if (closed) await page.press("Use Existing Passkey"); // which is the new one all the same
      await page.drop(...loose(await locked("b.txt", another)));
      await page.press("Save");
      expect(page.screen.title).toBe("Saved. One more thing");
      page.passkeys.push(...(then === "Not Now" ? [] : [another, mine]), another);
      await page.press(then);
      if (then !== "Not Now") {
        expect(page.screen.title).toBe("That’s a different passkey");
        await page.press("Try Again");
        expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
        await page.press("Done");
      }
      // Then it goes on, and nothing that's saved already comes back.
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" }, part: "2 of 2" });
      await page.press("Save");
      expect(page.screen.name).toEqual({ name: "b.txt" });
      expect(page.out).toBe(true);
      // From the menu, it's the code of the one that was used last.
      page.passkeys.push(mine, another);
      await menu(page, "code");
      await page.press("Show My Code");
      expect(page.screen.title).toBe("That’s a different passkey");
      await page.press("Try Again");
      expect(page.flow.step).toMatchObject({ at: "code", code: "the code of another" });
    }
  });

  test("two new ones in one line each have their own offered", async () => {
    const page = open({ touch: true, canSend: () => true });
    page.creations.push(mine, another);
    page.passkeys.push(mine, mine, another, another);
    for (const name of ["a.txt", "b.txt"]) await page.drop(...loose(file(name)));
    for (const [whose, way, title] of [["mine", "Save", "Saved. One more thing"], ["another", "Share", "One last thing"]] as const) {
      await page.press("Create New Passkey");
      await page.press(way);
      expect(page.screen.title).toBe(title);
      await page.press("Get My Recovery Code");
      expect(page.flow.step).toMatchObject({ at: "code", code: `the code of ${whose}` });
      await page.press("Done");
    }
    expect(page.out).toBe(true);
  });

  test("not as long as its keys are still needed, though", async () => {
    const page = open({ created: [1], always: mine });
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine), file("c.txt")));
    await page.drop(...loose(file("later.txt")));
    for (const name of ["b.txt", "c.txt.filekey"]) {
      await page.press("Save");
      expect(page.screen.name).toEqual({ name });
    }
    await page.press("Save");
    expect(page.at).toBe("offer");
    expect(page.asked).toHaveLength(1);
    await page.press("Not Now");
    expect(page.screen).toMatchObject({ name: { name: "later.txt.filekey" }, part: "4 of 4" });
    await page.press("Save");
    expect(page.out).toBe(true);
  });

  test("files that are dropped on the offer go on with the line", async () => {
    const page = open({ created: [1], always: mine });
    for (const name of ["a.txt", "b.txt"]) await page.drop(...loose(file(name)));
    await page.press("Save");
    expect(page.at).toBe("offer");
    await page.drop(...loose(file("c.txt")));
    expect(page.screen).toMatchObject({ name: { name: "b.txt.filekey" }, part: "2 of 3" });
  });

  test("the browser remembers which one is new, also when the page was closed before its first file was saved", async () => {
    const page = open({ created: [1, 2], owed: [mine.id, "one that was never used"] });
    for (const [by, then] of [[another, "ready"], [mine, "offer"], [mine, "ready"]] as const) {
      page.passkeys.push(by);
      await page.drop(...loose(await locked("a.txt", by)));
      await page.press("Save");
      expect(page.at).toBe(then);
      if (then === "offer") await page.press("Not Now");
    }
    expect(page.o.notes.owed()).toEqual(["one that was never used"]);
  });

  test("as long as none of its files is out of the page, it isn't offered, and another one's isn't either", async () => {
    const page = open({ known: true });
    page.creations.push(mine);
    page.passkeys.push(refusal(), mine, another, mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Create New Passkey");
    await page.giveUp();
    await page.drop(...loose(await locked("b.txt", another)));
    await page.press("Save");
    expect(page.out).toBe(true);
    await page.drop(...loose(await locked("c.txt", mine)));
    await page.press("Save");
    expect(page.at).toBe("offer");
  });

  test("a new one whose own window was closed counts by its first file, also after another new one", async () => {
    const page = open({ touch: true });
    page.creations.push(mine, another);
    page.passkeys.push(mine, refusal(), another, another);
    await page.drop(...loose(file("a.txt")));
    await page.press("Create New Passkey");
    await page.press("Save");
    await page.press("Not Now");
    await page.drop(...loose(file("b.txt")));
    await page.press("Create New Passkey");
    await page.press("Use Existing Passkey"); // which is the second one
    await page.press("Save");
    expect(page.at).toBe("offer");
    await page.press("Get My Recovery Code");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of another" });
  });

  test("somebody who has a passkey uses it", async () => {
    const page = open();
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Use Existing Passkey");
    expect(page.asked).toEqual(["use"]);
    expect(page.at).toBe("ready");
    // And next time FileKey knows.
    expect(page.notes.has("used")).toBe(true);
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
      [{ how: "cancelled" }, 1], [{ how: "cancelled", emptied: true }, 0], [{ how: "failed" }, 0], [new Error("the disk is gone"), 0],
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
    await menu(page, "code");
    await page.press("Show My Code");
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
        recoveryCode: async (signal) => ({ code: "secret", of: await window(signal) }),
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

      await menu(page, "code");
      await page.press("Show My Code");
      await leave();
      expect(page.at).toBe("offer");
      await page.press("Done");

      await menu(page, "link");
      await leave();
      expect(page.screen.title).toBe("Your link needs a passkey");
      await page.press("Create New Passkey");
      await leave();
      expect(page.screen.title).toBe("Your link needs a passkey");
      expect(page.o.notes.owed()).toEqual(obeys ? [] : [mine.id]); // it's there all the same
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
    await page.press("Create New Passkey");
    expect(page.screen).toMatchObject({ title: "Save your new passkey", name: { name: "a.txt" }, buttons: [], x: "Cancel" }); // under the browser's window
    await page.press("Cancel");
    await page.drop(...loose(file("a.txt")));
    page.creations.push(refusal());
    page.passkeys.push(refusal());
    await page.press("Create New Passkey");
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
    await page.press("Create New Passkey");
    expect(page.flow.step).toMatchObject({ at: "which", known: true });
    await page.press("Use Existing Passkey");
    expect(page.at).toBe("ready");
    expect(page.asked).toEqual(["create", "use the new one", "use"]); // now it can be any of them
  });

  test("later passkeys have a date in their name, and whatever else it takes to tell them apart", async () => {
    const page = open({ created: [1], touch: true, now: () => clock });
    let clock = 3 * 24 * 3600_000 + 5000;
    const name = async (after = 0) => {
      clock += after;
      page.creations.push(mine);
      page.passkeys.push(mine);
      await page.drop(...loose(file("a.txt")));
      await page.press("Create New Passkey");
      expect(page.at).toBe("ready");
      page.flow.reset();
      return /^FileKey · (.*1970)(.*)$/.exec(page.names.at(-1)!)!.slice(1);
    };
    const [day, none] = await name();
    expect(none).toBe("");
    const [sameDay, time] = await name(1000);
    expect([sameDay, time]).toEqual([day!, expect.stringMatching(/^\D+\d?\d:\d\d(\s?[AP]M)?$/)]);
    expect(await name(1000)).toEqual([day!, `${time} (2)`]);
    expect(await name(1000)).toEqual([day!, `${time} (3)`]);
    expect((await name(60_000))[1]).not.toStartWith(time!);
    expect((await name(24 * 3600_000))[1]).toBe("");
    expect(new Set(page.names).size).toBe(6);
    // One that an older version created today. It has only noted when that was.
    const today = open({ created: [3], known: true, touch: true });
    today.creations.push(mine);
    await today.drop(...loose(file("a.txt")));
    await today.press("Create New Passkey");
    expect(today.names[0]).toMatch(/^FileKey · .*1970\D+\d?\d:\d\d/);
  });

  test("after an error, trying again is still for the new one, and closing its window leads to the choice", async () => {
    const page = open({ known: true, touch: true });
    page.creations.push(mine);
    page.passkeys.push(new Error("the browser is confused"), refusal(), mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Create New Passkey");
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
      await page.press("Create New Passkey");
      // Its own window hasn't come yet, or they've closed it.
      const waits = { name: { name: "a.txt" }, buttons: closed ? [{ label: "Create New Passkey" }, { label: "Use Existing Passkey" }] : [{ label: "Use My Passkey" }] };
      expect(page.screen).toMatchObject(waits);
      await menu(page, meanwhile === "the code" ? "code" : "link");
      if (meanwhile === "the code") await page.press("Show My Code");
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
    await page.press("Create a New Passkey");
    expect(page.asked).toEqual(["use", "create"]);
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
    await page.press("Create New Passkey");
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
    await page.press("Create New Passkey");
    // It doesn't say that it can be deleted. Another device may have one that's called the same, and files would be lost with it.
    expect(page.screen).toMatchObject({ title: "This passkey won’t work", text: ["It can’t encrypt files.", "Try another one."] });
    expect(page.o.notes.created()).toEqual([]);
    await page.press("Try Another Passkey");
    expect(page.flow.step).toMatchObject({ at: "which", known: false, why: { name: "a.txt" } });
    await page.press("Create New Passkey");
    expect(page.at).toBe("ready");
    expect(page.names).toEqual(["FileKey", expect.stringMatching(/^FileKey · .*1970$/)]);
  });

  test("also when it was given up before it said so", async () => {
    let answer = () => {};
    const page = open({ createPasskey: (name) => new Promise((_, reject) => { page.names.push(name); answer = () => reject(new PasskeyWithoutPrf("no")); }) });
    for (let n = 0; n < 2; n++) {
      await page.drop(...loose(file("a.txt")));
      await page.press("Create New Passkey");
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
      await page.press("Create New Passkey");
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
    await menu(page, "code");
    await page.press("Show My Code");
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
    await page.press("Create New Passkey");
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
    await page.press("Create New Passkey");
    await page.press("Save");
    page.passkeys.push(mine);
    await page.press("Not Now");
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
    for (const [n, what] of (["link", "code"] as const).entries()) {
      page.flow.act(what);
      await page.settle();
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
    page.flow.act("code");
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
    const chosen = { how: "cancelled", emptied: true } as const;
    const answers: Saved[] = [{ how: "saved" }, { how: "cancelled" }, chosen, { how: "saved" }, { how: "failed" }];
    const page = await ready({ saveFile: async () => answers.shift()! });
    for (const out of [true, true, false, true, false]) { // the second time, they only close the browser's window
      await page.press("Save");
      expect([page.at, page.out]).toEqual(["ready", out]);
      expect(page.flow).toMatchObject({ unsaved: !out, idle: out });
    }
  });

  test("once there may be nothing where they wanted it, only a file that's known to be there will do", async () => {
    // The browser doesn't say how a download or somebody else's app went. So the page keeps the file, and says why.
    const gone = "If you were replacing a file, it’s already gone.";
    for (const [other, answer] of [["Save to Downloads", { how: "handed" }], ["Share", null], ["Save", { how: "saved" }]] as [string, Saved | null][]) {
      let broken = true;
      const page = open({
        known: true, always: mine, canSend: () => true, sendFile: async () => "sent",
        saveFile: async () => (broken ? { how: "failed", emptied: true } : answer!),
      });
      await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
      await page.press("Save");
      broken = false;
      await page.press(other);
      if (other === "Save") {
        expect(page.screen).toMatchObject({ name: { name: "b.txt" }, text: [] });
        continue;
      }
      expect(page.screen).toMatchObject({ name: { name: "a.txt" }, text: [gone], part: "1 of 2", low: [{ label: "Skip This File" }] });
      expect(page.flow).toMatchObject({ unsaved: true, idle: false });
      await page.press("Start Over");
      expect(page.screen).toMatchObject({ title: "Start over without saving?", text: [gone] });
      await page.press("Cancel");
      await page.press("Skip This File");
      expect(page.screen).toMatchObject({ name: { name: "b.txt" }, text: [] });
    }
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
    expect(page.screen).toMatchObject({ title: "Start over without saving?", text: ["If you were replacing a file, it’s already gone."] });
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

  test("if it can't be saved there, it stays on the page, and it only goes to the downloads if they say so", async () => {
    const places: string[] = [];
    let broken = true;
    const page = open({
      known: true, always: mine, canSend: () => true,
      saveFile: async (_blob, name, _onProgress, _signal, toDownloads) => {
        places.push(toDownloads ? "the downloads" : "where they said");
        return toDownloads ? { how: "handed" } : broken ? { how: "failed", emptied: true } : { how: "saved" };
      },
    });
    await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine), await locked("c.txt", mine)));
    await page.press("Save");
    const said = {
      title: "Decrypted", name: { name: "a.txt" }, text: ["It couldn’t be saved there.", "Try another place.", "If you were replacing a file, it’s already gone."],
      buttons: [{ label: "Share" }, { label: "Save", main: true }], low: [{ label: "Save to Downloads" }, { label: "Skip This File" }],
    };
    expect(page.screen).toMatchObject(said);
    expect(page.flow).toMatchObject({ unsaved: true, idle: false });
    await page.press("Save");
    expect(page.screen).toMatchObject(said);
    expect(places).toEqual(["where they said", "where they said"]);
    await page.press("Save to Downloads");
    expect(places.pop()).toBe("the downloads");
    // The next one is new to all of that.
    await page.press("Skip This File");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" }, text: [], low: [{ label: "Skip This File" }] });
    broken = false;
    await page.press("Save");
    await page.press("Save");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "c.txt" }, text: [], low: [] });
    expect(page.out).toBe(true);
    expect(places).toEqual(Array(4).fill("where they said"));
  });

  test("whoever chose a place and then gave up hears that what was there is gone, before the only copy goes too", async () => {
    const gone = "If you were replacing a file, it’s already gone.";
    const closed: Saved = { how: "cancelled" }, halfway: Saved = { how: "cancelled", emptied: true }, failed: Saved = { how: "failed" };
    for (const [answers, says] of [[[closed], false], [[failed], false], [[halfway], true], [[halfway, closed], true], [[halfway, failed], true]] as [Saved[], boolean][]) {
      const page = await ready({ canSend: () => true, sendFile: async () => "failed", saveFile: async () => answers.shift()! });
      while (answers.length) await page.press("Save");
      expect(page.screen.text!.includes(gone)).toBe(says);
      await page.press("Share");
      expect(page.screen.text!.includes(gone)).toBe(says);
      await page.press("Start Over");
      expect(page.screen).toMatchObject({ title: "Start over without saving?", text: says ? [gone] : [] });
    }
    // A disk that takes its time. Until it answers, nobody knows whether a place was chosen.
    for (const early of [true, false]) {
      let answer!: (saved: Saved) => void;
      const page = open({ known: true, always: mine, saveFile: () => new Promise((resolve) => (answer = resolve)) });
      await page.drop(...loose(await locked("a.txt", mine), await locked("b.txt", mine)));
      await page.press("Save");
      expect(page.screen.text).toEqual([]);
      expect(page.held).toHaveLength(1);
      await page.press("Start Over");
      expect(page.screen.text).toEqual([gone]);
      expect(page.held).toEqual([]); // it may take them a while to find another place
      if (early) answer(halfway);
      await page.settle();
      await page.press("Cancel");
      if (!early) answer(halfway);
      await page.settle();
      expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "a.txt" }, text: [gone] });
      await page.press("Start Over");
      expect(page.screen.text).toEqual([gone]);
    }
  });

  test("the page has to stay open for a big download, also when it isn't the last file", async () => {
    const big = { size: BIG } as Blob;
    const page = open({
      known: true, always: mine, saveFile: async () => ({ how: "handed" }),
      decrypt: (blob, by, onProgress) => {
        const { result, cancel } = decrypt(blob, by, onProgress);
        return { result: result.then((got) => (got.metadata.filename === "big" ? { ...got, blob: big } : got)), cancel };
      },
    });
    await page.drop(...loose(await locked("big", mine), await locked("small", mine)));
    await page.press("Save");
    await page.press("Save");
    const said = { name: { name: "small" }, text: ["Keep this page open until the download is done."] };
    expect(page.screen).toMatchObject(said);
    // It may still be going on when the next file is done. It doesn't take forever, though.
    for (const [minutes, done] of [[0.5, false], [2, true]] as const) {
      page.wait(minutes);
      await page.drop(...loose(await locked("small", mine)));
      await page.press("Save");
      expect(page.screen).toMatchObject(done ? { text: [] } : said);
      expect(page.flow.idle).toBe(done);
    }
    // Something that goes wrong meanwhile is no reason to close it.
    for (const minutes of [0, 2]) {
      await page.drop(...loose(await locked("big", mine)));
      await page.press("Save");
      page.wait(minutes);
      void page.flow.add(Promise.reject(refusal("NotFoundError")));
      await page.settle();
      expect(page.at).toBe("trouble");
      expect(page.screen.text!.includes(said.text[0]!)).toBe(!minutes);
      await page.press("Close");
      await page.drop(...loose(await locked("small", another)));
      expect(page.at).toBe("trouble");
      expect(page.screen.text!.includes(said.text[0]!)).toBe(!minutes);
      await page.press("Cancel");
      // Nor is giving up what came after it.
      const start = { title: "Encrypt files with Passkeys", facts: ["Free", "Offline", "Open Source"] };
      expect(page.screen).toMatchObject(minutes ? start : { title: start.title, text: said.text });
      expect(page.flow.idle).toBe(!!minutes);
      const { step } = page.flow;
      page.flow.close(); // Escape does nothing here
      expect(page.flow.step).toBe(step);
      page.flow.act("how");
      page.wait(2);
      await page.press("Got It");
      expect(page.screen).toMatchObject(start);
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

  test("the code and the link one after the other, and still back to the result", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, mine, mine);
    await page.drop(...loose(file("a.txt")));
    await menu(page, "code");
    await page.press("Show My Code");
    expect(page.at).toBe("code");
    await menu(page, "link");
    expect(page.at).toBe("link");
    await page.press("Done");
    expect(page.at).toBe("ready");
  });

  test("the code only comes from the passkey that the files are for", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, another, mine);
    await page.drop(...loose(file("a.txt")));
    await menu(page, "code");
    await page.press("Show My Code");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.at).toBe("code");
    expect(page.asked).toEqual(["use", "use for the code", "use for the code"]);
    await page.press("Done");
    expect(page.at).toBe("ready");
  });

  test("a file that doesn't open changes nothing about whose code it is", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, mine, another, mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Save");
    await page.drop(...loose(await locked("b.txt", another)));
    expect(page.at).toBe("trouble");
    await menu(page, "code");
    await page.press("Show My Code");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.flow.step).toMatchObject({ at: "code", code: "the code of mine" });
    // A passkey that nothing has come out right with yet isn't the one that it has to be.
    const nothingYet = open({ known: true });
    nothingYet.passkeys.push(mine, another);
    await nothingYet.drop(...loose(await locked("b.txt", another)));
    expect(nothingYet.at).toBe("trouble");
    await menu(nothingYet, "code");
    await nothingYet.press("Show My Code");
    expect(nothingYet.flow.step).toMatchObject({ at: "code", code: "the code of another" });
  });

  test("a code doesn't stay open for long, also when files are on top of it, and can be shown again", async () => {
    for (const covered of [false, true]) for (const [minutes, then] of [[14, "code"], [15, "offer"]] as const) {
      const page = open({ known: true });
      page.passkeys.push(mine, mine);
      await page.drop(...loose(file("a.txt")));
      await menu(page, "code");
      await page.press("Show My Code");
      page.wait(minutes);
      if (covered) void page.flow.add(new Promise(() => {})); // a folder that takes its time
      page.flow.tick();
      if (covered) await page.press("Cancel");
      expect(page.at).toBe(then);
      if (then === "offer") {
        page.passkeys.push(mine);
        await page.press("Show My Code");
        expect(page.at).toBe("code");
      }
      await page.press("Done");
      expect(page.at).toBe("ready"); // nothing that isn't saved went with it
    }
  });

  test("nor does it come back with a page that was left, also when files are on top of it", async () => {
    for (const reading of [false, true]) {
      const page = open({ known: true, always: mine });
      await menu(page, "code");
      await page.press("Show My Code");
      expect(page.at).toBe("code");
      if (reading) void page.flow.add(new Promise(() => {}));
      page.flow.leave();
      if (reading) await page.press("Cancel");
      expect(page.at).toBe("offer");
      await page.press("Show My Code");
      expect(page.at).toBe("code");
    }
  });

  test("whoever has only the code left hears where to use it, and isn't given a new passkey", async () => {
    const page = open();
    await menu(page, "code");
    expect(page.asked).toEqual([]);
    expect(page.screen.note).toMatchObject({ before: "Have one already? You use it in the ", link: "recovery tool" });
    for (const answer of [refusal(), new Error("the browser is confused")]) {
      page.passkeys.push(answer);
      if (page.at === "start") await menu(page, "code");
      await page.press("Show My Code");
      expect([...page.screen.buttons, ...page.screen.low!].map((b) => b.does)).not.toContain("create");
    }
    expect(page.screen.title).toBe("Try your passkey again?");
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
    await page.press("Create New Passkey");
    expect(page.at).toBe("link");
    await page.press("Done");
    expect(page.flow.step).toMatchObject({ at: "which", why: { name: "a.txt" }, known: true });
    await page.press("Use Existing Passkey");
    await page.press("Save");
    expect(await textOf(page.saved[0]!, another)).toBe("a.txt");
  });

  test("nor for one that's tried again, for the next one, or for the same one again", async () => {
    for (const then of ["Try Again", "Skip This File", "Cancel"]) for (const from of ["code", "link"] as const) {
      let fails = then === "Try Again";
      const failing = () => { fails = false; return { result: Promise.reject(new Error("the worker is gone")), cancel() {} }; };
      const page = open({ known: true, encrypt: (...job) => (fails ? failing() : encrypt(...job)) });
      page.passkeys.push(then === "Try Again" ? mine : refusal(), another, mine);
      await page.drop(...loose(file("a.txt")));
      if (then === "Skip This File") await page.drop(...loose(file("b.txt")));
      page.wait(16);
      await menu(page, from);
      if (from === "code") await page.press("Show My Code");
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
    await page.press("Create New Passkey");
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
    await menu(page, "code");
    await page.press("Show My Code");
    await page.press("See What Works");
    await page.press("Done");
    await page.press("Close");
    expect(page.at).toBe("ready");
  });

  test("it has to wait for what's under way", async () => {
    const page = open({ known: true });
    await page.drop(...loose(file("a.txt")));
    expect(page.flow.busy).toBe(true);
    await menu(page, "code");
    expect(page.at).toBe("ask");
  });
});

describe("how it works", () => {
  const read = () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    page.flow.act("how");
    expect(page.screen.title).toBe("How it works");
    return page;
  };

  test("leads back to the start", async () => {
    const page = read();
    await page.press("Got It");
    expect(page.at).toBe("start");
  });

  test("files can be dropped on it, and then it's done with", async () => {
    const page = read();
    await page.drop(...loose(file("a.txt")));
    expect(page.at).toBe("ready");
    await page.giveUp();
    expect(page.at).toBe("start");
  });

  test("so is it with something from the menu", async () => {
    const page = read();
    page.flow.act("link");
    await page.settle();
    expect(page.at).toBe("link");
    await page.press("Done");
    expect(page.at).toBe("start");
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

  test("the first one with a new passkey is followed by its recovery code, too, and that only once", async () => {
    for (const want of ["Get My Recovery Code", "Not Now"]) {
      const { page } = sharing({ created: [1], always: mine });
      await page.drop(...loose(file("a.txt")));
      await page.press("Share");
      expect(page.screen.title).toBe("One last thing");
      await page.press(want);
      if (want === "Get My Recovery Code") await page.press("Done");
      expect(page.out).toBe(true);
      await page.press("Share");
      expect(page.out).toBe(true);
      await page.drop(...loose(file("b.txt")));
      await page.press("Share");
      expect(page.out).toBe(true);
    }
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
      [(page: Page) => menu(page, "code"), { title: "Your recovery code" }],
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
    expect(page.screen).toMatchObject({ title: "Encrypted", name: { name: "a.txt.shared.filekey" } });
    await page.press("Save");
    expect(page.screen.title).toBe("Now send it to them");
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
    expect(page.screen.title).toBe("Now send it to them");
  });

  test("then it goes back to the start, where there's room for the next one", async () => {
    const page = open({ link: mine, canSend: () => true });
    for (const [way, back] of [["Send…", "Start Over"], ["Save", "Done"]] as const) {
      await page.drop(...loose(file("a.txt")));
      await page.press(way);
      await page.press(back);
      expect(page.screen.title).toBe("Drop files in to encrypt them");
    }
  });

  test("a passkey that they have created themselves has nothing to do with it, so its recovery code isn't offered", async () => {
    const page = open({ link: mine, created: [1], canSend: () => true });
    for (const [way, then] of [["Send…", "ready"], ["Save", "saved"]] as const) {
      await page.drop(...loose(file("a.txt")));
      await page.press(way);
      expect(page.at).toBe(then);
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
