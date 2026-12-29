import { describe, test, expect, spyOn } from "bun:test";
import { unzipSync } from "fflate";
import {
  Namespace,
  NamespaceSet,
  deriveIdentityFromPrf,
  encryptToSelf,
  encryptStream,
  decrypt,
  bytesSource,
  type Identity,
  type Metadata,
} from "../src/index.js";
import {
  collectFromDrop,
  zipBundleToBlob,
  crc32,
  zipLocalHeader,
  zipCentralRecord,
  zipEndRecords,
  zipDosTime,
  type BundleItem,
  type ZipEntry,
} from "../web/bundle.js";

const NS = new Namespace("filekey.app");
const SET = new NamespaceSet(["filekey.app"]);
const meta: Omit<Metadata, "originalSize"> = { filename: "F.zip", mimeType: "application/zip", createdAtUnixMs: 1_700_000_000_000, extras: new Map() };

function items(): BundleItem[] {
  const big = new Uint8Array(300_000);
  for (let i = 0; i < big.length; i += 65536) crypto.getRandomValues(big.subarray(i, Math.min(i + 65536, big.length)));
  return [
    { path: "F/a.txt", file: new File([new Uint8Array([1, 2, 3, 4, 5])], "a.txt"), fromFolder: true },
    { path: "F/sub/b.bin", file: new File([big as unknown as BlobPart], "b.bin"), fromFolder: true },
    { path: "F/empty/", file: new File([], "empty"), fromFolder: true },
  ];
}
const entriesOf = (u: Uint8Array) => Object.keys(unzipSync(u)).sort();

