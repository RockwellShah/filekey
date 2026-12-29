// One box, step by step: which step the box shows, and where each press, each file and each answer from the browser leads.
//
// There's no page in here. words.ts says what a step looks like, view.ts draws it, and app.ts hands in everything that
// reaches outside (the browser's passkey window, the encryption, saving), so the tests can play all of that.
import { FileKeyError, HEADER_LEN, type DecodedShareKey, type Identity } from "../src/index.js";
import type { Progress } from "./blob-encrypt.js";
import type { BundleItem } from "./bundle.js";
import { BIG, freeName, parcelOf, type Decrypted, type Going, type Parcel } from "./crypt.js";
import { downloadTime, safeName, stripBidi, type Saved } from "./save.js";
import { PasskeyWithoutPrf, type NewPasskey } from "./webauthn.js";

/** What a passkey is asked for. */
export type Why = { to: "encrypt" | "decrypt"; name: string } | { to: "code" } | { to: "link" };
/** Which one it is when there are several files. */
export interface Place { n: number; of: number }
/** What comes from a passkey: its keys, and what the browser calls it. */
export type Keys = Identity & { id: string };
/** A passkey's public side. It isn't secret, and it's enough to tell one passkey from another. */
export type PublicSide = Pick<Keys, "staticPkRaw" | "namespace" | "id">;
/** What came out: encrypted with your passkey, encrypted for whoever sent the link, or decrypted. */
export type Made = "encrypted" | "forThem" | "decrypted";

export type Trouble =
  | "wrongPasskey" | "oldFile" | "unknownFile" | "otherSite" | "noSpace" | "unreadable" | "failed"
  | "noPrf" | "passkeyNoPrf" | "otherPasskey" | "notCreated"
  | "noPasskeys" | "notSecure" | "badLink";

export type Step =
  /** `keepOpen`: the browser may still be busy with a big download from this page. */
  | { at: "start"; keepOpen?: boolean }
  /** With a new passkey, or with one that they have? `known`: one has been created or used here before. */
  | { at: "which"; why: Why; known: boolean; place?: Place }
  /**
   * The browser's passkey window is open. `press`: it may not open without a click, so there's a button. `only`: it's for the
   * passkey that has just been created.
   */
  | { at: "ask"; why: Why; make: boolean; press: boolean; only?: NewPasskey; place?: Place }
  | { at: "shutout"; why: Why; only?: NewPasskey; place?: Place }
  | { at: "work"; doing: "reading" | "encrypting" | "decrypting" | "saving"; name: string; done: number; total: number; place?: Place }
  /**
   * It stays there once it has been saved or shared. `send`: it can also be shared, with another app or a device nearby. `failed`:
   * what has just been tried, and didn't work. `emptied`: it isn't in the place that was chosen for it, and whatever was there
   * before is gone.
   */
  | { at: "ready"; made: Made; name: string; place?: Place; send: boolean; failed?: "save" | "send"; emptied?: boolean; keepOpen?: boolean }
  /** They want to start over, and what's ready hasn't been saved. */
  | { at: "sure"; made: Made; name: string; place?: Place; emptied?: boolean }
  /** Somebody's link opened this page, and what was encrypted for them has been saved. */
  | { at: "saved"; how: How; keepOpen: boolean }
  /**
   * What the recovery code is for. `after`: it comes up by itself, once a new passkey's first file has been saved or shared like
   * this. `more`: there are more files in line.
   */
  | { at: "offer"; after?: { how: How | "sent"; keepOpen: boolean; more: boolean } }
  /** `several`: there may be more than one passkey, and each has its own code. */
  | { at: "code"; code: string; several: boolean }
  | { at: "link"; link: string; send: boolean }
  /** How it works, and the list of what it works on. */
  | { at: "how" } | { at: "works" }
  /** `over`: closing it brings back what's under it. `file`: which one it is, where it isn't the one in line. */
  | { at: "trouble"; what: Trouble; why: Why; over?: boolean; place?: Place; keepOpen?: boolean; file?: string; site?: string };
type How = Exclude<Saved["how"], "cancelled" | "failed">;

