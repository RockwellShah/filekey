// One box, step by step: which step the box shows, and where each press, each file and each answer from the browser leads.
//
// There's no page in here. words.ts says what a step looks like, view.ts draws it, and app.ts hands in everything that
// reaches outside (the browser's passkey window, the encryption, saving), so the tests can play all of that.
import { FileKeyError, type DecodedShareKey, type Identity } from "../src/index.js";
import type { Progress } from "./blob-encrypt.js";
import type { BundleItem } from "./bundle.js";
import { BIG, parcelOf, type Decrypted, type Going, type Parcel } from "./crypt.js";
import { safeName, type Saved } from "./save.js";
import { PasskeyWithoutPrf } from "./webauthn.js";

/** What a passkey is asked for. */
export type Why = { to: "encrypt" | "decrypt"; name: string } | { to: "code" } | { to: "link" };
/** Which one it is when there are several files. */
export interface Place { n: number; of: number }
/** What came out: encrypted with your passkey, encrypted for whoever sent the link, or decrypted. */
export type Made = "encrypted" | "forThem" | "decrypted";

export type Trouble =
  | "wrongPasskey" | "oldFile" | "unknownFile" | "otherSite" | "noSpace" | "unreadable" | "failed"
  | "noPrf" | "newPasskeyNoPrf" | "passkeyNoPrf" | "otherPasskey" | "notCreated"
  | "noPasskeys" | "notSecure" | "badLink";

export type Step =
  | { at: "start" }
  | { at: "first" }
  /** The browser's passkey window is open. `press`: it only opens after a click, so there's a button. */
  | { at: "ask"; why: Why; make: boolean; press: boolean }
  | { at: "shutout"; why: Why }
  | { at: "work"; doing: "reading" | "encrypting" | "decrypting" | "saving"; name: string; done: number; total: number; place?: Place }
  | { at: "ready"; made: Made; name: string; place?: Place; send: boolean }
  | { at: "saved"; made: Made; name: string; how: Saved; many: boolean; keepOpen: boolean }
  | { at: "sent" }
  | { at: "offer"; keepOpen: boolean }
  | { at: "code"; code: string }
  | { at: "link"; link: string; send: boolean }
  /** How it works, and the list of what it works on. */
  | { at: "how" } | { at: "works" }
  | { at: "trouble"; what: Trouble; why: Why; place?: Place; passkey?: string; site?: string };

/** What a button does. The page takes care of the first ones itself. */
export type Action =
  | "files" | "folder" | "copy" | "sendLink" | "leave"
  | "use" | "other" | "create" | "save" | "again" | "send" | "retry" | "skip" | "code" | "link" | "how" | "works" | "close";

/** Everything outside this file. */
export interface Outside {
  /** Can the browser do what FileKey needs from passkeys? undefined: it doesn't say. */
  canPrf(): Promise<boolean | undefined>;
  /** Does the keyboard go to this page, or will it in a moment? If not, the browser turns a passkey down without asking. */
  focused(): Promise<boolean>;
  createPasskey(name: string, signal: AbortSignal): Promise<void>;
  unlock(signal: AbortSignal): Promise<Identity>;
  recoveryCode(signal: AbortSignal, inUse: Identity | null): Promise<{ code: string; identity: Identity } | null>;
  linkOf(identity: Identity): string;
  kindOf(file: Blob): Promise<"ours" | "unknown" | "other">;
  encrypt(parcel: Parcel, to: { self: Identity } | { link: DecodedShareKey }, onProgress: Progress): Going<Blob>;
  decrypt(file: Blob, identity: Identity, onProgress: Progress): Going<Decrypted>;
  saveFile(blob: Blob, name: string, onProgress: Progress, signal: AbortSignal): Promise<Saved>;
  canSend(blob: Blob, name: string): boolean;
  sendFile(blob: Blob, name: string): Promise<"sent" | "cancelled" | "failed">;
  canSendLink(): boolean;
  tooBigFor(bytes: number): Promise<boolean>;
  /** Where the first FileKey still is, for the files that only it can open. */
  oldSite: string;
  notes: Notes;
  now(): number;
}

