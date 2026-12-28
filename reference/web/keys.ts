// From a passkey to the keys that encrypt: the identity that's used for the rest of the visit, and the recovery code.
import { deriveIdentity, encodeRecoveryBip39, masterPrkFromPrfSecret, Namespace, type Identity } from "../src/index.js";
import type { PublicSide } from "./flow.js";
import { sameIdentity } from "./identity-match.js";
import { deploymentRpId, getPrfSecret, type NewPasskey } from "./webauthn.js";

/** Asks for a passkey and hands on its master_prk. What came from the passkey is wiped as soon as it isn't needed (best-effort). */
async function withMasterPrk<T>(signal: AbortSignal, use: (masterPrk: Uint8Array, namespace: Namespace) => Promise<T>, only?: NewPasskey): Promise<T> {
  const namespace = new Namespace(deploymentRpId());
  const secret = await getPrfSecret(signal, only);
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

/**
 * Asks for a passkey and derives its identity, which keeps its own copy of master_prk for as long as the page is open. `only`:
 * the one that has just been created, and no other.
 */
export const unlock = (signal: AbortSignal, only?: NewPasskey): Promise<Identity> => withMasterPrk(signal, deriveIdentity, only);

/**
 * Asks for the passkey and makes its recovery code. It's asked for every time, also when it has been used on this page before,
 * so that a page somebody left open doesn't show the code to whoever comes by.
 *
 * The browser offers every FileKey passkey, so the answer can come from another one than `mine`, which has been used on this
 * page. Its code wouldn't open what was encrypted here, so then the answer is null.
 */
export function recoveryCode(signal: AbortSignal, mine: PublicSide | null): Promise<{ code: string; identity: Identity } | null> {
  return withMasterPrk(signal, async (masterPrk, namespace) => {
    if (mine && !(await sameIdentity(masterPrk, mine))) return null;
    return { code: encodeRecoveryBip39(masterPrk), identity: await deriveIdentity(masterPrk, namespace) };
  });
}