/** What a button does. The page takes care of the first ones itself. */
export type Action =
  | "files" | "folder" | "copy" | "sendLink" | "leave"
  | "use" | "other" | "create" | "save" | "download" | "send" | "retry" | "skip" | "code" | "link" | "how" | "works" | "close" | "restart";

/** Everything outside this file. */
export interface Outside {
  /** Can the browser do what FileKey needs from passkeys? undefined: it doesn't say. */
  canPrf(): Promise<boolean | undefined>;
  /**
   * A phone or a tablet. When a file has been chosen there, most browsers only let the page use a passkey after another tap,
   * because until then it doesn't have the focus.
   */
  touch: boolean;
  /** Does the keyboard go to this page, or will it in a moment? If not, the browser turns a passkey down without asking. */
  focused(): Promise<boolean>;
  createPasskey(name: string, signal: AbortSignal): Promise<NewPasskey>;
  /** `only`: no other passkey than this one will do. */
  unlock(signal: AbortSignal, only?: NewPasskey): Promise<Keys>;
  /** `of`: which passkey it belongs to. null: it's another one than `mine`. */
  recoveryCode(signal: AbortSignal, mine: PublicSide | null): Promise<{ code: string; of: PublicSide } | null>;
  linkOf(passkey: PublicSide): string;
  kindOf(file: Blob): Promise<"ours" | "unknown" | "other">;
  encrypt(parcel: Parcel, to: { self: Identity } | { link: DecodedShareKey }, onProgress: Progress): Going<Blob>;
  decrypt(file: Blob, identity: Identity, onProgress: Progress): Going<Decrypted>;
  /** `toDownloads`: it doesn't ask where to. */
  saveFile(blob: Blob, name: string, onProgress: Progress, signal: AbortSignal, toDownloads: boolean): Promise<Saved>;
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
  /** What they're called, also the ones that turned out not to encrypt. */
  names(): string[];
  addName(name: string): void;
  /** The new ones whose recovery code hasn't been offered yet. Before 1.14, only "recovery_acked" said that there's one. */
  owed(): string[];
  setOwed(ids: string[]): void;
  /** "used": a passkey has worked here before. "recovery_acked": there's no recovery code left to offer. */
  has(note: "used" | "recovery_acked"): boolean;
  set(note: "used" | "recovery_acked", to: boolean): void;
}

/** `pick`: files that were dropped or chosen together have the same number. The passkey is asked for once for all of them. */
type InLine = { pick: number };
type Doable = InLine & ({ is: "encrypt"; parcel: Parcel } | { is: "decrypt"; file: File });
type Job = Doable | (InLine & { is: "oldFile" | "unknownFile" | "unreadable"; file: File });
/**
 * `bundle`: the .zip that went into it, if it's one. `out`: it has been saved, downloaded or shared, so nothing is lost without
 * this one. `handed`: when it was last downloaded. `emptied`: a place was chosen for it, and it isn't there. What was there before
 * is gone, so a download won't do: the browser doesn't say whether that worked.
 */
interface Result { blob: Blob; name: string; made: Made; bundle?: string; out?: boolean; handed?: number; emptied?: boolean }

/** Files that the first FileKey made have no FKEY header, only the name. That app still opens them, at v1.filekey.app. */
const OLD_NAME = /\.(shared[._])?filekey$/i;
/** An answer that comes this soon isn't the person's: the browser turned the passkey down without asking. */
const AT_ONCE = 700;
/** Between two files, the keys don't wait any longer than this: by then it may be somebody else at the computer. */
const PAUSE = 5 * 60_000;
/** Nor does a recovery code stay on the page forever. It takes a while to write one down, though. */
const CODE_STAYS = 15 * 60_000;
/** Where the browser downloads at once, a double click would do that twice. */
const TWICE = 1000;
/** The device's share sheet takes a moment to come. Until then, pressing the button once more is only impatience. */
const IMPATIENCE = 3000;

const publicSide = ({ staticPkRaw, namespace, id }: Keys): PublicSide => ({ staticPkRaw, namespace, id });
/** Overwrites what can be overwritten. The key pair is the browser's own, which clears it once nobody has it any more. */
const wipe = ({ masterPrk }: Identity) => void masterPrk?.fill(0);