/** What the browser remembers between visits. No keys, no names of files, nothing that opens anything. */
export interface Notes {
  /** When passkeys were created in this browser. */
  created(): number[];
  addCreated(at: number): void;
  /** "used": a passkey has worked here before. "recovery_acked": the recovery code was offered or shown. */
  has(note: "used" | "recovery_acked"): boolean;
  set(note: "used" | "recovery_acked"): void;
}

type Doable = { is: "encrypt"; parcel: Parcel } | { is: "decrypt"; file: File };
type Job = Doable | { is: "oldFile"; file: File } | { is: "unknownFile"; file: File };
interface Result { blob: Blob; name: string; made: Made; many: boolean }

/** Files that the first FileKey made have no FKEY header, only the name. That app still opens them, at v1.filekey.app. */
const OLD_NAME = /\.(shared[._])?filekey$/i;
/** An answer that comes this soon isn't the person's: the browser turned the passkey down without asking. */
const AT_ONCE = 700;

const day = (at: number) => {
  try {
    return new Date(at).toLocaleDateString(undefined, { month: "short", day: "numeric", year: "numeric" });
  } catch {
    return new Date(at).toISOString().slice(0, 10);
  }
};

export class Flow {
  step: Step;

  /** The keys of the passkey that's in use. They're only here, in memory, until the page closes. */
  private identity: Identity | null = null;
  private jobs: Job[] = [];
  private n = 0;
  private result: Result | null = null;
  /** What the passkey is wanted for: the files, or something from the menu. */
  private goal: "files" | "code" | "link" = "files";
  /** What's under something from the menu, or under one of the pages to read. It comes back after that. */
  private readonly before: Step[] = [];
  /** Goes up when something new begins, so that an answer to anything older is dropped. */
  private run = 0;
  /** Ends what's under way: closes the browser's window, stops the encryption, gives up saving. */
  private stop: (() => void) | null = null;
  private saving = false;
  private readonly zipNames = new Set<string>();

  /**
   * `link`: whose link opened this page. Then files are encrypted for them, without a passkey.
   * `home`: what it starts with and comes back to. If that's a trouble, such as a browser without passkeys, then that's it.
   */
  constructor(
    private readonly o: Outside,
    private readonly link: DecodedShareKey | null,
    private readonly changed: () => void,
    private readonly home: Step = { at: "start" },
  ) {
    this.step = home;
  }

  /** Something is under way. */
  get busy(): boolean {
    return this.saving || this.step.at === "work" || (this.step.at === "ask" && !this.step.press);
  }

  /** There's room for new files, or for something from the menu. */
  get free(): boolean {
    return !this.busy && this.home.at === "start";
  }

  /** There's a result that hasn't been saved, or one is being made. */
  get unsaved(): boolean {
    return this.busy || [this.step, ...this.before].some((step) => step.at === "ready");
  }

  // ---- what the person does ----

  /** Files or folders were dropped or chosen. */
  async add(collecting: Promise<BundleItem[]>): Promise<void> {
    if (!this.free) {
      collecting.catch(() => {});
      return;
    }
    const before = this.step;
    const run = this.begin(() => this.show(before)); // stopping it leaves everything as it was
    this.show({ at: "work", doing: "reading", name: "", done: 0, total: 0 });
    let jobs: Job[];
    try {
      const items = await collecting;
      if (run !== this.run) return;
      if (!items.length) return this.close(); // a piece of text was dropped, say
      jobs = await this.sort(items);
    } catch (e) {
      if (run !== this.run) return;
      console.error("FileKey: these files couldn't be read.", e);
      this.stop = null;
      this.startOver();
      return this.show({ at: "trouble", what: "unreadable", why: { to: "encrypt", name: "" } });
    }
    if (run !== this.run) return;
    this.stop = null;
    this.startOver();
    this.jobs = jobs;
    this.go();
  }

