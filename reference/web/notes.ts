// What the browser remembers between visits, in its storage for this site. flow.ts says what the notes are for.
import type { Notes } from "./flow.js";

const NUMBER = { passkey: "filekey.passkeys", backup: "filekey.backupKeys" };

/** `storage`: the browser's own. Some have none for this page, and even asking for it fails there. */
export function remember(storage: () => Storage) {
  /** What the browser didn't keep. Everything works there, it's just always the first visit. */
  const kept = new Map<string, string>();
  const recall = (key: string) => {
    try {
      return kept.get(key) ?? storage().getItem(key);
    } catch {
      return null;
    }
  };
  const note = (key: string, value: string) => {
    try {
      storage().setItem(key, value);
      kept.delete(key);
    } catch {
      kept.set(key, value);
    }
  };
  /** Everything in a list of notes. */
  const list = (key: string): unknown[] => {
    try {
      const all: unknown = JSON.parse(recall(key) ?? "[]");
      return Array.isArray(all) ? all : [];
    } catch {
      return [];
    }
  };

  const notes: Notes = {
    number(kind) {
      const n = Number(recall(NUMBER[kind]));
      return Number.isSafeInteger(n) && n > 0 ? n : 0;
    },
    setNumber: (kind, n) => note(NUMBER[kind], String(n)),
    backups: () => list("filekey.backups").filter((id) => typeof id === "string"),
    addBackup: (id) => note("filekey.backups", JSON.stringify([...notes.backups(), id])),
    used: () => recall("filekey.used") === "1",
    setUsed: () => note("filekey.used", "1"),
  };

  // Up to 1.16, it was noted when passkeys were created here, and what they were called. How many there are is all that's needed.
  const dates = list("filekey.created").length, names = list("filekey.names");
  const backups = names.filter((name) => String(name).startsWith("FileKey Backup")).length;
  try {
    for (const key of ["filekey.created", "filekey.names"]) storage().removeItem(key);
  } catch {}
  if (dates) notes.setUsed();
  for (const [kind, n] of [["passkey", Math.max(dates, names.length - backups)], ["backup", backups]] as const)
    if (n > notes.number(kind)) notes.setNumber(kind, n);

  return { recall, note, notes };
}
