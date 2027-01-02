import { afterAll, expect, spyOn, test } from "bun:test";
import { FileKeyError, Namespace, te, type DecodedShareKey, type Identity } from "../src/index.js";
import type { BundleItem } from "../web/bundle.js";
import { Flow, type Action, type Keys, type Outside } from "../web/flow.js";
import type { Saved } from "../web/save.js";
import { PasskeyWithoutPrf } from "../web/webauthn.js";
import { screenOf } from "../web/words.js";

// One box, played at random: files that are dropped at any time, every button that's there, and every answer that a browser can
// give, late ones too. flow.test.ts plays what people do, and this looks for what nobody thought of. After each step it checks
// what always has to be true. Some sequences have recovery files in them, too. Such a file opens whatever is still locked, whenever
// that was dropped, so there the rules about which files a passkey is for are looser.
//
//   FILEKEY_RANDOM="1 100000" bun test test/random.test.ts     the first sequence, and how many

const [FIRST = 1, MANY = 2000] = (process.env.FILEKEY_RANDOM ?? "").split(" ").filter(Boolean).map(Number);

const quiet = spyOn(console, "error").mockImplementation(() => {}); // what goes wrong here is meant to
afterAll(() => quiet.mockRestore());

const NS = new Namespace("filekey.app");
const MINUTE = 60_000;
const refusal = (name = "NotAllowedError") => Object.assign(new Error("no"), { name });
/** Everything that has an answer has happened then. */
const settled = () => new Promise<void>((done) => setImmediate(done));
type OnProgress = (done: number, total: number) => void;

/**
 * A file's name says it all: which ones it was dropped with, what it is, and which passkey opens it. If it's a recovery file, also
 * whose keys are in it, or "nobody" if it's damaged.
 */
const about = (name: string) => {
  const [, pick, kind = "", by, holds] = /^(\d+) (\w+)(?: by (\w+))?(?: for (\w+))?/.exec(name) ?? [];
  return { pick: Number(pick), kind, by, holds };
};
/** The recovery file that's made here. */
const NEW = "the new recovery file";
const LOOKS = /recovery code\.txt$/;
/** The passkey that these keys are from. */
const who = ({ staticPkRaw }: Pick<Identity, "staticPkRaw">) => new TextDecoder().decode(staticPkRaw);
const TROUBLES: Record<string, string> = { broken: "unreadable", unknown: "unknownFile", old: "oldFile" };