  act(action: Action): void {
    const { step } = this;
    if (action === "close") return this.close();
    if (this.busy) return;
    switch (action) {
      case "use": return void this.usePasskey(true);
      case "other":
        this.identity?.masterPrk?.fill(0);
        this.identity = null;
        return void this.usePasskey(true);
      case "create": return void this.createPasskey();
      case "save": case "again": return void this.save();
      case "send": return void this.send();
      case "retry": return this.go();
      case "skip": return this.next();
      case "code": case "link": return this.free ? this.aside(action) : undefined;
      case "how": case "works":
        if (step.at === action) return;
        this.before.push(step);
        return this.show({ at: action });
    }
  }

  /** The X, Done, Not Now, and Escape. */
  close(): void {
    const { step } = this;
    const reading = step.at === "how" || step.at === "works";
    if (step === this.home) return;
    if (step.at === "work" && step.doing === "saving") return this.stop?.(); // and then save() shows the result again
    this.begin();
    if (step.at === "work" && step.doing === "reading") return; // what was there before is back
    if (reading || this.goal !== "files") {
      if (!reading) this.goal = "files";
      const before = this.before.pop();
      if (before && before !== this.home) return this.show(before);
    }
    this.restart();
  }

  /** Forgets the files, and shows what the page starts with. The passkey that's in use stays in use. */
  restart(): void {
    this.begin();
    this.startOver();
    this.show(this.home);
  }

  // ---- files ----

  private get job(): Job {
    return this.jobs[this.n]!;
  }

  private get place(): Place {
    return { n: this.n + 1, of: this.jobs.length };
  }

  private get why(): Why {
    if (this.goal !== "files") return { to: this.goal };
    const { job } = this;
    return { to: job.is === "encrypt" ? "encrypt" : "decrypt", name: this.nameOf(job) };
  }

  private nameOf(job: Job): string {
    return safeName(job.is === "encrypt" ? job.parcel.shown : job.file.name);
  }

  /** FileKey's own files are decrypted one by one. Everything else is encrypted, together. */
  private async sort(items: BundleItem[]): Promise<Job[]> {
    const jobs: Job[] = [], rest: BundleItem[] = [];
    for (const item of items) {
      const kind = this.link || item.fromFolder ? "other" : await this.o.kindOf(item.file);
      if (kind === "ours") jobs.push({ is: "decrypt", file: item.file });
      else if (kind === "unknown") jobs.push({ is: "unknownFile", file: item.file });
      else if (!this.link && !item.fromFolder && OLD_NAME.test(item.file.name)) jobs.push({ is: "oldFile", file: item.file });
      else rest.push(item);
    }
    if (rest.length) jobs.push({ is: "encrypt", parcel: parcelOf(rest, this.zipNames) });
    return jobs;
  }

  /** The file that's next in line. */
  private go(): void {
    const { job } = this;
    if (job.is === "oldFile") return this.trouble("oldFile", { site: this.o.oldSite });
    if (job.is === "unknownFile") return this.trouble("unknownFile");
    if (this.link || this.identity) return void this.work(job);
    // Someone who has never used a passkey here may not have one. A locked file, though, always comes from a passkey.
    if (job.is === "encrypt" && !this.known) return this.show({ at: "first" });
    void this.usePasskey(false);
  }

  private next(): void {
    this.result = null;
    if (this.n + 1 < this.jobs.length) {
      this.n++;
      this.go();
    } else this.close();
  }

  private async work(job: Doable): Promise<void> {
    const run = this.begin();
    const { place } = this;
    const total = job.is === "encrypt" ? job.parcel.size : job.file.size;
    this.show({ at: "work", doing: job.is === "encrypt" ? "encrypting" : "decrypting", name: this.nameOf(job), done: 0, total, place });
    const onProgress = this.progress(run);
    try {
      if (job.is === "encrypt") {
        const { parcel } = job;
        const made: Made = this.link ? "forThem" : "encrypted";
        const going = this.o.encrypt(parcel, this.link ? { link: this.link } : { self: this.identity! }, onProgress);
        this.stop = going.cancel;
        const blob = await going.result;
        if (run !== this.run) return;
        this.result = { blob, made, name: safeName(`${parcel.name}${this.link ? ".shared" : ""}.filekey`), many: parcel.zip };
      } else {
        const going = this.o.decrypt(job.file, this.identity!, onProgress);
        this.stop = going.cancel;
        const { blob, metadata } = await going.result;
        if (run !== this.run) return;
        this.result = { blob, made: "decrypted", name: safeName(metadata.filename), many: false };
      }
    } catch (e) {
      if (run !== this.run) return;
      this.stop = null;
      console.error("FileKey: this file didn't work out.", e);
      const what = await this.reason(e as Error, job, total);
      return run === this.run ? this.trouble(what) : undefined;
    }
    this.stop = null;
    const { name, made, blob } = this.result;
    this.show({ at: "ready", made, name, place, send: made === "forThem" && this.o.canSend(blob, name) });
  }

