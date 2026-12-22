// filekey.app's own code from a command line, for tests/exchange.py: the commands and the answers of the Mac app's `fkcli`
// (mac/Sources/CLI), as far as that needs them. The web has no recovery files, so it doesn't know those commands.
import { readdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import {
  Namespace, NamespaceSet, decrypt, deriveIdentityFromPrf, encodeRecoveryBech32m, encodeRecoveryBip39, encryptToSelf, fromHex, identityFingerprint,
} from "../../reference/src/index.ts";
import { type BundleItem, zipBundleToBlob } from "../../reference/web/bundle.ts";

const [command, prf, path = ""] = process.argv.slice(2);
const site = new Namespace("filekey.app");
const identity = await deriveIdentityFromPrf(fromHex(prf ?? ""), site);

/** What dropping a folder on the page gives. */
function dropped(folder: string, prefix: string): BundleItem[] {
  const names = readdirSync(folder);
  if (!names.length) return [{ path: prefix, file: new File([], basename(folder)), fromFolder: true }];
  return names.flatMap((name) => {
    const item = join(folder, name);
    if (statSync(item).isDirectory()) return dropped(item, `${prefix}${name}/`);
    return [{ path: prefix + name, file: new File([readFileSync(item)], name), fromFolder: true }];
  });
}

if (command === "lock") {
  const isFolder = statSync(path).isDirectory();
  const filename = basename(path) + (isFolder ? ".zip" : "");
  const plaintext = isFolder ? await (await zipBundleToBlob(dropped(path, `${basename(path)}/`))).bytes() : new Uint8Array(readFileSync(path));
  const mimeType = isFolder ? "application/zip" : "application/octet-stream";
  const out = join(dirname(path), `${filename}.filekey`);
  writeFileSync(out, await encryptToSelf({ identity, plaintext, metadata: { filename, mimeType, createdAtUnixMs: Date.now(), extras: new Map() } }));
  console.log(out);
} else if (command === "unlock") {
  const file = new Uint8Array(readFileSync(path));
  const { metadata, plaintext, suiteId } = await decrypt({ file, namespaces: new NamespaceSet(["filekey.app"]), resolveIdentity: async () => identity });
  const output = join(dirname(path), metadata.filename);
  writeFileSync(output, plaintext);
  console.log(JSON.stringify({ output, name: metadata.filename, suite: suiteId, folder: false, zip_reason: "" }));
} else if (command === "recovery-of") {
  const code = identityFingerprint(identity.staticPkRaw).hex.toUpperCase();
  const display = `${code.slice(0, 4)} ${code.slice(4)}`;
  console.log(JSON.stringify({ bip39: encodeRecoveryBip39(identity.masterPrk!), bech32m: encodeRecoveryBech32m(identity.masterPrk!, site), display }));
} else {
  console.error("usage: bun web-fk.ts lock PRF PATH | unlock PRF FILE | recovery-of PRF");
  process.exit(2);
}
