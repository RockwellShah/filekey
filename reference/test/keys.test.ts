import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { decodeRecoveryBip39, deriveIdentityFromPrf, masterPrkFromPrfSecret, Namespace } from "../src/index.js";
import { recoveryCode, unlock } from "../web/keys.js";
import { PasskeyWithoutPrf } from "../web/webauthn.js";

// From what the browser answers to the keys, and to the recovery code.
const page = globalThis as unknown as { location?: unknown };
const place = page.location;
const credentials = Object.getOwnPropertyDescriptor(navigator, "credentials");
let answer: Uint8Array | undefined;
let asked: { signal?: AbortSignal; publicKey: PublicKeyCredentialRequestOptions } | undefined;
const { signal } = new AbortController();
const passkey = (n: number) => new Uint8Array(32).fill(n);

beforeAll(() => {
  page.location = { hostname: "go.filekey.app" };
  Object.defineProperty(navigator, "credentials", {
    configurable: true,
    value: {
      get: async (options: typeof asked) => {
        asked = options;
        return { id: "what it's called", getClientExtensionResults: () => ({ prf: answer ? { results: { first: answer.buffer } } : {} }) };
      },
    },
  });
});
afterAll(() => {
  page.location = place;
  if (credentials) Object.defineProperty(navigator, "credentials", credentials);
  else delete (navigator as { credentials?: unknown }).credentials;
});

describe("unlock", () => {
  test("gives the same keys for the same passkey, on every address of the site", async () => {
    answer = passkey(1);
    const { staticPkRaw, masterPrk, namespace, id } = await unlock(signal);
    const same = await deriveIdentityFromPrf(passkey(1), new Namespace("filekey.app"));
    expect(staticPkRaw).toEqual(same.staticPkRaw);
    expect(masterPrk).toEqual(same.masterPrk!);
    expect(namespace.canonicalRpId).toBe("filekey.app");
    expect(id).toBe("what it's called");
    expect(asked!.publicKey).toMatchObject({ rpId: "filekey.app", userVerification: "required" });
    expect(asked!.publicKey.allowCredentials).toBeUndefined();
    expect(asked!.signal).toBe(signal);
  });

  test("asks for just the one that has been created, if that's the one it has to be", async () => {
    answer = passkey(1);
    const descriptor: PublicKeyCredentialDescriptor = { type: "public-key", id: new ArrayBuffer(16), transports: ["internal"] };
    const { id } = await unlock(signal, { id: "the new one", descriptor });
    expect(asked!.publicKey.allowCredentials).toEqual([descriptor]);
    expect(id).toBe("the new one"); // whatever it's called now
  });

  test("wipes what the passkey gave", async () => {
    answer = passkey(1);
    await unlock(signal);
    expect(answer).toEqual(new Uint8Array(32));
  });

  test("a passkey that gives nothing can't be used", async () => {
    answer = undefined;
    await expect(unlock(signal)).rejects.toBeInstanceOf(PasskeyWithoutPrf);
  });

  test("nor one that gives something else than it should, which is wiped too", async () => {
    answer = new Uint8Array(16).fill(1);
    await expect(unlock(signal)).rejects.toThrow();
    expect(answer).toEqual(new Uint8Array(16));
  });
});

describe("the recovery code", () => {
  test("is the passkey's, in 24 words", async () => {
    answer = passkey(1);
    const got = (await recoveryCode(signal, null))!;
    expect(got.code.split(" ")).toHaveLength(24);
    expect(decodeRecoveryBip39(got.code)).toEqual(masterPrkFromPrfSecret(passkey(1)));
    expect(got.of.staticPkRaw).toEqual((await deriveIdentityFromPrf(passkey(1), new Namespace("filekey.app"))).staticPkRaw);
  });

  test("isn't shown for another passkey than the one that has been used, also when its keys are gone", async () => {
    answer = passkey(1);
    const { staticPkRaw, namespace, id } = await unlock(signal), used = { staticPkRaw, namespace, id };
    answer = passkey(1);
    const got = (await recoveryCode(signal, used))!;
    expect(decodeRecoveryBip39(got.code)).toEqual(masterPrkFromPrfSecret(passkey(1)));
    expect(got.of).toEqual(used); // and no keys
    answer = passkey(2);
    expect(await recoveryCode(signal, used)).toBeNull();
  });
});
