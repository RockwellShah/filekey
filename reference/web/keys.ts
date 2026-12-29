// From a passkey to the keys that encrypt, and to its recovery code. The browser asks for the passkey every time, and what
// comes from it is for one job. flow.ts says when that's over.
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
 * Asks for a passkey and derives its identity. That has a copy of master_prk, which has to be wiped when the job is over. `only`:
 * the one that has just been created, and no other.
 */
export const unlock = (signal: AbortSignal, only?: NewPasskey): Promise<Identity> => withMasterPrk(signal, deriveIdentity, only);

/**
 * Asks for the passkey and makes its recovery code. `of` says which passkey it was.
 *
 * The browser offers every FileKey passkey, so the answer can come from another one than `mine`, which has been used on this
 * page. Its code wouldn't open what was encrypted here, so then the answer is null.
 */
export function recoveryCode(signal: AbortSignal, mine: PublicSide | null): Promise<{ code: string; of: PublicSide } | null> {
  return withMasterPrk(signal, async (masterPrk, namespace) => {
    if (mine && !(await sameIdentity(masterPrk, mine))) return null;
    const { staticPkRaw, masterPrk: copy } = await deriveIdentity(masterPrk, namespace);
    copy?.fill(0);
    return { code: encodeRecoveryBip39(masterPrk), of: { staticPkRaw, namespace } };
  });
}
