// The page's side of encrypting and decrypting: small files right here, big ones in a worker, so that the page keeps up.
import { FileKeyError, HEADER_LEN, NamespaceSet, parseHeader, type DecodedShareKey, type Identity, type Metadata } from "../src/index.js";
import { decryptBlob } from "./blob-decrypt.js";
import { encryptBlob, type Progress } from "./blob-encrypt.js";
import { bundleName, type BundleItem } from "./bundle.js";
import type { Job } from "./worker.js";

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
const nameInside = (name: string) => name.replace(/[/\\]/g, "_").replace(/[\x00-\x1f\x7f]/g, "").trim() || "file";

/** `taken` has the .zip names given out so far, so that two bundles from the same visit don't end up with the same one. */
export function parcelOf(items: BundleItem[], taken: Set<string>): Parcel {
  const size = items.reduce((sum, item) => sum + item.file.size, 0);
  const [only] = items;
  if (items.length === 1 && only && !only.fromFolder) {
    const name = nameInside(only.file.name);
    return { items, zip: false, name, shown: name, size };
  }
  const base = nameInside(bundleName(items));
  const folders = new Set(items.map((item) => (item.fromFolder ? item.path.split("/")[0] : "")));
  let name = base;
  for (let n = 2; taken.has(name); n++) name = `${base}-${n}`;
  taken.add(name);
  return { items, zip: true, name: `${name}.zip`, shown: folders.size === 1 && !folders.has("") ? base : `${items.length} files`, size };
}

/**
 * What a file is, going by its first 12 bytes and not by its name: "ours" opens here, "unknown" is a FileKey file that this
 * version can't open or that's damaged, and "other" isn't one.
 */
export async function kindOf(file: Blob): Promise<"ours" | "unknown" | "other"> {
  const start = new Uint8Array(await file.slice(0, HEADER_LEN).arrayBuffer());
  try {
    parseHeader(start);
    return "ours";
  } catch (e) {
    const code = e instanceof FileKeyError ? e.code : "";
    return code === "bad_magic" || code === "header_length" ? "other" : "unknown";
  }
}

/** Encrypts it for yourself, or for whoever a link belongs to. */
export function encrypt(parcel: Parcel, to: { self: Identity } | { link: DecodedShareKey }, onProgress: Progress): Going<Blob> {
  const self = "self" in to ? to.self : null;
  if (self && !self.masterPrk) throw new FileKeyError("these keys can't encrypt for yourself", "master_prk_missing");
  const file = parcel.items[0]?.file;
  const job = {
    from: parcel.zip || !file ? { items: parcel.items } : { file },
    name: parcel.name,
    type: parcel.zip ? "application/zip" : (file?.type || "application/octet-stream").slice(0, 200),
    rpId: ("self" in to ? to.self : to.link).namespace.canonicalRpId,
    to: "self" in to ? { self: to.self.masterPrk! } : { link: to.link.recipientPkRaw },
  };
  return parcel.size < BIG ? here(encryptBlob(job, onProgress)) : inWorker<Blob>({ encrypt: job }, onProgress);
}

export type Decrypted = { blob: Blob; metadata: Metadata };

/** Decrypts it. The result is only there once every byte has proved to be right. */
export function decrypt(file: Blob, identity: Identity, onProgress: Progress): Going<Decrypted> {
  const { namespace, keyPair, staticPkRaw, masterPrk } = identity;
  if (file.size < BIG) return here(decryptBlob(file, new NamespaceSet([namespace.canonicalRpId]), async () => identity, onProgress));
  return inWorker<Decrypted>({ decrypt: { file, rpId: namespace.canonicalRpId, keyPair, staticPk: staticPkRaw, masterPrk } }, onProgress);
}

// A small job can't be stopped, but it's over in a moment, and then nobody takes its result.
const here = <T>(result: Promise<T>): Going<T> => ({ result, cancel: () => {} });

function inWorker<T>(job: Job, onProgress: Progress): Going<T> {
  const worker = new Worker(new URL("./worker.js", import.meta.url), { type: "module" });
  const result = new Promise<T>((resolve, reject) => {
    worker.onmessage = ({ data }: MessageEvent) => {
      if (data.kind === "progress") return onProgress(data.done, data.total);
      worker.terminate();
      if (data.kind === "done") resolve(data.result);
      else reject(data.code ? new FileKeyError(data.message, data.code) : Object.assign(new Error(data.message), { name: data.name }));
    };
    worker.onerror = (e) => {
      worker.terminate();
      reject(new Error((e as ErrorEvent).message || "the worker couldn't start"));
    };
    worker.postMessage(job);
  });
  return { result, cancel: () => worker.terminate() };
}
