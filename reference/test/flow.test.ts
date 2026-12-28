import { afterAll, beforeAll, describe, expect, spyOn, test } from "bun:test";
import { deriveIdentityFromPrf, decodeShareKey, encodeShareKey, Namespace, NamespaceSet, type Identity } from "../src/index.js";
import type { BundleItem } from "../web/bundle.js";
import { decrypt, encrypt, kindOf } from "../web/crypt.js";
import { Flow, type Action, type Outside, type Step } from "../web/flow.js";
import { PasskeyWithoutPrf } from "../web/webauthn.js";
import { screenOf } from "../web/words.js";

// One box from start to finish, with real encryption. Only the browser is played: its passkey window, saving and sharing.

const NS = new Namespace("filekey.app");
const SET = new NamespaceSet(["filekey.app"]);
const passkey = (n: number) => deriveIdentityFromPrf(new Uint8Array(32).fill(n), NS);
let mine: Identity, another: Identity;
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

type Answer = Identity | Error;

/** A page to play with. Whatever the browser is asked for waits for its next answer in the lists. */
function open(settings: { known?: boolean; created?: number[]; link?: Identity; home?: Step } & Partial<Outside> = {}) {
  const { known, created = [], link, home, ...more } = settings;
  const notes = new Set<string>(known ? ["used"] : []);
  const saved: { name: string; blob: Blob }[] = [];
  const passkeys: Answer[] = [], creations: (string | Error)[] = [];
  const asked: string[] = [], names: string[] = [], seen: string[] = [];
  let clock = 0;
  let going = 0;
  /** Real reading and encrypting takes as long as it takes, so settle() waits for it. */
  const counted = <T>(work: Promise<T>): Promise<T> => {
    going++;
    return work.finally(() => going--);
  };
  /** Takes the next answer. With none left, the window stays open until it's closed from here. */
  const next = <T>(answers: (T | Error)[], signal: AbortSignal) => new Promise<T>((resolve, reject) => {
    clock += 3000; // somebody reads it and touches the sensor
    if (!answers.length) return signal.addEventListener("abort", () => { asked.push("closed"); reject(refusal("AbortError")); });
    const answer = answers.shift()!;
    answer instanceof Error ? reject(answer) : resolve(answer);
  });
  const o: Outside = {
    canPrf: async () => true,
    focused: async () => true,
    createPasskey: async (name, signal) => { asked.push("create"); names.push(name); await next(creations, signal); },
    unlock: (signal) => { asked.push("use"); return next(passkeys, signal) as Promise<Identity>; },
    recoveryCode: async (signal, inUse) => {
      asked.push("use for the code");
      const identity = (await next(passkeys, signal)) as Identity;
      return inUse && inUse !== identity ? null : { code: "orbit velvet lemon", identity };
    },
    linkOf: (identity) => encodeShareKey(identity.staticPkRaw, NS),
    kindOf: (file) => counted(kindOf(file)),
    encrypt: (...job) => ({ result: counted(encrypt(...job).result), cancel: () => {} }),
    decrypt: (...job) => ({ result: counted(decrypt(...job).result), cancel: () => {} }),
    saveFile: async (blob, name) => { saved.push({ name, blob }); return "saved"; },
    canSend: () => false,
    sendFile: async () => "sent",
    canSendLink: () => false,
    tooBigFor: async () => false,
    oldSite: "v1.filekey.app",
    notes: {
      created: () => created,
      addCreated: (at) => void created.push(at),
      has: (note) => notes.has(note),
      set: (note) => void notes.add(note),
    },
    now: () => clock,
    ...more,
  };
  const flow = new Flow(o, link ? decodeShareKey(encodeShareKey(link.staticPkRaw, NS), SET) : null, () => {
    const { at } = flow.step;
    if (seen.at(-1) !== at) seen.push(at);
  }, home);
  const page = {
    flow, o, saved, passkeys, creations, asked, names, notes, seen,
    get at() { return flow.step.at; },
    get screen() { return screenOf(flow.step, { guest: !!link, touch: false, folders: true }); },
    /** Everything that has an answer has happened. */
    async settle() {
      for (let quiet = 0, last = flow.step; quiet < 4; quiet++) {
        await new Promise((r) => setTimeout(r, 2));
        if (going || flow.step !== last) [last, quiet] = [flow.step, 0];
      }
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
  };
  return page;
}
const textOf = async (saved: { blob: Blob }, by: Identity) => new TextDecoder().decode(await (await decrypt(saved.blob, by, () => {}).result).blob.arrayBuffer());

describe("encrypting for the first time", () => {
  test("create a passkey, use it, save, and get the recovery code", async () => {
    const page = open();
    page.creations.push("ok");
    page.passkeys.push(mine, mine);
    await page.drop(...loose(file("tax.pdf", "numbers")));
    expect(page.screen.title).toBe("First time here?");
    await page.press("Create a Passkey");
    expect(page.asked).toEqual(["create", "use"]);
    expect(page.names).toEqual(["FileKey"]);
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "tax.pdf.filekey" }, icon: "locked" });
    await page.press("Save");
    expect(page.saved.map((s) => s.name)).toEqual(["tax.pdf.filekey"]);
    expect(await textOf(page.saved[0]!, mine)).toBe("numbers");
    expect(page.at).toBe("offer");
    await page.press("Get My Recovery Code");
    expect(page.flow.step).toEqual({ at: "code", code: "orbit velvet lemon" });
    await page.press("Done");
    expect(page.at).toBe("start");
    expect(page.seen).toEqual(["work", "first", "ask", "work", "ready", "offer", "ask", "code", "start"]);
  });

  test("the code is only offered once, and not at all where no passkey was created", async () => {
    const page = open({ created: [1] });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Save");
    expect(page.at).toBe("offer");
    await page.press("Not Now");
    await page.drop(...loose(file("b.txt")));
    await page.press("Save");
    expect(page.at).toBe("saved");

    const elsewhere = open({ known: true });
    elsewhere.passkeys.push(mine);
    await elsewhere.drop(...loose(file("a.txt")));
    await elsewhere.press("Save");
    expect(elsewhere.at).toBe("saved");
  });

  test("not wanting the code just now goes back to the offer", async () => {
    const page = open({ created: [1] });
    page.passkeys.push(mine, refusal());
    await page.drop(...loose(file("a.txt")));
    await page.press("Save");
    await page.press("Get My Recovery Code");
    expect(page.at).toBe("offer");
  });

  test("somebody who has a passkey uses it", async () => {
    const page = open();
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("I’ve Used FileKey Before");
    expect(page.asked).toEqual(["use"]);
    expect(page.at).toBe("ready");
    // And next time FileKey knows.
    expect(page.notes.has("used")).toBe(true);
  });

  test("a passkey that has worked is asked for once per visit", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Start Over");
    expect(page.at).toBe("start");
    await page.drop(...loose(file("b.txt")));
    expect(page.at).toBe("ready");
    expect(page.asked).toEqual(["use"]);
  });
});