describe("what was dropped", () => {
  // Enough of the browser's side of it: its list is empty as soon as anything else gets a turn. `unreadable` is what the person
  // may not look into, or what's gone by now.
  type Entry = { name: string };
  const entry = (name: string, inside?: Entry[], unreadable = false): Entry => ({
    name, isFile: !inside, isDirectory: !!inside,
    file: (done: (f: File) => void, failed: (e: Error) => void) => (unreadable ? failed(new DOMException("gone", "NotFoundError")) : done(new File([name], name))),
    createReader: () => {
      const batches = [inside!, []];
      return { readEntries: (done: (batch: Entry[]) => void, failed: (e: Error) => void) => (unreadable ? failed(new DOMException("no", "NotReadableError")) : done(batches.shift()!)) };
    },
  }) as Entry;
  type Item = { kind: string; webkitGetAsEntry?: () => unknown; getAsFile: () => File | null };
  function drop(items: Item[]): DataTransfer {
    let gone = false;
    queueMicrotask(() => (gone = true));
    const now = <T>(get: () => T) => () => (gone ? null : get());
    return {
      get items() {
        return items.map((i) => ({ ...i, webkitGetAsEntry: i.webkitGetAsEntry && now(i.webkitGetAsEntry), getAsFile: now(i.getAsFile) }));
      },
    } as unknown as DataTransfer;
  }
  const paths = async (items: Item[]) => (await collectFromDrop(drop(items))).map((i) => [i.path, i.fromFolder]);
  const none = () => null;

  test("files, folders and what's in them, and folders with nothing in them", async () => {
    const photos = entry("Photos", [entry("a.jpg"), entry("more", [entry("b.jpg")]), entry("empty", [])]);
    expect(await paths([{ kind: "file", webkitGetAsEntry: () => entry("x.txt"), getAsFile: none }, { kind: "file", webkitGetAsEntry: () => photos, getAsFile: none }])).toEqual([
      ["x.txt", false], ["Photos/a.jpg", true], ["Photos/more/b.jpg", true], ["Photos/empty/", true],
    ]);
  });

  test("something that isn't on the disk comes along too, next to something that is", async () => {
    const picture: Item = { kind: "file", webkitGetAsEntry: none, getAsFile: () => new File(["png"], "image.png") };
    const onDisk: Item = { kind: "file", webkitGetAsEntry: () => entry("x.txt"), getAsFile: none };
    expect(await paths([onDisk, picture])).toEqual([["x.txt", false], ["image.png", false]]);
    expect(await paths([{ kind: "file", getAsFile: () => new File([], "old browser.txt") }])).toEqual([["old browser.txt", false]]);
  });

  test("a folder that can't be read, or not all of it, is named, and the rest comes along", async () => {
    const quiet = spyOn(console, "error").mockImplementation(() => {});
    const onDisk = (e: Entry): Item => ({ kind: "file", webkitGetAsEntry: () => e, getAsFile: none });
    const photos = entry("Photos", [entry("a.jpg"), entry("private", [], true)]);
    const music = entry("Music", [entry("b.mp3"), entry("gone.mp3", undefined, true)]);
    const found = await collectFromDrop(drop([photos, entry("x.txt"), music, entry("Papers", [entry("c.pdf")]), entry("gone.txt", undefined, true)].map(onDisk)));
    expect(found.map((i) => [i.path, i.fromFolder, !!i.unreadable])).toEqual([
      ["Photos", false, true], ["x.txt", false, false], ["Music", false, true], ["Papers/c.pdf", true, false], ["gone.txt", false, true],
    ]);
    expect(quiet).toHaveBeenCalledTimes(3);
    quiet.mockRestore();
  });

  test("two folders of the same name aren't mixed up", async () => {
    const onDisk = (e: Entry): Item => ({ kind: "file", webkitGetAsEntry: () => e, getAsFile: none });
    expect(await paths([entry("Photos", [entry("a.jpg")]), entry("Photos", [entry("a.jpg"), entry("more", [])]), entry("Photos", [])].map(onDisk))).toEqual([
      ["Photos/a.jpg", true], ["Photos (2)/a.jpg", true], ["Photos (2)/more/", true], ["Photos (3)/", true],
    ]);
  });

  test("nor are two that a Mac or Windows takes for the same", async () => {
    const onDisk = (e: Entry): Item => ({ kind: "file", webkitGetAsEntry: () => e, getAsFile: none });
    const [one, two] = ["r\u00e9sum\u00e9.txt", "Re\u0301sume\u0301.txt"], greek = ["\u1fb4", "\u1fb3\u0301"]; // two ways to write an é, and an ᾴ
    expect(await paths([entry("Photos", [entry("a.jpg")]), entry("photos", [entry("a.jpg")]), entry(one), entry(two), entry("Straße"), entry("STRASSE"), ...greek.map((name) => entry(name))].map(onDisk))).toEqual([
      ["Photos/a.jpg", true], ["photos (2)/a.jpg", true], [one, false], [two.replace(".", " (2)."), false], ["Straße", false], ["STRASSE (2)", false], [greek[0]!, false], [`${greek[1]} (2)`, false],
    ]);
    // Files can be chosen from different places too, in a list of search results say. What's inside a folder keeps its names.
    const chosen = (path: string, fromFolder: boolean): BundleItem => ({ path, file: new File([path], path.split("/").pop()!), fromFolder });
    const zip = async (...items: BundleItem[]) => entriesOf(new Uint8Array(await (await zipBundleToBlob(items)).arrayBuffer()));
    expect(await zip(chosen("a.txt", false), chosen("A.txt", false))).toEqual(["A (2).txt", "a.txt"]);
    expect(await zip(chosen("src/readme", true), chosen("src/README", true))).toEqual(["src/README", "src/readme"]);
  });

  test("nor is a file that has the name of a folder, or of another file", async () => {
    const onDisk = (e: Entry): Item => ({ kind: "file", webkitGetAsEntry: () => e, getAsFile: none });
    const pasted: Item = { kind: "file", webkitGetAsEntry: none, getAsFile: () => new File([], "a.txt") };
    const all = [entry("Photos", [entry("a.jpg")]), entry("Photos", [entry("a.jpg")]), entry("Photos (2)"), entry("a.txt"), entry("Photos")].map(onDisk);
    const expected = ["Photos/a.jpg", "Photos (2)/a.jpg", "Photos (2) (2)", "a.txt", "Photos (3)", "a (2).txt"];
    const found = await collectFromDrop(drop([...all, pasted]));
    expect(found.map((i) => i.path)).toEqual(expected);
    // Those are their names in the archive, too, and no tool that unpacks it finds a file where a folder has to be.
    expect(entriesOf(new Uint8Array(await (await zipBundleToBlob(found)).arrayBuffer()))).toEqual([...expected].sort());
  });

  test("text and links aren't files", async () => {
    expect(await paths([{ kind: "string", webkitGetAsEntry: none, getAsFile: none }])).toEqual([]);
  });
});

