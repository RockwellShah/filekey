// Encrypts a file, or a folder's or several files' .zip, held as Blobs (a File is a Blob) into one .filekey, without
// reading it whole. The page (crypt.ts) runs this for small ones and the worker (crypt-worker.ts) for big ones, so
// there's one way to encrypt whatever the size. blob-decrypt.ts is the way back.
//
// It takes plain values and keys rather than an Identity or a Namespace: those are classes, and they'd lose their methods
// on the way to the worker.
import { deriveIdentityFromPrf, encryptStream, selfEncryptStream, Namespace, type ByteSource, type Metadata } from "../src/index.js";
import { ensureReadable } from "./blob-decrypt.js";
import { zipBundleToBlob, type BundleItem } from "./bundle.js";

export interface EncryptJob {
  /** What goes in: one file as it is, or everything in the list as one .zip. */
  from: { file: Blob } | { items: BundleItem[] };
  /** Its name and type once it's decrypted again. */
  name: string;
  type: string;
  /** The site whose passkeys open it. */
  rpId: string;
  /**
   * Who can open it. You alone: suite 0x02, straight from your passkey's master_prk (no public key in the file, and safe
   * from quantum computers). Or whoever a link belongs to: suite 0x01, to their public key. One of the two has to be named,
   * so a mistake can't quietly encrypt for the wrong one.
   */
  to: { self: Uint8Array } | { link: Uint8Array };
}

export type Progress = (done: number, total: number) => void;

function read(blob: Blob, onRead: (upTo: number) => void): ByteSource {
  return {
    size: blob.size,
    async slice(start: number, end: number): Promise<Uint8Array> {
      const stop = Math.min(end, blob.size);
      const bytes = new Uint8Array(await blob.slice(start, stop).arrayBuffer());
      onRead(stop);
      return bytes;
    },
  };
}

export async function encryptBlob(job: EncryptJob, onProgress?: Progress): Promise<Blob> {
  const namespace = new Namespace(job.rpId);
  let plaintext: ByteSource;
  if ("items" in job.from) {
    // Everything is read twice, once into the .zip and once out of it, and each time counts for half.
    const total = job.from.items.reduce((sum, item) => sum + item.file.size, 0);
    const zip = await zipBundleToBlob(job.from.items, (done) => onProgress?.(Math.round(done / 2), total));
    await ensureReadable(zip);
    plaintext = read(zip, (done) => onProgress?.(Math.min(total, Math.round((total + done) / 2)), total));
  } else {
    const { file } = job.from;
    plaintext = read(file, (done) => onProgress?.(done, file.size));
  }
  const metadata: Omit<Metadata, "originalSize"> = { filename: job.name, mimeType: job.type, createdAtUnixMs: Date.now(), extras: new Map() };
  const stream = "self" in job.to
    ? selfEncryptStream({ masterPrk: job.to.self, namespace, plaintext, metadata })
    // Whoever opens a link has no passkey here, so the file comes from a sender made up for it and forgotten afterwards.
    : encryptStream({
        senderIdentity: await deriveIdentityFromPrf(crypto.getRandomValues(new Uint8Array(32)), namespace),
        recipientPkRaw: job.to.link,
        namespace,
        plaintext,
        metadata,
      });
  // A Blob for every piece, so that the browser can keep them on disk and a big file needn't fit in memory.
  const pieces: Blob[] = [];
  for await (const piece of stream) pieces.push(new Blob([piece as unknown as BlobPart]));
  const blob = new Blob(pieces, { type: "application/octet-stream" });
  await ensureReadable(blob);
  return blob;
}
