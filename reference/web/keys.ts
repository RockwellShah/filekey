// From a passkey to the keys that encrypt: the identity that's used for the rest of the visit, and the recovery code.
import { deriveIdentity, encodeRecoveryBip39, masterPrkFromPrfSecret, Namespace, type Identity } from "../src/index.js";
import { sameIdentity } from "./identity-match.js";
import { deploymentRpId, getPrfSecret } from "./webauthn.js";

/** Asks for a passkey and hands on its master_prk. What came from the passkey is wiped as soon as it isn't needed (best-effort). */
async function withMasterPrk<T>(signal: AbortSignal, use: (masterPrk: Uint8Array, namespace: Namespace) => Promise<T>): Promise<T> {
  const namespace = new Namespace(deploymentRpId());
  const secret = await getPrfSecret(signal);
  let masterPrk: Uint8Array;
  try {
    masterPrk = masterPrkFromPrfSecret(secret);
  } finally {
    secret.fill(0);
  }
  try {
    return await use(masterPrk, namespace);
  } finally {
    masterPrk.fill(0);
  }
}

/** Asks for a passkey and derives its identity, which keeps its own copy of master_prk for as long as the page is open. */
export const unlock = (signal: AbortSignal): Promise<Identity> => withMasterPrk(signal, deriveIdentity);

/**
 * Asks for the passkey and makes its recovery code. It's asked for every time, also when it has been used on this page before,
 * so that a page somebody left open doesn't show the code to whoever comes by.
 *
 * The browser offers every FileKey passkey, so the answer can come from another one than the one in use. Its code wouldn't
 * open what was encrypted on this page, so then the answer is null.
 */
export function recoveryCode(signal: AbortSignal, inUse: Identity | null): Promise<{ code: string; identity: Identity } | null> {
  return withMasterPrk(signal, async (masterPrk, namespace) => {
    if (inUse && !(await sameIdentity(masterPrk, inUse))) return null;
    return { code: encodeRecoveryBip39(masterPrk), identity: inUse ?? (await deriveIdentity(masterPrk, namespace)) };
  });
}
