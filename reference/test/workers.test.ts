import { afterEach, beforeAll, describe, expect, test } from "bun:test";
import { mkdtempSync, rmdirSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { unzipSync } from "fflate";
import { deriveIdentityFromPrf, encryptToSelf, Namespace, type Identity } from "../src/index.js";
import type { BundleItem } from "../web/bundle.js";
import { BIG, decrypt, encrypt, parcelOf } from "../web/crypt.js";

// The two workers, really running: the page's own for big files (crypt-worker.ts), and the one for tabs that have been open
// since before 1.14 (worker.ts).

const NS = new Namespace("filekey.app");
let mine: Identity, another: Identity;
beforeAll(async () => {
  [mine, another] = await Promise.all([1, 2].map((n) => deriveIdentityFromPrf(new Uint8Array(32).fill(n), NS))) as [Identity, Identity];
});
const quiet = () => {};
const metadata = (filename: string) => ({ filename, mimeType: "text/plain", createdAtUnixMs: 1, extras: new Map<string, Uint8Array>() });

describe("a big file", () => {
  const big = (): BundleItem => ({ path: "big.bin", file: new File([new Uint8Array(BIG).fill(7)], "big.bin"), fromFolder: false });

  test("goes there and back in the worker, with the progress on the way", async () => {
    const seen: number[] = [];
    /** The page can wipe its key right away: the worker has one of its own. */
    const wiped = <T>(use: (keys: Identity) => T): T => {
      const masterPrk = mine.masterPrk!.slice();
      const going = use({ ...mine, masterPrk });
      masterPrk.fill(0);
      return going;
    };
    const locked = await wiped((self) => encrypt(parcelOf([big()]), { self }, (done) => seen.push(done))).result;
    expect(seen.length).toBeGreaterThan(2);
    expect(seen.at(-1)).toBe(BIG);
    const { blob, metadata } = await wiped((keys) => decrypt(locked, keys, quiet)).result;
    expect(metadata).toMatchObject({ filename: "big.bin", originalSize: BIG });
    expect(blob.size).toBe(BIG);
    // The kind of error survives the trip: another passkey is something else than a worker that broke.
    await expect(decrypt(locked, another, quiet).result).rejects.toMatchObject({ code: expect.stringMatching(/./) });
  }, 30_000);

  test("one in a folder that can't be read is named", async () => {
    // A folder in place of the file: reading that fails on every system. (On a Mac, Bun reads a file that's gone as an empty one.)
    const place = mkdtempSync(join(tmpdir(), "filekey-test-"));
    try {
      const gone = { path: "Photos/gone.jpg", file: Bun.file(place) as unknown as File, fromFolder: true };
      expect(gone.file.size).toBeGreaterThan(0);
      const inFolder = { ...big(), path: "Photos/big.bin", fromFolder: true };
      await expect(encrypt(parcelOf([inFolder, gone]), { self: mine }, quiet).result).rejects.toMatchObject({ file: "Photos/gone.jpg" });
    } finally {
      rmdirSync(place);
    }
  }, 30_000);
});

const real = globalThis.Worker;
afterEach(() => void (globalThis.Worker = real));

describe("the key for a big file", () => {
  const blob = { size: BIG, name: "big.bin", type: "" } as File;

  test("is handed over to the worker, so the page is left with its own", () => {
    const sent: { key: Uint8Array; handedOver: unknown }[] = [];
    globalThis.Worker = class extends EventTarget {
      postMessage(job: any, handedOver: unknown) { sent.push({ key: job.decrypt?.masterPrk ?? job.encrypt.to.self, handedOver }); }
    } as unknown as typeof Worker;
    void encrypt(parcelOf([{ path: "big.bin", file: blob, fromFolder: false }]), { self: mine }, quiet);
    void decrypt(blob, mine, quiet);
    expect(sent.length).toBe(2);
    for (const { key, handedOver } of sent) {
      expect(key).toEqual(mine.masterPrk!);
      expect(key.buffer).not.toBe(mine.masterPrk!.buffer);
      expect(handedOver).toEqual([key.buffer]);
    }
  });

  test("is wiped in there when the job is over", async () => {
    // It's loaded into this test in place of a worker, to see its memory.
    const inside = globalThis as unknown as { onmessage: ((e: { data: unknown }) => void) | null; postMessage: unknown };
    const { onmessage, postMessage } = inside;
    let answered: (answer: { kind: string; result: any }) => void;
    inside.postMessage = (answer: { kind: string; result: any }) => { if (answer.kind !== "progress") answered(answer); };
    try {
      await import("../web/crypt-worker.js");
      const ask = (job: unknown) => new Promise<{ kind: string; result: any }>((resolve) => {
        answered = resolve;
        inside.onmessage!({ data: job });
      });
      const key = (identity: Identity) => identity.masterPrk!.slice(), wiped = new Uint8Array(32);
      const forIt = key(mine), forOpening = key(mine), wrong = key(another);
      const locked = await ask({ encrypt: { from: { file: new Blob(["hello"]) }, name: "a.txt", type: "text/plain", rpId: "filekey.app", to: { self: forIt } } });
      const open = ({ keyPair, staticPkRaw }: Identity, masterPrk: Uint8Array) => ask({ decrypt: { file: locked.result, rpId: "filekey.app", keyPair, staticPk: staticPkRaw, masterPrk } });
      expect(await (await open(mine, forOpening)).result.blob.text()).toBe("hello");
      expect((await open(another, wrong)).kind).toBe("error");
      expect([forIt, forOpening, wrong]).toEqual([wiped, wiped, wiped]);
    } finally {
      Object.assign(inside, { onmessage, postMessage });
    }
  });
});

describe("a worker that breaks", () => {

  test("doesn't leave the page waiting", async () => {
    for (const how of ["error", "messageerror"]) {
      let ended = 0;
      globalThis.Worker = class extends EventTarget {
        postMessage() { queueMicrotask(() => this.dispatchEvent(new Event(how))); }
        terminate() { ended++; }
      } as unknown as typeof Worker;
      const file = { size: BIG, name: "big.bin", type: "" } as File;
      await expect(encrypt(parcelOf([{ path: "big.bin", file, fromFolder: false }]), { self: mine }, quiet).result).rejects.toThrow("worker");
      expect(ended).toBe(1);
    }
  });

  test("or doesn't take the job is ended, and its key is wiped", async () => {
    let ended = 0, key: Uint8Array = new Uint8Array();
    globalThis.Worker = class extends EventTarget {
      postMessage(job: any) {
        key = job.encrypt.to.self;
        expect(key).toEqual(mine.masterPrk!);
        throw new Error("can't be handed over");
      }
      terminate() { ended++; }
    } as unknown as typeof Worker;
    const file = { size: BIG, name: "big.bin", type: "" } as File;
    await expect(encrypt(parcelOf([{ path: "big.bin", file, fromFolder: false }]), { self: mine }, quiet).result).rejects.toThrow("handed over");
    expect(ended).toBe(1);
    expect(key).toEqual(new Uint8Array(32));
  });
});

describe("the worker for tabs from before 1.14", () => {
  // What 1.13.2's page sends, and what it makes of the answer.
  const ask = (job: Record<string, unknown>) => new Promise<{ kind: string; code?: string; blob: Blob; shareSource?: Blob; metadata?: { filename: string } }>((resolve, reject) => {
    const worker = new Worker(new URL("../web/worker.ts", import.meta.url), { type: "module" });
    worker.onmessage = ({ data }) => {
      if (data.kind === "progress") return;
      worker.terminate();
      resolve(data);
    };
    worker.onerror = (e) => reject(new Error(e.message));
    worker.postMessage({ rpId: "filekey.app", ...job });
  });
  const from = () => ({ senderKeyPair: mine.keyPair, senderPk: mine.staticPkRaw });
  const back = async (blob: Blob, identity: Identity) => (await decrypt(blob, identity, quiet).result).blob;

  test("still encrypts: for oneself, for somebody else, and a folder", async () => {
    const own = await ask({ kind: "encrypt", ...from(), recipientPk: mine.staticPkRaw, blob: new Blob(["mine"]), metadata: metadata("a.txt"), selfEncrypt: true, senderMasterPrk: mine.masterPrk });
    expect(await (await back(own.blob, mine)).text()).toBe("mine");
    const theirs = await ask({ kind: "encrypt", ...from(), recipientPk: another.staticPkRaw, blob: new Blob(["theirs"]), metadata: metadata("a.txt") });
    expect(await (await back(theirs.blob, another)).text()).toBe("theirs");
    const items: BundleItem[] = [{ path: "Photos/a.jpg", file: new File(["jpg"], "a.jpg"), fromFolder: true }];
    const folder = await ask({ kind: "zipEncrypt", ...from(), recipientPk: mine.staticPkRaw, items, totalBytes: 3, metadata: metadata("Photos.zip"), selfEncrypt: true, senderMasterPrk: mine.masterPrk });
    for (const zip of [await back(folder.blob, mine), folder.shareSource!]) {
      expect(Object.keys(unzipSync(new Uint8Array(await zip.arrayBuffer())))).toEqual(["Photos/a.jpg"]);
    }
  });

  test("still decrypts, and says what's wrong when it can't", async () => {
    const file = new Blob([(await encryptToSelf({ identity: mine, plaintext: new TextEncoder().encode("hello"), metadata: metadata("a.txt") })) as unknown as BlobPart]);
    const job = (identity: Identity) => ({ kind: "decrypt", rpIds: ["filekey.app"], keyPair: identity.keyPair, staticPk: identity.staticPkRaw, file, masterPrk: identity.masterPrk });
    const opened = await ask(job(mine));
    expect(opened).toMatchObject({ kind: "done", metadata: { filename: "a.txt" } });
    expect(await opened.blob.text()).toBe("hello");
    expect(await ask(job(another))).toMatchObject({ kind: "error", code: expect.stringMatching(/./) });
  });
});
