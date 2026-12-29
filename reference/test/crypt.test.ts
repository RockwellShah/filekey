import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { unzipSync } from "fflate";
import {
  decodeShareKey, deriveIdentityFromPrf, encodeShareKey, encryptToSelf, encryptToShareKey, Namespace, NamespaceSet, parseHeader,
  type Identity,
} from "../src/index.js";
import type { BundleItem } from "../web/bundle.js";
import { BIG, decrypt, encrypt, freeName, kindOf, parcelOf } from "../web/crypt.js";

// What the page encrypts and decrypts with. The files are the same as before, so what's checked here most is that they
// still go both ways.

const NS = new Namespace("filekey.app"), SET = new NamespaceSet(["filekey.app"]);
let mine: Identity, another: Identity;
beforeAll(async () => {
  [mine, another] = await Promise.all([1, 2].map((n) => deriveIdentityFromPrf(new Uint8Array(32).fill(n), NS))) as [Identity, Identity];
});

const text = (bytes: ArrayBuffer | Uint8Array) => new TextDecoder().decode(bytes);
const loose = (name: string, content = name): BundleItem => ({ path: name, file: new File([content], name, { type: "application/pdf" }), fromFolder: false });
const inFolder = (path: string): BundleItem => ({ path, file: new File([path], path.split("/").pop()!), fromFolder: true });
const linkOf = (identity: Identity) => decodeShareKey(encodeShareKey(identity.staticPkRaw, NS), SET);
const suite = async (blob: Blob) => parseHeader(new Uint8Array(await blob.slice(0, 12).arrayBuffer())).suiteId;
const quiet = () => {};

describe("what goes into one file", () => {
  test("a file goes in as it is", () => {
    const parcel = parcelOf([loose("tax.pdf")]);
    expect(parcel).toMatchObject({ zip: false, name: "tax.pdf", shown: "tax.pdf", size: 7 });
  });

  test("a folder, and several files, go in as one .zip", () => {
    expect(parcelOf([inFolder("Photos/a.jpg")])).toMatchObject({ zip: true, name: "Photos.zip", shown: "Photos" });
    expect(parcelOf([loose("a"), loose("b")])).toMatchObject({ zip: true, name: "filekey-bundle.zip", shown: "2 files" });
    expect(parcelOf([inFolder("Photos/a.jpg"), loose("b")])).toMatchObject({ name: "filekey-bundle.zip", shown: "2 files" });
  });

  test("a second .zip in the same visit gets another name, and a file keeps its own", () => {
    const taken = new Set<string>();
    const names = [1, 2, 3].map(() => {
      const name = freeName(parcelOf([loose("a"), loose("b")]), taken);
      taken.add(name);
      return name;
    });
    expect(names).toEqual(["filekey-bundle.zip", "filekey-bundle-2.zip", "filekey-bundle-3.zip"]);
    expect(freeName(parcelOf([loose("a.zip")]), new Set(["a.zip"]))).toBe("a.zip");
  });

  test("a name that a .filekey can't hold is made one that it can", async () => {
    const parcel = parcelOf([loose(" a/b\\c\u0007\n.txt ")]);
    expect(parcel.name).toBe("a_b_c.txt");
    const locked = await encrypt(parcel, { self: mine }, quiet).result;
    expect((await decrypt(locked, mine, quiet).result).metadata.filename).toBe("a_b_c.txt");
    for (const name of [" ", " . ", ".. "]) expect(parcelOf([loose(name)]).name).toBe("file");
  });
});