async function collectGen(gen: AsyncGenerator<Uint8Array>): Promise<Uint8Array> {
  const parts: Uint8Array[] = [];
  for await (const p of gen) parts.push(p);
  let len = 0;
  for (const p of parts) len += p.length;
  const out = new Uint8Array(len);
  let off = 0;
  for (const p of parts) { out.set(p, off); off += p.length; }
  return out;
}

describe("streaming zip bundle (web/bundle.ts)", () => {
  // Verify the streamed zip directly (don't call zipBundle here: its level-6 deflate runs in a Worker that
  // the bun test runtime can't host for larger entries — a test-env quirk, not a browser/app problem).
  test("zipBundleToBlob yields a valid zip with the expected entries + byte-exact contents", async () => {
    const its = items();
    const streamed = new Uint8Array(await (await zipBundleToBlob(its)).arrayBuffer());
    const names = entriesOf(streamed);
    expect(names).toContain("F/a.txt");
    expect(names).toContain("F/sub/b.bin");
    expect(names).toContain("F/empty/"); // preserved empty directory
    const u = unzipSync(streamed);
    expect(Array.from(u["F/a.txt"]!)).toEqual([1, 2, 3, 4, 5]);
    const original = new Uint8Array(await its[1]!.file.arrayBuffer());
    expect(Array.from(u["F/sub/b.bin"]!)).toEqual(Array.from(original)); // 300KB survives store round-trip byte-for-byte
  });

  test("zipBundleToBlob reports cumulative progress over every source byte", async () => {
    const its = items();
    let last = 0;
    await zipBundleToBlob(its, (b) => { last = b; });
    expect(last).toBe(its.reduce((n, it) => n + it.file.size, 0));
  });

  test("streamed bundle encrypts + decrypts back to the same archive (the large-folder path)", async () => {
    const id: Identity = await deriveIdentityFromPrf(new Uint8Array(32).fill(0x66), NS);
    const its = items();
    const zipBlob = await zipBundleToBlob(its);
    const file = await collectGen(
      encryptStream({ senderIdentity: id, recipientPkRaw: id.staticPkRaw, namespace: id.namespace, plaintext: bytesSource(new Uint8Array(await zipBlob.arrayBuffer())), metadata: meta }),
    );
    const res = await decrypt({ file, namespaces: SET, resolveIdentity: async () => id });
    expect(entriesOf(res.plaintext)).toEqual(entriesOf(new Uint8Array(await zipBlob.arrayBuffer())));
  });
});

// ---- the zip writer itself ----
const le16 = (b: Uint8Array, i: number) => b[i]! | (b[i + 1]! << 8);
const le32 = (b: Uint8Array, i: number) => (le16(b, i) | (le16(b, i + 2) << 16)) >>> 0;
const le64 = (b: Uint8Array, i: number) => le32(b, i) + le32(b, i + 4) * 2 ** 32;
const MAX32 = 0xffffffff;
const GiB = 2 ** 30;

function must(ok: boolean, what: string): asserts ok {
  if (!ok) throw new Error(what);
}

interface ReadEntry { name: string; flags: number; crc: number; size: number; offset: number; time: number; date: number; data: Uint8Array }

