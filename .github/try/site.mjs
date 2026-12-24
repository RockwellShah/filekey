// filekey.app in Edge, with the passkey that Windows has: it opens what FileKey encrypted, and encrypts another file.
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const e2e = join(import.meta.dirname, "../../reference/e2e");
const { chromium } = createRequire(join(e2e, "lib.mjs"))("playwright-core");
const { gotoAndAuth, dropAndSave, fingerprint, sha, PROD } = await import(pathToFileURL(join(e2e, "lib.mjs")));
const folder = process.argv[2];
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);
const browser = await chromium.launch({ channel: "msedge", headless: false });
log("Edge", browser.version());
const context = await browser.newContext({ acceptDownloads: true, reducedMotion: "reduce" });
const page = await context.newPage();
page.on("pageerror", (e) => log("PAGEERROR", e.message));
page.on("console", (m) => log("page:", m.text()));
await page.addInitScript(() => { try { Object.defineProperty(window, "showSaveFilePicker", { value: undefined, configurable: true }); } catch {} });
try {
  await gotoAndAuth(page, PROD, { create: false });
  log("signed in, passkey code", await fingerprint(page));
  const opened = await dropAndSave(page, join(folder, "from FileKey.bin.filekey"));
  log("opened", opened.name, opened.bytes.length, "the same:", sha(opened.bytes) === sha(readFileSync(join(folder, "original.bin"))));
  const made = await dropAndSave(page, join(folder, "from the site.bin"));
  log("encrypted", made.name, made.bytes.length);
  writeFileSync(join(folder, "from the site.bin.filekey"), made.bytes);
} catch (e) {
  log("FAILED", e.message);
  log("the page says", (await page.locator("body").innerText().catch(() => "")).slice(0, 1500));
}
await browser.close();
