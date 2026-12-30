import { beforeAll, describe, expect, test } from "bun:test";
import {
  concat, deriveIdentityFromPrf, encodeRecoveryBech32m, encodeRecoveryBip39, encodeShareKey, encryptToSelf, encryptToShareKey, FileKeyError,
  Namespace, NamespaceSet, te, type Identity, type Metadata,
} from "../src/index.js";
import { decrypt } from "../web/crypt.js";
import { keysIn, looksLikeRecoveryFile, makeRecoveryFile, MOST, RECOVERY_FILE } from "../web/recovery-file.js";

// A passkey's recovery code, in a file that the backup key opens. The desktop apps make these too, and read them
// (desktop/core/src/files/recovery_file.rs), so both have to agree on every bit of it.
const NS = new Namespace("filekey.app"), SET = new NamespaceSet(["filekey.app"]);
const passkey = (n: number, site = NS) => deriveIdentityFromPrf(new Uint8Array(32).fill(n), site);
let main: Identity, backup: Identity, stranger: Identity;
beforeAll(async () => {
  [main, backup, stranger] = await Promise.all([1, 2, 3].map((n) => passkey(n))) as [Identity, Identity, Identity];
});

/** Made by the desktop apps' own code, for the first of these passkeys and with the second one as its backup key. */
const FROM_THE_DESKTOP =
  "RktFWQECAADx04FRXyx8cY+LMECD68wGRaqYu3i5KtBxakVZVNWuc/t+d2sAAACztUjBeS565WdbMXb5YXfmdjjRa4vJi8SoAqhHzA7h3ceK/A24QTUE7ydGTEwQTb11Bdzf50jw3/nX" +
  "4R1MV3VXQcEhUrMxs0/Y0pTMPiBcJwSA5ZKNhxC7OmALr7uN+r0XduOMs9uPAt2O1RDo7TQQB2+NssX+pMbB79AZrBgwIFxMFGg1ZhXxW33nKiLZkOvtbT6mk1bFh+au+TpJg51cwV1+" +
  "tIflOPpiuid8ScpfwnA3hKmljs7M9EVcT8DZm6dYQfB6lYmp4jy9AvmVY30DeWN4CqeZICGe3NF77w9pwQNkX8QSOrtbnyRYcB7+USDSgGyi14VwQ5QqWo1YgI3/1O7BCsAOnFBHmE9x" +
  "TzpIRs9O6UGi173hvcnlSf+ns8Kl94AtO3fiwcDKdFJpYp0DHUf7BBTIxWydC0j/Slgvj2QvXBxfY/1OcFoHuPRujmuN95tCmF54I/YIVS79sHOxTlZhO27sZtIja0reFfrBb/i9Fth7" +
  "aEZNutt8gW7LLA/ugLdKbkNiHujGh9XGW4mbk/3uCWJPN2Uk78mW5fy2BZyAeRnKX3CuMlPf3cBSLpQsZIBLVoUX936ow1AkKoQoU2XCSTR2OJptCFbhGhKse609xk2TO/fO9zWhz9J4" +
  "RWWlo1b/x5415GoldEjYyqA8aJlztkVPyvLpYv4JZbFgjmR1ns1g8VHifknXvD3yry1e4RsEqOL8FOugRLEI0kjiW8/RFfnVRaFHDyslp6wMpO9YfJjbFDZUeSxJYuTcLHFUOVtyEPV4" +
  "auEhPYvjLWcGKE5XTFAAWXCTdifDWOCEBOrfanlOSFKFOOhp6ExeJQTLMhwXAQmf1/Jooc7Yto5lpKMNeQGKCRSpGfSAEkmPy4o0jrvGfelWQEXYaKInKSjdDQX8eeOH86a7f0GSdQ6F" +
  "z+AjTZo=";

const read = async (file: Blob, by: Identity) => keysIn(await decrypt(file, by, () => {}).result, NS);
/** The code that a try to read it ends with. */
const refusal = (work: Promise<unknown>) => work.then(() => "none", (e) => (e instanceof FileKeyError ? e.code : String(e)));
const blob = (bytes: Uint8Array) => new Blob([bytes as BlobPart]);