/**
 * A strict reader for the layout zipBundleToBlob writes: entries one after another from the first byte, each
 * local header followed by its data and nothing else (no data descriptor), then the central directory, then
 * the end records, with nothing between or after. Every local header must agree with its directory record,
 * a number may sit in a ZIP64 field only where it reads all ones, a directory record with a ZIP64 field has
 * both sizes in it (unzip 6.00 needs that, see web/bundle.ts), and every CRC-32 is checked with Bun's.
 */
function readZip(zip: Uint8Array): { entries: ReadEntry[]; zip64End: boolean } {
  const end = zip.length - 22;
  must(le32(zip, end) === 0x06054b50 && le16(zip, end + 20) === 0, "an end record without a comment, last");
  must(le16(zip, end + 4) === 0 && le16(zip, end + 6) === 0 && le16(zip, end + 8) === le16(zip, end + 10), "one disk");
  let count = le16(zip, end + 10), cdSize = le32(zip, end + 12), cdStart = le32(zip, end + 16), cdEnd = end;
  const zip64End = count === 0xffff || cdSize === MAX32 || cdStart === MAX32;
  if (zip64End) {
    const loc = end - 20;
    must(le32(zip, loc) === 0x07064b50 && le32(zip, loc + 4) === 0 && le32(zip, loc + 16) === 1, "a ZIP64 locator");
    const rec = le64(zip, loc + 8);
    must(rec === loc - 56 && le32(zip, rec) === 0x06064b50 && le64(zip, rec + 4) === 44, "a ZIP64 end record before it");
    must(le16(zip, rec + 12) === 45 && le16(zip, rec + 14) === 45 && le32(zip, rec + 16) === 0 && le32(zip, rec + 20) === 0, "ZIP64 end record versions, disks");
    must(le64(zip, rec + 24) === le64(zip, rec + 32), "ZIP64 entry counts");
    const [c, s, o] = [le64(zip, rec + 32), le64(zip, rec + 40), le64(zip, rec + 48)];
    must((count === 0xffff || count === c) && (cdSize === MAX32 || cdSize === s) && (cdStart === MAX32 || cdStart === o), "end records agree");
    [count, cdSize, cdStart, cdEnd] = [c, s, o, rec];
  }
  must(cdStart + cdSize === cdEnd, "the directory ends where its end records start");
  const entries: ReadEntry[] = [];
  let p = cdStart;
  let next = 0; // where the next local header has to start
  for (let i = 0; i < count; i++) {
    must(le32(zip, p) === 0x02014b50, `entry ${i}: a directory record`);
    const madeBy = le16(zip, p + 4), version = le16(zip, p + 6), flags = le16(zip, p + 8);
    const time = le16(zip, p + 12), date = le16(zip, p + 14), crc = le32(zip, p + 16);
    const n = le16(zip, p + 28), m = le16(zip, p + 30);
    let csize = le32(zip, p + 20), size = le32(zip, p + 24), offset = le32(zip, p + 42);
    must(le16(zip, p + 10) === 0 && le16(zip, p + 32) === 0 && le16(zip, p + 34) === 0 && le16(zip, p + 36) === 0 && le32(zip, p + 38) === 0, `entry ${i}: stored, no comment, disk 0, no attributes`);
    must(madeBy === version && version === (m ? 45 : 20), `entry ${i}: version ${madeBy}/${version} with ${m} extra bytes`);
    const nameBytes = zip.subarray(p + 46, p + 46 + n);
    if (m) {
      let x = p + 46 + n;
      must(le16(zip, x) === 1, `entry ${i}: only a ZIP64 field`);
      const fieldEnd = x + 4 + le16(zip, x + 2);
      must(fieldEnd === p + 46 + n + m, `entry ${i}: the ZIP64 field fills the extra field`);
      x += 4;
      must(size === MAX32 && csize === MAX32, `entry ${i}: a ZIP64 field, so both sizes read all ones`);
      [size, csize] = [le64(zip, x), le64(zip, x + 8)];
      x += 16;
      if (offset === MAX32) {
        offset = le64(zip, x);
        x += 8;
      }
      must(x === fieldEnd, `entry ${i}: the ZIP64 field holds just what reads all ones`);
      must(size >= MAX32 || offset >= MAX32, `entry ${i}: ZIP64 only where needed`);
    } else {
      must(size < MAX32 && csize < MAX32 && offset < MAX32, `entry ${i}: no ZIP64 field, so nothing reads all ones`);
    }
    must(csize === size, `entry ${i}: stored, so both sizes match`);
    must((flags & ~0x0800) === 0 && (flags === 0x0800) === nameBytes.some((b) => b >= 0x80), `entry ${i}: UTF-8 flag only for a non-ASCII name`);
    // Its local header.
    must(offset === next, `entry ${i}: right after the one before`);
    must(le32(zip, offset) === 0x04034b50, `entry ${i}: a local header`);
    const ln = le16(zip, offset + 26), lm = le16(zip, offset + 28);
    must(le16(zip, offset + 4) === (lm ? 45 : 20) && le16(zip, offset + 6) === flags && le16(zip, offset + 8) === 0, `entry ${i}: local version, flags, method`);
    must(le16(zip, offset + 10) === time && le16(zip, offset + 12) === date && le32(zip, offset + 14) === crc, `entry ${i}: local time, date, CRC`);
    must(ln === n && Buffer.from(zip.subarray(offset + 30, offset + 30 + n)).equals(Buffer.from(nameBytes)), `entry ${i}: local name`);
    if (lm) {
      const x = offset + 30 + n;
      must(lm === 20 && le16(zip, x) === 1 && le16(zip, x + 2) === 16 && size >= MAX32, `entry ${i}: a local ZIP64 field of both sizes, for a file of 0xFFFFFFFF bytes or more`);
      must(le32(zip, offset + 18) === MAX32 && le32(zip, offset + 22) === MAX32 && le64(zip, x + 4) === size && le64(zip, x + 12) === size, `entry ${i}: local ZIP64 sizes`);
    } else {
      must(le32(zip, offset + 18) === size && le32(zip, offset + 22) === size && size < MAX32, `entry ${i}: local sizes`);
    }
    const dataStart = offset + 30 + n + lm;
    const data = zip.subarray(dataStart, dataStart + size);
    must(data.length === size && Bun.hash.crc32(data) === crc, `entry ${i}: data and CRC-32`);
    next = dataStart + size;
    entries.push({ name: new TextDecoder().decode(nameBytes), flags, crc, size, offset, time, date, data });
    p += 46 + n + m;
  }
  must(p === cdEnd, "the directory holds its entries and nothing else");
  must(next === cdStart, "the directory starts right after the last entry");
  return { entries, zip64End };
}

