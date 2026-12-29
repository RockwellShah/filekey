// Getting a finished file out of the page: into a folder, or into another app.
import type { Progress } from "./blob-encrypt.js";

export interface Saved {
  /**
   * "saved": it's in the place the person chose. "handed": the browser downloads it, and doesn't say when that's done, or
   * whether it worked. "instead": it's downloaded because it couldn't be written in the place they chose. "cancelled": they
   * changed their mind.
   */
  how: "saved" | "handed" | "instead" | "cancelled";
  /** What it's called there. In the browser's window, the person can give it another name. */
  name: string;
  /**
   * It's "cancelled", but they had chosen a place already, which is the one with that `name`. The browser empties a file as soon
   * as it's to be replaced, so whatever was there before is gone.
   */
  emptied?: boolean;
}

/**
 * Strip Unicode's direction controls (U+202A-202E, U+2066-2069). With one of them, a name that somebody else chose, such as
 * "photo<U+202E>gpj.exe", reads as "photo.jpg" but is an .exe once it's saved. The marks U+200E and U+200F stay, since real
 * names in Hebrew or Arabic use them.
 */
export const stripBidi = (s: string) => s.replace(/[\u202a-\u202e\u2066-\u2069]/g, "");

/**
 * A name that's safe to show and to save under. A very long one loses its middle, so that it keeps its ending: most disks take
 * 255 bytes, which are 255 letters in English, but only 85 in Chinese.
 */
export function safeName(name: string): string {
  const start = [...(stripBidi(name).replace(/[/\\]/g, "_").replace(/[\x00-\x1f]/g, "").trim() || "filekey-output")];
  const end = start.splice(-40);
  start.length = Math.min(start.length, 160);
  const joined = () => [...start, ...end].join("");
  while (new TextEncoder().encode(joined()).length > 240) start.pop();
  return joined();
}

interface FileHandle {
  name: string;
  getFile(): Promise<File>;
  /** "exclusive": until this one is closed, nobody else can write there, not even another tab. */
  createWritable(how: { mode: "exclusive" }): Promise<Writing>;
  isSameEntry(other: FileHandle): Promise<boolean>;
  /** Not in older versions of Chrome and Edge. */
  remove?(): Promise<void>;
}
interface Writing {
  write(piece: Blob): Promise<void>;
  close(): Promise<void>;
  abort(): Promise<void>;
}
const MB = 1024 * 1024;
const PIECE = 32 * MB;

/** Waits for the disk, but not once `signal` has given up: one that has gone away may never answer. */
const unless = <T>(signal: AbortSignal, work: Promise<T>) => new Promise<T>((resolve, reject) => {
  signal.addEventListener("abort", () => reject(signal.reason), { once: true });
  work.then(resolve, reject);
});

/** That long, in ms, tidying up can take without anybody having to know. */
const SOON = 2000;

/**
 * The places where something is being taken away again. Whatever is saved there next waits until that's done, or it would be
 * taken away too.
 */
const leaving = new Map<FileHandle, Promise<void>>();
/** If the page was closed now, something that was cancelled could stay there. */
export const tidying = () => leaving.size > 0;

/**
 * Saves it. Where the browser has a window for that (Chrome and Edge), the person chooses the place, and it's known when the
 * file is written; `onProgress` is called while that lasts, and `signal` gives it up. If they do that so late that the file is
 * there all the same, it's deleted again. `left` is called if that doesn't work, or takes long, and what it returns once the
 * file is gone after all. Everywhere else the browser downloads it, the way it does with any file.
 */
export async function saveFile(blob: Blob, name: string, onProgress: Progress, signal: AbortSignal, left: (name: string) => () => void): Promise<Saved> {
  const picker = (window as unknown as { showSaveFilePicker?: (o: { suggestedName: string }) => Promise<FileHandle> }).showSaveFilePicker;
  if (!picker) return download(blob, name, "handed");
  let place: FileHandle;
  try {
    place = await picker.call(window, { suggestedName: name });
  } catch (e) {
    const why = (e as Error).name;
    if (why === "AbortError" || signal.aborted) return { how: "cancelled", name };
    console.error("FileKey: the browser's window for saving didn't work, so it's downloaded instead.", e);
    // These say that it didn't open. With anything else, the person did choose a place, and it can't be written there.
    return download(blob, name, ["SecurityError", "NotAllowedError", "TypeError"].includes(why) ? "handed" : "instead");
  }
  try {
    await write(blob, place, onProgress, signal, left);
    return { how: "saved", name: place.name };
  } catch (e) {
    if (signal.aborted) return { how: "cancelled", name: place.name, emptied: true };
    console.error("FileKey: it couldn't be saved there, so it's downloaded instead.", e);
    return download(blob, name, "instead");
  }
}

