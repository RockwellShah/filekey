// Getting a finished file out of the page: into a folder, or into another app.
import type { Progress } from "./blob-encrypt.js";

/**
 * "saved": it's in the folder the person chose. "handed": the browser is saving it, and doesn't say when it's done.
 * "cancelled": the person changed their mind.
 */
export type Saved = "saved" | "handed" | "cancelled";

/**
 * Strip Unicode's direction controls (U+202A-202E, U+2066-2069). With one of them, a name that somebody else chose, such as
 * "photo<U+202E>gpj.exe", reads as "photo.jpg" but is an .exe once it's saved. The marks U+200E and U+200F stay, since real
 * names in Hebrew or Arabic use them.
 */
export const stripBidi = (s: string) => s.replace(/[\u202a-\u202e\u2066-\u2069]/g, "");

/** A name that's safe to show and to save under. A very long one loses its middle, so that it keeps its ending. */
export function safeName(name: string): string {
  const all = [...(stripBidi(name).replace(/[/\\]/g, "_").replace(/[\x00-\x1f]/g, "").trim() || "filekey-output")];
  return (all.length > 200 ? [...all.slice(0, 160), ...all.slice(-40)] : all).join("");
}

type FileHandle = { createWritable: () => Promise<{ write: (b: Blob) => Promise<void>; close: () => Promise<void>; abort: () => Promise<void> }> };
const PIECE = 32 * 1024 * 1024;

/**
 * Saves it. Where the browser has a window for that (Chrome and Edge), the person chooses the place, and it's known when the
 * file is written; `onProgress` is called while that lasts, and `signal` gives it up. Everywhere else the browser downloads
 * it, the way it does with any file.
 */
export async function saveFile(blob: Blob, name: string, onProgress: Progress, signal: AbortSignal): Promise<Saved> {
  const picker = (window as unknown as { showSaveFilePicker?: (o: { suggestedName: string }) => Promise<FileHandle> }).showSaveFilePicker;
  if (!picker) return download(blob, name);
  let place: FileHandle;
  try {
    place = await picker.call(window, { suggestedName: name });
  } catch (e) {
    if ((e as Error).name === "AbortError") return "cancelled";
    console.error("FileKey: the browser's window for saving didn't open, so it's downloaded instead.", e);
    return download(blob, name);
  }
  try {
    await write(blob, place, onProgress, signal);
    return "saved";
  } catch (e) {
    if (signal.aborted) return "cancelled";
    console.error("FileKey: it couldn't be saved there, so it's downloaded instead.", e);
    return download(blob, name);
  }
}

async function write(blob: Blob, place: FileHandle, onProgress: Progress, signal: AbortSignal): Promise<void> {
  const file = await place.createWritable();
  try {
    onProgress(0, blob.size);
    for (let at = 0; at < blob.size; at += PIECE) {
      signal.throwIfAborted();
      await file.write(blob.slice(at, at + PIECE));
      onProgress(Math.min(at + PIECE, blob.size), blob.size);
    }
    signal.throwIfAborted();
  } catch (e) {
    await file.abort().catch(() => {}); // What was written goes away, and a file that was being replaced is as it was.
    throw e;
  }
  await file.close();
}

function download(blob: Blob, name: string): Saved {
  const a = document.createElement("a");
  a.href = URL.createObjectURL(blob);
  a.download = name;
  a.click();
  // The browser reads the file after the click, so its address has to last for a while: about 1 s per MB, and between one and
  // ten minutes. It ends with the page in any case.
  setTimeout(() => URL.revokeObjectURL(a.href), Math.min(600_000, Math.max(60_000, Math.ceil(blob.size / (1024 * 1024)) * 1000)));
  return "handed";
}

const asFile = (blob: Blob, name: string) => new File([blob], name, { type: "application/octet-stream" });

/** A phone or a tablet. Computers may say that they can share files, and then fail (Chrome does). */
export const onTouch = () => matchMedia("(pointer: coarse)").matches;

/** Can it go straight to another app, through the phone's share sheet? */
export function canSend(blob: Blob, name: string): boolean {
  try {
    return onTouch() && typeof navigator.canShare === "function" && navigator.canShare({ files: [asFile(blob, name)] });
  } catch {
    return false;
  }
}

export async function sendFile(blob: Blob, name: string): Promise<"sent" | "cancelled" | "failed"> {
  try {
    await navigator.share({ files: [asFile(blob, name)] });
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