const zipBytes = async (its: BundleItem[]) => new Uint8Array(await (await zipBundleToBlob(its)).arrayBuffer());
const fileItem = (path: string, bytes: Uint8Array): BundleItem => ({ path, file: new File([bytes as unknown as BlobPart], path.split("/").pop()!), fromFolder: true });

describe("zip writer (web/bundle.ts)", () => {
  test("crc32 is the standard CRC-32, in one go or in pieces", () => {
    expect(crc32(new TextEncoder().encode("123456789"))).toBe(0xcbf43926);
    expect(crc32(new Uint8Array(0))).toBe(0);
    const buf = new Uint8Array(1_000_003);
    for (let i = 0; i < buf.length; i += 65536) crypto.getRandomValues(buf.subarray(i, Math.min(i + 65536, buf.length)));
    for (const n of [1, 7, 8, 9, 15, 16, 17, 255, 4096, 65537]) expect(crc32(buf.subarray(0, n))).toBe(Bun.hash.crc32(buf.subarray(0, n)));
    const whole = Bun.hash.crc32(buf);
    expect(crc32(buf)).toBe(whole);
    for (const cut of [1, 3, 8, 13, 500_001]) expect(crc32(buf.subarray(cut), crc32(buf.subarray(0, cut)))).toBe(whole);
  });

  test("a small bundle is a plain zip: no data descriptors, no ZIP64, every header in agreement", async () => {
    const its: BundleItem[] = [
      ...items(),
      fileItem("F/a.txt", new Uint8Array(7).fill(9)), // a duplicate path: written as "F/a (2).txt"
      fileItem("F/naïve résumé 📄.txt", new Uint8Array(11).fill(1)),
      fileItem("F/zero.bin", new Uint8Array(0)),
    ];
    const zip = await zipBytes(its);
    const { entries, zip64End } = readZip(zip);
    expect(zip64End).toBe(false);
    expect(entries.map((e) => e.name)).toEqual(["F/a.txt", "F/sub/b.bin", "F/empty/", "F/a (2).txt", "F/naïve résumé 📄.txt", "F/zero.bin"]);
    for (const [i, e] of entries.entries()) {
      expect(Buffer.from(e.data).equals(Buffer.from(await its[i]!.file.arrayBuffer()))).toBe(true);
      expect(e.flags).toBe(e.name.includes("📄") ? 0x0800 : 0);
    }
    // One time for the whole bundle, in local and directory headers alike (readZip checks they agree).
    expect(new Set(entries.map((e) => `${e.time}/${e.date}`)).size).toBe(1);
    expect((entries[0]!.date >> 9) + 1980).toBe(new Date().getFullYear());
    // fflate's reader sees the same archive.
    const u = unzipSync(zip);
    expect(Object.keys(u)).toEqual(entries.map((e) => e.name));
    expect(Array.from(u["F/a (2).txt"]!)).toEqual(Array(7).fill(9));
  });

  test("the sizes written are what was read, so a file that shrinks mid-read still makes a sound zip", async () => {
    const real = new Uint8Array(6).fill(5);
    // Claims 10 bytes, gives back only the 6 it still has.
    const shrinking = { size: 10, name: "s.bin", slice: (a: number, b: number) => new Blob([real.slice(a, b) as unknown as BlobPart]) };
    const zip = await zipBytes([{ path: "F/s.bin", file: shrinking as unknown as File, fromFolder: true }, fileItem("F/t.txt", new Uint8Array([1, 2]))]);
    const { entries } = readZip(zip);
    expect(entries.map((e) => [e.name, e.size])).toEqual([["F/s.bin", 6], ["F/t.txt", 2]]);
  });

  test("cancelling stops reading and gives back an empty Blob", async () => {
    let reads = 0;
    const big: BundleItem = { path: "F/big.bin", file: new File([new Uint8Array(9 * 1024 * 1024) as unknown as BlobPart], "big.bin"), fromFolder: true };
    let cancelled = false;
    const out = await zipBundleToBlob([big, fileItem("F/after.txt", new Uint8Array(3))], () => { reads++; cancelled = true; }, () => cancelled);
    expect(out.size).toBe(0);
    expect(reads).toBe(1); // stopped after the first 4 MB slice
  });

  test("two of the same name both stay, in the same folder and with the same ending", async () => {
    const one = new Uint8Array(1);
    const twice = ["v1.2/notes", "v1.2/a.tar.gz", "F/.env", "v1.2/empty/"].flatMap((path) => [path, path, path]);
    const zip = await zipBytes(twice.map((path) => (path.endsWith("/") ? { path, file: new File([], "empty"), fromFolder: true } : fileItem(path, one))));
    expect(readZip(zip).entries.map((e) => e.name)).toEqual([
      "v1.2/notes", "v1.2/notes (2)", "v1.2/notes (3)",
      "v1.2/a.tar.gz", "v1.2/a.tar (2).gz", "v1.2/a.tar (3).gz",
      "F/.env", "F/.env (2)", "F/.env (3)",
      "v1.2/empty/", "v1.2/empty (2)/", "v1.2/empty (3)/",
    ]);
  });

  test("a file that can't be read is named", async () => {
    const gone = { size: 3, name: "b.txt", slice: () => ({ arrayBuffer: () => Promise.reject(new DOMException("gone", "NotFoundError")) }) };
    const err = await zipBundleToBlob([fileItem("F/a.txt", new Uint8Array(1)), { path: "F/b.txt", file: gone as unknown as File, fromFolder: true }]).catch((e: unknown) => e);
    expect(err).toMatchObject({ name: "NotFoundError", file: "F/b.txt" });
  });

  test("a name too long for a zip's 16-bit length is refused", async () => {
    const err = await zipBundleToBlob([fileItem(`F/${"x".repeat(65_534)}`, new Uint8Array(1))]).catch((e: unknown) => e);
    expect(err).toBeInstanceOf(Error);
    expect(await zipBytes([fileItem(`F/${"x".repeat(65_533)}`, new Uint8Array(1))])).toBeInstanceOf(Uint8Array); // 65,535 bytes fit
  });

  test("65,534 entries end with a plain end record; 65,535 add the ZIP64 end records, which readers follow", async () => {
    const empties = (n: number) => Array.from({ length: n }, (_, i) => fileItem(`F/${i}`, new Uint8Array(0)));
    const under = await zipBytes(empties(65_534));
    expect(readZip(under).zip64End).toBe(false);
    expect(le16(under, under.length - 22 + 10)).toBe(65_534);
    const at = await zipBytes(empties(65_535));
    const read = readZip(at);
    expect(read.zip64End).toBe(true);
    expect(read.entries.length).toBe(65_535);
    expect(le16(at, at.length - 22 + 10)).toBe(0xffff); // the end record's count reads all ones
    expect(Object.keys(unzipSync(at)).length).toBe(65_535);
  });
});

