// One box, step by step: which step the box shows, and where each press, each file and each answer from the browser leads.
//
// There's no page in here. words.ts says what a step looks like, view.ts draws it, and app.ts hands in everything that
// reaches outside (the browser's passkey window, the encryption, saving), so the tests can play all of that.
import { equalCT, FileKeyError, HEADER_LEN, type DecodedShareKey, type Identity, type Namespace } from "../src/index.js";
import type { Progress } from "./blob-encrypt.js";
import type { BundleItem } from "./bundle.js";
import { BIG, freeName, parcelOf, type Decrypted, type Going, type Parcel } from "./crypt.js";
import { looksLikeRecoveryFile, MOST, RECOVERY_FILE } from "./recovery-file.js";
import { downloadTime, safeName, stripBidi, type Saved } from "./save.js";
import { PasskeyWithoutPrf, type NewPasskey } from "./webauthn.js";

/** What a passkey is asked for. */
export type Why =
  /** `backup`: there's a recovery file among these files, so it takes the backup key. */
  | { to: "encrypt" | "decrypt"; name: string; backup?: boolean }
  | { to: "code" } | { to: "link" }
  /** To set up a backup key, it takes the passkey that gets one, and then the backup key itself. */
  | { to: "setUp" } | { to: "backup" };
/** Which one it is when there are several files. */
export interface Place { n: number; of: number }
/** What comes from a passkey: its keys, and what the browser calls it. */
export type Keys = Identity & { id: string };
/** A passkey's public side. It isn't secret, and it's enough to tell one passkey from another. */
export type PublicSide = Pick<Keys, "staticPkRaw" | "namespace" | "id">;
/** What came out: encrypted with your passkey, encrypted for whoever sent the link, decrypted, or what goes with a backup key. */
export type Made = "encrypted" | "forThem" | "decrypted" | "recoveryFile";

export type Trouble =
  | "wrongPasskey" | "oldFile" | "unknownFile" | "otherSite" | "noSpace" | "unreadable" | "failed"
  | "noPrf" | "passkeyNoPrf" | "otherPasskey" | "notCreated" | "samePlace" | "noRecoveryFile"
  | "noPasskeys" | "notSecure" | "badLink";

export type Step =
  | { at: "start" }
  /** With a new passkey, or with one that they have? `known`: one has been created or used here before. */
  | { at: "which"; why: Why; known: boolean; place?: Place }
  /**
   * What should a new passkey be called? `name`: what the field says. `usual`: what it's called if that's nothing. `from`: where
   * Cancel leads. `backup`: it's a backup key.
   */
  | { at: "name"; name: string; usual: string; from: Step; backup?: boolean }
  /**
   * The browser's passkey window is open. `press`: it may not open without a click, so there's a button. `only`: it's for the
   * passkey that has just been created. `anyway`: a backup key is going to where the passkey is, because they've said so.
   */
  | { at: "ask"; why: Why; make: boolean; press: boolean; only?: NewPasskey; place?: Place; anyway?: boolean }
  | { at: "shutout"; why: Why; only?: NewPasskey; place?: Place }
  | { at: "work"; doing: "reading" | "encrypting" | "decrypting" | "saving"; name: string; done: number; total: number; place?: Place }
  /**
   * It stays there once it has been saved or shared. `send`: it can also be shared, with another app or a device nearby. `failed`:
   * that has just been tried, and didn't work.
   */
  | { at: "ready"; made: Made; name: string; place?: Place; send: boolean; failed?: boolean }
  /** They want to start over, and what's ready hasn't been saved. */
  | { at: "sure"; made: Made; name: string; place?: Place }
  /** What a backup is made of. They come here before they set one up, and again if that didn't get anywhere. */
  | { at: "backup" }
  /** `several`: there's more than one passkey, and each has its own code. */
  | { at: "code"; code: string; several: boolean }
  | { at: "link"; link: string; send: boolean }
  /** The backup key opens files together with the recovery file, so it's time for both. `by`: that file has been here before. */
  | { at: "bring"; by?: File }
  /** The recovery file came alone. It's open, so now it's time for the others. */
  | { at: "opened"; by: File }
  /** The list of what it works on. */
  | { at: "works" }
  /**
   * `over`: closing it brings back what's under it. `file`: which one it is, where it isn't the one in line. `naming`: a backup key
   * with this name was going to where the passkey is, so it isn't there yet. It can still go there, if they say so.
   */
  | { at: "trouble"; what: Trouble; why: Why; over?: boolean; place?: Place; file?: string; site?: string; naming?: Naming };