describe("when the passkey doesn't come", () => {
  test("changing your mind about creating one, or about using one, goes back to the question", async () => {
    const page = open();
    page.creations.push(refusal());
    page.passkeys.push(refusal());
    await page.drop(...loose(file("a.txt")));
    await page.press("Create a Passkey");
    expect(page.at).toBe("first");
    await page.press("I’ve Used FileKey Before");
    expect(page.at).toBe("first");
  });

  test("created but not used: it isn't forgotten, and trying again is enough", async () => {
    const page = open();
    page.creations.push("ok");
    page.passkeys.push(refusal(), mine);
    await page.drop(...loose(file("a.txt")));
    await page.press("Create a Passkey");
    expect(page.screen.title).toBe("Try your passkey again?");
    await page.press("Try Again");
    expect(page.at).toBe("ready");
  });

  test("a second passkey has a date in its name", async () => {
    const page = open({ created: [1] });
    page.passkeys.push(refusal(), mine);
    page.creations.push("ok");
    await page.drop(...loose(file("a.txt")));
    expect(page.screen.text).toEqual(["A new one won’t open files you’ve already encrypted."]);
    await page.press("Create a New Passkey");
    expect(page.names[0]).toMatch(/^FileKey · .*1970/);
    expect(page.at).toBe("ready");
  });

  test("a locked file never offers a new passkey, which couldn't open it", async () => {
    const page = open();
    page.passkeys.push(refusal());
    await page.drop(...loose(await locked("a.txt", mine)));
    expect(page.screen.title).toBe("Try your passkey again?");
    expect(page.screen.buttons.map((b) => b.label)).toEqual(["Try Again"]);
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
    expect(page.flow.step).toMatchObject({ at: "ask", press: true });
    front = true;
    await page.press("Use My Passkey");
    expect(page.at).toBe("ready");
  });

  test("so does a browser that turns it down at once", async () => {
    let calls = 0;
    const page = open({ known: true, now: () => 0, unlock: async () => { if (!calls++) throw refusal(); return mine; } });
    await page.drop(...loose(file("a.txt")));
    expect(page.flow.step).toMatchObject({ at: "ask", press: true });
    await page.press("Use My Passkey");
    expect(page.at).toBe("ready");
  });

  test("a click that's turned down at once isn't asked for again and again", async () => {
    const page = open({ known: true, now: () => 0, unlock: async () => { throw refusal(); } });
    await page.drop(...loose(file("a.txt")));
    await page.press("Use My Passkey");
    expect(page.at).toBe("shutout");
  });

  test("a browser that can't do it says so before it leaves a passkey behind", async () => {
    const page = open({ canPrf: async () => false });
    await page.drop(...loose(file("a.txt")));
    await page.press("Create a Passkey");
    expect(page.asked).toEqual([]);
    expect(page.screen.title).toBe("This browser can’t do it yet");
    await page.press("See What Works");
    expect(page.at).toBe("works");
    await page.press("Done");
    expect(page.screen.title).toBe("This browser can’t do it yet");
  });

  test("a new passkey that can't encrypt is named, so that it can be deleted", async () => {
    const page = open();
    page.creations.push(new PasskeyWithoutPrf("no"));
    await page.drop(...loose(file("a.txt")));
    await page.press("Create a Passkey");
    expect(page.screen.text).toContain("You can delete “FileKey” in your passkey settings.");
    expect(page.o.notes.created()).toEqual([]);
  });

  test("one that can't encrypt doesn't stop another one", async () => {
    const page = open({ known: true });
    page.passkeys.push(new PasskeyWithoutPrf("no"), mine);
    await page.drop(...loose(file("a.txt")));
    expect(page.screen.title).toBe("This passkey won’t work");
    await page.press("Try Another Passkey");
    expect(page.at).toBe("ready");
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
    expect(page.screen).toMatchObject({ title: "Saved", name: { name: "tax.pdf" } });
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

  test("a damaged file doesn't open", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    const whole = await locked("a.txt", mine);
    await page.drop(...loose(new File([whole.slice(0, whole.size - 3)], "a.txt.filekey")));
    expect(page.screen.title).toBe("It didn’t open");
  });

  test("files that only the first FileKey opens, and files of a kind that isn't known", async () => {
    const page = open({ known: true });
    await page.drop(...loose(file("old.pdf.shared_filekey"), new File([new TextEncoder().encode("FKEY"), new Uint8Array(20).fill(9)], "new.filekey")));
    expect(page.screen.title).toBe("This one needs the old FileKey");
    expect(page.screen.buttons).toMatchObject([{ label: "Open v1.filekey.app", href: "https://v1.filekey.app" }]);
    await page.press("Skip This File");
    expect(page.screen.title).toBe("This file can’t be opened");
    expect(page.screen.buttons.map((b) => b.label)).toEqual(["Choose Files"]);
    await page.press("Start Over");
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
    expect(page.screen).toMatchObject({ title: "Saved", text: ["Your originals are still there, not encrypted."] });
    expect(page.saved.map((s) => s.name)).toEqual(["b.txt", "d.txt", "filekey-bundle.zip.filekey"]);
    expect(page.asked).toEqual(["use"]);
  });

  test("a folder goes by its name, and several files by how many there are", async () => {
    const page = open({ known: true });
    await page.drop(inFolder("Photos/a.jpg"), inFolder("Photos/more/b.jpg"));
    expect(page.screen.name).toEqual({ before: "to encrypt ", name: "Photos" });
    await page.press("Cancel");
    await page.drop(...loose(file("a.txt"), file("b.txt")));
    expect(page.screen.name).toEqual({ before: "to encrypt ", name: "2 files" });
    await page.press("Cancel");
    await page.drop(inFolder("Photos/a.jpg"), inFolder("Taxes/b.pdf"));
    expect(page.screen.name).toEqual({ before: "to encrypt ", name: "2 files" });
  });

  test("a FileKey file inside a folder stays as it is", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop({ path: "Safe/a.txt.filekey", file: await locked("a.txt", mine), fromFolder: true });
    expect(page.screen).toMatchObject({ title: "Encrypted with your passkey", name: { name: "Safe.zip.filekey" } });
  });

  test("one that doesn't open doesn't hold up the next", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop(...loose(await locked("a.txt", another), await locked("b.txt", mine)));
    await page.press("Skip This File");
    expect(page.screen).toMatchObject({ title: "Decrypted", name: { name: "b.txt" }, part: "2 of 2" });
  });
});

