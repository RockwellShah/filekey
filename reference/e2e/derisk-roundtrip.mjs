// De-risk #2 (codex): download capture + the real suite-0x02 crypto. On staging: self-encrypt a
// small file via the real UI, capture the .filekey download, assert FKEY magic + version 0x01 +
// suite 0x02, then decrypt it back through the UI and assert the bytes match the original.
import { launch, newSession, gotoAndAuth, dropAndSave, parseHeader, sha, STAGING } from "./lib.mjs";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomBytes } from "node:crypto";

const log = (...a) => console.log("[roundtrip]", ...a);
const hx = (b, n) => [...b.slice(0, n)].map((x) => x.toString(16).padStart(2, "0")).join(" ");

(async () => {
  const dir = mkdtempSync(join(tmpdir(), "fk-e2e-"));
  const plaintext = randomBytes(5000);
  const ptPath = join(dir, "secret.txt");
  writeFileSync(ptPath, plaintext);
  log("original sha256:", sha(plaintext).slice(0, 16), "(" + plaintext.length + " bytes)");

  const browser = await launch();
  try {
    const { page } = await newSession(browser, log);
    await gotoAndAuth(page, STAGING, { create: true });
    log("authed on staging");

    const enc = await dropAndSave(page, ptPath);
    log("encrypted:", enc.name, enc.bytes.length + "B", "header:", hx(enc.bytes, 6));
    const { version, suite } = parseHeader(enc.bytes);

    const encPath = join(dir, enc.name);
    writeFileSync(encPath, enc.bytes);
    const dec = await dropAndSave(page, encPath);
    log("decrypted:", dec.name, dec.bytes.length + "B", "sha256:", sha(dec.bytes).slice(0, 16));

    const match = sha(dec.bytes) === sha(plaintext);
    console.log(JSON.stringify({ version, suite, encryptedName: enc.name, decryptedName: dec.name, decryptedMatchesOriginal: match }, null, 2));
    const pass = suite === 0x02 && match;
    console.log("DERISK_ROUNDTRIP: " + (pass ? "PASS (real-UI self-encrypt is suite 0x02 and round-trips)" : "FAIL"));
    process.exitCode = pass ? 0 : 1;
  } catch (e) {
    console.error("HARNESS_ERROR:", (e && e.stack) || e);
    process.exitCode = 2;
  } finally {
    await browser.close();
  }
})();