describe("ZIP64 fields (web/bundle.ts headers)", () => {
  const name = new TextEncoder().encode("F/movie.mov");
  const entry = (size: number, offset: number): ZipEntry => ({ name, crc: 0x12345678, size, offset, time: 0x6abc, date: 0x5b7d });
  const n = name.length;

  test("below 0xFFFFFFFF, sizes and offsets stay in their own places", () => {
    const e = entry(MAX32 - 1, MAX32 - 1);
    const local = zipLocalHeader(e), central = zipCentralRecord(e);
    expect([local.length, le16(local, 4), le16(local, 28), le32(local, 18), le32(local, 22), le32(local, 14)]).toEqual([30 + n, 20, 0, MAX32 - 1, MAX32 - 1, 0x12345678]);
    expect([central.length, le16(central, 4), le16(central, 6), le16(central, 30), le32(central, 20), le32(central, 24), le32(central, 42)]).toEqual([46 + n, 20, 20, 0, MAX32 - 1, MAX32 - 1, MAX32 - 1]);
  });

  test("a file of 0xFFFFFFFF bytes or more has both sizes in ZIP64 fields, in its local header and its record", () => {
    for (const size of [MAX32, 5 * GiB + 3]) {
      const e = entry(size, 1000);
      const local = zipLocalHeader(e);
      expect([local.length, le16(local, 4), le32(local, 18), le32(local, 22), le16(local, 28)]).toEqual([30 + n + 20, 45, MAX32, MAX32, 20]);
      expect([le16(local, 30 + n), le16(local, 32 + n), le64(local, 34 + n), le64(local, 42 + n)]).toEqual([1, 16, size, size]);
      const central = zipCentralRecord(e);
      expect([central.length, le16(central, 4), le16(central, 6), le32(central, 20), le32(central, 24), le16(central, 30), le32(central, 42)]).toEqual([46 + n + 20, 45, 45, MAX32, MAX32, 20, 1000]);
      expect([le16(central, 46 + n), le16(central, 48 + n), le64(central, 50 + n), le64(central, 58 + n)]).toEqual([1, 16, size, size]);
    }
  });

  test("a local header at 0xFFFFFFFF or later has its offset in its record's ZIP64 field, after both sizes; its own header stays plain", () => {
    // The sizes fit, but they go in the field too: Info-ZIP's unzip 6.00 reads an offset-only field as sizes
    // when the entry before is exactly 0xFFFFFFFF bytes ("bad zipfile offset"), and the next entry's header
    // always starts past 0xFFFFFFFF.
    for (const offset of [MAX32, 6 * GiB + 5]) {
      const e = entry(42, offset);
      const local = zipLocalHeader(e);
      expect([local.length, le16(local, 4), le32(local, 18), le16(local, 28)]).toEqual([30 + n, 20, 42, 0]);
      const central = zipCentralRecord(e);
      expect([central.length, le16(central, 4), le16(central, 6), le32(central, 20), le32(central, 24), le16(central, 30), le32(central, 42)]).toEqual([46 + n + 28, 45, 45, MAX32, MAX32, 28, MAX32]);
      expect([le16(central, 46 + n), le16(central, 48 + n), le64(central, 50 + n), le64(central, 58 + n), le64(central, 66 + n)]).toEqual([1, 24, 42, 42, offset]);
    }
  });

  test("with both, the record's ZIP64 field has the sizes, then the offset", () => {
    const central = zipCentralRecord(entry(5 * GiB, 9 * GiB));
    expect([le16(central, 30), le16(central, 48 + n), le64(central, 50 + n), le64(central, 58 + n), le64(central, 66 + n)]).toEqual([28, 24, 5 * GiB, 5 * GiB, 9 * GiB]);
  });

  test("the end records get ZIP64 ones only when a count, size or offset doesn't fit", () => {
    const plain = zipEndRecords(65_534, MAX32 - 1, MAX32 - 1);
    expect([plain.length, le32(plain, 0), le16(plain, 8), le16(plain, 10), le32(plain, 12), le32(plain, 16)]).toEqual([22, 0x06054b50, 65_534, 65_534, MAX32 - 1, MAX32 - 1]);
    const cases: [number, number, number][] = [[65_535, 100, 1000], [3, MAX32, 1000], [3, 100, MAX32], [70_000, 5 * GiB, 9 * GiB]];
    for (const [count, size, start] of cases) {
      const r = zipEndRecords(count, size, start);
      expect(r.length).toBe(56 + 20 + 22);
      expect([le32(r, 0), le64(r, 4), le16(r, 12), le16(r, 14), le32(r, 16), le32(r, 20), le64(r, 24), le64(r, 32), le64(r, 40), le64(r, 48)])
        .toEqual([0x06064b50, 44, 45, 45, 0, 0, count, count, size, start]);
      expect([le32(r, 56), le32(r, 60), le64(r, 64), le32(r, 72)]).toEqual([0x07064b50, 0, start + size, 1]);
      expect([le32(r, 76), le16(r, 84), le16(r, 86), le32(r, 88), le32(r, 92), le16(r, 96)])
        .toEqual([0x06054b50, Math.min(count, 0xffff), Math.min(count, 0xffff), Math.min(size, MAX32), Math.min(start, MAX32), 0]);
    }
  });

  test("DOS times: local time to 2 seconds, held to the years a zip can hold", () => {
    expect(zipDosTime(new Date(2026, 10, 29, 13, 45, 31))).toEqual({ time: (13 << 11) | (45 << 5) | 15, date: (46 << 9) | (11 << 5) | 29 });
    expect(zipDosTime(new Date(1975, 5, 1))).toEqual({ time: 0, date: (1 << 5) | 1 });
    expect(zipDosTime(new Date(2200, 0, 1))).toEqual({ time: (23 << 11) | (59 << 5) | 29, date: (127 << 9) | (12 << 5) | 31 });
  });
});
