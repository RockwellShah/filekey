// FileKey — input bundling for multi-file / folder encryption (web/ only; the crypto core
// is untouched). Collects dropped/picked files with their relative paths — recursing into
// folders via the drag-drop entry API — and zips them into one archive. app.ts then encrypts
// that archive as a single .filekey. Decryption is unchanged: it yields the .zip, which the
// user unpacks themselves. So this is an encrypt-side-only concern.

export interface BundleItem {
  /** Path inside the archive ("MyFolder/sub/file.txt"), or just the filename for a loose file. */
  path: string;
  file: File;
  /** True if this came from inside a dropped/picked folder (vs a loose top-level file). */
  fromFolder: boolean;
  /** Set if it can't be read, or not all of it, for a folder. `file` then only has its name. */
  unreadable?: boolean;
}

/** Collect items from a file <input> (honors webkitdirectory's relative paths). */
export function collectFromInput(files: FileList): BundleItem[] {
  return Array.from(files).map((file) => {
    const rel = file.webkitRelativePath; // "" for a plain multi-file pick; "Folder/…" for a directory pick
    return rel ? { path: rel, file, fromFolder: true } : { path: file.name, file, fromFolder: false };
  });
}

/** Collect items from a drop, recursing into folders via the (desktop) entry API. */
export async function collectFromDrop(dt: DataTransfer): Promise<BundleItem[]> {
  // The browser empties the list as soon as this waits for anything, so everything is taken out of it first. What has no
  // entry (something dragged out of another app, say, or a browser without that API) is a loose file.
  const dropped = Array.from(dt.items).filter((item) => item.kind === "file").map((item) => item.webkitGetAsEntry?.() ?? item.getAsFile());
  const out: BundleItem[] = [], names = new Set<string>();
  for (const one of dropped) {
    if (!one) continue;
    // Two of the same name can come from different places, and mustn't be mixed up in the archive.
    const folder = !(one instanceof File) && one.isDirectory;
    const name = dedupePath(folder ? `${one.name}/` : one.name, names);
    names.add(bare(name));
    if (one instanceof File) {
      out.push({ path: name, file: one, fromFolder: false });
      continue;
    }
    const found: BundleItem[] = [];
    try {
      await walk(one, name, found, false);
      for (const item of found) out.push(item);
    } catch (e) {
      // A folder goes in as a whole or not at all, or nobody would notice what's missing. The others still can.
      console.error("FileKey: this couldn't be read.", e);
      out.push({ path: one.name, file: new File([], one.name), fromFolder: false, unreadable: true });
    }
  }
  return out;
}

/** `path`: what the entry is called in the archive, with a "/" at the end if it's a folder. */
async function walk(entry: FileSystemEntry, path: string, out: BundleItem[], fromFolder: boolean): Promise<void> {
  if (entry.isFile) {
    const file = await new Promise<File>((res, rej) => (entry as FileSystemFileEntry).file(res, rej));
    out.push({ path, file, fromFolder });
  } else if (entry.isDirectory) {
    const children = await readAll((entry as FileSystemDirectoryEntry).createReader());
    // Preserve an empty directory: a zero-byte entry whose path ends in "/" becomes a real dir in the zip.
    if (!children.length) out.push({ path, file: new File([], entry.name), fromFolder: true });
    for (const child of children) await walk(child, path + child.name + (child.isDirectory ? "/" : ""), out, true);
  }
}

// readEntries returns results in batches; call until it yields an empty batch.
function readAll(reader: FileSystemDirectoryReader): Promise<FileSystemEntry[]> {
  return new Promise((resolve, reject) => {
    const all: FileSystemEntry[] = [];
    const next = () => reader.readEntries((batch) => {
      if (!batch.length) resolve(all);
      else { all.push(...batch); next(); }
    }, reject);
    next();
  });
}

