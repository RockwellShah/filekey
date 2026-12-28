// Does a passkey's master_prk belong to the identity this session unlocked with?
//
// Re-checks (like revealing the recovery code) run a fresh discoverable PRF assertion, and the OS picker
// offers every FileKey passkey for this site. Extra ones are easy to make (flow.ts names them
// "FileKey · <date>"), so the answer can come from a different passkey, which derives a different identity.
// Comparing the derived public key with the unlocked one tells them apart without trusting which
// credential the browser picked.
import { deriveIdentity, equalCT, type Identity } from "../src/index.js";

export async function sameIdentity(masterPrk: Uint8Array, unlocked: Pick<Identity, "staticPkRaw" | "namespace">): Promise<boolean> {
  const fresh = await deriveIdentity(masterPrk, unlocked.namespace);
  try {
    return equalCT(fresh.staticPkRaw, unlocked.staticPkRaw);
  } finally {
    fresh.masterPrk?.fill(0); // deriveIdentity keeps its own copy of master_prk; scrub it (best-effort)
  }
}
