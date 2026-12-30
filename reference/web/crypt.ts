// The page's side of encrypting and decrypting: small files right here, big ones in a worker, so that the page keeps up.
import { FileKeyError, HEADER_LEN, MAGIC, NamespaceSet, parseHeader, type DecodedShareKey, type Identity, type Metadata } from "../src/index.js";
import { decryptBlob } from "./blob-decrypt.js";
import { encryptBlob, type Progress } from "./blob-encrypt.js";
import { bundleName, type BundleItem } from "./bundle.js";
import type { Job } from "./crypt-worker.js";

/** From this size on, a job goes to the worker. AES does about 1 GB/s, so a smaller one is done before it needs a progress bar. */
export const BIG = 64 * 1024 * 1024;

/** What becomes one .filekey: a file as it is, or a folder or several files as one .zip. */
export interface Parcel {
  items: BundleItem[];
  /** The items go in as a .zip. */
  zip: boolean;
  /** What it's called once it's decrypted again. */
  name: string;
  /** What the page calls it: a file's or a folder's name, or how many files there are. */
  shown: string;
  size: number;
}

/** Something that's under way. `cancel` ends it, and then `result` may never come. */
export interface Going<T> {
  result: Promise<T>;
  cancel: () => void;
}

/** The name goes into the file, where it can't have everything that some systems allow (see src/metadata.ts). */
function nameInside(name: string): string {
  const allowed = name.replace(/[/\\]/g, "_").replace(/[\x00-\x1f\x7f]/g, "").trim();
  return ["", ".", ".."].includes(allowed) ? "file" : allowed;
}

export function parcelOf(items: BundleItem[]): Parcel {
  const size = items.reduce((sum, item) => sum + item.file.size, 0);
  const [only] = items;
  if (items.length === 1 && only && !only.fromFolder) {
    const name = nameInside(only.file.name);
    return { items, zip: false, name, shown: name, size };
  }
  const name = nameInside(bundleName(items));
  const folders = new Set(items.map((item) => (item.fromFolder ? item.path.split("/")[0] : "")));
  return { items, zip: true, name: `${name}.zip`, shown: folders.size === 1 && !folders.has("") ? name : `${items.length} files`, size };
}

/** Two bundles from the same visit don't end up with the same name. `taken` has the names of those that are done. */
export function freeName({ zip, name }: Parcel, taken: Set<string>): string {
  let free = name;
  for (let n = 2; zip && taken.has(free); n++) free = name.replace(/\.zip$/, `-${n}.zip`);
  return free;
}

/**
 * What a file is, going by its first bytes and not by its name: "ours" opens here, "unknown" is a FileKey file that this
 * version can't open or that's damaged, and "other" isn't one.
 */
export async function kindOf(file: Blob): Promise<"ours" | "unknown" | "other"> {
  const start = new Uint8Array(await file.slice(0, HEADER_LEN).arrayBuffer());
  if (MAGIC.some((byte, i) => start[i] !== byte)) return "other";
  try {
    parseHeader(start);
    return "ours";
  } catch {
    return "unknown";
  }
}

/**
 * Each job has a copy of the key for itself, which is wiped when the job is over. So the page can wipe its own at any time: a
 * small job that was cancelled still goes on for a moment, and it must never encrypt with the zeros that are left then. Nor may
 * a new one, so what has been wiped is no key at all.
 */
function ownKey({ masterPrk }: Identity): Uint8Array<ArrayBuffer> | undefined {
  if (!masterPrk?.some(Boolean)) return undefined;
  const key = new Uint8Array(new ArrayBuffer(masterPrk.length)); // in a buffer of its own, which can be handed over
  key.set(masterPrk);
  return key;
}

/** Encrypts it for yourself, or for whoever a link belongs to. */
export function encrypt(parcel: Parcel, to: { self: Identity } | { link: DecodedShareKey }, onProgress: Progress): Going<Blob> {
  const key = "self" in to ? ownKey(to.self) : undefined;
  if ("self" in to && !key) throw new FileKeyError("these keys can't encrypt for yourself", "master_prk_missing");
  const file = parcel.items[0]?.file;
  const job = {
    from: parcel.zip || !file ? { items: parcel.items } : { file },
    name: parcel.name,
    type: parcel.zip ? "application/zip" : (file?.type || "application/octet-stream").slice(0, 200),
    rpId: ("self" in to ? to.self : to.link).namespace.canonicalRpId,
    to: "self" in to ? { self: key! } : { link: to.link.recipientPkRaw },
  };
  return parcel.size < BIG ? here((seen) => encryptBlob(job, seen), onProgress, key) : inWorker<Blob>({ encrypt: job }, onProgress, key);
}

/** `suiteId`: whether they've encrypted it for themselves, or somebody else has for them. */
export type Decrypted = { blob: Blob; metadata: Metadata; suiteId: number };

/** Decrypts it. The result is only there once every byte has proved to be right. */
export function decrypt(file: Blob, identity: Identity, onProgress: Progress): Going<Decrypted> {
  const { namespace, keyPair, staticPkRaw } = identity, masterPrk = ownKey(identity), rpId = namespace.canonicalRpId;
  if (file.size < BIG) return here((seen) => decryptBlob(file, new NamespaceSet([rpId]), async () => ({ ...identity, masterPrk }), seen), onProgress, masterPrk);
  return inWorker<Decrypted>({ decrypt: { file, rpId, keyPair, staticPk: staticPkRaw, masterPrk } }, onProgress, masterPrk);
}

/**
 * A small job. When it's cancelled, its key goes at once, also if a slow disk still holds it up. It ends after the piece that it's
 * reading, and whatever it made of the zeros that are left by then doesn't get out.
 */
function here<T>(work: (seen: Progress) => Promise<T>, onProgress: Progress, key?: Uint8Array): Going<T> {
  const quit = new AbortController(), wipe = () => void key?.fill(0);
  const result = work((done, total) => {
    quit.signal.throwIfAborted();
    onProgress(done, total);
  }).then((made) => {
    quit.signal.throwIfAborted();
    return made;
  });
  return { result: result.finally(wipe), cancel: () => (quit.abort(), wipe()) };
}

function inWorker<T>(job: Job, onProgress: Progress, key?: Uint8Array<ArrayBuffer>): Going<T> {
  let worker: Worker | undefined;
  const result = new Promise<T>((resolve, reject) => {
    worker = new Worker(new URL("./crypt-worker.js", import.meta.url), { type: "module" });
    worker.onmessage = ({ data }: MessageEvent) => {
      if (data.kind === "progress") onProgress(data.done, data.total);
      else if (data.kind === "done") resolve(data.result);
      else reject(data.code ? new FileKeyError(data.message, data.code) : Object.assign(new Error(data.message), { name: data.name, file: data.file }));
    };
    const lost = (e: Event) => reject(new Error((e as ErrorEvent).message || "the worker couldn't start, or its answer got lost"));
    worker.addEventListener("error", lost);
    worker.addEventListener("messageerror", lost);
    worker.postMessage(job, key ? [key.buffer] : []); // the key goes over to the worker, so there's no copy of it left here
  }).finally(() => {
    worker?.terminate();
    if (key?.length) key.fill(0); // it didn't go over
  });
  return { result, cancel: () => worker?.terminate() };
}