async function write(blob: Blob, place: FileHandle, onProgress: Progress, signal: AbortSignal, left: (name: string) => () => void): Promise<void> {
  let opening: Promise<Writing> | undefined, closing: Promise<void> | undefined;
  try {
    signal.throwIfAborted(); // the disk may have been so slow that they gave up before the place was known
    onProgress(0, blob.size); // before anything that can take long, so that it can be cancelled
    for (const [other, gone] of leaving) if (await unless(signal, place.isSameEntry(other))) await unless(signal, gone);
    opening = place.createWritable({ mode: "exclusive" });
    const file = await unless(signal, opening);
    for (let at = 0; at < blob.size; at += PIECE) {
      signal.throwIfAborted();
      await unless(signal, file.write(blob.slice(at, at + PIECE)));
      onProgress(Math.min(at + PIECE, blob.size), blob.size);
    }
    signal.throwIfAborted();
    closing = file.close();
    await unless(signal, closing);
  } catch (e) {
    // What was written so far goes away. But once the browser is finishing the file, that can't be stopped any more. For a big one
    // it takes seconds, because it's checked first, and on a slow disk much longer.
    const came = closing ? closing.then(() => blob.size) : Promise.resolve(opening).then((file) => file?.abort()).then(() => 0);
    const gone = came.catch(() => 0).then((size) => takeAway(place, size));
    const over = gone.catch(() => {}).then(() => void leaving.delete(place));
    leaving.set(place, over);
    if (closing && signal.aborted) {
      let takeBack: (() => void) | undefined;
      const say = () => void (takeBack ??= left(place.name));
      const soon = setTimeout(say, SOON);
      gone.then(() => (clearTimeout(soon), takeBack?.()), (e) => (say(), console.error("FileKey: what was cancelled couldn't be deleted.", e)));
    }
    // The download that comes instead may be for the same folder, where the name is free after this. It isn't held up for long, though.
    if (!signal.aborted) await Promise.race([over, new Promise((done) => setTimeout(done, SOON))]);
    throw e;
  }
}

/**
 * The browser makes an empty file as soon as the place is chosen, before the page gets to know it, and empties one that's to
 * be replaced. If nothing gets written after all, it mustn't stay there and look like the real one, and neither must a whole
 * one that was cancelled. `size`: how much of it is there. With any other size, it's something that has been saved there
 * since, from another tab, say.
 */
async function takeAway(place: FileHandle, size: number): Promise<void> {
  try {
    if ((await place.getFile()).size === size) await place.remove!();
  } catch (e) {
    if ((e as Error).name !== "NotFoundError") throw e; // or it's gone already
  }
}

/**
 * How long a download may take, in ms. The browser reads the file after the click and doesn't say when it's done, so this is a
 * guess: 1 s per MB, between one and ten minutes.
 */
export const downloadTime = (bytes: number) => Math.min(600_000, Math.max(60_000, Math.ceil(bytes / MB) * 1000));

function download(blob: Blob, name: string, how: "handed" | "instead"): Saved {
  const a = document.createElement("a");
  a.href = URL.createObjectURL(blob);
  a.download = name;
  a.click();
  setTimeout(() => URL.revokeObjectURL(a.href), downloadTime(blob.size)); // it ends with the page in any case
  return { how, name };
}

/** A phone or a tablet. */
export const onTouch = () => matchMedia("(pointer: coarse)").matches;

/**
 * What Chrome lets a page share, and with it every browser that's made from it. They say that anything else can be shared, too,
 * and then refuse it. So there's no way to share a .filekey there. This is most of the list:
 * https://chromium.googlesource.com/chromium/src/+/main/third_party/blink/renderer/modules/webshare/FILE_TYPES.md
 */
const CHROME_SHARES = Object.entries({
  "application/pdf": "pdf",
  "audio/flac": "flac", "audio/mpeg": "mp3", "audio/ogg": "oga ogg opus", "audio/wav": "wav", "audio/x-m4a": "m4a",
  "image/avif": "avif", "image/bmp": "bmp", "image/gif": "gif", "image/jpeg": "jpeg jpg", "image/png": "png", "image/svg+xml": "svg", "image/tiff": "tif tiff", "image/webp": "webp",
  "text/csv": "csv", "text/html": "htm html", "text/plain": "text txt",
  "video/mp4": "m4v mp4", "video/mpeg": "mpeg mpg", "video/webm": "webm",
}).map(([type, endings]) => ({ type, endings: endings.split(" ") }));

/** The file as the device's share sheet takes it. null: this browser can't share it, or can't say how it went. */
function toShare(blob: Blob, name: string): File | null {
  if (/Windows/.test(navigator.userAgent)) return null; // it says that it's shared as soon as the share sheet opens
  const chrome = navigator.vendor === "Google Inc."; // they all have that
  const ending = /\.([^.]+)$/.exec(name)?.[1]?.toLowerCase() ?? "";
  const type = chrome ? CHROME_SHARES.find(({ endings }) => endings.includes(ending))?.type : "application/octet-stream";
  if (!type || (chrome && name.includes(".."))) return null; // it doesn't take a name with two dots in a row either
  // Chrome's own limit. Safari has none, but it takes the whole file into memory, and a phone hasn't got much of that.
  if (blob.size > (chrome ? 50 : 250) * MB) return null;
  const file = new File([blob], name, { type });
  return navigator.canShare({ files: [file] }) ? file : null;
}

/** Can it go straight to another app, or to a device nearby, through the device's own share sheet? */
export function canSend(blob: Blob, name: string): boolean {
  try {
    return typeof navigator.canShare === "function" && !!toShare(blob, name);
  } catch {
    return false;
  }
}

export async function sendFile(blob: Blob, name: string): Promise<"sent" | "cancelled" | "failed"> {
  try {
    await navigator.share({ files: [toShare(blob, name)!] });
    return "sent";
  } catch (e) {
    if ((e as Error).name === "AbortError") return "cancelled";
    console.error("FileKey: sending failed.", e);
    return "failed";
  }
}

/**
 * Is there too little space for so many bytes? Browsers cap what a page may keep, and a private window's cap is low. This is
 * only to explain a failure, so not knowing counts as no.
 */
export async function tooBigFor(bytes: number): Promise<boolean> {
  try {
    const { quota, usage } = await navigator.storage.estimate();
    return quota !== undefined && quota - (usage ?? 0) < bytes;
  } catch {
    return false;
  }
}