/** Suggested archive base name: the common top-level folder, else a generic name. */
export function bundleName(items: BundleItem[]): string {
  const tops = new Set(items.map((i) => (i.path.includes("/") ? i.path.split("/")[0]! : "")));
  if (tops.size === 1) {
    const only = [...tops][0]!;
    if (only) return only;
  }
  return "filekey-bundle";
}

/**
 * A name as it counts here, without the "/" at the end of a folder, because a file and a folder can't have the same one either.
 * At the top, where things from different places come together, "Photos" and "photos" are the same: on a Mac and on Windows,
 * unpacking them would lose one. So are "Straße" and "STRASSE" on a Mac, which is why it goes to small letters and then to
 * capitals, with the accents apart. What's inside a folder was on one disk, and keeps its names.
 */
function bare(p: string): string {
  const name = p.replace(/\/$/, "");
  return name.includes("/") ? name : name.normalize("NFD").toLowerCase().toUpperCase();
}

// Dedupe a path against already-used names (without the "/"): "a.txt" -> "a (2).txt", and a folder "a/" -> "a (2)/".
function dedupePath(p: string, seen: Set<string>): string {
  if (!seen.has(bare(p))) return p;
  const [, stem = p, ext = ""] = /^(.*[^/])(\.[^./]*|\/)$/s.exec(p) ?? [];
  let n = 2;
  while (seen.has(bare(`${stem} (${n})${ext}`))) n++;
  return `${stem} (${n})${ext}`;
}

/** The entry names zipBundleToBlob writes, in item order: each item's path, de-duplicated. */
function archivePaths(items: BundleItem[]): string[] {
  const seen = new Set<string>();
  return items.map((it) => {
    const p = dedupePath(it.path, seen);
    seen.add(bare(p));
    return p;
  });
}

// ---- the zip format ----
// FileKey writes its bundles' zip itself. fflate's Zip writer, used before, has no ZIP64: past 4 GiB it cut
// sizes and offsets to 32 bits, so a file of 4 GiB or more came out broken in every unzip tool, and bigger
// bundles only opened in lenient ones. The structure here is the one FileKey for Mac uses for folders
// (mac/Sources/Core/FolderZip.swift), and Info-ZIP's zip when it writes to a file: stored entries one after
// another, each local header holding the CRC-32 and both sizes (no data descriptors), then the central
// directory and its end record. A number too big for its 16- or 32-bit place reads all ones there and goes in
// a ZIP64 field or record instead (APPNOTE 4.4, 4.5.3):
//   - a file of 0xFFFFFFFF bytes or more: both sizes in a ZIP64 extra field, in its local header and in its
//     central directory record;
//   - a local header that starts at 0xFFFFFFFF or later: that offset in its central record's ZIP64 field,
//     after both sizes. A central record with a ZIP64 field always has both sizes in it (their own places
//     reading all ones), even when they'd fit. Info-ZIP's unzip 6.00, the one macOS ships, needs that: after
//     an entry of exactly 0xFFFFFFFF bytes it reads the next record's ZIP64 field as if it began with the
//     sizes, so a field holding only the offset stops it with "bad zipfile offset";
//   - 65,535 entries or more, or a central directory that starts at 0xFFFFFFFF or later or is that big: a
//     ZIP64 end record and its locator, right before the end record.
// All ones itself counts as too big, because it's the value that sends a reader to the ZIP64 field. So a
// bundle under 4 GiB with fewer than 65,535 entries has no ZIP64 parts at all.
// Kept as fflate wrote them: version 2.0 (4.5 where a header has a ZIP64 field), made on MS-DOS with no
// attributes (so unzip tools give the files their usual permissions), names marked UTF-8 (flag bit 11) only
// when they aren't plain ASCII, and the time the bundle was made as every entry's time.
const MAX16 = 0xffff;
const MAX32 = 0xffffffff;
const VERSION = 20; // 2.0: stored entries in folders
const VERSION_ZIP64 = 45; // 4.5: ZIP64 format extensions
const FLAG_UTF8 = 0x0800;
const ZIP64_FIELD = 0x0001; // the ZIP64 extended information extra field's ID