/** In these, the files are waiting for a passkey. */
const waiting = (step: Step) =>
  ["which", "ask", "shutout"].includes(step.at) ||
  (step.at === "trouble" && ["noPrf", "passkeyNoPrf", "notCreated"].includes(step.what));

/** The date, with the time of day if one isn't enough. */
const day = (at: number, time = false) => {
  try {
    return new Date(at).toLocaleString(undefined, { month: "short", day: "numeric", year: "numeric", ...(time && { hour: "numeric", minute: "2-digit" }) });
  } catch {
    return new Date(at).toISOString().slice(0, time ? 16 : 10).replace("T", " ");
  }
};

export class Flow {
  step: Step;

  /**
   * The passkey is asked for every time, and what comes from it is only for the files that were dropped or chosen together. The
   * keys are only here, in memory, and they go as soon as the last of these files has been encrypted or decrypted, which is
   * before it's saved. They also go when it's cancelled, when something doesn't work out, and when nothing happens for a while
   * between two files. (A link and a recovery code are jobs of their own. Their keys don't get here at all.)
   */
  private keys: Keys | null = null;
  /** Which files they're for. */
  private keysFor = 0;
  private picks = 0;
  /** When something happened last. */
  private stirred = 0;
  /** Since when the recovery code has been on the page. */
  private codeSince = 0;
  /**
   * The passkey that the recovery code has to come from: the last one that a file here came out right with. As long as there's
   * none, it's the one that the last link was made with. They're still known when their keys are gone.
   */
  private mine: { file?: PublicSide; link?: PublicSide } = {};
  /** The file at hand hasn't opened with a passkey that was tried on it. */
  private tried = false;
  private jobs: Job[] = [];
  private n = 0;
  private result: Result | null = null;
  /** Until when the browser may be busy with a big download. */
  private downloads = 0;
  /** What the passkey is wanted for: the files, or something from the menu. */
  private goal: "files" | "code" | "link" = "files";
  /**
   * What's under the box's step: the files' own step under something from the menu, either of them under the list of what works,
   * and a result under the question whether to start over without it.
   */
  private readonly before: Step[] = [];
  /** Goes up when something new begins, so that an answer to anything older is dropped. */
  private run = 0;
  /** Ends what's under way: closes the browser's window, stops the encryption, gives up saving. */
  private stop: (() => void) | null = null;
  /** The run that's saving, and the one that's sharing. They don't count any more once another one has begun. */
  private saving = -1;
  private sharing = { run: -1, since: 0 };
  /** What the .zip bundles from this visit are called. */
  private readonly bundles = new Set<string>();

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

  /** Something is under way. Sharing doesn't count: the device's share sheet can stay open for long, or never answer. */
  get busy(): boolean {
    return this.saving === this.run || this.step.at === "work" || (this.step.at === "ask" && !this.step.press);
  }

  /** There's room for new files, or for something from the menu. */
  get free(): boolean {
    return !this.busy && this.home.at === "start";
  }

  /** There's a result that isn't out yet, or one is being made. It may also be on its way to where it's saved once more. */
  get unsaved(): boolean {
    return this.saving === this.run || this.step.at === "work" || (!!this.result && !this.result.out);
  }

  /** The browser may still need this page for a big download. It doesn't say when it's done, so this is a guess. */
  private get downloading(): boolean {
    return this.o.now() < this.downloads;
  }

  /** The page could be loaded again now, and nothing would be gone. */
  get idle(): boolean {
    return ["start", "ready", "saved"].includes(this.step.at) && !this.busy && !this.unsaved && !this.downloading;
  }

  // ---- what the person does ----

