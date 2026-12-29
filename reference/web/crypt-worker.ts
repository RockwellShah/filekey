// Encrypts and decrypts big files off the main thread, so that the page keeps up. Small ones stay on the page (crypt.ts
// says which is which). Both run the same code: blob-encrypt.ts and blob-decrypt.ts.
//
// A passkey can't be asked for in here (a Worker has no navigator.credentials), so the page sends the keys along with the
// job. They're the ones it holds itself, and this worker is the same bundle from the same place, so nothing new gets to see
// them. An Identity and a Namespace are classes that don't survive the trip, so they're put together again here (a CryptoKey
// does survive it).
//
// One worker does one job. The page stops it by ending the worker, so there's no cancel in here.
//
// If what the page and the worker say to each other changes, this file needs a new name: a tab that has been open since
// before an update still asks for the worker it knows (worker.ts is there for the tabs from before 1.14).
import { FileKeyError, Namespace, NamespaceSet, type Identity } from "../src/index.js";
import { decryptBlob } from "./blob-decrypt.js";
import { encryptBlob, type EncryptJob } from "./blob-encrypt.js";

export type DecryptJob = { file: Blob; rpId: string; keyPair: CryptoKeyPair; staticPk: Uint8Array; masterPrk?: Uint8Array };
export type Job = { encrypt: EncryptJob } | { decrypt: DecryptJob };

// tsconfig uses the DOM lib (not WebWorker), so `self` is typed as Window; narrow to the bits we use.
const ctx = self as unknown as { onmessage: ((e: MessageEvent) => void) | null; postMessage: (m: unknown) => void };
const progress = (done: number, total: number) => ctx.postMessage({ kind: "progress", done, total });

function run(job: Job): Promise<unknown> {
  if ("encrypt" in job) return encryptBlob(job.encrypt, progress);
  const { file, rpId, keyPair, staticPk, masterPrk } = job.decrypt;
  const identity: Identity = { namespace: new Namespace(rpId), keyPair, staticPkRaw: staticPk, masterPrk };
  return decryptBlob(file, new NamespaceSet([rpId]), async () => identity, progress);
}

/** The key that came with the job, if it takes one. It's this worker's own. */
const keyOf = (job: Job) => ("decrypt" in job ? job.decrypt.masterPrk : "self" in job.encrypt.to ? job.encrypt.to.self : undefined);

ctx.onmessage = (e: MessageEvent) => {
  const job = e.data as Job;
  run(job)
    .finally(() => keyOf(job)?.fill(0))
    .then((result) => ctx.postMessage({ kind: "done", result }))
    // An error's class doesn't survive the trip either, so what the page needs goes along (crypt.ts puts it together again).
    .catch((err: Error & { file?: string }) =>
      ctx.postMessage({ kind: "error", code: err instanceof FileKeyError ? err.code : "", name: err?.name, message: err?.message, file: err?.file }));
};
