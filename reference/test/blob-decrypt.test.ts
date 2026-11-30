import { describe, test, expect } from "bun:test";
import {
  Namespace,
  NamespaceSet,
  FileKeyError,
  CHUNK_SIZE,
  GCM_TAG_LEN,
  deriveIdentity,
  deriveIdentityFromPrf,
  masterPrkFromPrfSecret,
  encodeRecoveryBip39,
  decodeRecoveryAuto,
  encrypt,
  encryptToSelf,
  type Metadata,
} from "../src/index.js";
import { decryptBlob, ensureReadable } from "../web/blob-decrypt.js";

// The offline recovery tool (web/recover.ts) decrypts through decryptBlob, with the identity rebuilt from
// the recovery code alone. These tests follow that path.
const NS = new Namespace("filekey.app");
const SET = new NamespaceSet(["filekey.app"]);
const prf = new Uint8Array(32).fill(0x42);
const meta: Omit<Metadata, "originalSize"> = { filename: "scan.pdf", mimeType: "application/pdf", createdAtUnixMs: 1_700_000_000_000, extras: new Map() };

const blobOf = (u: Uint8Array) => new Blob([u as unknown as BlobPart]);

function randomBytes(n: number): Uint8Array {
  const a = new Uint8Array(n);
  for (let o = 0; o < n; o += 65536) crypto.getRandomValues(a.subarray(o, Math.min(o + 65536, n)));
  return a;
}

// What recover.ts does: recovery code -> master_prk -> deriveIdentity for the file's namespace.
function fromRecoveryCode() {
  const code = encodeRecoveryBip39(masterPrkFromPrfSecret(prf));
  const masterPrk = decodeRecoveryAuto(code, SET).masterPrk;
  return (ns: Namespace) => deriveIdentity(masterPrk, ns);
}

const TAIL = 123; // plaintext bytes in the last (short) chunk
const plaintext = randomBytes(3 * CHUNK_SIZE + TAIL); // 4 chunks
const LAST_CHUNK_CT = TAIL + GCM_TAG_LEN;

async function selfFile(): Promise<Uint8Array> {
  return encryptToSelf({ identity: await deriveIdentityFromPrf(prf, NS), plaintext, metadata: meta });
}

describe("decryptBlob (offline recovery tool)", () => {
  test("a self-encrypted file opens from the recovery code, byte for byte, with progress", async () => {
    let done = 0, total = 0;
    const res = await decryptBlob(blobOf(await selfFile()), SET, fromRecoveryCode(), (d, t) => { done = d; total = t; });
    expect(res.metadata.filename).toBe("scan.pdf");
    expect(res.blob.type).toBe("application/pdf");
    expect(res.blob.size).toBe(plaintext.length);
    expect(Buffer.from(await res.blob.arrayBuffer()).equals(Buffer.from(plaintext))).toBe(true);
    expect([done, total]).toEqual([plaintext.length, plaintext.length]);
  });

  test("a file shared to you (suite 0x01) opens too", async () => {
    const sender = await deriveIdentityFromPrf(new Uint8Array(32).fill(0x07), NS);
    const me = await deriveIdentityFromPrf(prf, NS);
    const file = await encrypt({ senderIdentity: sender, recipientPkRaw: me.staticPkRaw, namespace: NS, plaintext, metadata: meta });
    const res = await decryptBlob(blobOf(file), SET, fromRecoveryCode());
    expect(Buffer.from(await res.blob.arrayBuffer()).equals(Buffer.from(plaintext))).toBe(true);
  });

  test("reads the file in slices, never whole", async () => {
    const blob = blobOf(await selfFile());
    let biggest = 0;
    // No arrayBuffer()/text()/stream() here: reading the whole file any other way than slice() throws.
    const spy = {
      size: blob.size,
      slice(start?: number, end?: number) { biggest = Math.max(biggest, (end ?? blob.size) - (start ?? 0)); return blob.slice(start, end); },
    } as unknown as Blob;
    const res = await decryptBlob(spy, SET, fromRecoveryCode());
    expect(res.blob.size).toBe(plaintext.length);
    expect(biggest).toBeLessThanOrEqual(CHUNK_SIZE + GCM_TAG_LEN);
    expect(biggest).toBeLessThan(blob.size / 3);
  });

  test("a file cut at a chunk boundary throws after decrypting a prefix, and releases nothing", async () => {
    const file = await selfFile();
    const cut = file.subarray(0, file.length - LAST_CHUNK_CT); // drop the whole last chunk: every remaining chunk is intact
    let done = 0;
    const err = await decryptBlob(blobOf(cut), SET, fromRecoveryCode(), (d) => { done = d; }).catch((e: unknown) => e);
    expect(err).toBeInstanceOf(FileKeyError);
    expect(done).toBe(2 * CHUNK_SIZE); // two chunks authenticated and were held, then dropped with the error
  });

  test("a tampered last chunk throws, and releases nothing", async () => {
    const file = await selfFile();
    const bad = file.slice();
    bad[bad.length - 1]! ^= 0x01;
    let done = 0;
    const err = await decryptBlob(blobOf(bad), SET, fromRecoveryCode(), (d) => { done = d; }).catch((e: unknown) => e);
    expect(err).toBeInstanceOf(FileKeyError);
    expect((err as FileKeyError).code).toBe("auth_failed");
    expect(done).toBe(3 * CHUNK_SIZE);
  });

  test("a file for another site keeps its wrong_namespace code (the tool's error message depends on it)", async () => {
    const err = await decryptBlob(blobOf(await selfFile()), new NamespaceSet(["example.com"]), fromRecoveryCode()).catch((e: unknown) => e);
    expect((err as FileKeyError).code).toBe("wrong_namespace");
  });
});

describe("ensureReadable (can the browser keep the result?)", () => {
  // Stands in for a Blob the browser couldn't keep: Chrome fails every read of one with NotReadableError.
  const unkept = (size: number, reads: number[] = []) => ({
    size,
    slice(start?: number, end?: number) {
      reads.push(start ?? 0);
      return { arrayBuffer: () => Promise.reject(new DOMException("The requested file could not be read", "NotReadableError")) };
    },
  }) as unknown as Blob;

  test("a Blob the browser kept passes", async () => {
    await ensureReadable(blobOf(randomBytes(1000)));
  });

  test("an unreadable Blob throws out_of_space after reading only its last byte", async () => {
    const reads: number[] = [];
    const err = await ensureReadable(unkept(5 * 2 ** 30, reads)).catch((e: unknown) => e);
    expect(err).toBeInstanceOf(FileKeyError);
    expect((err as FileKeyError).code).toBe("out_of_space");
    expect(reads).toEqual([5 * 2 ** 30 - 1]);
  });

  test("an empty Blob passes without a read", async () => {
    const reads: number[] = [];
    await ensureReadable(unkept(0, reads));
    expect(reads).toEqual([]);
  });
});