  /**
   * Files or folders were dropped or chosen. They come after the ones that are still in line, so nothing gets lost. If there's
   * only one that's out already, they take its place.
   */
  async add(collecting: Promise<BundleItem[]>): Promise<void> {
    if (!this.free) {
      collecting.catch(() => {});
      return;
    }
    const before = this.step;
    const run = this.begin(() => { // stopping it leaves everything as it was
      this.show(before);
      this.tick();
    });
    this.show({ at: "work", doing: "reading", name: "", done: 0, total: 0 });
    let jobs: Job[] | null = null;
    try {
      const items = await collecting;
      if (run !== this.run) return;
      if (!items.length) return this.close(); // a piece of text was dropped, say
      jobs = await this.sort(items);
    } catch (e) {
      console.error("FileKey: these files couldn't be read.", e);
    }
    if (run !== this.run) return;
    this.stop = null;
    // Something from the menu is done with now. What counts is the files' own step under it.
    const own = this.before[0] ?? before;
    this.before.length = 0;
    this.goal = "files";
    if (!jobs) {
      this.before.push(own);
      return this.show({ at: "trouble", what: "unreadable", why: { to: "encrypt", name: "" }, over: true, keepOpen: this.downloading });
    }
    if ((own.at === "ready" && !this.result!.out) || waiting(own) || this.more) {
      this.jobs.push(...jobs);
      return this.resume(own);
    }
    this.startOver();
    this.jobs = jobs;
    this.go();
  }

  act(action: Action): void {
    const { step } = this;
    if (action !== "close" && this.busy) return;
    this.stir();
    switch (action) {
      case "close": return this.close();
      case "use": return void this.usePasskey(true, "only" in step ? step.only : undefined);
      case "other":
        // A new one may do as well, but it's no help with what an old one encrypted.
        return ["encrypt", "link"].includes(this.why.to) ? this.askWhich() : void this.usePasskey(true);
      case "create": return void this.createPasskey();
      case "save": case "download":
        if (step.at === "sure") this.resume(this.before.pop()!); // whatever comes of it, that question is done with
        return void this.save(action === "download");
      case "send": return void this.send();
      case "retry": return this.go();
      case "skip":
        this.begin(); // the browser's window for this file may still be on its way, and mustn't answer for the next one
        return this.next();
      case "code": case "link": return this.free ? this.aside(action) : undefined;
      case "how": case "works":
        this.before.push(step);
        return this.show({ at: action });
      case "restart": return this.restart();
    }
  }

  /** The X, Done, Not Now, and Escape. */
  close(): void {
    const { step } = this;
    if (this.isHome(step)) return;
    if (step.at === "ready") {
      const result = this.result!;
      if (this.saving === this.run) { // by now, a place may have been chosen, on a disk that doesn't answer
        [result.emptied, result.out] = [true, false];
        this.forget();
      }
      this.begin(); // ends that
      if (result.out) return this.restart();
      this.before.push(step);
      const { made, name, place } = step;
      return this.show({ at: "sure", made, name, place, emptied: result.emptied });
    }
    if (this.saving === this.run) {
      if (step.at === "work") this.stop?.(); // and then save() shows the result again
      // Otherwise the browser is asking where to save it once more. It empties a file as soon as that's chosen to be replaced,
      // before the page gets to know, so giving up now could take away what was saved before.
      return;
    }
    this.begin();
    if (step.at === "work" && step.doing === "reading") return; // what was there before is back
    const under = this.before.pop();
    if (!under || this.isHome(under)) return this.restart();
    if (step.at !== "works") this.goal = "files"; // something from the menu is done with
    if (this.goal === "files") this.resume(under);
    else this.show(under);
  }

  /** Forgets the files, and shows what the page starts with. */
  restart(): void {
    this.begin();
    this.startOver();
    this.show(this.home.at === "start" && this.downloading ? { at: "start", keepOpen: true } : this.home);
  }

  /** The page calls this now and then, for what doesn't stay for long. A recovery code goes back to the button that shows it. */
  tick(): void {
    this.lapse();
    if (this.step.at === "code" && this.o.now() - this.codeSince >= CODE_STAYS) this.show({ at: "offer" });
  }

  /** Wipes the keys. The page calls this when it's frozen: no timer runs then, and it may come back later as it was. */
  forget(): void {
    if (this.keys) wipe(this.keys);
    this.keys = null;
  }

  /**
   * The page was left for another one, and the browser may bring it back as it was. A recovery code isn't there any more then. And
   * if the passkey was just being asked for, that's off, as if they had closed the browser's window.
   */
  leave(): void {
    this.forget();
    if (this.step.at === "ask") this.stop?.();
    this.codeSince = -Infinity;
    this.tick();
  }

  /** As if the page had just been opened. It doesn't know any more which passkey was used here, either. */
  reset(): void {
    this.mine = {};
    this.restart();
  }