/** One entry, as its local header and its central directory record describe it. */
export interface ZipEntry {
  /** The entry's name, UTF-8. */
  name: Uint8Array;
  crc: number;
  /** The data's size (stored, so the same compressed and not). */
  size: number;
  /** Where the entry's local header starts in the archive. */
  offset: number;
  /** DOS time and date (zipDosTime). */
  time: number;
  date: number;
}

const utf8Flag = (name: Uint8Array) => (name.some((b) => b >= 0x80) ? FLAG_UTF8 : 0);

// A number of up to 2^53 as 8 bytes, little-endian.
function put64(v: DataView, at: number, n: number) {
  v.setUint32(at, n % 0x1_0000_0000, true);
  v.setUint32(at + 4, Math.floor(n / 0x1_0000_0000), true);
}

/** An entry's local header: the CRC-32 and both sizes in place, the sizes in a ZIP64 field when they need it. */
export function zipLocalHeader(e: ZipEntry): Uint8Array {
  const wide = e.size >= MAX32;
  const n = e.name.length;
  const out = new Uint8Array(30 + n + (wide ? 20 : 0));
  const v = new DataView(out.buffer);
  v.setUint32(0, 0x04034b50, true);
  v.setUint16(4, wide ? VERSION_ZIP64 : VERSION, true);
  v.setUint16(6, utf8Flag(e.name), true);
  v.setUint16(8, 0, true); // stored
  v.setUint16(10, e.time, true);
  v.setUint16(12, e.date, true);
  v.setUint32(14, e.crc, true);
  v.setUint32(18, wide ? MAX32 : e.size, true); // compressed size
  v.setUint32(22, wide ? MAX32 : e.size, true); // uncompressed size
  v.setUint16(26, n, true);
  v.setUint16(28, wide ? 20 : 0, true);
  out.set(e.name, 30);
  if (wide) {
    // In a local header the ZIP64 field holds both sizes, uncompressed first (APPNOTE 4.5.3).
    v.setUint16(30 + n, ZIP64_FIELD, true);
    v.setUint16(32 + n, 16, true);
    put64(v, 34 + n, e.size);
    put64(v, 42 + n, e.size);
  }
  return out;
}

/** An entry's central directory record: as its local header, plus where that header is. */
export function zipCentralRecord(e: ZipEntry): Uint8Array {
  const wideOffset = e.offset >= MAX32;
  // With a ZIP64 field, both sizes go in it whether or not they fit (see "the zip format" above).
  const zip64 = e.size >= MAX32 || wideOffset;
  const field = zip64 ? 16 + (wideOffset ? 8 : 0) : 0;
  const extra = field ? 4 + field : 0;
  const version = zip64 ? VERSION_ZIP64 : VERSION;
  const n = e.name.length;
  const out = new Uint8Array(46 + n + extra);
  const v = new DataView(out.buffer);
  v.setUint32(0, 0x02014b50, true);
  v.setUint16(4, version, true); // made by: MS-DOS (high byte 0), so no Unix permissions are implied
  v.setUint16(6, version, true); // needed to extract
  v.setUint16(8, utf8Flag(e.name), true);
  v.setUint16(10, 0, true); // stored
  v.setUint16(12, e.time, true);
  v.setUint16(14, e.date, true);
  v.setUint32(16, e.crc, true);
  v.setUint32(20, zip64 ? MAX32 : e.size, true);
  v.setUint32(24, zip64 ? MAX32 : e.size, true);
  v.setUint16(28, n, true);
  v.setUint16(30, extra, true);
  // Comment length, disk number, internal and external attributes: all 0.
  v.setUint32(42, wideOffset ? MAX32 : e.offset, true);
  out.set(e.name, 46);
  if (zip64) {
    // What reads all ones above, in the field's order: uncompressed size, compressed size, offset.
    const at = 46 + n;
    v.setUint16(at, ZIP64_FIELD, true);
    v.setUint16(at + 2, field, true);
    put64(v, at + 4, e.size);
    put64(v, at + 12, e.size);
    if (wideOffset) put64(v, at + 20, e.offset);
  }
  return out;
}