  private async reason(e: Error, job: Job, size: number): Promise<Trouble> {
    const code = e instanceof FileKeyError ? e.code : "";
    if (code === "out_of_space") return "noSpace";
    if (code && job.is === "decrypt") return code === "wrong_namespace" ? "otherSite" : "wrongPasskey";
    if (e.name === "NotReadableError" || e.name === "NotFoundError") return "unreadable";
    return (await this.o.tooBigFor(size * 2)) ? "noSpace" : "failed";
  }

  private async save(): Promise<void> {
    const { result, step } = this;
    if (!result) return;
    const { run } = this;
    const quit = new AbortController();
    this.saving = true;
    this.stop = () => quit.abort();
    let how: Saved;
    try {
      how = await this.o.saveFile(result.blob, result.name, (done, total) => {
        if (run === this.run) this.show({ at: "work", doing: "saving", name: result.name, done, total });
      }, quit.signal);
    } finally {
      this.saving = false;
      if (run === this.run) this.stop = null;
    }
    if (run !== this.run) return;
    if (how === "cancelled") return this.show(step);
    if (this.n + 1 < this.jobs.length) return this.next();
    const keepOpen = how === "handed" && result.blob.size >= BIG; // the browser may still be at it for a while
    if (step.at === "ready" && result.made !== "forThem" && this.offersCode()) return this.show({ at: "offer", keepOpen });
    this.show({ at: "saved", made: result.made, name: result.name, how, many: result.many, keepOpen });
  }

  private async send(): Promise<void> {
    const { result, run } = this;
    if (!result) return;
    this.saving = true;
    const how = await this.o.sendFile(result.blob, result.name).finally(() => (this.saving = false));
    if (run !== this.run) return;
    if (how === "sent") this.show({ at: "sent" });
    else if (how === "failed") void this.save(); // it can still be sent from there
  }

  // ---- passkeys ----

  /** There's a passkey, as far as this browser remembers. */
  private get known(): boolean {
    return this.o.notes.has("used") || this.o.notes.created().length > 0;
  }

  private async createPasskey(): Promise<void> {
    const before = this.step, { why } = this;
    // The first one here is just "FileKey". Later ones get a date, so that they can be told apart in the browser's window.
    const name = this.known ? `FileKey · ${day(this.o.now())}` : "FileKey";
    const quit = new AbortController();
    const run = this.begin(() => quit.abort());
    this.show({ at: "ask", why, make: true, press: false });
    try {
      // If the browser can't do it at all, don't leave a passkey behind that's good for nothing.
      if ((await this.o.canPrf()) === false) throw new NoPrf();
      if (run !== this.run) return;
      await this.o.createPasskey(name, quit.signal);
      this.o.notes.addCreated(this.o.now());
    } catch (e) {
      if (run !== this.run) return;
      this.stop = null;
      if (e instanceof NoPrf) return this.trouble("noPrf");
      if (e instanceof PasskeyWithoutPrf) return this.trouble("newPasskeyNoPrf", { passkey: name });
      if (turnedDown(e)) return this.show(before);
      console.error("FileKey: the passkey couldn't be created.", e);
      return this.trouble("notCreated");
    }
    if (run !== this.run) return;
    this.stop = null;
    // Creating it isn't using it: the key that encrypts comes from signing in with it.
    await this.usePasskey(false);
  }