type Naming = Extract<Step, { at: "name" }>;

/** What a button does. The page takes care of the first ones itself. */
export type Action =
  | "files" | "folder" | "copy" | "sendLink" | "leave"
  | "use" | "other" | "create" | "make" | "anyway" | "save" | "send" | "retry" | "skip" | "setUp" | "works" | "close" | "restart"
  | Aside;
/** What the menu has for the box. */
type Aside = "link" | "backup" | "showCode" | "bring";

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
  /** `not`: it's not to be saved where this passkey is. The browser sees to that, with an InvalidStateError. */
  createPasskey(name: string, signal: AbortSignal, not?: string): Promise<NewPasskey>;
  /** `only`: no other passkey than this one will do. */
  unlock(signal: AbortSignal, only?: NewPasskey): Promise<Keys>;
  /** null: it's another passkey than `mine`, or it's one of `backups`. */
  recoveryCode(signal: AbortSignal, mine: PublicSide | null, backups: string[]): Promise<string | null>;
  linkOf(passkey: PublicSide): string;
  codeOf(keys: Identity): string;
  /** `main`'s recovery code, in a file that `backup` opens. */
  makeRecoveryFile(main: Identity, backup: Identity): Promise<Blob>;
  /** The keys in a recovery file. null: it isn't one. */
  keysIn(opened: Decrypted, namespace: Namespace): Promise<Identity | null>;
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

/** What the browser remembers between visits. No keys, no names, no dates, nothing that opens anything. */
export interface Notes {
  /**
   * How far the usual names have counted: "FileKey 2" is 2. Every passkey that's created in this browser takes a number, whatever
   * they call it, and even if it can't encrypt. 0: there's none yet. Backup keys are counted on their own.
   */
  number(kind: Kind): number;
  setNumber(kind: Kind, n: number): void;
  /** The backup keys that were created in this browser, by what it calls them. */
  backups(): string[];
  addBackup(id: string): void;
  /** There's a passkey: one has worked here, or was created here and can encrypt. */
  used(): boolean;
  setUsed(): void;
}
type Kind = "passkey" | "backup";

/** `pick`: files that were dropped or chosen together have the same number. The passkey is asked for once for all of them. */
type InLine = { pick: number };
/**
 * A file that a passkey locked. `backup`: there's a recovery file with it, or there should be, so the backup key opens it. `by`: that
 * recovery file, once it has been open. It isn't in line itself any more then.
 */
type Locked = InLine & { is: "decrypt"; file: File; backup?: boolean; by?: File };
type Doable = (InLine & { is: "encrypt"; parcel: Parcel }) | Locked;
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

/** It's only on this page. */
const isUnsaved = (result: Result | null) => !!result && !result.out;

const isLocked = (job: Job): job is Locked => job.is === "decrypt";

/**
 * It's a recovery file, as far as anyone can tell before it's open: it's called like one. Or it's the same file as `by`, which is
 * one, and they've chosen it once more.
 */
const isRecovery = (job: Job, by?: File): boolean =>
  isLocked(job) && (looksLikeRecoveryFile(job.file.name) || (!!by && (["name", "size", "lastModified"] as const).every((what) => job.file[what] === by[what])));

/** These come once the passkey that gets a backup key has been used, and they need its keys until there's a recovery file. */
const needsMain = (step: Step) => (step.at === "name" ? !!step.backup : "why" in step && step.why.to === "backup");

