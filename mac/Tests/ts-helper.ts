// TypeScript side of the Swift/TS interop check (Tests/interop.sh). Drives the reference core directly.
//   bun ts-helper.ts make <dir>          write TS-made fixtures + expected.json
//   bun ts-helper.ts open <prfhex> <f> [out]   decrypt with the TS core, print JSON (suite, name, size,
//                                              sha256, extras), or {"error": code}
//   bun ts-helper.ts sha <file>          sha256 of a file
//   bun ts-helper.ts wrap <senderprf> <recipientprf> <zip> <name> <mime> <extras> <out>   lock a zip as a folder's lock
//                                              does (self when both prfs are the same, else shared from the sender)
//   bun ts-helper.ts fflate <out> <path>=<content>...   a zip made the way filekey.app's bundles are
import { readFileSync, writeFileSync } from "node:fs";
import { createHash } from "node:crypto";

const REF = `${import.meta.dir}/../../reference/src`;
const { Namespace, NamespaceSet, deriveIdentityFromPrf, encryptToSelf, encrypt, decrypt, fromHex, toHex,
  encodeRecoveryBip39, encodeRecoveryBech32m, decodeRecoveryAuto } = await import(`${REF}/index.ts`);
const { selfEncryptWithSaltForTest } = await import(`${REF}/cipher.ts`);

const NS = new Namespace("filekey.app");
const SET = new NamespaceSet(["filekey.app"]);
const ALICE = "11".repeat(32);
const BOB = "22".repeat(32);
const sha = (b: Uint8Array) => createHash("sha256").update(b).digest("hex");

// Same generator as the Swift side (32-bit LCG, top byte).
function detBytes(n: number): Uint8Array {
  const out = new Uint8Array(n);
  let x = 0x12345678;
  for (let i = 0; i < n; i++) { x = (Math.imul(x, 1103515245) + 12345) >>> 0; out[i] = x >>> 24; }
  return out;
}

const [cmd, ...args] = process.argv.slice(2);