  private isHome(step: Step): boolean {
    return step === this.home || step.at === "start";
  }

  // ---- files ----

  private get job(): Job {
    return this.jobs[this.n]!;
  }

  private get place(): Place {
    return { n: this.n + 1, of: this.jobs.length };
  }

  /** The same, if it's about a file, and not about something from the menu. */
  private get placeOfFile(): Place | undefined {
    return this.goal === "files" ? this.place : undefined;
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
    const jobs: Job[] = [], rest: BundleItem[] = [], pick = ++this.picks;
    for (const item of items) {
      const { file } = item;
      if (item.unreadable) {
        jobs.push({ is: "unreadable", file, pick });
        continue;
      }
      if (item.fromFolder) {
        rest.push(item);
        continue;
      }
      const kind = await this.o.kindOf(file).catch((e) => {
        console.error("FileKey: this file couldn't be read.", e);
        return "unreadable" as const;
      });
      if (kind === "unreadable") jobs.push({ is: "unreadable", file, pick });
      else if (this.link) rest.push(item);
      else if (kind === "ours") jobs.push({ is: "decrypt", file, pick });
      else if (kind === "unknown") jobs.push({ is: "unknownFile", file, pick });
      // One that's this short was never finished, whoever began it.
      else if (OLD_NAME.test(file.name)) jobs.push({ is: file.size < HEADER_LEN ? "unknownFile" : "oldFile", file, pick });
      else rest.push(item);
    }
    if (rest.length) jobs.push({ is: "encrypt", parcel: parcelOf(rest), pick });
    return jobs;
  }

  /** The file that's next in line. */
  private go(): void {
    this.stir();
    const { job } = this;
    if (job.pick !== this.keysFor) this.forget(); // they're never for anything else than what they were asked for
    if (job.is !== "encrypt" && job.is !== "decrypt") return this.trouble(job.is);
    if (this.link || this.keys) return void this.work(job);
    // Someone who has never used a passkey here may not have one. And where it takes a tap anyway, they can say which one it
    // should be. A locked file, though, always comes from a passkey that they have.
    if (job.is === "encrypt" && (!this.known || this.o.touch)) return this.askWhich();
    void this.usePasskey(false);
  }

  /** Back to the files' own step. */
  private resume(own: Step): void {
    if (own.at === "which") return this.askWhich(); // a passkey may have been created in the meantime
    if (own.at === "ready") return this.result!.out && this.more ? this.next() : this.show(this.ready(own.failed));
    this.show("place" in own ? { ...own, place: this.place } : own); // and more files may have joined
  }

  private next(): void {
    this.result = null;
    if (!this.more) return this.restart();
    this.n++;
    this.tried = false;
    this.go();
  }

  private async work(job: Doable): Promise<void> {
    const run = this.begin();
    const { link, keys } = this;
    const total = job.is === "encrypt" ? job.parcel.size : job.file.size;
    this.show({ at: "work", doing: job.is === "encrypt" ? "encrypting" : "decrypting", name: this.nameOf(job), done: 0, total, place: this.place });
    const onProgress = this.progress(run);
    let result: Result;
    try {
      if (job.is === "encrypt") {
        const parcel = { ...job.parcel, name: freeName(job.parcel, this.bundles) };
        const going = this.o.encrypt(parcel, link ? { link } : { self: keys! }, onProgress);
        this.stop = going.cancel;
        const blob = await going.result;
        const name = safeName(`${parcel.name}${link ? ".shared" : ""}.filekey`);
        result = { blob, name, made: link ? "forThem" : "encrypted", bundle: parcel.zip ? parcel.name : undefined };
      } else {
        const going = this.o.decrypt(job.file, keys!, onProgress);
        this.stop = going.cancel;
        const { blob, metadata } = await going.result;
        result = { blob, name: safeName(metadata.filename), made: "decrypted" };
      }
    } catch (e) {
      if (run !== this.run) return;
      this.stop = null;
      this.forget();
      this.tried ||= job.is === "decrypt";
      console.error("FileKey: this file didn't work out.", e);
      const what = await this.reason(e as Error, job, total);
      if (run !== this.run) return;
      return this.trouble(what, { file: stripBidi((e as { file?: string }).file ?? "") || undefined });
    }
    if (run !== this.run) return;
    this.stop = null;
    if (!this.keysNeeded) this.forget();
    if (keys) this.mine.file = publicSide(keys);
    this.result = result;
    this.show(this.ready());
  }

