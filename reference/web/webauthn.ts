// WebAuthn PRF provider (browser-only). Produces the 32-byte prf_secret the core consumes.
// The credential is discoverable (residentKey: required), so re-authentication needs no
// stored credential ID — nothing is stored beyond the passkey (§1.1 rule 1).
import { base64urlnopad } from "@scure/base";
import { PRF_INPUT_SALT, bs } from "../src/index.js";

export interface PrfSupport {
  webauthn: boolean;
  secureContext: boolean;
}

export function checkSupport(): PrfSupport {
  return {
    webauthn: typeof PublicKeyCredential !== "undefined" && !!navigator.credentials,
    secureContext: window.isSecureContext,
  };
}

/**
 * Browser-level PRF capability via getClientCapabilities() (where available).
 * Returns false only when the browser explicitly reports no PRF; true when it reports
 * PRF; undefined when unknown (older browsers without the API, or no explicit answer) —
 * the caller should then just attempt the ceremony. Note this reflects the *browser*,
 * not the chosen authenticator, so a `true` still needs the post-create prf.enabled
 * check (e.g. Windows Hello before 11 25H2 reports browser-PRF but can't do it).
 */
export async function prfBrowserSupport(): Promise<boolean | undefined> {
  const PKC = typeof PublicKeyCredential !== "undefined"
    ? (PublicKeyCredential as unknown as { getClientCapabilities?: () => Promise<Record<string, boolean>> })
    : undefined;
  if (!PKC?.getClientCapabilities) return undefined;
  try {
    const v = (await PKC.getClientCapabilities())["extension:prf"];
    return v === true ? true : v === false ? false : undefined;
  } catch { return undefined; }
}

function randomBytes(n: number): Uint8Array {
  return crypto.getRandomValues(new Uint8Array(n));
}

/**
 * The RP-ID / namespace for this deployment, normalized to the registrable domain (apex) so the
 * derived identity survives being served from a subdomain (v1.filekey.app, www.filekey.app, …).
 * This is the same normalization v1 uses, so both apps agree on the rp.id and share the passkey.
 * localhost and bare (≤2-label) hostnames are returned unchanged.
 */
export function deploymentRpId(): string {
  const host = location.hostname;
  if (host === "localhost") return host;
  const parts = host.split(".");
  return parts.length > 2 ? parts.slice(-2).join(".") : host;
}

/** This passkey can't do PRF, so it can't encrypt files. One that was being created has been saved all the same. */
export class PasskeyWithoutPrf extends Error {}

/** A passkey that has just been created. `id` is what the browser calls it, and `descriptor` is how it wants to hear that. */
export interface NewPasskey { id: string; descriptor: PublicKeyCredentialDescriptor }

/**
 * Enroll a new passkey with the PRF extension enabled (§4.1). Throws PasskeyWithoutPrf if it was saved but can't do PRF.
 * Returns which one it is, for the sign-in right after this. Nothing persistent — the credential is discoverable. `signal`
 * closes the browser's window. `not`: what the browser calls another passkey, and where that one is, the new one isn't saved.
 * It fails with an InvalidStateError there.
 */
export async function enrollPasskey(displayName: string, signal?: AbortSignal, not?: string): Promise<NewPasskey> {
  const cred = (await navigator.credentials.create({
    signal,
    publicKey: {
      rp: { id: deploymentRpId(), name: "FileKey" },
      user: { id: bs(randomBytes(16)), name: displayName || "FileKey", displayName: displayName || "FileKey" },
      challenge: bs(randomBytes(32)),
      pubKeyCredParams: [
        { type: "public-key", alg: -7 }, // ES256
        { type: "public-key", alg: -257 }, // RS256
      ],
      // userVerification MUST be "required", for two reasons:
      //  1. PRF consistency — the CTAP2 hmac-secret returns a DIFFERENT secret for UV vs non-UV assertions
      //     (CredRandomWithUV vs CredRandomWithoutUV). Under "preferred" a later assertion can silently skip
      //     UV and derive a different secret → a different identity that can't open the user's files.
      //     "required" pins every assertion to UV, so the PRF secret (and thus the identity) is stable.
      //  2. Theft resistance — forcing UV means a stolen authenticator alone can't decrypt without its
      //     PIN/biometric (vs a touch-only assertion that needs only physical possession).
      // (residentKey:"required" already mandates a PIN on a roaming security key at enrollment, so there
      // are no no-PIN credentials in play either way — "required" excludes no authenticator that could
      // have enrolled.)
      authenticatorSelection: { residentKey: "required", userVerification: "required" },
      excludeCredentials: not === undefined ? [] : [{ type: "public-key", id: bs(base64urlnopad.decode(not)) }],
      timeout: 60_000,
      // The input is given here too, not only when signing in. Without it, Windows Hello says that its new passkey has no
      // PRF (enabled: false), although it does, and Firefox on Windows fails before it asks for anything. (Seen on Windows
      // 11 25H2, in Edge and Chrome 159 and in Firefox 162.)
      extensions: { prf: { eval: { first: bs(PRF_INPUT_SALT) } } } as AuthenticationExtensionsClientInputs,
    },
  })) as PublicKeyCredential | null;

  if (!cred) throw new Error("passkey creation returned null");
  const ext = cred.getClientExtensionResults() as { prf?: { enabled?: boolean; results?: { first?: ArrayBuffer } } };
  // Some give the PRF secret right away. It isn't used, so scrub it (best-effort). Files are encrypted with what the
  // sign-in after this gives: that's the secret that has to come back every time, so it's also the one to start with.
  const first = ext.prf?.results?.first;
  if (first) new Uint8Array(first).fill(0);
  // One that gave it can do PRF, even if it doesn't say so.
  if (!ext.prf?.enabled && !first) {
    throw new PasskeyWithoutPrf("this authenticator/browser does not support the PRF extension");
  }
  const transports = (cred.response as AuthenticatorAttestationResponse).getTransports?.() as AuthenticatorTransport[] | undefined;
  return { id: cred.id, descriptor: { type: "public-key", id: cred.rawId, transports } };
}

/**
 * Perform a PRF assertion and return the 32-byte prf_secret (§4.1), and what the browser calls the passkey that it's from.
 * Throws PasskeyWithoutPrf if the passkey gives none.
 * Uses a discoverable-credential get() with no allowCredentials, unless it has to be the one that has `only` just been created.
 * `signal` closes the browser's window.
 */
export async function getPrfSecret(signal?: AbortSignal, only?: NewPasskey): Promise<{ secret: Uint8Array; id: string }> {
  const assertion = (await navigator.credentials.get({
    signal,
    publicKey: {
      rpId: deploymentRpId(),
      challenge: bs(randomBytes(32)),
      allowCredentials: only && [only.descriptor],
      userVerification: "required", // MUST match enrollment: PRF returns a different secret without UV (see enrollPasskey)
      timeout: 60_000,
      extensions: {
        prf: { eval: { first: bs(PRF_INPUT_SALT) } },
      } as AuthenticationExtensionsClientInputs,
    },
  })) as PublicKeyCredential | null;

  if (!assertion) throw new Error("assertion returned null");
  const ext = assertion.getClientExtensionResults() as { prf?: { results?: { first?: ArrayBuffer } } };
  const first = ext.prf?.results?.first;
  if (!first) throw new PasskeyWithoutPrf("no PRF output returned");
  const secret = new Uint8Array(first);
  if (secret.length !== 32) {
    secret.fill(0);
    throw new Error(`PRF output is ${secret.length} bytes, expected 32`);
  }
  return { secret, id: assertion.id };
}