/**
 * The end of the archive, for `count` entries whose central directory is `cdSize` bytes from `cdStart`: the
 * end record, after a ZIP64 end record and its locator when a number doesn't fit the end record.
 */
export function zipEndRecords(count: number, cdSize: number, cdStart: number): Uint8Array {
  const wide = count >= MAX16 || cdSize >= MAX32 || cdStart >= MAX32;
  const out = new Uint8Array((wide ? 76 : 0) + 22);
  const v = new DataView(out.buffer);
  let at = 0;
  if (wide) {
    v.setUint32(0, 0x06064b50, true); // the ZIP64 end record, at cdStart + cdSize
    put64(v, 4, 44); // its size after this field
    v.setUint16(12, VERSION_ZIP64, true); // made by
    v.setUint16(14, VERSION_ZIP64, true); // needed to extract
    // This disk's number and the central directory's disk: both 0.
    put64(v, 24, count); // entries on this disk
    put64(v, 32, count); // entries in all
    put64(v, 40, cdSize);
    put64(v, 48, cdStart);
    v.setUint32(56, 0x07064b50, true); // its locator
    // The ZIP64 end record's disk: 0.
    put64(v, 64, cdStart + cdSize);
    v.setUint32(72, 1, true); // disks in all
    at = 76;
  }
  v.setUint32(at, 0x06054b50, true);
  // This disk's number and the central directory's disk: both 0.
  v.setUint16(at + 8, Math.min(count, MAX16), true);
  v.setUint16(at + 10, Math.min(count, MAX16), true);
  v.setUint32(at + 12, Math.min(cdSize, MAX32), true);
  v.setUint32(at + 16, Math.min(cdStart, MAX32), true);
  // Comment length: 0.
  return out;
}

/** A zip's DOS time and date for `d` (local time, to 2 seconds), held to the years a zip can hold. */
export function zipDosTime(d: Date): { time: number; date: number } {
  const y = d.getFullYear();
  if (y < 1980) return { time: 0, date: (1 << 5) | 1 }; // 1980-01-01 00:00
  if (y > 2107) return { time: (23 << 11) | (59 << 5) | 29, date: (127 << 9) | (12 << 5) | 31 }; // 2107-12-31 23:59:58
  return {
    time: (d.getHours() << 11) | (d.getMinutes() << 5) | (d.getSeconds() >> 1),
    date: ((y - 1980) << 9) | ((d.getMonth() + 1) << 5) | d.getDate(),
  };
}

// CRC-32 (the zip and PNG one, reflected polynomial 0xEDB88320), eight bytes at a time ("slicing-by-8").
// Table k (at k * 256) gives the CRC of a byte followed by k zero bytes.
const CRC_TABLES = /* @__PURE__ */ (() => {
  const t = new Int32Array(8 * 256);
  for (let b = 0; b < 256; b++) {
    let c = b;
    for (let k = 0; k < 8; k++) c = c & 1 ? 0xedb88320 ^ (c >>> 1) : c >>> 1;
    t[b] = c;
  }
  for (let b = 0; b < 256; b++) {
    let c = t[b]!;
    for (let k = 1; k < 8; k++) {
      c = t[c & 0xff]! ^ (c >>> 8);
      t[k * 256 + b] = c;
    }
  }
  return t;
})();