  /** It's ready to be saved or shared, also once more. */
  private ready(failed?: "save" | "send"): Step {
    const { made, name, blob, emptied } = this.result!;
    const send = failed !== "send" && this.o.canSend(blob, name);
    return { at: "ready", made, name, place: this.place, send, failed, emptied, keepOpen: this.downloading };
  }

  private async reason(e: Error, job: Job, size: number): Promise<Trouble> {
    const code = e instanceof FileKeyError ? e.code : "";
    if (code === "out_of_space") return "noSpace";
    if (code && job.is === "decrypt") return code === "wrong_namespace" ? "otherSite" : "wrongPasskey";
    if (e.name === "NotReadableError" || e.name === "NotFoundError") return "unreadable";
    return (await this.o.tooBigFor(size * 2)) ? "noSpace" : "failed";
  }

  private async save(toDownloads: boolean): Promise<void> {
    const { result, step } = this;
    if (!result || this.o.now() - (result.handed ?? -Infinity) < TWICE) return;
    const quit = new AbortController();
    const run = this.saving = this.begin(() => quit.abort());
    const { how, emptied } = await this.o.saveFile(result.blob, result.name, (done, total) => {
      if (run === this.run) this.show({ at: "work", doing: "saving", name: result.name, done, total });
    }, quit.signal, toDownloads).catch((e): Saved => {
      console.error("FileKey: saving didn't work.", e);
      return { how: "failed" };
    });
    if (run !== this.run) return; // close() has said what there is to say
    this.saving = -1;
    this.stop = null;
    // It couldn't be written there, or it was given up halfway. (Closing the browser's window before that is neither.) It isn't
    // downloaded without being asked: that leaves a copy where they didn't want one. And if it was saved before, that may have
    // been in the same place.
    if (how === "failed" || emptied) {
      result.emptied ||= emptied;
      result.out = false;
      this.forget();
      return this.show(this.ready(how === "failed" ? "save" : undefined));
    }
    if (how === "cancelled") return this.show(step);
    if (how === "saved") result.emptied = false;
    else {
      const { size } = result.blob;
      result.handed = this.o.now();
      if (size >= BIG) this.downloads = Math.max(this.downloads, result.handed + downloadTime(size));
    }
    this.done(result, how);
  }

  private async send(): Promise<void> {
    const { result, sharing } = this;
    if (!result || (sharing.run === this.run && this.o.now() - sharing.since < IMPATIENCE)) return;
    const run = this.begin();
    this.sharing = { run, since: this.o.now() };
    const how = await this.o.sendFile(result.blob, result.name);
    if (run !== this.run) return;
    this.sharing.run = -1;
    if (how === "failed") return this.show(this.ready("send"));
    if (how === "sent") this.done(result, how);
  }

  /**
   * It's out, as far as the browser says. If there's another file in line, that's next. Otherwise it stays, and can be saved or
   * shared again. If a new passkey has made it, its recovery code is offered now, before anything else: once for each of them, and
   * not as long as the keys are still needed.
   */
  private done(result: Result, how: How | "sent"): void {
    if (result.bundle) this.bundles.add(result.bundle);
    result.out = !result.emptied;
    if (result.made === "forThem" && how !== "sent" && result.out && !this.more) return this.show({ at: "saved", how, keepOpen: this.downloading });
    const ready = this.ready(), { file } = this.mine;
    if (!result.out || !file || this.keysNeeded || !this.owes(file)) return this.resume(ready);
    this.settle(file);
    this.before.push(ready);
    this.goal = "code";
    this.show({ at: "offer", after: { how, keepOpen: this.downloading, more: this.more } });
  }

  /** There's another file in line behind this one. */
  private get more(): boolean {
    return this.n + 1 < this.jobs.length;
  }

  // ---- passkeys ----

  /** There's a passkey, as far as this browser remembers. */
  private get known(): boolean {
    return this.o.notes.has("used") || this.o.notes.created().length > 0;
  }