describe("there and back", () => {
  test("for yourself, with suite 0x02", async () => {
    const parcel = parcelOf([loose("tax.pdf", "numbers")]);
    const locked = await encrypt(parcel, { self: mine }, quiet).result;
    expect(await suite(locked)).toBe(0x02);
    const { blob, metadata } = await decrypt(locked, mine, quiet).result;
    expect(await blob.text()).toBe("numbers");
    expect(metadata).toMatchObject({ filename: "tax.pdf", mimeType: "application/pdf", originalSize: 7 });
    expect(blob.type).toBe("application/pdf");
    await expect(decrypt(locked, another, quiet).result).rejects.toThrow();
  });

  test("for whoever sent the link, with suite 0x01, and nobody else, not even who encrypted it", async () => {
    const parcel = parcelOf([loose("for you.txt", "hello")]);
    const locked = await encrypt(parcel, { link: linkOf(mine) }, quiet).result;
    expect(await suite(locked)).toBe(0x01);
    expect(await (await decrypt(locked, mine, quiet).result).blob.text()).toBe("hello");
    await expect(decrypt(locked, another, quiet).result).rejects.toThrow();
  });

  test("a folder", async () => {
    const parcel = parcelOf([inFolder("Photos/a.jpg"), inFolder("Photos/more/b.jpg")]);
    const locked = await encrypt(parcel, { self: mine }, quiet).result;
    const { blob, metadata } = await decrypt(locked, mine, quiet).result;
    expect(metadata).toMatchObject({ filename: "Photos.zip", mimeType: "application/zip" });
    const files = unzipSync(new Uint8Array(await blob.arrayBuffer()));
    expect(Object.keys(files)).toEqual(["Photos/a.jpg", "Photos/more/b.jpg"]);
    expect(text(files["Photos/more/b.jpg"]!)).toBe("Photos/more/b.jpg");
  });

  test("an empty file", async () => {
    const locked = await encrypt(parcelOf([loose("empty.txt", "")]), { self: mine }, quiet).result;
    expect((await (await decrypt(locked, mine, quiet).result).blob.arrayBuffer()).byteLength).toBe(0);
  });

  test("files from before this page still open: your own, and ones that others encrypted for your share key", async () => {
    const metadata = { filename: "old.txt", mimeType: "text/plain", createdAtUnixMs: 1, extras: new Map() };
    const plaintext = new TextEncoder().encode("from before");
    const own = await encryptToSelf({ identity: mine, plaintext, metadata });
    const shared = await encryptToShareKey({
      senderIdentity: another, recipientShareKey: encodeShareKey(mine.staticPkRaw, NS), namespaces: SET, plaintext, metadata,
    });
    for (const bytes of [own, shared]) {
      const opened = await decrypt(new Blob([bytes as unknown as BlobPart]), mine, quiet).result;
      expect(await opened.blob.text()).toBe("from before");
    }
  });

  test("the progress goes from nothing to all of it, also when there's a .zip to make first", async () => {
    const big = new File([new Uint8Array(400_000).fill(7)], "big.bin");
    for (const items of [[{ path: "big.bin", file: big, fromFolder: false }], [{ path: "f/big.bin", file: big, fromFolder: true }]]) {
      const seen: number[] = [];
      let total = 0;
      await encrypt(parcelOf(items), { self: mine }, (done, all) => { seen.push(done); total = all; }).result;
      expect(total).toBe(400_000);
      expect(seen.at(-1)).toBe(400_000);
      expect(seen).toEqual([...seen].sort((a, b) => a - b));
      expect(seen[0]!).toBeLessThan(400_000);
    }
  });
});

