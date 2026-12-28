// The way files come from someone else (fast, no large file): Bob gets his link, a visitor without a passkey opens it and
// encrypts a file for him, and Bob decrypts it. Such files are suite 0x01 (HPKE).
import { launch, newSession, gotoAndAuth, shareKey, dropAndSave, sendThroughLink, sha, suiteByte, STAGING } from "./lib.mjs";
import { mkdtempSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomBytes } from "node:crypto";

const log = (...a) => console.log("[share]", ...a);

(async () => {
  const dir = mkdtempSync(join(tmpdir(), "fk-share-"));
  const ptBytes = randomBytes(3000);
  const ptPath = join(dir, "for-bob.txt");
  writeFileSync(ptPath, ptBytes);

  const browser = await launch();
  try {
    const { page } = await newSession(browser, log);
    await gotoAndAuth(page, STAGING, { create: true });
    const link = `${STAGING}/web/#to=${await shareKey(page)}`;
    log("Bob's link:", link);

    const sent = await sendThroughLink(browser, link, ptPath);
    log("the visitor's file:", sent.name, sent.bytes.length + "B", "suite 0x" + suiteByte(sent.bytes).toString(16));
    const sentPath = join(dir, sent.name);
    writeFileSync(sentPath, sent.bytes);

    const dec = await dropAndSave(page, sentPath);
    const match = sha(dec.bytes) === sha(ptBytes);
    log("Bob decrypted:", dec.name, "match:", match);
    const pass = suiteByte(sent.bytes) === 0x01 && match;
    console.log("DERISK_SHARE: " + (pass ? "PASS (a visitor's HPKE 0x01 file opens for the link's owner)" : "FAIL"));
    process.exitCode = pass ? 0 : 1;
  } catch (e) {
    console.error("HARNESS_ERROR:", (e && e.stack) || e);
    process.exitCode = 2;
  } finally {
    await browser.close();
  }
})();
