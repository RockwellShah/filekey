import { afterAll, expect, spyOn, test } from "bun:test";
import { FileKeyError, Namespace, type DecodedShareKey } from "../src/index.js";
import type { BundleItem } from "../web/bundle.js";
import { Flow, type Action, type Keys, type Outside, type PublicSide } from "../web/flow.js";
import type { Saved } from "../web/save.js";
import { PasskeyWithoutPrf } from "../web/webauthn.js";
import { screenOf } from "../web/words.js";

// One box, played at random: files that are dropped at any time, every button that's there, and every answer that a browser can
// give, late ones too. flow.test.ts plays what people do, and this looks for what nobody thought of. After each step it checks
// what always has to be true.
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

/** A file's name says it all: which ones it was dropped with, what it is, and which passkey opens it. */
const about = (name: string) => {
  const [, pick, kind = "", by] = /^(\d+) (\w+)(?: by (\w+))?/.exec(name) ?? [];
  return { pick: Number(pick), kind, by };
};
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
  /** A browser that closes its passkey window when it's told to. Another one may answer all the same. */
  const obeys = maybe(0.6);
  /** At the end, everything works out. */
  let lucky = false;
  let clock = 1e6;

  const passkeys = ["A", "B"];
  /** The new ones whose recovery code has to be offered. "any": before 1.14, nobody noted which one it was. */
  const due = new Set<string>(maybe(0.15) ? ["any"] : []);
  const isDue = (id: string) => due.has(id) || due.has("any");
  const offered = (id: string) => { due.delete(id); due.delete("any"); };

  /** A passkey came into being after all. A page that was there before doesn't know that yet. */
  let unnoticed = false;
  const created = due.size ? [1] : [], names: string[] = [], marks = new Set<string>(due.size || maybe(0.5) ? ["used"] : []);
  let owed: string[] = [];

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
    return pick === about(name).pick && (kind === "locked" || (kind === "plain" && !apart.has(pick)));
  });

  /** What came from a passkey, and the file that it was asked for. */
  interface Given { of: string; name: string; key: Uint8Array; thrownAway: boolean }
  const given: Given[] = [];
  const held = () => given.filter(({ key }) => key.some(Boolean));
  /** The files whose passkey is at hand: it isn't asked for again, unless something comes in between. */
  let ready = 0;
  /** For how long nothing has happened. */
  let waited = 0;

  /** What came out, and hasn't been given up. `out`: it was saved or shared. */
  let result: { of: string; out: boolean } | null = null;
  /** The ones that have had a place chosen for them, and aren't known to be there. */
  const emptied = new Set<string>();
  const byWhom = new Map<string, string | undefined>();
  /** It has just been saved or shared. `more`: the passkey is still needed for the ones that came with it. */
  let out: { by?: string; as: string; more: boolean } | null = null;
  const takeOut = () => { const it = out; out = null; return it; };
  /** What it has to say about the file that has just gone wrong: one of these. */
  let why: string[] | null = null;
  let lastFile: string | undefined, lastLink: string | undefined, codeSince = 0;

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
      rule("a passkey is only for the files that were dropped together", about(its.name).pick === pick);
      rule("one that was tried on a file that didn't open doesn't encrypt what came with it", kind === "locked" || its.name === name || !apart.has(pick));
    } else rule("only somebody's link does without a passkey", guest && !keys);
    let it: Open;
    const done = new Promise<{ of: string }>((yes, no) => {
      it = ask(`work on ${names.join(" and ")}`, ({ off }) => {
        if (off) return no(refusal("AbortError"));
        const wrong = !guest && kind === "locked" && by !== its?.of;
        if (!wrong && (lucky || maybe(0.9))) {
          for (const name of names) left.delete(name);
          result = { of: name, out: false };
          byWhom.set(name, its?.of);
          lastFile = its?.of ?? lastFile;
          return yes({ of: name });
        }
        if (kind === "locked") didntOpen.add(name);
        ready = 0;
        const full = !wrong && maybe(0.5);
        why = wrong ? ["wrongPasskey"] : full ? ["noSpace"] : ["failed", "noSpace"];
        no(wrong ? new FileKeyError("another passkey", "decrypt_failed") : full ? new FileKeyError("full", "out_of_space") : new Error("strange"));
      }, onProgress);
    });
    return { done, cancel: () => void (it.off = true) };
  };
  const went = (name: string, as: string) => {
    log.push(`  ${as}`);
    if (as === "saved") emptied.delete(name);
    if (emptied.has(name)) return; // nobody knows whether a download worked, so it stays
    out = { by: byWhom.get(name), as, more: forMore(name) };
    result!.out = true;
  };

  const o: Outside = {
    touch,
    canPrf: () => soon("what the browser can do", canPrf || undefined),
    focused: () => soon("where the keyboard goes", lucky || maybe(0.85)),
    createPasskey: (_, signal) => passkey("create", signal, (yes, not, thrownAway) => {
      if (!lucky && maybe(0.3)) return not(no());
      unnoticed ||= thrownAway;
      const id = `N${passkeys.length - 1}`;
      log.push(`  ${id}`);
      passkeys.push(id);
      due.delete("any");
      due.add(id);
      yes({ id, descriptor: { type: "public-key", id: new ArrayBuffer(1) } });
    }),
    unlock: (signal, only) => {
      const link = flow["goal"] === "link", name = link ? "" : atHand()[0]!, { pick, kind, by } = about(name);
      rule("it's asked for once for what was dropped together", link || signal.aborted || pick !== ready || (kind === "plain" && apart.has(pick)));
      return passkey(link ? "for the link" : `for ${name}`, signal, (yes, not, thrownAway) => {
        if (!lucky && maybe(0.25)) return not(no());
        const of = only?.id ?? ((lucky && by) || oneOf(passkeys)), key = new Uint8Array(4).fill(1);
        log.push(`  ${of}`);
        given.push({ of, name, key, thrownAway });
        if (!thrownAway && link) lastLink = of;
        if (!thrownAway && !link) {
          ready = pick;
          if (didntOpen.has(name)) apart.add(pick);
        }
        yes({ id: of, masterPrk: key } as Keys);
      });
    },
    recoveryCode: (signal, mine) => {
      rule("the code has to be the last passkey's", signal.aborted || mine?.id === (lastFile ?? lastLink));
      return passkey("for the code", signal, (yes, not) => {
        if (!lucky && maybe(0.25)) return not(no());
        const id = mine && maybe(0.7) ? mine.id : oneOf(passkeys);
        log.push(`  ${id}`);
        codeSince = clock;
        yes(mine && mine.id !== id ? null : { code: id, of: { id } as PublicSide });
      });
    },
    linkOf: ({ id }) => id,
    kindOf: async (file) => {
      const { name } = file as File, { kind } = about(name);
      await soon(`a look at ${name}`, null);
      if (kind === "broken") throw new Error("it's gone");
      return kind === "locked" ? "ours" : kind === "unknown" ? "unknown" : "other";
    },
    encrypt: (parcel, to, onProgress) => {
      const { done, cancel } = work(parcel.items.map(({ file }) => file.name), "self" in to ? (to.self as Keys) : null, onProgress);
      return { result: done.then(({ of }) => ({ size: maybe(0.1) ? 1e9 : 1, of }) as unknown as Blob), cancel };
    },
    decrypt: (file, keys, onProgress) => {
      const { done, cancel } = work([(file as File).name], keys as Keys, onProgress);
      return { result: done.then(({ of }) => ({ blob: { size: 1, of } as unknown as Blob, metadata: { filename: of } }) as never), cancel };
    },
    saveFile: (blob, name, onProgress, signal, toDownloads) => new Promise<Saved>((yes, not) => {
      const { of } = blob as unknown as { of: string };
      rule("nothing goes to the downloads without being asked", toDownloads === (done === "download"));
      const it = ask(`save ${of}`, () => {
        // Even when it's called off, it may just have been done.
        const goes = lucky || toDownloads ? "well" : it.off && maybe(0.8) ? "halfway" : oneOf(["well", "well", "well", "well", "closed", "failed", "broke"]);
        const how = goes === "well" ? (toDownloads ? "handed" : lucky ? "saved" : oneOf(["saved", "handed"] as const)) : goes === "failed" ? "failed" : "cancelled";
        const gone = (goes === "halfway" || goes === "failed") && maybe(0.7);
        if (!late(it)) {
          waited = 0; // also if the window was only closed: somebody is there
          if (gone) emptied.add(of);
          if (goes === "well") went(of, how);
          if (gone || goes === "failed" || goes === "broke") [result!.out, ready] = [false, 0]; // also if it was saved there before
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
      created: () => created, addCreated: (at) => void created.push(at),
      names: () => names, addName: (name) => void names.push(name),
      owed: () => owed, setOwed: (ids) => void (owed = ids),
      has: (mark) => marks.has(mark), set: (mark, to) => void (to ? marks.add(mark) : marks.delete(mark)),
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
    if (does === "skip") for (const name of atHand()) left.delete(name);
    if (does === "skip" || does === "restart") result = null;
    if (does === "close") {
      why = null;
      if (flow.step.at === "ready" && flow.busy) { // they were asked where to save it, and may have chosen a place
        emptied.add(result!.of);
        [result!.out, ready] = [false, 0];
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
      const kind = oneOf(["plain", "plain", "plain", "locked", "locked", "locked", "unknown", "old", "broken"]);
      const path = `${pick} ${kind}${kind === "locked" ? ` by ${oneOf(passkeys)}` : ""} ${++files}${kind === "old" ? ".shared_filekey" : ".txt"}`;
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
    if (waited >= 5 * MINUTE) rule("keys don't wait for more than 5 minutes", !held().length);
    if (at === "code") rule("the code stays for 15 minutes, and no longer", (flow.step.at === "code") === (clock - codeSince < 15 * MINUTE));
  };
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
    [3, () => { if (flow.free && !guest) { const what = oneOf(["code", "link"]); press(what, `menu: ${what}`); } }],
    [3, wait],
    [2, () => press("close", "Escape")],
    [1, () => { toThePage("it's left, and comes back"); flow.leave(); rule("a page that's left has no keys", !held().length); rule("nor a passkey window", !windows().length); }],
    [1, () => { toThePage("it's frozen"); flow.forget(); rule("a page that's frozen has no keys", !held().length); }],
    [1, () => { if (!guest && !flow.busy && !flow.unsaved) { toThePage("the logo"); flow.reset(); lastFile = lastLink = undefined; } }],
    [1, () => { if (!flow.unsaved) { toThePage("it's loaded again"); visit(); } }],
  ];
  const chances = things.reduce((sum, [chance]) => sum + chance, 0);

  // ---- what has to be true ----

  const step = async (happens: () => void) => {
    const before = flow.step, moment = oneOf([0, 0, 500, 2000]);
    clock += moment;
    waited += moment;
    done = "";
    takeOut();
    happens();
    await settled();
    const gone = takeOut(), { step } = flow, at = [step, ...flow["before"]].map(({ at }) => at), more = flow["n"] + 1 < flow["jobs"].length;
    if (step !== before) {
      log.push(`= ${step.at}${"why" in step && "name" in step.why ? ` ${step.why.name}` : ""}${"what" in step ? `, ${step.what}` : ""}`);
      waited = 0;
    }
    if (at.includes("trouble")) ready = 0;
    if (result?.out && !at.some((at) => ["ready", "saved"].includes(at)) && !(step.at === "work" && ["reading", "saving"].includes(step.doing))) result = null; // it made room for something else
    if (done === "too late") rule("an answer that comes too late changes nothing", step === before);

    // files
    if (step.at !== "work" || step.doing !== "reading") {
      for (const name of reading) left.add(name);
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
      rule("it says which one of how many", step.place.n === flow["n"] + 1 && step.place.of === flow["jobs"].length);
      if ("why" in step) rule("but only where it's about a file", "name" in step.why);
    }

    // passkeys
    const working = open.some(({ what, off }) => what.startsWith("work") && !off);
    const waits = ["which", "ask", "shutout"].includes(step.at) && flow["goal"] === "files"; // so there can't be any for it
    rule("keys are only there as long as they're needed", held().every(({ name, thrownAway }) =>
      !thrownAway && !waits && ((working && about(atHand()[0]!).pick === about(name).pick) || forMore(name))));
    rule("and they're one passkey's at most", held().length <= 1);
    rule("a passkey window is only open while the page waits for it", step.at === "ask" || !windows().length);
    for (const { what } of windows()) rule("the page says whether it's to create one or to use it", step.at === "ask" && step.make === (what === "passkey: create"));
    if (step.at === "which" && step !== before && !unnoticed) rule("it knows whether they've had one before", step.known === (marks.has("used") || created.length > 0));

    // what came out
    if (result && !result.out) rule("what isn't saved stays, and the browser asks before the page goes", flow["result"] && flow.unsaved && (at.includes("ready") || at.includes("work")));
    if (step.at === "ready" || step.at === "sure") {
      rule("what's ready is really there", result && (flow["result"]!.blob as unknown as { of: string }).of === result.of);
      rule("it says when a file that it was to replace is gone", !!step.emptied === emptied.has(result!.of));
    }
    if (step.at === "ready") rule("what's out makes room for the next one", !result?.out || !more);
    if (step.at === "sure") rule("it doesn't ask whether to go without what's out", !result!.out);
    if (!at.some((at) => ["ready", "work", "saved"].includes(at))) rule("what's done with doesn't stay in memory", !flow["result"]);
    if (result?.out !== false && step.at !== "work" && !open.some(({ what }) => what.startsWith("save"))) rule("the browser doesn't ask for nothing", !flow.unsaved);

    // the recovery code
    if (step.at === "code") {
      rule("the code doesn't show when nobody waits for it", done !== "it's left, and comes back");
      rule("it's the last passkey's", step.code === (lastFile ?? lastLink ?? step.code));
      offered(step.code);
    }
    if (gone?.by && isDue(gone.by) && !gone.more) {
      rule("a new passkey's code is offered once its first files are out", step.at === "offer" && step.after?.more === more);
      offered(gone.by);
    } else rule("it's offered once, and for no other passkey", !gone || step.at !== "offer");

    // what to do next
    if (flow.idle) rule("the page isn't loaded again while something is still to do", result?.out !== false && !left.size && !flow.busy && !windows().length);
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
      const { at } = flow.step, on = (at === "ready" && !result!.out) || at === "sure" || (canPrf && ["which", "ask", "shutout"].includes(at));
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