/** The CRC-32 of `d`, continuing from `crc`, the CRC-32 of what came before it (0 for none). */
export function crc32(d: Uint8Array, crc = 0): number {
  const t = CRC_TABLES;
  let c = ~crc;
  let i = 0;
  for (const end = d.length - (d.length % 8); i < end; i += 8) {
    const a = c ^ (d[i]! | (d[i + 1]! << 8) | (d[i + 2]! << 16) | (d[i + 3]! << 24));
    c = t[1792 + (a & 0xff)]! ^ t[1536 + ((a >>> 8) & 0xff)]! ^ t[1280 + ((a >>> 16) & 0xff)]! ^ t[1024 + (a >>> 24)]!
      ^ t[768 + d[i + 4]!]! ^ t[512 + d[i + 5]!]! ^ t[256 + d[i + 6]!]! ^ t[d[i + 7]!]!;
  }
  for (; i < d.length; i++) c = t[(c ^ d[i]!) & 0xff]! ^ (c >>> 8);
  return ~c >>> 0;
}

const ZIP_READ_CHUNK = 4 * 1024 * 1024; // read source files in 4MB slices when streaming them into the archive

/**
 * Stream the items into a zip Blob (Blob-of-Blobs, disk-backed) without ever holding the whole archive —
 * or any whole source file — in memory. Stored (no compression) so framing stays cheap and non-blocking;
 * the payload is encrypted afterward anyway, and bundles are usually already-compressed media. `onRead`
 * reports cumulative source bytes consumed (for progress). This is the only zipper on the encrypt path;
 * every multi-file/folder bundle streams through it, whatever its size (see "the zip format" above).
 */
export async function zipBundleToBlob(
  items: BundleItem[],
  onRead?: (bytes: number) => void,
  isCancelled?: () => boolean,
): Promise<Blob> {
  const enc = new TextEncoder();
  const { time, date } = zipDosTime(new Date());
  const paths = archivePaths(items);
  const parts: BlobPart[] = [];
  const central: Uint8Array[] = [];
  let offset = 0; // where the next local header starts
  let read = 0;
  for (const [i, it] of items.entries()) {
    if (isCancelled?.()) return new Blob([]); // caller polls the same flag and discards this
    const name = enc.encode(paths[i]!);
    if (name.length > MAX16) throw new Error(`a name in this bundle is too long for a zip (${name.length} bytes)`);
    // The local header goes before the data but holds its CRC-32, so its place is kept and it's written once
    // the data is in. Size is what was read, so header and data agree even if the file changed meanwhile.
    const headerAt = parts.push(new Uint8Array(0) as unknown as BlobPart) - 1;
    let crc = 0;
    let size = 0;
    const total = it.file.size; // 0 for an empty file or a preserved empty directory
    for (let off = 0; off < total; off += ZIP_READ_CHUNK) {
      if (isCancelled?.()) return new Blob([]);
      const chunk = new Uint8Array(await it.file.slice(off, Math.min(off + ZIP_READ_CHUNK, total)).arrayBuffer().catch((e) => {
        // It says which one, since a folder may have hundreds.
        throw Object.assign(new Error((e as Error).message), { name: (e as Error).name, file: it.path });
      }));
      crc = crc32(chunk, crc);
      size += chunk.length;
      parts.push(new Blob([chunk as unknown as BlobPart]));
      read += chunk.length;
      onRead?.(read);
    }
    const entry: ZipEntry = { name, crc, size, offset, time, date };
    const header = zipLocalHeader(entry);
    parts[headerAt] = header as unknown as BlobPart;
    central.push(zipCentralRecord(entry));
    offset += header.length + size;
  }
  let cdSize = 0;
  for (const r of central) cdSize += r.length;
  const cd = new Uint8Array(cdSize);
  let at = 0;
  for (const r of central) {
    cd.set(r, at);
    at += r.length;
  }
  parts.push(cd as unknown as BlobPart, zipEndRecords(central.length, cdSize, offset) as unknown as BlobPart);
  return new Blob(parts, { type: "application/zip" });
}