  /** These are the keys for this file, and for the ones that were dropped or chosen with it. */
  private take(keys: Keys): void {
    this.stir();
    this.forget();
    this.keys = keys;
    this.keysFor = this.job.pick;
    // If a file didn't open, the next passkey may be one that's only tried on that file, and not the one that's meant to encrypt.
    // So what's to be encrypted after that is on its own now, and asks for it again.
    if (this.tried) for (const job of this.others) if (job.is === "encrypt") job.pick = ++this.picks;
  }

  /** The files behind this one that were dropped or chosen with it. */
  private get others(): Job[] {
    return this.jobs.slice(this.n + 1).filter(({ pick }) => pick === this.job.pick);
  }

  /** The keys are for another file, too. */
  private get keysNeeded(): boolean {
    return this.others.some(({ is }) => is === "encrypt" || is === "decrypt");
  }

  /** Something happens here. */
  private stir(): void {
    this.lapse();
    this.stirred = this.o.now();
  }

  /** The keys are gone once nothing has happened for a while. */
  private lapse(): void {
    if (this.o.now() - this.stirred >= PAUSE) this.forget();
  }

  private askWhich(): void {
    this.show({ at: "which", why: this.why, known: this.known, place: this.placeOfFile });
  }

  private async createPasskey(): Promise<void> {
    const before = this.step, { why } = this, { notes } = this.o;
    const name = this.newName();
    let made: NewPasskey;
    const quit = new AbortController();
    const run = this.begin(() => quit.abort());
    this.show({ at: "ask", why, make: true, press: false, place: this.placeOfFile });
    try {
      // If the browser can't do it at all, don't leave a passkey behind that's good for nothing.
      if ((await this.o.canPrf()) === false) throw new NoPrf();
      if (run !== this.run) return;
      made = await this.o.createPasskey(name, quit.signal);
      notes.addName(name);
      notes.addCreated(this.o.now());
      notes.setOwed([...notes.owed(), made.id]); // each one has a code of its own
      notes.set("recovery_acked", false);
      quit.signal.throwIfAborted(); // it's there, but nobody waits for it any more
    } catch (e) {
      if (e instanceof PasskeyWithoutPrf) notes.addName(name); // it's there all the same
      if (run !== this.run) return;
      this.stop = null;
      if (e instanceof NoPrf) return this.trouble("noPrf");
      if (e instanceof PasskeyWithoutPrf) return this.trouble("passkeyNoPrf");
      if (turnedDown(e)) return before.at === "which" ? this.askWhich() : this.show(before);
      console.error("FileKey: the passkey couldn't be created.", e);
      return this.trouble("notCreated");
    }
    this.stop = null;
    // Creating it isn't using it: the key that encrypts comes from signing in with it.
    await this.usePasskey(false, made);
  }

  /**
   * The first one here is just "FileKey". Later ones get a date, and more if there's one like that already, so that they can be
   * told apart in the browser's window.
   */
  private newName(): string {
    const { notes } = this.o, now = this.o.now();
    const from = (when: string) => `FileKey · ${when}`;
    const taken = new Set([...notes.names(), ...notes.created().map((at) => from(day(at)))]); // older versions didn't note the names
    if (!this.known && !taken.size) return "FileKey";
    let name = from(day(now));
    if (taken.has(name)) name = from(day(now, true));
    for (let n = 2; taken.has(name); n++) name = from(`${day(now, true)} (${n})`);
    return name;
  }