/** Plays one sequence, always the same one for this number. The answer is the rule that was broken, and how it came to that. */
async function play(seed: number): Promise<string | null> {
  let state = seed;
  const random = () => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), state | 1);
    t ^= t + Math.imul(t ^ (t >>> 7), t | 61);
    return ((t ^ (t >>> 14)) >>> 0) / 2 ** 32;
  };
  const maybe = (chance: number) => random() < chance;
  const oneOf = <T>(these: readonly T[]) => these[Math.floor(random() * these.length)]!;

  const log: string[] = [];
  let broken = "";
  const rule = (what: string, kept: unknown) => { if (!kept) broken ||= what; };

  // ---- the person, the device and the browser ----

  const guest = maybe(0.05), touch = maybe(0.4), canSend = maybe(0.6), canPrf = maybe(0.95);
  /** There are recovery files among the files. `atBring`: or they've said that they have a backup key, which comes to the same. */
  const mixed = !guest && maybe(0.3);
  let atBring = false;
  /** A browser that closes its passkey window when it's told to. Another one may answer all the same. */
  const obeys = maybe(0.6);
  /** At the end, everything works out. */
  let lucky = false;
  let clock = 1e6;

  const passkeys = ["A", "B"];
  /** A passkey came into being after all. A page that was there before doesn't know that yet. */
  let unnoticed = false;
  /** They have had one before, and the browser remembers it. */
  let known = maybe(0.6);
  const notes = { used: known, passkey: known && maybe(0.25) ? 1 : 0, backup: 0 }, backups: string[] = [];
  /** What the field for a new one's name says, and what it's called if that's nothing. */
  let field = "", usual = "";
  /** The usual names that are taken. */
  const taken = new Set(notes.passkey ? ["FileKey"] : []);

  /** What the browser, the disk or the encryption hasn't answered yet. `off`: it was told to stop. */
  interface Open { what: string; run: number; off: boolean; onProgress?: OnProgress; answer(): void }
  let open: Open[] = [];
  const ask = (what: string, answer: (it: Open) => void, onProgress?: OnProgress) => {
    const it: Open = { what, run: flow["run"], off: false, onProgress, answer() { open = open.filter((other) => other !== it); answer(it); } };
    open.push(it);
    return it;
  };
  /** Nobody waits for it any more. */
  const late = ({ run }: Open) => run !== flow["run"];
  const windows = () => open.filter(({ what, off }) => what.startsWith("passkey") && !off);
  /** Most of these answers come at once, and some take a while. */
  const soon = <T>(what: string, answer: T) => (lucky || maybe(0.9) ? Promise.resolve(answer) : new Promise<T>((yes) => void ask(what, () => yes(answer))));

  // ---- what has become of the files so far ----

  /** Dropped, and nothing has become of it yet. */
  const left = new Set<string>();
  /** It didn't open. When another passkey is tried on it, what came with it to be encrypted needs one of its own (`apart`). */
  const didntOpen = new Set<string>(), apart = new Set<number>();
  /** The passkey for this one is also for something that's left. */
  const forMore = (name: string) => [...left].some((other) => {
    const { pick, kind } = about(other);
    if (mixed || atBring) return ["locked", "recovery", "plain"].includes(kind);
    return pick === about(name).pick && (kind === "locked" || (kind === "plain" && !apart.has(pick)));
  });

  /** What came from a passkey, and the file that it was asked for. MAIN gets a backup key, which is SPARE. */
  interface Given { of: string; name: string; key: Uint8Array; thrownAway: boolean; held?: boolean }
  const given: Given[] = [];
  const held = () => given.filter(({ key }) => key.some(Boolean));
  /** The files whose passkey is at hand: it isn't asked for again, unless something comes in between. */
  let ready = 0;
  /** For how long nothing has happened. */
  let waited = 0;

  const [MAIN, SPARE] = ["the one to back up", "the backup key"];
  /** What came out, and hasn't been given up. `out`: it was saved or shared. */
  interface Result { of: string; out: boolean }
  let result: Result | null = null;
  /** The same for a new recovery file, which comes on top of that. */
  let extra: Result | null = null;
  const itsResult = (of: string) => (of === NEW ? extra : result)!;
  /** The ones that have had a place chosen for them, and aren't known to be there. */
  const emptied = new Set<string>();
  /** Something has just been saved or shared. */
  let out = false;
  /** What it has to say about the file that has just gone wrong: one of these. */
  let why: string[] | null = null;
  let lastFile: string | undefined, lastLink: string | undefined, codeSince = 0;
  /** The recovery file that's open says whose code it is, too. */
  let codeInIt: string | undefined;

  let flow: Flow;
  const namesOf = (job: Flow["jobs"][number]) => (job.is === "encrypt" ? job.parcel.items.map(({ file }) => file.name) : [job.file.name]);
  const atHand = () => (flow["jobs"][flow["n"]] ? namesOf(flow["jobs"][flow["n"]]!) : []);

  // ---- how the outside answers ----

  const passkey = <T>(what: string, signal: AbortSignal, answer: (yes: (value: T) => void, no: (e: Error) => void, thrownAway: boolean) => void) =>
    new Promise<T>((yes, no) => {
      if (signal.aborted) return no(refusal("AbortError"));
      rule("somebody's link needs no passkey", !guest);
      rule("there's one passkey window at a time", !windows().length);
      const it = ask(`passkey: ${what}`, () => answer(yes, no, it.off));
      signal.addEventListener("abort", () => {
        it.off = true;
        if (!obeys) return;
        open = open.filter((other) => other !== it);
        no(refusal("AbortError"));
      });
    });
  const no = () => (maybe(0.7) ? refusal() : maybe(0.5) ? new PasskeyWithoutPrf("no") : new Error("strange"));

  /** Encrypts or decrypts. */
  const work = (names: string[], keys: Keys | null, onProgress: OnProgress) => {
    const [name] = names as [string], { pick, kind, by } = about(name);
    const its = keys && given.find(({ key }) => key === keys.masterPrk);
    rule("only what was dropped together is encrypted together", names.every((other) => about(other).pick === pick));
    if (its) {
      rule("keys that were wiped aren't used any more", its.key.some(Boolean));
      if (mixed || atBring) rule("what comes from a recovery file never encrypts anything", kind !== "plain" || !its.held);
      else {
        rule("a passkey is only for the files that were dropped together", about(its.name).pick === pick);
        rule("one that was tried on a file that didn't open doesn't encrypt what came with it", kind === "locked" || its.name === name || !apart.has(pick));
      }
    } else rule("only somebody's link does without a passkey", guest && !keys);
    let it: Open;
    const done = new Promise<{ of: string }>((yes, no) => {
      it = ask(`work on ${names.join(" and ")}`, ({ off }) => {
        if (off) return no(refusal("AbortError"));
        const wrong = !guest && ["locked", "recovery"].includes(kind) && by !== its?.of;
        if (!wrong && (lucky || maybe(0.9))) {
          for (const name of names) left.delete(name);
          if (kind === "recovery") return yes({ of: name }); // that isn't a file for them
          result = { of: name, out: false };
          lastFile = its?.of ?? lastFile;
          return yes({ of: name });
        }
        if (kind === "locked") didntOpen.add(name);
        ready = 0;
        const full = !wrong && maybe(0.5);
        why = wrong ? ["wrongPasskey", ...(mixed || atBring ? ["noRecoveryFile"] : [])] : full ? ["noSpace"] : ["failed", "noSpace"];
        no(wrong ? new FileKeyError("another passkey", "decrypt_failed") : full ? new FileKeyError("full", "out_of_space") : new Error("strange"));
      }, onProgress);
    });
    return { done, cancel: () => void (it.off = true) };
  };
  const went = (name: string, as: string) => {
    log.push(`  ${as}`);
    if (as === "saved") emptied.delete(name);
    if (emptied.has(name)) return; // nobody knows whether a download worked, so it stays
    itsResult(name).out = true;
    if (name !== NEW) out = true;
  };

  const o: Outside = {
    touch,
    canPrf: () => soon("what the browser can do", canPrf || undefined),
    focused: () => soon("where the keyboard goes", lucky || maybe(0.85)),
    createPasskey: (name, signal, elsewhere) => {
      rule("it's called what the field says", name === (field.trim() || usual));
      const isUsual = name === usual, isBackup = flow["goal"] === "backup", anyway = done === "anyway";
      rule("a backup key goes somewhere else, unless they say so", elsewhere === (isBackup && !anyway ? flow["main"]?.id : undefined) && (isBackup || !anyway));
      return passkey("create", signal, (yes, not, thrownAway) => {
        if (!lucky && elsewhere && maybe(0.5)) return not(refusal("InvalidStateError"));
        const why = !lucky && maybe(0.3) && no();
        if (isUsual && (!why || why instanceof PasskeyWithoutPrf)) taken.add(name);
        if (why) return not(why);
        unnoticed ||= thrownAway;
        known ||= !isBackup;
        const id = `N${passkeys.length - 1}`;
        log.push(`  ${id}`);
        passkeys.push(id);
        yes({ id, descriptor: { type: "public-key", id: new ArrayBuffer(1) } });
      });
    },
    unlock: (signal, only) => {
      const goal = flow["goal"], isFile = goal === "files";
      const name = isFile ? atHand()[0]! : goal === "link" ? "" : only ? SPARE : MAIN, { pick, kind, by } = about(name);
      rule("it's asked for once for what was dropped together", !isFile || mixed || atBring || signal.aborted || pick !== ready || (kind === "plain" && apart.has(pick)));
      return passkey(isFile ? `for ${name}` : name || "for the link", signal, (yes, not, thrownAway) => {
        if (!lucky && maybe(0.25)) return not(no());
        const right = isFile ? by : name === MAIN ? lastFile ?? lastLink ?? passkeys.find((one) => !backups.includes(one)) : undefined;
        const of = only?.id ?? ((lucky && right) || oneOf(passkeys)), key = new Uint8Array(4).fill(1);
        log.push(`  ${of}`);
        given.push({ of, name, key, thrownAway });
        known ||= !thrownAway;
        if (!thrownAway && goal === "link") lastLink = of;
        if (!thrownAway && isFile) {
          ready = pick;
          if (didntOpen.has(name)) apart.add(pick);
        }
        yes({ id: of, masterPrk: key, staticPkRaw: te.encode(of), namespace: NS } as unknown as Keys);
      });
    },
    recoveryCode: (signal, mine, not) => {
      codeInIt = undefined;
      rule("the code has to be the last passkey's", signal.aborted || (mine && who(mine)) === (lastFile ?? lastLink ?? null));
      rule("and not a backup key's", not === backups);
      return passkey("for the code", signal, (yes, no_, thrownAway) => {
        if (!lucky && maybe(0.25)) return no_(no());
        known ||= !thrownAway;
        const id = mine && maybe(0.7) ? who(mine) : oneOf(passkeys);
        log.push(`  ${id}`);
        codeSince = clock;
        yes((mine && who(mine) !== id) || backups.includes(id) ? null : id);
      });
    },
    codeOf: (keys) => {
      rule("the code is made from keys that are still there", keys.masterPrk!.some(Boolean));
      codeSince = clock;
      return (codeInIt = who(keys));
    },
    makeRecoveryFile: async (main, backup) => {
      const [of, by] = [who(main), who(backup)];
      rule("a recovery file is made from keys that are still there", main.masterPrk!.some(Boolean) && backup.masterPrk!.some(Boolean));
      rule("a passkey isn't its own backup, and what gets one isn't a backup key", of !== by && !backups.includes(of));
      const run = flow["run"];
      await soon(NEW, null);
      if (!lucky && maybe(0.1)) throw new Error("strange");
      if (run !== flow["run"]) return {} as Blob;
      [extra, lastLink] = [{ of: NEW, out: false }, of];
      emptied.delete(NEW); // an older one was
      return { size: 1, of: NEW } as unknown as Blob;
    },
    keysIn: async ({ blob }) => {
      const { of } = blob as unknown as { of: string }, { kind, holds } = about(of);
      if (kind !== "recovery") return null;
      if (holds === "nobody") {
        if (flow.step.at === "work") [why, ready] = [["wrongPasskey"], 0];
        throw new FileKeyError("it's damaged", "recovery_damaged");
      }
      log.push(`  with the keys of ${holds}`);
      const key = new Uint8Array(4).fill(1);
      given.push({ of: holds!, name: atHand()[0] ?? of, key, thrownAway: false, held: true });
      for (const name of [...left]) if (about(name).kind === "recovery" && (name === of || LOOKS.test(name))) left.delete(name); // they've done their part
      return { masterPrk: key, staticPkRaw: te.encode(holds), namespace: NS } as unknown as Identity;
    },
    linkOf: who,
    kindOf: async (file) => {
      const { name } = file as File, { kind } = about(name);
      await soon(`a look at ${name}`, null);
      if (kind === "broken") throw new Error("it's gone");
      return kind === "locked" || kind === "recovery" ? "ours" : kind === "unknown" ? "unknown" : "other";
    },
    encrypt: (parcel, to, onProgress) => {
      const { done, cancel } = work(parcel.items.map(({ file }) => file.name), "self" in to ? (to.self as Keys) : null, onProgress);
      return { result: done.then(({ of }) => ({ size: maybe(0.1) ? 1e9 : 1, of }) as unknown as Blob), cancel };
    },
    decrypt: (file, keys, onProgress) => {
      const { name } = file as File, { by } = about(name);
      if (flow.step.at !== "work") { // it only looks whether there's a recovery file among them
        const opens = by === given.find(({ key }) => key === keys.masterPrk)?.of;
        const opened = { blob: { size: 1, of: name } as unknown as Blob, metadata: { filename: name } } as never;
        return { result: opens ? Promise.resolve(opened) : Promise.reject(new FileKeyError("another passkey", "auth_failed")), cancel: () => {} };
      }
      const { done, cancel } = work([name], keys as Keys, onProgress);
      return { result: done.then(({ of }) => ({ blob: { size: 1, of } as unknown as Blob, metadata: { filename: of } }) as never), cancel };
    },
    saveFile: (blob, _name, onProgress, signal) => new Promise<Saved>((yes, not) => {
      const { of } = blob as unknown as { of: string };
      const it = ask(`save ${of}`, () => {
        // Even when it's called off, it may just have been done. "instead": it's downloaded, because the place didn't work.
        const goes = lucky ? "saved" : it.off && maybe(0.8) ? "halfway" : oneOf(["saved", "saved", "handed", "handed", "closed", "instead", "broke"]);
        const how = goes === "saved" ? "saved" : ["handed", "instead"].includes(goes) ? "handed" : "cancelled";
        const gone = ["halfway", "instead", "broke"].includes(goes);
        if (!late(it)) {
          waited = 0; // also if the window was only closed: somebody is there
          if (gone) {
            emptied.add(of);
            [itsResult(of).out, ready] = [false, 0]; // also if it was saved there before
          }
          if (how !== "cancelled") went(of, how);
        }
        if (goes === "broke") not(new Error("the disk is gone"));
        else yes({ how, emptied: gone });
      }, onProgress);
      signal.addEventListener("abort", () => void (it.off = true));
    }),
    canSend: () => canSend,
    sendFile: (blob) => new Promise((yes) => {
      const { of } = blob as unknown as { of: string };
      ask(`share ${of}`, (it) => {
        const how = lucky ? "sent" : oneOf(["sent", "sent", "cancelled", "failed"] as const);
        if (!late(it) && how === "sent") went(of, how);
        yes(how);
      });
    }),
    canSendLink: () => touch,
    tooBigFor: () => soon("how much room there is", maybe(0.1)),
    oldSite: "v1.filekey.app",
    notes: {
      number: (kind) => notes[kind], setNumber: (kind, n) => void (notes[kind] = n),
      backups: () => backups, addBackup: (id) => void backups.push(id),
      used: () => notes.used, setUsed: () => void (notes.used = true),
    },
    now: () => clock,
  };
  /** A new visit. What's still open belongs to the old one. */
  const visit = () => {
    for (const { key } of given) key.fill(0);
    open = [];
    left.clear();
    lastFile = lastLink = undefined;
    flow = new Flow(o, guest ? ({} as DecodedShareKey) : null, () => {});
  };
  visit();

  // ---- what can happen ----

  let picks = 0, files = 0;
  /** What's being read right now. */
  let reading: string[] = [];
  /** This has just been pressed, or done to the page. */
  let done = "";

  const press = (does: string, label: string) => {
    log.push(`"${label}"`);
    if (flow.busy && does !== "close") return flow.act(does as Action); // which does nothing
    done = does;
    waited = 0;
    if (does === "bring") atBring = true;
    if (does === "skip") for (const name of atHand()) left.delete(name);
    if (does === "restart" && flow["goal"] === "backup") extra = null;
    else if (does === "skip" || does === "restart") result = null;
    if (does === "close") {
      why = null;
      if (flow.step.at === "ready" && flow.busy) { // they were asked where to save it, and may have chosen a place
        const its = itsResult(flow["goal"] === "backup" ? NEW : "");
        emptied.add(its.of);
        [its.out, ready] = [false, 0];
      }
      if (flow.step.at === "work" && flow.step.doing === "reading") reading = [];
    }
    flow.act(does as Action);
    if (does === "use" || does === "other") rule("one press is enough", flow.step.at !== "ask" || !flow.step.press);
  };
  const buttons = () => {
    const { buttons, low = [], x } = screenOf(flow.step, { guest, touch, folders: true });
    return [...buttons, ...low, ...(x ? [{ does: "close", label: x, main: false }] : [])].filter(({ does }) => !["files", "folder", "copy", "sendLink", "leave"].includes(does));
  };
  const drop = () => {
    const pick = ++picks, items = Array.from({ length: oneOf([0, 1, 1, 1, 1, 2, 2, 3, 4]) }, (): BundleItem => { // nothing: a piece of text, say
      const kind = oneOf(["plain", "plain", "plain", "locked", "locked", "locked", "unknown", "old", "broken", ...(mixed ? ["recovery", "recovery", "locked"] : [])]);
      const by = kind === "locked" || kind === "recovery" ? ` by ${oneOf(passkeys)}` : "", holds = kind === "recovery" ? ` for ${maybe(0.1) ? "nobody" : oneOf(passkeys)}` : "";
      const path = `${pick} ${kind}${by}${holds} ${++files}${kind === "old" ? ".shared_filekey" : kind === "recovery" && maybe(0.7) ? " FileKey recovery code.txt" : ".txt"}`;
      return { path, file: { name: path, size: 400 } as File, fromFolder: false };
    });
    log.push(`drop ${items.map(({ path }) => path).join(" and ") || "nothing"}`);
    const { step, free } = flow;
    let read!: (items: BundleItem[]) => void;
    void flow.add(new Promise((yes) => (read = yes)));
    if (maybe(0.8)) read(items);
    else ask("the files", () => read(items));
    if (free) [reading, waited] = [items.map(({ path }) => path), 0];
    else rule("nothing is taken in while something is under way", flow.step === step);
  };
  const answer = (it: Open) => {
    log.push(`answer: ${it.what}${late(it) ? ", too late" : ""}`);
    if (late(it)) done = "too late";
    it.answer();
  };
  const type = () => {
    if (flow.step.at !== "name") return;
    field = oneOf(["", " ", "Work", " Home "]);
    log.push(`type "${field}"`);
    waited = 0;
    flow.type(field);
  };
  const goOn = (it?: Open) => {
    if (!it?.onProgress) return;
    log.push(`${it.what} goes on${late(it) ? ", too late" : ""}`);
    if (late(it)) done = "too late";
    it.onProgress(1, 2);
  };
  const wait = () => {
    const minutes = oneOf([0.1, 1, 4, 6, 20]), { at } = flow.step;
    log.push(`${minutes} minutes go by`);
    clock += minutes * MINUTE;
    waited += minutes * MINUTE;
    if (waited >= 5 * MINUTE) ready = 0;
    flow.tick();
    if (waited >= 5 * MINUTE) rule("keys don't wait for more than 5 minutes", held().every(({ name }) => (name === MAIN && flow.busy) || (name === SPARE && making())));
    if (at === "code") rule("the code stays for 15 minutes, and no longer", (flow.step.at === "code") === (clock - codeSince < 15 * MINUTE));
  };
  /** A recovery file is open, and its keys wait for the files. */
  let opened = false;
  /** The page was put to sleep, and doesn't know yet. */
  let asleep = false;
  const making = () => open.some(({ what }) => what === NEW);
  const toThePage = (what: string) => {
    log.push(what);
    done = what;
    ready = 0;
  };
  const things: [chance: number, happens: () => void][] = [
    [30, () => { const them = open.filter(({ what }) => !what.startsWith("share") || maybe(0.3)); if (them.length) answer(oneOf(them)); }],
    [20, () => { const them = buttons(); if (them.length) { const { does, label } = oneOf(them); press(does, label); } }],
    [6, drop],
    [4, () => goOn(oneOf(open))],
    [4, type],
    [3, () => { if (flow.free && !guest) { const what = oneOf(["link", "backup", "showCode", "bring"]); press(what, `menu: ${what}`); } }],
    [3, wait],
    [2, () => press("close", "Escape")],
    [1, () => { toThePage("it's left, and comes back"); flow.leave(); rule("a page that's left has no keys", held().every(({ name }) => name === SPARE && making())); rule("nor a passkey window", !windows().length); }],
    [1, () => { toThePage("it's frozen"); flow.forget(); asleep = true; rule("a page that's frozen has no keys", held().every(({ name }) => name === SPARE && making())); }],
    [1, () => { if (!guest && !flow.busy && !flow.unsaved) { toThePage("the logo"); flow.reset(); lastFile = lastLink = undefined; } }],
    [1, () => { if (!flow.unsaved) { toThePage("it's loaded again"); visit(); } }],
  ];
  const chances = things.reduce((sum, [chance]) => sum + chance, 0);

  // ---- what has to be true ----

  const step = async (happens: () => void) => {
    const before = flow.step, n = flow["n"], moment = oneOf([0, 0, 500, 2000]);
    clock += moment;
    waited += moment;
    done = "";
    out = false;
    happens();
    await settled();
    const { step } = flow, at = [step, ...flow["before"]].map(({ at }) => at), more = flow["n"] + 1 < flow["jobs"].length;
    if (step !== before) {
      log.push(`= ${step.at}${"why" in step && "name" in step.why ? ` ${step.why.name}` : ""}${"what" in step ? `, ${step.what}` : ""}`);
      waited = 0;
    }
    if (at.includes("trouble")) ready = 0;
    if (result?.out && !at.includes("ready") && !(step.at === "work" && ["reading", "saving"].includes(step.doing))) result = null; // it made room for something else
    if (extra && flow["goal"] !== "backup") {
      rule("a new recovery file is only given up when it's out, or when they say so", extra.out || done === "restart");
      extra = null;
    }
    if (done === "too late") rule("an answer that comes too late changes nothing", step === before);

    // files
    if (step.at !== "work" || step.doing !== "reading") {
      // Once a recovery file is open, it has done its part, also if it comes along again with files that are still locked.
      const locked = reading.filter((name) => ["locked", "recovery"].includes(about(name).kind)), done = opened && !locked.every((name) => LOOKS.test(name));
      for (const name of reading) if (!done || !locked.includes(name) || !LOOKS.test(name)) left.add(name);
      reading = [];
    }
    if (step.at === "trouble" && flow["goal"] === "files") {
      const { kind } = about(atHand()[0]!);
      if (why) rule("it says why it didn't work out", why.includes(step.what));
      else if (kind in TROUBLES && (kind === "broken" || !guest)) rule("it says what's wrong with a file", step.what === TROUBLES[kind]);
      for (const name of atHand()) left.delete(name);
    }
    if (step.at !== "work") why = null;
    if (step.at === "start") {
      if (before.at !== "start") rule("files are only forgotten when they say so", !left.size || ["close", "restart", "the logo", "it's loaded again"].includes(done));
      rule("and then they're gone", !flow["jobs"].length);
      left.clear();
    }
    const line = flow["jobs"].slice(flow["n"]).flatMap(namesOf);
    rule("no file gets lost", [...left].every((name) => line.includes(name)));
    if ("place" in step && step.place) {
      // Until a passkey has been tried on a file, a recovery file for it doesn't count.
      const [job, ...rest] = flow["jobs"].slice(flow["n"]), asked = job!.is === "decrypt" && !flow["tried"] && !["work", "ready", "sure"].includes(step.at);
      const helpers = asked ? rest.filter((one) => one.is === "decrypt" && one.pick === job!.pick && LOOKS.test(one.file.name)) : [];
      rule("it says which one of how many", step.place.n === flow["n"] + 1 && step.place.of === flow["jobs"].length - helpers.length);
      if ("why" in step) rule("but only where it's about a file", "name" in step.why);
    }

    // passkeys
    const its = step.at === "ready" || step.at === "sure" ? itsResult(step.made === "recoveryFile" ? NEW : "") : null;
    const working = open.some(({ what, off }) => what.startsWith("work") && !off);
    const waits = ["which", "name", "ask", "shutout"].includes(step.at) && flow["goal"] === "files"; // so there can't be any for it
    const setUp = flow["goal"] === "backup" && (step.at === "works" || (step.at === "name" ? step.backup : "why" in step && step.why.to === "backup"));
    if (step.at !== "work" || step.doing !== "reading") opened = (flow["before"][0] ?? step).at === "opened";
    rule("keys are only there as long as they're needed", held().every(({ name, thrownAway }) =>
      !thrownAway && (name === MAIN ? setUp : name === SPARE ? making() : opened ||
        (!waits && ((working && (mixed || atBring || about(atHand()[0]!).pick === about(name).pick)) || forMore(name))))));
    rule("and they're one passkey's at most", [MAIN, SPARE, ""].every((one) => held().filter(({ name }) => (one ? name === one : ![MAIN, SPARE].includes(name))).length <= 1));
    rule("a passkey window is only open while the page waits for it", step.at === "ask" || !windows().length);
    for (const { what } of windows()) rule("the page says whether it's to create one or to use it", step.at === "ask" && step.make === (what === "passkey: create"));
    if (step.at === "which" && step !== before && !unnoticed) rule("it knows whether they've had one before", step.known === known);
    if (step.at === "name" && step !== before) {
      rule("a new one isn't called what another one is, unless they say so", unnoticed || !taken.has(step.usual));
      [field, usual] = [step.name, step.usual];
    }

    // what came out
    const { files: file, backup } = flow["results"];
    if (result && !result.out) rule("what isn't saved stays, and the browser asks before the page goes", file && flow.unsaved && (at.includes("ready") || at.includes("work")));
    if (extra && !extra.out) rule("and nothing gets in the way of a new recovery file", backup && flow.unsaved && !flow.free && ["ready", "sure", "work"].includes(step.at));
    if (its || step.at === "ready" || step.at === "sure") {
      const there = flow["result"]!;
      rule("what's ready is really there", its && (there.blob as unknown as { of: string }).of === its.of);
      rule("it knows when there may be nothing in the place that was chosen", !!there.emptied === emptied.has(its!.of));
    }
    if (step.at === "ready" && its === result) rule("what's out makes room for the next one", !result?.out || !more);
    if (out) rule("and with none in line, it stays", step.at === "ready" || flow["n"] > n);
    if (step.at === "sure") rule("it doesn't ask whether to go without what's out", !its!.out);
    if (!at.includes("ready") && !at.includes("work")) rule("what's done with doesn't stay in memory", !file && !backup);
    if (result?.out !== false && extra?.out !== false && step.at !== "work" && !open.some(({ what }) => what.startsWith("save"))) rule("the browser doesn't ask for nothing", !flow.unsaved);

    // the recovery code
    if (step.at === "code") {
      rule("the code doesn't show when nobody waits for it", done !== "it's left, and comes back");
      rule("it's the last passkey's, or the one in the recovery file", step.code === (codeInIt ?? lastFile ?? lastLink ?? step.code));
    }
    if (step.at === "code") rule("it's only there for what's asked for", flow["goal"] === "code");
    if (step.at === "backup" || step.at === "bring") rule("it only comes up from the menu, or for a recovery file", flow["goal"] === "backup" || (step.at === "bring" && !!step.by));
    if (step !== before) asleep = false;
    if (step.at === "opened") rule("a recovery file that's open has its keys", asleep || held().some((one) => one.held));

    // what to do next
    if (flow.idle) rule("the page isn't loaded again while something is still to do", result?.out !== false && extra?.out !== false && !left.size && !flow.busy && !windows().length);
    if (flow.busy) rule("it's only busy with something", open.some(({ what }) => !what.startsWith("share")));
    else rule("there's always something to press", buttons().length || step.at === "start");
  };

  for (let steps = 10 + Math.floor(random() * 90); steps && !broken; steps--) {
    let chance = random() * chances;
    await step(things.find(([its]) => (chance -= its) < 0)![1]);
  }

  // From everywhere, there's a way to the end. Nothing goes wrong any more now.
  lucky = true;
  log.push("---");
  for (let presses = 0; flow!.step.at !== "start" && !broken; presses++) {
    rule("there's a way to the end", presses < 100);
    await step(() => {
      if (open[0]) return answer(open[0]);
      const { at } = flow.step, on = (at === "ready" && !itsResult(flow["goal"] === "backup" ? NEW : "").out) || at === "sure" || (canPrf && ["which", "name", "ask", "shutout"].includes(at));
      const button = buttons().find(({ does, main }) => (!on ? does === "skip" : at === "ready" ? does === "save" : main));
      press(button?.does ?? "close", button?.label ?? "Escape");
    });
  }
  return broken ? `sequence ${seed}: ${broken}\n${log.slice(MANY > 1 ? -40 : 0).join("\n")}` : null; // one alone shows all of it
}

test("nothing goes wrong, whatever happens in whatever order", async () => {
  const broken: string[] = [];
  for (let seed = FIRST; seed < FIRST + MANY && broken.length < 3; seed++) {
    const what = await play(seed);
    if (what) broken.push(what);
  }
  expect(broken.join("\n\n")).toBe("");
}, 600_000);