if (cmd === "make") {
  const dir = args[0]!;
  const alice = await deriveIdentityFromPrf(fromHex(ALICE), NS);
  const bob = await deriveIdentityFromPrf(fromHex(BOB), NS);
  const expected: Record<string, unknown> = {};
  const meta = (filename: string, extras = new Map<string, Uint8Array>()) =>
    ({ filename, mimeType: "application/octet-stream", createdAtUnixMs: 1_700_000_000_000, extras });

  // Self-encrypted (suite 0x02) at the chunk-boundary sizes.
  for (const n of [0, 1, 100, 65535, 65536, 65537, 200_000, 3 * 65536]) {
    const pt = detBytes(n);
    writeFileSync(`${dir}/plain-${n}.bin`, pt);
    writeFileSync(`${dir}/ts-self-${n}.bin.filekey`, await encryptToSelf({ identity: alice, plaintext: pt, metadata: meta(`ts-${n}.bin`) }));
    expected[`ts-self-${n}`] = { name: `ts-${n}.bin`, size: n, sha256: sha(pt) };
  }

  // Shared (suite 0x01), Alice to Bob, multi-chunk.
  const shared = detBytes(200_000);
  writeFileSync(`${dir}/ts-shared.bin.shared.filekey`, await encrypt({ senderIdentity: alice, recipientPkRaw: bob.staticPkRaw, namespace: NS, plaintext: shared, metadata: meta("from-alice.bin") }));
  expected["ts-shared"] = { name: "from-alice.bin", size: shared.length, sha256: sha(shared) };

  // Fixed salt: the Swift encoder must reproduce these bytes exactly.
  const fixedPt = detBytes(200_000);
  writeFileSync(`${dir}/fixed-plain.bin`, fixedPt);
  writeFileSync(`${dir}/ts-fixed.filekey`, await selfEncryptWithSaltForTest({ masterPrk: alice.masterPrk, namespace: NS, plaintext: fixedPt, metadata: meta("spike.bin") }, fromHex("ab".repeat(32))));

  // Hostile and unusual names, plus extras.
  const tiny = new TextEncoder().encode("hello");
  const names: Record<string, string> = {
    bidi: "invoice‮txt.exe",
    dotfile: ".zshrc",
    dots: "...",
    unicode: "Résumé 2026 📄.pdf",
  };
  for (const [k, name] of Object.entries(names)) {
    writeFileSync(`${dir}/ts-name-${k}.filekey`, await encryptToSelf({ identity: alice, plaintext: tiny, metadata: meta(name) }));
  }
  writeFileSync(`${dir}/ts-extras.filekey`, await encryptToSelf({ identity: alice, plaintext: tiny, metadata: meta("extras.txt", new Map([["x-one", new Uint8Array([1, 2, 3])], ["x-two", new Uint8Array(0)]])) }));

  writeFileSync(`${dir}/expected.json`, JSON.stringify(expected, null, 1));
  console.log(`made fixtures in ${dir}`);
} else if (cmd === "open") {
  // Prints {"error": code} and exits 1 when the TS core refuses the file, so the suite can compare codes.
  const [prfHex, file] = args as [string, string];
  const id = await deriveIdentityFromPrf(fromHex(prfHex), NS);
  let res;
  try {
    res = await decrypt({ file: new Uint8Array(readFileSync(file)), namespaces: SET, resolveIdentity: async () => id });
  } catch (e) {
    console.log(JSON.stringify({ error: (e as { code?: string }).code ?? String(e) }));
    process.exit(1);
  }
  const extras = [...res.metadata.extras].map(([k, v]) => [k, Buffer.from(v).toString("hex")]);
  console.log(JSON.stringify({ suite: res.suiteId, name: res.metadata.filename, mime: res.metadata.mimeType, size: res.plaintext.length, sha256: sha(res.plaintext), extras }));
  if (args[2]) writeFileSync(args[2], res.plaintext);
} else if (cmd === "wrap") {
  // Lock a zip the way a folder's lock does: wrap <senderprf> <recipientprf> <zip> <name> <mime> <extras> <out>. The same
  // prf twice self-encrypts (suite 0x02); two different ones share it from the sender (suite 0x01). extras: "k=v,..."
  // with UTF-8 values, or "-" for none.
  const [senderHex, recipientHex, zip, filename, mimeType, extrasArg, out] = args as [string, string, string, string, string, string, string];
  const sender = await deriveIdentityFromPrf(fromHex(senderHex), NS);
  const extras = new Map<string, Uint8Array>();
  if (extrasArg !== "-") {
    for (const kv of extrasArg.split(",")) extras.set(kv.slice(0, kv.indexOf("=")), new TextEncoder().encode(kv.slice(kv.indexOf("=") + 1)));
  }
  const metadata = { filename, mimeType, createdAtUnixMs: 1_700_000_000_000, extras };
  const plaintext = new Uint8Array(readFileSync(zip));
  writeFileSync(out, senderHex === recipientHex
    ? await encryptToSelf({ identity: sender, plaintext, metadata })
    : await encrypt({ senderIdentity: sender, recipientPkRaw: (await deriveIdentityFromPrf(fromHex(recipientHex), NS)).staticPkRaw, namespace: NS, plaintext, metadata }));
} else if (cmd === "fflate") {
  // A zip made the way filekey.app makes its bundles (web/bundle.ts: fflate's Zip, one ZipPassThrough per file):
  // fflate <out> <path>=<content>... A path ending in "/" is an empty folder, as there.
  const { Zip, ZipPassThrough } = await import(`${import.meta.dir}/../../reference/node_modules/fflate/esm/index.mjs`);
  const parts: Uint8Array[] = [];
  await new Promise<void>((resolve, reject) => {
    const archive = new Zip((err: Error | null, chunk: Uint8Array, final: boolean) => {
      if (err) return reject(err);
      parts.push(chunk);
      if (final) resolve();
    });
    for (const spec of args.slice(1)) {
      const entry = new ZipPassThrough(spec.slice(0, spec.indexOf("=")));
      archive.add(entry);
      entry.push(new TextEncoder().encode(spec.slice(spec.indexOf("=") + 1)), true);
    }
    archive.end();
  });
  writeFileSync(args[0]!, Buffer.concat(parts));
} else if (cmd === "sha") {
  console.log(sha(new Uint8Array(readFileSync(args[0]!))));
} else if (cmd === "recovery-encode") {
  // Both forms of a recovery code for master_prk, as filekey.app makes them.
  const m = fromHex(args[0]!);
  console.log(JSON.stringify({ bip39: encodeRecoveryBip39(m), bech32m: encodeRecoveryBech32m(m, NS) }));
} else if (cmd === "recovery-decode") {
  // Either form back to master_prk, as recover.html reads it, or {"error": code} (exit 1).
  try {
    const r = decodeRecoveryAuto(args[0] ?? "", SET);
    console.log(JSON.stringify({ master_prk: toHex(r.masterPrk), namespace: r.namespace?.canonicalRpId ?? null }));
  } catch (e) {
    console.log(JSON.stringify({ error: (e as { code?: string }).code ?? String(e) }));
    process.exit(1);
  }
} else {
  console.error("usage: bun ts-helper.ts make <dir> | open <prfhex> <file> [out] | sha <file> | recovery-encode <masterhex> | recovery-decode <code>");
  process.exit(2);
}