describe("saving", () => {
  const ready = async (more: Partial<Outside>) => {
    const page = open({ known: true, ...more });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    return page;
  };

  test("changing your mind keeps the result", async () => {
    const page = await ready({ saveFile: async () => "cancelled" });
    await page.press("Save");
    expect(page.at).toBe("ready");
  });

  test("giving up halfway keeps it too", async () => {
    const page = await ready({
      saveFile: (_blob, _name, onProgress, signal) => new Promise((resolve) => {
        onProgress(1, 2);
        signal.addEventListener("abort", () => resolve("cancelled"));
      }),
    });
    await page.press("Save");
    expect(page.flow.step).toMatchObject({ at: "work", doing: "saving", done: 1, total: 2 });
    await page.press("Cancel");
    expect(page.at).toBe("ready");
    expect(page.flow.free).toBe(true);
  });

  test("a download says where it went, and it can be saved again", async () => {
    const page = await ready({ saveFile: async () => "handed" });
    await page.press("Save");
    expect(page.screen.title).toBe("Saved to your downloads");
    await page.press("Save Again");
    expect(page.at).toBe("saved");
  });

  test("a file that has changed can't be read", async () => {
    const page = await ready({ encrypt: () => ({ result: Promise.reject(refusal("NotReadableError")), cancel() {} }) });
    expect(page.screen.title).toBe("FileKey can’t read it");
  });

  test("it says when there isn't enough space, and otherwise lets you try again", async () => {
    const failing = () => ({ result: Promise.reject(new Error("?")), cancel() {} });
    expect((await ready({ encrypt: failing, tooBigFor: async () => true })).screen.title).toBe("There isn’t enough space");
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

  test("new files wait for nothing but what's under way", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await page.drop(...loose(file("b.txt")));
    expect(page.screen.name).toEqual({ name: "b.txt.filekey" });
    page.flow.act("other");
    await page.settle();
    expect(page.at).toBe("ask");
    expect(page.flow.free).toBe(false);
    await page.drop(...loose(file("c.txt")));
    expect(page.screen.name).toEqual({ before: "to encrypt ", name: "b.txt" });
  });
});

describe("from the menu", () => {
  const menu = async (page: ReturnType<typeof open>, what: "code" | "link" | "how") => {
    page.flow.act(what);
    await page.settle();
  };

  test("the link to get files with, and back to the result that's still waiting", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    await menu(page, "link");
    expect(page.screen).toMatchObject({ title: "Get files from someone", link: encodeShareKey(mine.staticPkRaw, NS) });
    await page.press("Done");
    expect(page.screen.title).toBe("Encrypted with your passkey");
    await page.press("Save");
    expect(page.saved).toHaveLength(1);
  });

  test("the code and the link one after the other, and still back to the result", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, mine);
    await page.drop(...loose(file("a.txt")));
    await menu(page, "code");
    expect(page.at).toBe("code");
    await menu(page, "link");
    expect(page.at).toBe("link");
    await page.press("Done");
    expect(page.at).toBe("ready");
  });

  test("the code needs the passkey every time, and only the one that's in use", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, another, mine);
    await page.drop(...loose(file("a.txt")));
    await menu(page, "code");
    expect(page.screen.title).toBe("That’s a different passkey");
    await page.press("Try Again");
    expect(page.at).toBe("code");
    expect(page.asked).toEqual(["use", "use for the code", "use for the code"]);
    await page.press("Done");
    expect(page.at).toBe("ready");
  });

  test("somebody new creates a passkey on the way", async () => {
    const page = open();
    page.creations.push("ok");
    page.passkeys.push(mine);
    await menu(page, "link");
    expect(page.at).toBe("first");
    await page.press("Create a Passkey");
    expect(page.at).toBe("link");
    await page.press("Done");
    expect(page.at).toBe("start");
  });

  test("files can be dropped on it, and then it's done with", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine);
    await menu(page, "link");
    await page.drop(...loose(file("a.txt")));
    await page.press("Start Over");
    expect(page.at).toBe("start");
  });

  test("the list of what works doesn't lose what's under it", async () => {
    let can = true;
    const page = open({ known: true, canPrf: async () => can });
    page.passkeys.push(mine);
    await page.drop(...loose(file("a.txt")));
    can = false;
    await menu(page, "code");
    await page.press("See What Works");
    await page.press("Done");
    await page.press("Close");
    expect(page.at).toBe("ready");
  });

  test("how it works can be read at any time, and then everything is as it was", async () => {
    const page = open({ known: true });
    page.passkeys.push(mine, mine);
    await menu(page, "how");
    await page.press("Got It");
    expect(page.at).toBe("start");
    await page.drop(...loose(file("a.txt")));
    for (const what of ["ready", "code"]) {
      if (what === "code") await menu(page, "code");
      await menu(page, "how");
      await menu(page, "how");
      expect(page.at).toBe("how");
      expect(page.flow.unsaved).toBe(true);
      await page.press("Got It");
      expect(page.at).toBe(what as Step["at"]);
    }
    // Something else from the menu takes the place of both, and what comes back after that is the result.
    await menu(page, "how");
    await menu(page, "link");
    await page.press("Done");
    expect(page.at).toBe("ready");
  });

  test("how it works has to wait for what's under way", async () => {
    const page = open({ known: true });
    await page.drop(...loose(file("a.txt")));
    expect(page.flow.busy).toBe(true);
    await menu(page, "how");
    expect(page.at).toBe("ask");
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

  test("phones send it on, and save it if that doesn't work", async () => {
    let how: "cancelled" | "failed" | "sent" = "cancelled";
    const page = open({ link: mine, canSend: () => true, sendFile: async () => how });
    await page.drop(...loose(file("a.txt")));
    await page.press("Send…");
    expect(page.at).toBe("ready");
    how = "sent";
    await page.press("Send…");
    expect(page.at).toBe("sent");
    how = "failed";
    await page.press("Send Again…");
    expect(page.at).toBe("saved");
    expect(page.saved).toHaveLength(1);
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