  /** `clicked`: the person has just clicked for it. Without a click, the browser may turn it down before it asks anything. */
  private async usePasskey(clicked: boolean): Promise<void> {
    const { goal, why } = this;
    const quit = new AbortController();
    const run = this.begin(() => quit.abort());
    const askToPress = () => {
      this.stop = null;
      this.show({ at: "ask", why, make: false, press: true });
    };
    this.show({ at: "ask", why, make: false, press: false });
    // Dropped from another window, which is still the one in front.
    if (!clicked && !(await this.o.focused())) return run === this.run ? askToPress() : undefined;
    if (run !== this.run) return;
    let code = "";
    let asked = 0;
    try {
      if ((await this.o.canPrf()) === false) throw new NoPrf();
      if (run !== this.run) return;
      asked = this.o.now();
      if (goal === "code") {
        const got = await this.o.recoveryCode(quit.signal, this.identity);
        if (run !== this.run) {
          if (got && got.identity !== this.identity) got.identity.masterPrk?.fill(0);
          return;
        }
        if (!got) return this.trouble("otherPasskey");
        ({ code, identity: this.identity } = got);
        this.o.notes.set("recovery_acked");
      } else {
        const identity = await this.o.unlock(quit.signal);
        if (run !== this.run) return void identity.masterPrk?.fill(0);
        this.identity = identity;
      }
      this.o.notes.set("used");
    } catch (e) {
      if (run !== this.run) return;
      this.stop = null;
      if (e instanceof NoPrf) return this.trouble("noPrf");
      if (e instanceof PasskeyWithoutPrf) return this.trouble("passkeyNoPrf");
      if (!turnedDown(e)) {
        console.error("FileKey: the passkey couldn't be used.", e);
        return this.show({ at: "shutout", why });
      }
      if (!clicked && this.o.now() - asked < AT_ONCE) return askToPress();
      if (goal === "code") return this.close();
      // Someone who said that they've used FileKey before may find that they haven't.
      return this.show(goal === "link" || this.job.is === "encrypt" ? (this.known ? { at: "shutout", why } : { at: "first" }) : { at: "shutout", why });
    }
    this.stop = null;
    if (goal === "code") {
      if (this.before[0]?.at === "offer") this.before[0] = this.home; // it's been taken up
      this.show({ at: "code", code });
    } else if (goal === "link") this.showLink();
    else this.go();
  }

  /** Something from the menu. It leaves the files as they are, and what the box showed comes back afterwards. */
  private aside(goal: "code" | "link"): void {
    if (this.before.length) this.before.length = 1; // it takes the place of another one
    else this.before.push(this.step);
    this.begin();
    this.goal = goal;
    if (goal === "link" && this.identity) this.showLink();
    else if (!this.identity && !this.known) this.show({ at: "first" });
    else void this.usePasskey(true);
  }

  private showLink(): void {
    this.show({ at: "link", link: this.o.linkOf(this.identity!), send: this.o.canSendLink() });
  }

  /** Once, after the first file saved in a browser where a passkey was created, unless they've had the code already. */
  private offersCode(): boolean {
    const { notes } = this.o;
    if (notes.has("recovery_acked") || !notes.created().length) return false;
    notes.set("recovery_acked");
    return true;
  }

  // ---- the rest ----

  private show(step: Step): void {
    this.step = step;
    this.changed();
  }

  private trouble(what: Trouble, more: { passkey?: string; site?: string } = {}): void {
    const files = this.goal === "files" && this.jobs.length > 0;
    this.show({ at: "trouble", what, why: this.why, place: files ? this.place : undefined, ...more });
  }

  private progress(run: number): Progress {
    return (done, total) => {
      if (run === this.run && this.step.at === "work") this.show({ ...this.step, done, total });
    };
  }

  /** Ends what's under way and begins something new. `stop` ends that in turn. */
  private begin(stop: (() => void) | null = null): number {
    const before = this.stop;
    this.stop = stop;
    this.run++;
    before?.();
    return this.run;
  }

  private startOver(): void {
    this.jobs = [];
    this.n = 0;
    this.result = null;
    this.goal = "files";
    this.before.length = 0;
  }
}

class NoPrf extends Error {}

/** The browser says no in the same way whether the person cancelled, took too long, or was never asked. */
const turnedDown = (e: unknown) => ["NotAllowedError", "AbortError"].includes((e as Error)?.name);