/** In these, the files are waiting for a passkey. */
const waiting = (step: Step) =>
  ["which", "name", "ask", "shutout"].includes(step.at) ||
  (step.at === "trouble" && ["noPrf", "passkeyNoPrf", "notCreated"].includes(step.what));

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
  /** The recovery file that they came out of, if it wasn't the passkey itself. */
  private keysBy: File | undefined;
  /** The keys of the passkey that gets a backup key. They're only here while that's being set up, and go in the same way. */
  private main: Keys | null = null;
  private picks = 0;
  /** When something happened last. */
  private stirred = 0;
  /** Since when the recovery code has been on the page. */
  private codeSince = 0;
  /**
   * The passkey that the recovery code has to come from, and the one that gets a backup key: the last one that a file here came out
   * right with. As long as there's none, it's the one that the last link or backup key was made with. They're still known when
   * their keys are gone.
   */
  private mine: { file?: PublicSide; other?: PublicSide } = {};
  /** What they've typed as a new passkey's name. The field still says it when it comes back, until there's a passkey with it. */
  private typed: { name: string; backup: boolean } | null = null;
  /** The file at hand hasn't opened with a passkey that was tried on it. */
  private tried = false;
  private jobs: Job[] = [];
  private n = 0;
  /** What came out of the file at hand, and the recovery file, which leaves that where it is. */
  private readonly results: { files: Result | null; backup: Result | null } = { files: null, backup: null };
  /** Until when the browser may be busy with a big download. It doesn't say when it's done, so this is a guess. */
  private downloads = 0;
  /** What the passkey is wanted for: the files, or something from the menu. */
  private goal: "files" | "code" | "link" | "backup" = "files";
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

  /**
   * There's room for new files, or for something from the menu. A new recovery file comes first, though: the backup key is no good
   * without it.
   */
  get free(): boolean {
    return !this.busy && this.home.at === "start" && !isUnsaved(this.results.backup);
  }

  /** There's a result that isn't out yet, or one is being made. It may also be on its way to where it's saved once more. */
  get unsaved(): boolean {
    return this.saving === this.run || this.step.at === "work" || Object.values(this.results).some(isUnsaved);
  }

  /** The page could be loaded again now, and nothing would be gone. */
  get idle(): boolean {
    if (this.goal !== "files" && this.jobs.length) return false; // there are files under it
    return ["start", "ready"].includes(this.step.at) && !this.busy && !this.unsaved && this.o.now() >= this.downloads;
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
    const own = this.before[0] ?? before, { job } = this;
    this.before.length = 0;
    this.goal = "files";
    this.results.backup = null;
    if (!jobs) {
      this.before.push(own);
      return this.show({ at: "trouble", what: "unreadable", why: { to: "encrypt", name: "" }, over: true });
    }
    const locked = jobs.filter(isLocked);
    if ([before, own].some(({ at }) => at === "bring" || at === "opened")) for (const job of locked) job.backup = true;
    if ("by" in own) for (const job of locked) job.by = own.by;
    // The recovery file has done its part, also if it comes along once more. If it's the only one, though, they mean that one.
    const files = own.at === "opened" && this.keys ? jobs.filter((job) => !isRecovery(job, own.by)) : [];
    if (files.some(isLocked)) {
      // These keys are for what's locked. Which passkey encrypts is another question.
      for (const job of files) job.pick = job.is === "encrypt" ? ++this.picks : this.keysFor;
      this.jobs = files;
      return this.go();
    }
    /** The file at hand is still locked, and with a recovery file, the backup key may open it after all. */
    const helps = !!job && isLocked(job) && !this.results.files && [job, ...locked].some(({ backup }) => backup);
    if (helps || (own.at === "ready" && isUnsaved(this.results.files)) || waiting(own) || this.more) {
      this.jobs.push(...jobs);
      return helps ? this.go() : this.resume(own);
    }
    this.startOver();
    this.jobs = jobs;
    this.go();
  }

  act(action: Action): void {
    const { step } = this;
    if (action !== "close" && this.busy) return;
    this.stir();
    if (action !== "close" && this.renew()) return;
    switch (action) {
      case "close": return this.close();
      case "use": return void this.usePasskey(true, "only" in step ? step.only : undefined);
      case "other": {
        const { to } = this.why;
        if (to === "backup") return this.askName({ at: "backup" }); // that's always a new one
        // A new one may do as well, but it's no help with what an old one encrypted.
        return ["encrypt", "link"].includes(to) ? this.askWhich() : void this.usePasskey(true);
      }
      case "create": return void this.newPasskey(step);
      case "make": return step.at === "name" ? void this.createPasskey(step) : undefined;
      case "anyway": return step.at === "trouble" && step.naming ? void this.createPasskey(step.naming, true) : undefined;
      case "save":
        if (step.at === "sure") this.resume(this.before.pop()!); // whatever comes of it, that question is done with
        return void this.save();
      case "send": return void this.send();
      case "retry": return this.go();
      case "skip":
        this.begin(); // the browser's window for this file may still be on its way, and mustn't answer for the next one
        return this.next();
      case "link": case "backup": case "showCode": case "bring": return this.free ? this.aside(action) : undefined;
      case "setUp": return void this.usePasskey(true);
      case "works":
        this.before.push(step);
        return this.show({ at: "works" });
      case "restart": return this.goal === "files" ? this.restart() : this.back();
    }
  }

  /** What the field for the new passkey's name says now. The page calls this with every letter. */
  type(name: string): void {
    this.stir();
    this.typed = { name, backup: this.goal === "backup" };
    if (this.step.at === "name") this.step.name = name;
  }

  /** The X, Done, Not Now, and Escape. */
  close(): void {
    const { step } = this;
    if (step === this.home) return;
    if (step.at === "ready") {
      const result = this.result!;
      if (this.saving === this.run) { // by now, a place may have been chosen, on a disk that doesn't answer
        [result.emptied, result.out] = [true, false];
        this.forget();
      }
      this.begin(); // ends that
      if (result.out) return this.back();
      this.before.push(step);
      const { made, name, place } = step;
      return this.show({ at: "sure", made, name, place });
    }
    if (this.saving === this.run) return this.stop?.(); // and then save() shows the result again
    this.begin();
    if (step.at === "work" && step.doing === "reading") return; // what was there before is back
    if (step.at === "name") return this.resume(step.from);
    if (step.at !== "works" && step.at !== "sure") return this.back();
    const under = this.before.pop()!;
    if (under === this.home) this.restart();
    else this.resume(under);
  }

  /** Something from the menu is done with, and the files' own step comes back. If that's what it was, then the files are done with. */
  private back(): void {
    const [own] = this.before;
    if (!own || own === this.home) return this.restart();
    this.begin();
    this.before.length = 0;
    this.goal = "files";
    this.results.backup = null;
    this.resume(own);
  }

  /** Forgets the files, and shows what the page starts with. */
  restart(): void {
    this.begin();
    this.startOver();
    this.show(this.home);
  }

  /** The page calls this now and then, for what doesn't stay for long. A recovery code goes back to where there's a button for it. */
  tick(): void {
    this.lapse();
    if (this.step.at === "code" && this.o.now() - this.codeSince >= CODE_STAYS) {
      if (this.before[0]!.at === "opened") this.back(); // it was in the recovery file
      else this.show({ at: "ask", why: this.why, make: false, press: true });
    }
    this.renew();
  }

  /** Wipes the keys. The page calls this when it's frozen: no timer runs then, and it may come back later as it was. */
  forget(): void {
    this.drop("keys");
    this.drop("main");
  }

  private drop(which: "keys" | "main"): void {
    const keys = this[which];
    if (keys) wipe(keys);
    this[which] = null;
  }

  /** The same step, or if the keys that it needs are gone by now, the one where that begins. */
  private asFarAs(step: Step): Step {
    if (step.at === "opened" && !this.keys) return { at: "bring", by: step.by };
    return needsMain(step) && !this.main ? { at: "backup" } : step;
  }

  /** Goes back to where it began, if the keys that this step needs are gone. */
  private renew(): boolean {
    const step = this.asFarAs(this.step);
    if (step === this.step) return false;
    this.begin(); // the browser's window may still be open for it
    this.show(step);
    return true;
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

  // ---- files ----

  private get job(): Job {
    return this.jobs[this.n]!;
  }

  /** What came out of what's under way: a file, or the recovery file. */
  private get result(): Result | null {
    return this.results[this.goal === "backup" ? "backup" : "files"];
  }

  /** Which one of how many. While they're asked for the backup key, its recovery file doesn't count: it goes once it has opened the others. */
  private get place(): Place {
    const { job, jobs, n } = this, asked = isLocked(job) && !this.tried && !this.keys && !this.results.files;
    const helpers = asked ? this.others.filter((one) => isRecovery(one)) : [];
    return { n: n + 1, of: jobs.length - helpers.length };
  }

  /** The same, if it's about a file, and not about something from the menu. */
  private get placeOfFile(): Place | undefined {
    return this.goal === "files" ? this.place : undefined;
  }

  private get why(): Why {
    if (this.goal === "backup") return { to: this.main ? "backup" : "setUp" };
    if (this.goal !== "files") return { to: this.goal };
    const { job } = this;
    return { to: job.is === "encrypt" ? "encrypt" : "decrypt", name: this.nameOf(job), backup: isLocked(job) ? job.backup : undefined };
  }

  private nameOf(job: Job): string {
    return safeName(job.is === "encrypt" ? job.parcel.shown : job.file.name);
  }

  /** FileKey's own files are decrypted one by one, with a recovery file after the ones that it opens. Everything else is encrypted, together. */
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
    const recovery = jobs.filter((job) => isRecovery(job));
    if (recovery.length) for (const job of jobs) if (isLocked(job)) job.backup = true;
    const line = [...jobs.filter((job) => !recovery.includes(job)), ...recovery];
    if (rest.length) line.push({ is: "encrypt", parcel: parcelOf(rest), pick });
    return line;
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
    if (job.is === "decrypt") this.join();
    void this.usePasskey(false);
  }

  /** A recovery file opens whatever is still locked here. So if there is one, that's one job, whenever these files came. */
  private join(): void {
    const locked = this.jobs.slice(this.n).filter(isLocked);
    if (!locked.some(({ backup }) => backup)) return;
    const pick = ++this.picks, by = locked.find((job) => job.by)?.by;
    for (const job of locked) Object.assign(job, { pick, by, backup: true });
  }

  /** Back to a step from before. */
  private resume(own: Step): void {
    if (own.at === "which") return this.askWhich(); // a passkey may have been created in the meantime
    if (own.at === "name") return this.askName(own.from); // and that one may have the usual name
    if (own.at === "ready") return this.goal === "files" && this.result!.out && this.more ? this.next() : this.show(this.ready(own.failed));
    this.show("place" in own ? { ...own, place: this.placeOfFile } : own); // and more files may have joined
  }

  private next(): void {
    this.results.files = null;
    if (!this.more) return this.restart();
    this.n++;
    this.tried = false;
    this.go();
  }

  private async work(job: Doable): Promise<void> {
    const run = this.begin();
    const { link, keys, keysBy: by } = this;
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
        const opened = await going.result;
        // A recovery file that goes by another name. What's in it is for opening the others, and never a file to save.
        const held = await this.o.keysIn(opened, keys!.namespace);
        if (held) {
          if (run !== this.run) return wipe(held);
          this.stop = null;
          this.take({ ...keys!, ...held }, job.file);
          return this.goOn();
        }
        result = { blob: opened.blob, name: safeName(opened.metadata.filename), made: "decrypted" };
      }
    } catch (e) {
      if (run !== this.run) return;
      this.stop = null;
      this.forget();
      this.tried ||= job.is === "decrypt";
      console.error("FileKey: this file didn't work out.", e);
      const what = await this.reason(e as Error, job, total);
      if (run !== this.run) return;
      if (what === "wrongPasskey" && by && isLocked(job)) {
        // It's not from the passkey that was backed up. It may be from the backup key itself, so that's what is tried on it next.
        Object.assign(job, { pick: ++this.picks, by: undefined, backup: undefined });
      }
      return this.trouble(what, { file: stripBidi((e as { file?: string }).file ?? "") || undefined });
    }
    if (run !== this.run) return;
    this.stop = null;
    if (!this.keysNeeded) this.forget();
    if (keys) this.mine.file = publicSide(keys);
    this.results.files = result;
    this.show(this.ready());
  }

  /** It's ready to be saved or shared, also once more. `failed`: sharing it didn't work. */
  private ready(failed = false): Step {
    const { made, name, blob } = this.result!;
    return { at: "ready", made, name, place: this.placeOfFile, send: !failed && this.o.canSend(blob, name), failed };
  }

  private async reason(e: Error, job: Job, size: number): Promise<Trouble> {
    const code = e instanceof FileKeyError ? e.code : "";
    if (code === "out_of_space") return "noSpace";
    if (code && isLocked(job)) {
      if (code === "wrong_namespace") return "otherSite";
      if (code === "recovery_damaged") return "wrongPasskey";
      const alone = job.backup && !job.by && ![job, ...this.others].some((one) => isRecovery(one));
      return alone ? "noRecoveryFile" : "wrongPasskey";
    }
    if (e.name === "NotReadableError" || e.name === "NotFoundError") return "unreadable";
    return (await this.o.tooBigFor(size * 2)) ? "noSpace" : "failed";
  }

  private async save(): Promise<void> {
    const { result, step } = this;
    if (!result || this.o.now() - (result.handed ?? -Infinity) < TWICE) return;
    const quit = new AbortController();
    const run = this.saving = this.begin(() => quit.abort());
    const { how, emptied } = await this.o.saveFile(result.blob, result.name, (done, total) => {
      if (run === this.run) this.show({ at: "work", doing: "saving", name: result.name, done, total });
    }, quit.signal).catch((e): Saved => {
      console.error("FileKey: saving didn't work.", e);
      return { how: "cancelled", emptied: true };
    });
    if (run !== this.run) return; // close() has seen to it
    this.saving = -1;
    this.stop = null;
    // It couldn't be written there, or it was given up halfway. (Closing the browser's window before that is neither.) If it was
    // saved before, that may have been in the same place.
    if (emptied) {
      [result.emptied, result.out] = [true, false];
      this.forget();
    }
    if (how === "cancelled") return this.show(step);
    if (how === "saved") result.emptied = false;
    else {
      const { size } = result.blob;
      result.handed = this.o.now();
      if (size >= BIG) this.downloads = Math.max(this.downloads, result.handed + downloadTime(size));
    }
    this.done(result);
  }

  private async send(): Promise<void> {
    const { result, sharing } = this;
    if (!result || (sharing.run === this.run && this.o.now() - sharing.since < IMPATIENCE)) return;
    const run = this.begin();
    this.sharing = { run, since: this.o.now() };
    const how = await this.o.sendFile(result.blob, result.name);
    if (run !== this.run) return;
    this.sharing.run = -1;
    if (how === "failed") return this.show(this.ready(true));
    if (how === "sent") this.done(result);
  }

  /** It's out, as far as the browser says. If there's another file in line, that's next. Otherwise it stays, and can go out again. */
  private done(result: Result): void {
    if (result.bundle) this.bundles.add(result.bundle);
    result.out = !result.emptied;
    this.resume(this.ready());
  }

  /** There's another file in line behind this one. */
  private get more(): boolean {
    return this.n + 1 < this.jobs.length;
  }

  // ---- passkeys ----

  /** There's a passkey, as far as this browser remembers. */
  private get known(): boolean {
    return this.o.notes.used();
  }

  /**
   * These are the keys for this file, and for the ones that were dropped or chosen with it. `by`: they came out of this recovery
   * file, which has done its part with that. It isn't one of the files to decrypt any more.
   */
  private take(keys: Keys, by?: File): void {
    this.stir();
    this.forget();
    const { job, others } = this;
    [this.keys, this.keysFor, this.keysBy] = [keys, job.pick, by];
    // If a file didn't open, the next passkey may be one that's only tried on that file, and not the one that's meant to encrypt.
    // So what's to be encrypted after that is on its own now, and asks for it again. That goes for a recovery file's keys, too.
    if (this.tried || by) for (const one of others) if (one.is === "encrypt") one.pick = ++this.picks;
    if (!by) return;
    const locked = [job, ...others].filter(isLocked), done: Job[] = locked.filter((one) => isRecovery(one, by));
    for (const one of locked) Object.assign(one, { by, backup: true });
    this.jobs = this.jobs.filter((one) => !done.includes(one));
    if (this.job !== job) this.tried = false; // that was about the one that's gone now
  }

  /** The keys are here now. If the recovery file came alone, it's time for the files. */
  private goOn(): void {
    if (this.n < this.jobs.length) return this.go();
    [this.jobs, this.n, this.tried] = [[], 0, false];
    this.show({ at: "opened", by: this.keysBy! });
  }

  /**
   * If there's a recovery file among these files, and it's the backup key that has been used, then the keys that the others need are
   * in there.
   */
  private async inRecoveryFile(keys: Keys): Promise<{ keys: Keys; by: File } | null> {
    const { job } = this;
    if (!isLocked(job) || !job.backup) return null;
    const files = [job, ...this.others].filter(isLocked).map(({ file }) => file).filter(({ size }) => size <= MOST);
    const likely = files.filter(({ name }) => looksLikeRecoveryFile(name));
    for (const by of new Set([...likely, ...(job.by ? [job.by] : files)])) {
      try {
        const held = await this.o.keysIn(await this.o.decrypt(by, keys, () => {}).result, keys.namespace);
        if (held) return { keys: { ...keys, ...held }, by };
      } catch {} // it's for another passkey, say, and it will say so when it's its turn
    }
    return null;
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

  /** The keys are gone once nothing has happened for a while. But saving a backup key can take that long, with the browser's window open. */
  private lapse(): void {
    if (this.o.now() - this.stirred < PAUSE) return;
    this.drop("keys");
    if (!this.busy) this.drop("main");
  }

  private askWhich(): void {
    this.show({ at: "which", why: this.why, known: this.known, place: this.placeOfFile });
  }

  /** They want a new one. It gets a name first. */
  private async newPasskey(from: Step): Promise<void> {
    const run = this.begin();
    // If the browser can't do it at all, nobody has to think of a name, and no passkey is left behind that's good for nothing.
    const can = await this.o.canPrf();
    if (run !== this.run) return;
    if (can === false) return this.trouble("noPrf");
    this.askName(from);
  }

  private askName(from: Step): void {
    const backup = this.goal === "backup", usual = this.usualName(backup ? "backup" : "passkey"), { typed } = this;
    this.show({ at: "name", name: typed?.backup === backup ? typed.name : usual, usual, from, backup });
  }

  /** `anyway`: a backup key may go to where the passkey is. Otherwise the browser is asked not to let it. */
  private async createPasskey(naming: Naming, anyway = false): Promise<void> {
    const { step, why, main } = this, { notes } = this.o;
    const { usual, from } = naming;
    const name = stripBidi(naming.name).trim() || usual;
    const not = anyway ? undefined : main?.id;
    const quit = new AbortController();
    const run = this.begin(() => quit.abort());
    /** It exists now, whatever comes of it. So the next one gets another name. */
    const exists = () => {
      const kind = main ? "backup" : "passkey";
      notes.setNumber(kind, this.nextNumber(kind));
      if (run === this.run) this.typed = null;
    };
    this.show({ at: "ask", why, make: true, press: false, place: this.placeOfFile, anyway });
    let made: NewPasskey | undefined;
    try {
      made = await this.o.createPasskey(name, quit.signal, not);
      exists();
      if (!main) notes.setUsed();
      else if (made.id !== main.id) notes.addBackup(made.id); // or the passkey would be taken for a backup key from now on
      quit.signal.throwIfAborted(); // but nobody waits for it any more
    } catch (e) {
      if (e instanceof PasskeyWithoutPrf) exists();
      if (run !== this.run) return;
      this.stop = null;
      if (e instanceof PasskeyWithoutPrf) return this.trouble("passkeyNoPrf");
      if (turnedDown(e)) return made ? this.resume(from) : anyway ? this.show(step) : this.askName(from);
      if (not && (e as Error).name === "InvalidStateError") return this.trouble("samePlace", { naming });
      console.error("FileKey: the passkey couldn't be created.", e);
      return this.trouble("notCreated");
    }
    this.stop = null;
    if (this.renew()) return;
    // Creating it isn't using it: the key that encrypts comes from signing in with it.
    await this.usePasskey(false, made);
  }

  /**
   * What a new one is called unless they type something else: "FileKey", then "FileKey 2" and so on, as in the desktop apps. There's
   * no date in it: the name shows in lists of passkeys and on security keys, where that would tell anyone when it was made.
   */
  private usualName(kind: Kind): string {
    const n = this.nextNumber(kind), plain = kind === "backup" ? "FileKey Backup" : "FileKey";
    return n > 1 ? `${plain} ${n}` : plain;
  }

  /** The first one that's created here is the second if there's one from somewhere else. */
  private nextNumber(kind: Kind): number {
    return (this.o.notes.number(kind) || Number(kind === "passkey" && this.known)) + 1;
  }

  /**
   * `clicked`: the person has just clicked for it. Without a click, the browser may turn it down before it asks anything.
   * `only`: this passkey has just been created, so it's the one to use, and there's no need to ask which one it should be.
   */
  private async usePasskey(clicked: boolean, only?: NewPasskey): Promise<void> {
    const { why, placeOfFile: place } = this;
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
    let next: () => void;
    let asked = 0;
    try {
      if ((await this.o.canPrf()) === false) throw new NoPrf();
      if (run !== this.run) return;
      asked = this.o.now();
      next = await this.answer(quit.signal, only);
      this.o.notes.setUsed();
    } catch (e) {
      if (run !== this.run) return;
      this.stop = null;
      if (e instanceof NoPrf) return this.trouble("noPrf");
      if (e instanceof PasskeyWithoutPrf) return this.trouble("passkeyNoPrf");
      const no = turnedDown(e);
      if (no && !clicked && this.o.now() - asked < AT_ONCE) return askToPress();
      if (no && why.to === "backup") return askToPress(); // it's there by now, and only has to be used
      if (no && why.to === "setUp") return this.show({ at: "backup" });
      if (no && (why.to === "encrypt" || why.to === "link")) return this.askWhich();
      if (!no) console.error("FileKey: the passkey couldn't be used.", e);
      return this.show({ at: "shutout", why, only, place });
    }
    this.stop = null;
    next();
  }

  /** Asks for the passkey, and does with it what it's wanted for. It says what comes next. */
  private async answer(signal: AbortSignal, only?: NewPasskey): Promise<() => void> {
    const { goal } = this, own = this.mine.file ?? this.mine.other ?? null, backups = this.o.notes.backups();
    if (goal === "code") {
      const code = await this.o.recoveryCode(signal, own, backups);
      signal.throwIfAborted(); // nobody waits for the answer any more
      return () => (code ? this.showCode(code) : this.trouble("otherPasskey"));
    }
    let keys = await this.o.unlock(signal, only), by: File | undefined;
    const goesOn = () => {
      if (signal.aborted) wipe(keys);
      signal.throwIfAborted();
    };
    goesOn();
    if (goal === "files") {
      const inside = await this.inRecoveryFile(keys);
      if (inside) {
        wipe(keys);
        ({ keys, by } = inside);
      }
      goesOn();
      this.take(keys, by);
      return () => this.goOn();
    }
    if (goal === "backup" && !only) {
      // It has to be the one that encrypts their files, and the browser offers all of them, the backup keys too.
      if ((!own || equalCT(own.staticPkRaw, keys.staticPkRaw)) && !backups.includes(keys.id)) {
        this.main = keys;
        return () => this.askName({ at: "backup" });
      }
      wipe(keys);
      return () => this.trouble("otherPasskey");
    }
    try {
      if (goal === "link") {
        const passkey = this.mine.other = publicSide(keys);
        return () => this.show({ at: "link", link: this.o.linkOf(passkey), send: this.o.canSendLink() });
      }
      const { main } = this;
      if (!main) return () => this.show({ at: "backup" }); // it was gone before the backup key came
      // It's really the same one. A password manager may give that, whichever one it's asked for. So saving it there anyway is no use.
      if (equalCT(main.staticPkRaw, keys.staticPkRaw)) return () => this.trouble("samePlace");
      const blob = await this.o.makeRecoveryFile(main, keys);
      signal.throwIfAborted();
      this.mine.other = publicSide(main);
      this.results.backup = { blob, name: RECOVERY_FILE, made: "recoveryFile" };
      return () => this.show(this.ready());
    } finally {
      wipe(keys);
    }
  }

  private showCode(code: string): void {
    this.codeSince = this.o.now();
    this.show({ at: "code", code, several: this.o.notes.number("passkey") > 1 });
  }

  /** Something from the menu. It leaves the files as they are, and what the box showed comes back afterwards. */
  private aside(what: Aside): void {
    const { step } = this;
    if (this.before.length) this.before.length = 1; // it takes the place of another one
    else this.before.push(step);
    this.begin();
    this.results.backup = null;
    this.goal = what === "link" ? "link" : what === "showCode" ? "code" : "backup";
    if (what === "backup" || what === "bring") return this.show({ at: what });
    if (what === "showCode" && step.at === "opened") return this.showCode(this.o.codeOf(this.keys!)); // it's in the recovery file
    // A link can also come from a new passkey. A recovery code is always for the one that has encrypted something.
    if (what === "showCode" || this.known) void this.usePasskey(true);
    else this.askWhich();
  }

  // ---- the rest ----

  private show(step: Step): void {
    this.stir();
    if (step.at === "trouble") this.drop("keys");
    this.step = this.asFarAs(step);
    if (!needsMain(this.step) && this.step.at !== "works") this.drop("main");
    this.changed();
  }

  private trouble(what: Trouble, more: { file?: string; naming?: Naming } = {}): void {
    this.show({
      at: "trouble", what, why: this.why, over: this.before.length > 0,
      place: this.placeOfFile,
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
    this.results.files = this.results.backup = null;
    this.goal = "files";
    this.typed = null;
    this.before.length = 0;
  }
}

class NoPrf extends Error {}

/** The browser says no in the same way whether the person cancelled, took too long, or was never asked. */
const turnedDown = (e: unknown) => ["NotAllowedError", "AbortError"].includes((e as Error)?.name);