  /**
   * `clicked`: the person has just clicked for it. Without a click, the browser may turn it down before it asks anything.
   * `only`: this passkey has just been created, so it's the one to use, and there's no need to ask which one it should be.
   */
  private async usePasskey(clicked: boolean, only?: NewPasskey): Promise<void> {
    const { goal, why, placeOfFile: place } = this;
    const quit = new AbortController();
    const run = this.begin(() => quit.abort());
    const askToPress = () => {
      this.stop = null;
      if (this.step.at === "ask" && this.step.press) return; // that's what it shows already
      if (why.to === "encrypt" && !only) return this.askWhich();
      this.show({ at: "ask", why, make: false, press: true, only, place });
    };
    // Where it probably takes a tap, the button is there from the start, and the window opens over it if it does without.
    this.show({ at: "ask", why, make: false, press: this.o.touch && !clicked, only, place });
    // Dropped from another window, which is still the one in front.
    if (!clicked && !(await this.o.focused())) return run === this.run ? askToPress() : undefined;
    let code = "", link = "";
    let asked = 0;
    try {
      if ((await this.o.canPrf()) === false) throw new NoPrf();
      if (run !== this.run) return;
      asked = this.o.now();
      if (goal === "code") {
        const got = await this.o.recoveryCode(quit.signal, this.mine.file ?? this.mine.link ?? null);
        quit.signal.throwIfAborted(); // nobody waits for the answer any more
        if (got) {
          code = got.code;
          this.settle(got.of);
          this.codeSince = this.o.now();
        }
      } else {
        const keys = await this.o.unlock(quit.signal, only);
        if (quit.signal.aborted) wipe(keys);
        quit.signal.throwIfAborted();
        if (goal === "files") this.take(keys);
        else {
          this.mine.link = publicSide(keys);
          wipe(keys);
          link = this.o.linkOf(this.mine.link);
        }
      }
      this.o.notes.set("used", true);
    } catch (e) {
      if (run !== this.run) return;
      this.stop = null;
      if (e instanceof NoPrf) return this.trouble("noPrf");
      if (e instanceof PasskeyWithoutPrf) return this.trouble("passkeyNoPrf");
      const no = turnedDown(e);
      if (no && !clicked && this.o.now() - asked < AT_ONCE) return askToPress();
      if (no && goal === "code") return this.show({ at: "offer" });
      if (no && why.to !== "decrypt") return this.askWhich();
      if (!no) console.error("FileKey: the passkey couldn't be used.", e);
      return this.show({ at: "shutout", why, only, place });
    }
    this.stop = null;
    if (goal === "files") this.go();
    else if (goal === "link") this.show({ at: "link", link, send: this.o.canSendLink() });
    else if (code) this.show({ at: "code", code, several: this.o.notes.created().length > 1 || this.owing });
    else this.trouble("otherPasskey");
  }

  /** Something from the menu. It leaves the files as they are, and what the box showed comes back afterwards. */
  private aside(goal: "code" | "link"): void {
    if (this.before.length) this.before.length = 1; // it takes the place of another one
    else this.before.push(this.step);
    this.begin();
    this.goal = goal;
    // Whoever wants the code may have lost the passkey, so that's not the first thing to ask for.
    if (goal === "code") this.show({ at: "offer" });
    else if (this.known) void this.usePasskey(true);
    else this.askWhich();
  }

  /** A passkey was created in this browser, and its recovery code hasn't been offered yet. */
  private get owing(): boolean {
    const { notes } = this.o;
    return notes.created().length > 0 && !notes.has("recovery_acked");
  }

  /** It's this one. If it isn't known which one is new, it may be any. */
  private owes({ id }: PublicSide): boolean {
    const owed = this.o.notes.owed();
    return this.owing && (!owed.length || owed.includes(id));
  }

  /** Its recovery code is offered or shown now. */
  private settle({ id }: PublicSide): void {
    const { notes } = this.o, owed = notes.owed().filter((other) => other !== id);
    notes.setOwed(owed);
    if (!owed.length) notes.set("recovery_acked", true);
  }

  // ---- the rest ----

  private show(step: Step): void {
    this.stir();
    if (step.at === "trouble") this.forget();
    this.step = step;
    this.changed();
  }

  private trouble(what: Trouble, more: { file?: string } = {}): void {
    this.show({
      at: "trouble", what, why: this.why, over: this.before.length > 0,
      place: this.placeOfFile, keepOpen: this.downloading,
      site: what === "oldFile" ? this.o.oldSite : undefined, ...more,
    });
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
    this.forget();
    this.jobs = [];
    this.n = 0;
    this.tried = false;
    this.result = null;
    this.goal = "files";
    this.before.length = 0;
  }
}

class NoPrf extends Error {}

/** The browser says no in the same way whether the person cancelled, took too long, or was never asked. */
const turnedDown = (e: unknown) => ["NotAllowedError", "AbortError"].includes((e as Error)?.name);
