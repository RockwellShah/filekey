import { describe, test, expect } from "bun:test";
import { Namespace, deriveIdentity, deriveIdentityFromPrf, masterPrkFromPrfSecret, encodeRecoveryBip39, decodeRecoveryBip39 } from "../src/index.js";
import { sameIdentity } from "../web/identity-match.js";

const NS = new Namespace("filekey.app");
const prf = (b: number) => new Uint8Array(32).fill(b); // stand-ins for two passkeys' PRF secrets

describe("sameIdentity (guard on revealing the recovery code)", () => {
  test("the passkey that unlocked the session matches", async () => {
    const unlocked = await deriveIdentityFromPrf(prf(1), NS);
    expect(await sameIdentity(masterPrkFromPrfSecret(prf(1)), unlocked)).toBe(true);
  });

  test("a different passkey (say an extra 'FileKey · <date>' one) does not", async () => {
    const unlocked = await deriveIdentityFromPrf(prf(1), NS);
    expect(await sameIdentity(masterPrkFromPrfSecret(prf(2)), unlocked)).toBe(false);
  });

  test("derives in the unlocked identity's own namespace", async () => {
    const unlocked = await deriveIdentityFromPrf(prf(1), new Namespace("example.com"));
    expect(await sameIdentity(masterPrkFromPrfSecret(prf(1)), unlocked)).toBe(true);
  });

  test("leaves the caller's master_prk intact for encoding the code", async () => {
    const unlocked = await deriveIdentityFromPrf(prf(1), NS);
    const masterPrk = masterPrkFromPrfSecret(prf(1));
    const before = masterPrk.slice();
    await sameIdentity(masterPrk, unlocked);
    expect(Array.from(masterPrk)).toEqual(Array.from(before));
  });

  test("a code shown after a match recovers the unlocked identity", async () => {
    const unlocked = await deriveIdentityFromPrf(prf(1), NS);
    const masterPrk = masterPrkFromPrfSecret(prf(1));
    expect(await sameIdentity(masterPrk, unlocked)).toBe(true);
    const recovered = await deriveIdentity(decodeRecoveryBip39(encodeRecoveryBip39(masterPrk)), NS);
    expect(Array.from(recovered.staticPkRaw)).toEqual(Array.from(unlocked.staticPkRaw));
  });
});