describe("a recovery file", () => {
  test("holds the passkey's keys, and only the backup key opens it", async () => {
    const file = await makeRecoveryFile(main, backup);
    const held = (await read(file, backup))!;
    expect(held.staticPkRaw).toEqual(main.staticPkRaw);
    expect(held.masterPrk).toEqual(main.masterPrk!);
    expect(await refusal(read(file, main))).toBe("auth_failed");
    expect(main.masterPrk!.some(Boolean) && backup.masterPrk!.some(Boolean)).toBe(true); // it leaves these as they are
  });

  test("is an ordinary file, with the 24 words on one line for whoever has no FileKey that knows it", async () => {
    const file = await makeRecoveryFile(main, backup);
    expect(file.size).toBeLessThan(MOST);
    const { blob, metadata, suiteId } = await decrypt(file, backup, () => {}).result;
    expect(suiteId).toBe(2);
    expect(metadata).toMatchObject({ filename: "FileKey recovery code.txt", mimeType: "text/plain" });
    expect(new TextDecoder().decode(metadata.extras.get("filekey.recovery-code"))).toBe(encodeRecoveryBech32m(main.masterPrk!, NS));
    const lines = (await blob.text()).split("\n");
    expect(lines.filter((line) => line === encodeRecoveryBip39(main.masterPrk!))).toHaveLength(1);
    expect(lines.join()).not.toMatch(/\r|undefined|null/);
    expect(RECOVERY_FILE).toBe(`${metadata.filename}.filekey`);
  });

  test("from the desktop apps opens here, and says the same as one from here", async () => {
    const theirs = blob(Uint8Array.from(atob(FROM_THE_DESKTOP), (c) => c.charCodeAt(0)));
    expect((await read(theirs, backup))!.masterPrk).toEqual(main.masterPrk!);
    const [text, ours] = await Promise.all([theirs, await makeRecoveryFile(main, backup)].map(async (file) => (await decrypt(file, backup, () => {}).result).blob.text()));
    expect(ours).toBe(text!);
  });

  test("isn't handed out if the backup key doesn't get the code back", async () => {
    // A masterPrk that doesn't belong to its public key, as if something had gone wrong on the way.
    await expect(makeRecoveryFile({ ...main, masterPrk: stranger.masterPrk! }, backup)).rejects.toThrow();
  });
});

describe("what isn't one", () => {
  const metadata = (extras: [string, string][] = []): Omit<Metadata, "originalSize"> =>
    ({ filename: "FileKey recovery code.txt", mimeType: "text/plain", createdAtUnixMs: 0, extras: new Map(extras.map(([key, value]) => [key, te.encode(value)])) });

  test("is any other file, whatever it's called", async () => {
    expect(await read(blob(await encryptToSelf({ identity: backup, plaintext: te.encode("hello"), metadata: metadata() })), backup)).toBeNull();
    expect(await read(blob(await encryptToSelf({ identity: backup, plaintext: te.encode("hello"), metadata: metadata([["filekey.something", "else"]]) })), backup)).toBeNull();
  });

  test("is one that somebody else has sent: it could hold keys of theirs", async () => {
    const words = encodeRecoveryBip39(stranger.masterPrk!);
    const file = await encryptToShareKey({
      senderIdentity: stranger, recipientShareKey: encodeShareKey(backup.staticPkRaw, NS), namespaces: SET,
      plaintext: te.encode(`${words}\n`), metadata: metadata([["filekey.recovery-code", encodeRecoveryBech32m(stranger.masterPrk!, NS)]]),
    });
    expect(await read(blob(file), backup)).toBeNull();
  });

  // The same ones as in the desktop apps' own tests (a_damaged_recovery_file_is_refused).
  test("is one that's damaged, and that's never taken for another file", async () => {
    const words = encodeRecoveryBip39(main.masterPrk!), good = `FileKey recovery code\n\n${words}\n\nThen delete this file.\n`;
    const own = encodeRecoveryBech32m(main.masterPrk!, NS), elsewhere = encodeRecoveryBech32m(main.masterPrk!, new Namespace("example.com"));
    const made = async (text: string | Uint8Array, code: string) =>
      blob(await encryptToSelf({ identity: backup, plaintext: typeof text === "string" ? te.encode(text) : text, metadata: metadata([["filekey.recovery-code", code]]) }));
    const cases: [string, Blob][] = [
      ["a code that isn't one", await made(good, "fkeyrec1notacode")],
      ["no code at all", await made(good, "")],
      ["a code in capitals", await made(good, own.toUpperCase())],
      ["a code for another site", await made(good, elsewhere)],
      ["no line of the words", await made("FileKey recovery code\n", own)],
      ["the words twice", await made(`${good}${words}\n`, own)],
      ["another passkey's words", await made(`${encodeRecoveryBip39(stranger.masterPrk!)}\n`, own)],
      ["Windows line endings", await made(good.replaceAll("\n", "\r\n"), own)],
      ["one carriage return", await made(`${good}note\rmore\n`, own)],
      ["too much in it", await made(`${good}${" ".repeat(4100)}`, own)],
      ["contents that aren't text", await made(concat(te.encode(good), new Uint8Array([0xff, 0xfe])), own)],
    ];
    for (const [what, file] of cases) expect([what, await refusal(read(file, backup))]).toEqual([what, "recovery_damaged"]);
    expect((await read(await made(good, own), backup))!.masterPrk).toEqual(main.masterPrk!);
    const whole = await makeRecoveryFile(main, backup);
    expect(await refusal(read(whole.slice(0, whole.size - 5), backup))).not.toBe("none");
  });
});

test("its name gives it away, also with a number in it, or as a copy", () => {
  for (const name of [
    RECOVERY_FILE, "FileKey recovery code (2).txt.filekey", "FileKey recovery code.txt (1).filekey", "FileKey recovery code.txt - Copy.filekey",
    "Copy of FileKey recovery code.txt.filekey", "FileKey_recovery_code.txt.filekey", "filekey recovery code 2.TXT.filekey",
  ]) expect([name, looksLikeRecoveryFile(name)]).toEqual([name, true]);
  for (const name of ["tax return.pdf.filekey", "recovery code.txt.filekey", "FileKey recovery plan.txt.filekey", "FileKey recovery codes.pdf.filekey", "letter.txt"]) {
    expect([name, looksLikeRecoveryFile(name)]).toEqual([name, false]);
  }
});
