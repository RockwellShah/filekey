import { afterAll, beforeAll, describe, expect, test } from "bun:test";
import { PRF_INPUT_SALT } from "../src/index.js";
import { enrollPasskey, PasskeyWithoutPrf } from "../web/webauthn.js";

// What the page asks the browser for when it saves a passkey, and what it makes of the answer.
describe("enrollPasskey", () => {
  let asked: PublicKeyCredentialCreationOptions;
  let prf: { enabled?: boolean; results?: { first: ArrayBuffer } } | undefined;
  const id = new ArrayBuffer(16);
  let response: { getTransports?: () => string[] } = {};
  const page = globalThis as unknown as { location?: unknown };
  const place = page.location;
  const credentials = Object.getOwnPropertyDescriptor(navigator, "credentials");

  beforeAll(() => {
    page.location = { hostname: "filekey.app" };
    Object.defineProperty(navigator, "credentials", {
      configurable: true,
      value: {
        create: async ({ publicKey }: { publicKey: PublicKeyCredentialCreationOptions }) => {
          asked = publicKey;
          return { id: "the new one", rawId: id, response, getClientExtensionResults: () => ({ prf }) };
        },
      },
    });
  });
  afterAll(() => {
    page.location = place;
    if (credentials) Object.defineProperty(navigator, "credentials", credentials);
    else delete (navigator as { credentials?: unknown }).credentials;
  });

  test("gives the PRF input, without which Windows Hello says that its passkey can't do PRF", async () => {
    prf = { enabled: true };
    await enrollPasskey("FileKey");
    const { extensions } = asked as { extensions?: { prf?: { eval?: { first: ArrayBuffer | Uint8Array } } } };
    expect([...new Uint8Array(extensions!.prf!.eval!.first as ArrayBuffer)]).toEqual([...PRF_INPUT_SALT]);
    expect(asked.rp.id).toBe("filekey.app");
    expect(asked.authenticatorSelection).toEqual({ residentKey: "required", userVerification: "required" });
  });

  test("says which passkey it is, and how to reach it where the browser knows that", async () => {
    prf = { enabled: true };
    expect(await enrollPasskey("FileKey")).toEqual({ id: "the new one", descriptor: { type: "public-key", id, transports: undefined } });
    response = { getTransports: () => ["internal", "hybrid"] };
    expect(await enrollPasskey("FileKey")).toEqual({ id: "the new one", descriptor: { type: "public-key", id, transports: ["internal", "hybrid"] } });
  });

  test("says where it isn't to be saved: where another passkey is", async () => {
    prf = { enabled: true };
    await enrollPasskey("FileKey");
    expect(asked.excludeCredentials).toEqual([]);
    await enrollPasskey("FileKey Backup", undefined, "-_8AAQ"); // as the browser writes these bytes
    const [other, ...more] = asked.excludeCredentials!;
    expect(more).toEqual([]);
    expect(other!.type).toBe("public-key");
    expect([...new Uint8Array(other!.id as ArrayBuffer)]).toEqual([0xfb, 0xff, 0, 1]);
  });

  test("scrubs a PRF secret that comes at once", async () => {
    const first = new Uint8Array(32).fill(7);
    prf = { enabled: true, results: { first: first.buffer } };
    await enrollPasskey("FileKey");
    expect([...first]).toEqual(new Array(32).fill(0));
  });

  test("takes a passkey that gives the secret but doesn't say that it can", async () => {
    const first = new Uint8Array(32).fill(7);
    prf = { results: { first: first.buffer } };
    await enrollPasskey("FileKey");
    expect([...first]).toEqual(new Array(32).fill(0));
  });

  test("turns down a passkey that can't do PRF", async () => {
    for (const answer of [{ enabled: false }, {}, undefined]) {
      prf = answer;
      await expect(enrollPasskey("FileKey")).rejects.toBeInstanceOf(PasskeyWithoutPrf);
    }
  });
});
