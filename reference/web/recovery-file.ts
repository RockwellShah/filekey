// A recovery file: a passkey's recovery code, in an ordinary FileKey file that a second passkey opens, the backup key. Whoever
// loses the first one opens it with that, and the code in it opens everything that the first one did.
//
// The desktop apps make the same file and read this one (desktop/core/src/files/recovery_file.rs), so what's in it can't change
// here alone. It's marked by an extra in its metadata, whose value is the code. Its contents are for people, with the 24 words on
// a line of their own, so that a FileKey which doesn't know the mark still gives them the code.
import {
  decodeRecoveryBech32m, deriveIdentity, encodeRecoveryBech32m, encodeRecoveryBip39, encryptToSelf, equalCT, FileKeyError, identityFingerprint,
  NamespaceSet, SUITE_SELF, td, te, type Identity, type Namespace,
} from "../src/index.js";
import { decryptBlob } from "./blob-decrypt.js";
import type { Decrypted } from "./crypt.js";

const MARK = "filekey.recovery-code";
/** What it holds at most, in bytes. It's really about 600. */
const LIMIT = 4096;
/** No recovery file is bigger than this. */
export const MOST = 4 * LIMIT;
/** The name that's stored in it. */
const NAME = "FileKey recovery code.txt";
export const RECOVERY_FILE = `${NAME}.filekey`;

/**
 * Is it called like one? There may be a number in the name, or "Copy of" before it. This is only for what the page says before it's
 * open. Then the mark says whether it's one.
 */
export const looksLikeRecoveryFile = (name: string) => /filekey[\W_]+recovery[\W_]+code[\W_].*txt/i.test(name);

const contents = (words: string, passkeyCode: string) => `FileKey recovery code
For the passkey with code ${passkeyCode}

${words}

To use it, open FileKey for Mac, Windows or Linux and choose Recovery > Decrypt with Recovery Code, or open the offline recovery tool at filekey.app/recover.html, and type in these 24 words.
Then delete this file. Anyone who reads it can open everything encrypted with that passkey.
`;

/** Puts `main`'s code into a file that only `backup` opens. */
export async function makeRecoveryFile(main: Identity, backup: Identity): Promise<Blob> {
  const { masterPrk, namespace, staticPkRaw } = main;
  const { hex } = identityFingerprint(staticPkRaw);
  const plaintext = te.encode(contents(encodeRecoveryBip39(masterPrk!), `${hex.slice(0, 4)} ${hex.slice(4)}`.toUpperCase()));
  const extras = new Map([[MARK, te.encode(encodeRecoveryBech32m(masterPrk!, namespace))]]);
  const file = new Blob([
    (await encryptToSelf({ identity: backup, plaintext, metadata: { filename: NAME, mimeType: "text/plain", createdAtUnixMs: Date.now(), extras } })) as BlobPart,
  ], { type: "application/octet-stream" });
  plaintext.fill(0);
  // Nobody finds out that there's something wrong with it until they need it. So it's opened once.
  const held = await keysIn(await decryptBlob(file, new NamespaceSet([namespace.canonicalRpId]), async () => backup), namespace);
  held?.masterPrk?.fill(0);
  if (!held || !equalCT(held.staticPkRaw, staticPkRaw)) throw new Error("the recovery file doesn't hold the right code");
  return file;
}

/** The keys that an opened file holds, if it's a recovery file, and null if it isn't. It throws if it's one that's damaged. */
export async function keysIn({ blob, metadata, suiteId }: Decrypted, namespace: Namespace): Promise<Identity | null> {
  const mark = metadata.extras.get(MARK);
  // One that somebody else encrypted isn't one, whatever it says: it could hold their keys.
  if (!mark || suiteId !== SUITE_SELF) return null;
  let masterPrk: Uint8Array | undefined;
  try {
    const code = td.decode(mark);
    ({ masterPrk } = decodeRecoveryBech32m(code, new NamespaceSet([namespace.canonicalRpId])));
    const words = encodeRecoveryBip39(masterPrk), text = blob.size > LIMIT ? "" : td.decode(await blob.arrayBuffer());
    if (encodeRecoveryBech32m(masterPrk, namespace) !== code || text.includes("\r") || text.split("\n").filter((line) => line === words).length !== 1) {
      throw new Error("the code in it isn't right");
    }
    return await deriveIdentity(masterPrk, namespace); // which keeps a copy of its own
  } catch (e) {
    throw new FileKeyError(`it's a recovery file, but it's damaged: ${(e as Error).message}`, "recovery_damaged");
  } finally {
    masterPrk?.fill(0);
  }
}
