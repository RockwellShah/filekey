// Decrypt a .filekey held as a Blob (a File is a Blob) without reading it whole, for the web app (crypt.ts and
// crypt-worker.ts) and for the offline recovery tool (recover.ts). The file is read in slices through a ByteSource and
// each plaintext chunk is kept as a Blob part, which the browser can page to disk, so files too big for memory
// still open.
//
// Release is all-or-nothing: the plaintext Blob is only built after decryptStream's generator finishes
// without throwing, which means every chunk authenticated and the stream ended where the header said.
// decryptStream yields authenticated chunks before it can detect truncation (it throws after the last
// one), so a failed file throws here and its partial plaintext is dropped, never offered for download.
//
// The browser has to be able to keep the result, too. Chrome holds Blob data in memory up to a quota and
// pages the rest to disk; where it can't (a private window never pages, or the disk is full) it marks the
// Blob unreadable instead of failing where it was built. ensureReadable checks the finished Blob, so that
// case is an error here rather than a Download link whose download fails. blob-encrypt.ts checks what it made
// the same way.
import { FileKeyError, decryptStream, type ByteSource, type Identity, type Metadata, type Namespace, type NamespaceSet } from "../src/index.js";

/** A Blob as a random-access ByteSource. */
export function blobSource(blob: Blob): ByteSource {
  return {
    size: blob.size,
    async slice(start: number, end: number): Promise<Uint8Array> {
      return new Uint8Array(await blob.slice(start, Math.min(end, blob.size)).arrayBuffer());
    },
  };
}

export async function decryptBlob(
  file: Blob,
  namespaces: NamespaceSet,
  resolveIdentity: (namespace: Namespace) => Promise<Identity>,
  onProgress?: (done: number, total: number) => void,
): Promise<{ blob: Blob; metadata: Metadata; suiteId: number }> {
  const res = await decryptStream({ file: blobSource(file), namespaces, resolveIdentity });
  const total = res.metadata.originalSize;
  const parts: Blob[] = [];
  let done = 0;
  for await (const pt of res.chunks) {
    parts.push(new Blob([pt as unknown as BlobPart]));
    done += pt.length;
    onProgress?.(done, total);
  }
  const blob = new Blob(parts, { type: res.metadata.mimeType || "application/octet-stream" });
  await ensureReadable(blob);
  return { blob, metadata: res.metadata, suiteId: res.suiteId };
}

/**
 * Throws FileKeyError "out_of_space" if the browser couldn't keep this Blob's data. An unkept Blob fails
 * every read, so reading its last byte is enough, and cheap however big the Blob is.
 */
export async function ensureReadable(blob: Blob): Promise<void> {
  if (blob.size === 0) return;
  try {
    await blob.slice(blob.size - 1).arrayBuffer();
  } catch {
    throw new FileKeyError("the browser couldn't keep the finished file", "out_of_space");
  }
}