describe("the key", () => {
  const zeros = (bytes: Uint8Array) => bytes.every((byte) => !byte);
  const arrays = Object.getPrototypeOf(Uint8Array.prototype) as Uint8Array, { set } = arrays;
  const copiesOf = new Map<unknown, Uint8Array[]>();
  beforeAll(() => {
    arrays.set = function (from, at) {
      copiesOf.get(from)?.push(this);
      return set.call(this, from, at);
    };
  });
  afterAll(() => void (arrays.set = set));
  /** Keys that the page has, and every copy that's made of the one that matters. */
  const watched = () => {
    const masterPrk = mine.masterPrk!.slice(), copies: Uint8Array[] = [];
    copiesOf.set(masterPrk, copies);
    return { keys: { ...mine, masterPrk }, copies };
  };

  test("can be wiped while it's in use: each job has a copy, which goes when the job is over", async () => {
    // A folder becomes a .zip first, so its key is only needed later.
    for (const parcel of [parcelOf([loose("a.jpg")]), parcelOf([inFolder("Photos/a.jpg")])]) {
      const one = watched(), other = watched();
      const locking = encrypt(parcel, { self: one.keys }, quiet);
      one.keys.masterPrk.fill(0);
      const locked = await locking.result;
      const opening = decrypt(locked, other.keys, quiet);
      other.keys.masterPrk.fill(0);
      expect((await opening.result).metadata.filename).toBe(parcel.name);
      expect([...one.copies, ...other.copies].map(zeros)).toEqual([true, true]);
    }
  });

  test("also when it doesn't work out", async () => {
    const { keys, copies } = watched();
    const theirs = await encrypt(parcelOf([loose("a.txt")]), { self: another }, quiet).result;
    await expect(decrypt(theirs, keys, quiet).result).rejects.toThrow();
    expect(copies.map(zeros)).toEqual([true]);
  });

  test("goes at once when a small job is cancelled, however slow the disk is, and nothing comes of that job", async () => {
    const theirs = await encrypt(parcelOf([loose("a.jpg")]), { self: mine }, quiet).result;
    for (const what of ["a file", "a folder", "a locked file"]) {
      const { keys, copies } = watched();
      let answer!: () => void;
      const disk = new Promise<void>((resolve) => (answer = resolve));
      const file = new File([what === "a locked file" ? theirs : "jpg"], "a.jpg"), part = file.slice.bind(file);
      file.slice = (...at) => {
        const piece = part(...at), read = piece.arrayBuffer.bind(piece);
        return Object.assign(piece, { arrayBuffer: () => disk.then(read) });
      };
      const seen: number[] = [], see = (done: number) => void seen.push(done);
      const { result, cancel } = what === "a locked file" ? decrypt(file, keys, see)
        : encrypt(parcelOf([{ path: "Photos/a.jpg", file, fromFolder: what === "a folder" }]), { self: keys }, see);
      await new Promise((r) => setTimeout(r, 5));
      expect(copies.map(zeros)).toEqual([false]);
      cancel();
      expect(copies.map(zeros)).toEqual([true]);
      answer();
      await expect(result).rejects.toThrow();
      expect(seen).toEqual([]);
    }
    // This one has nothing to read, so nothing on the way would stop it.
    const { result, cancel } = encrypt(parcelOf([loose("empty.txt", "")]), { self: watched().keys }, quiet);
    cancel();
    await expect(result).rejects.toMatchObject({ name: "AbortError" });
    // And this one is cancelled when it has read everything.
    let stop = () => {};
    const read = encrypt(parcelOf([loose("a.txt")]), { self: watched().keys }, (done, total) => done === total && stop());
    stop = read.cancel;
    await expect(read.result).rejects.toMatchObject({ name: "AbortError" });
  });

  test("goes when there's no worker for a big job", async () => {
    const real = globalThis.Worker, file = { size: BIG, name: "big.bin", type: "" } as File;
    globalThis.Worker = class { constructor() { throw new Error("no workers here"); } } as unknown as typeof Worker;
    try {
      for (const job of [(keys: Identity) => encrypt(parcelOf([{ path: "big.bin", file, fromFolder: false }]), { self: keys }, quiet), (keys: Identity) => decrypt(file, keys, quiet)]) {
        const { keys, copies } = watched();
        const { result, cancel } = job(keys);
        await expect(result).rejects.toThrow("no workers here");
        cancel();
        expect(copies.map(zeros)).toEqual([true]);
      }
    } finally {
      globalThis.Worker = real;
    }
  });

  test("encrypts nothing any more once it has been wiped", async () => {
    const { keys } = watched();
    const locked = await encrypt(parcelOf([loose("a.txt")]), { self: keys }, quiet).result;
    keys.masterPrk.fill(0);
    expect(() => encrypt(parcelOf([loose("a.txt")]), { self: keys }, quiet)).toThrow("these keys can't encrypt for yourself");
    await expect(decrypt(locked, keys, quiet).result).rejects.toThrow();
  });
});

describe("what a file is", () => {
  const start = (...bytes: number[]) => new Blob([new TextEncoder().encode("FKEY"), new Uint8Array(bytes)]);

  test("goes by its first bytes", async () => {
    const locked = await encrypt(parcelOf([loose("a")]), { self: mine }, quiet).result;
    expect(await kindOf(locked)).toBe("ours");
    expect(await kindOf(new Blob(["just text, and long enough"]))).toBe("other");
    expect(await kindOf(new Blob([]))).toBe("other");
    expect(await kindOf(locked.slice(0, 8))).toBe("unknown"); // the rest of it got lost
    expect(await kindOf(start(9, 9, 9, 9, 9, 9, 9, 9))).toBe("unknown");
  });
});
