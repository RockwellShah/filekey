// From a passkey to the keys that encrypt, and to its recovery code. The browser asks for the passkey every time, and what
// comes from it is for one job. flow.ts says when that's over.
import { deriveIdentity, encodeRecoveryBip39, masterPrkFromPrfSecret, Namespace, type Identity } from "../src/index.js";
import type { Keys, PublicSide } from "./flow.js";
import { sameIdentity } from "./identity-match.js";
import { deploymentRpId, getPrfSecret, type NewPasskey } from "./webauthn.js";

/** Asks for a passkey and hands on its master_prk. What came from the passkey is wiped as soon as it isn't needed (best-effort). */
async function withMasterPrk<T>(signal: AbortSignal, use: (masterPrk: Uint8Array, namespace: Namespace, id: string) => Promise<T>, only?: NewPasskey): Promise<T> {
  const namespace = new Namespace(deploymentRpId());
  const { secret, id } = await getPrfSecret(signal, only);
  let masterPrk: Uint8Array;
  try {
    masterPrk = masterPrkFromPrfSecret(secret);
  } finally {
    secret.fill(0);
  }
  try {
    return await use(masterPrk, namespace, id);
  } finally {
    masterPrk.fill(0);
  }
}

/**
 * Asks for a passkey and derives its identity. That has a copy of master_prk, which has to be wiped when the job is over. `only`:
 * the one that has just been created, and no other.
 */
export const unlock = (signal: AbortSignal, only?: NewPasskey): Promise<Keys> =>
  withMasterPrk(signal, async (masterPrk, namespace, id) => ({ ...(await deriveIdentity(masterPrk, namespace)), id: only?.id ?? id }), only);

/** The recovery code of a passkey whose keys are here. */
export const codeOf = ({ masterPrk }: Identity): string => encodeRecoveryBip39(masterPrk!);

/**
 * Asks for the passkey and makes its recovery code.
 *
 * The browser offers every FileKey passkey, so the answer can come from another one than `mine`, which has been used on this
 * page, or from one of the `backups`, which are only there to open recovery files. Its code wouldn't open what was encrypted
 * here, so then the answer is null.
 */
export function recoveryCode(signal: AbortSignal, mine: PublicSide | null, backups: string[]): Promise<string | null> {
  return withMasterPrk(signal, async (masterPrk, _, id) =>
    backups.includes(id) || (mine && !(await sameIdentity(masterPrk, mine))) ? null : encodeRecoveryBip39(masterPrk));
}
