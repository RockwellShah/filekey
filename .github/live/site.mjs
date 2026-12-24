// filekey.app in Edge. With the passkey that Windows has, it opens what FileKey encrypted and encrypts another file. Or, with "create",
// it makes a passkey first, asking for the key while saving as the changed website does.
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const e2e = join(import.meta.dirname, "../../reference/e2e");
const { chromium } = createRequire(join(e2e, "lib.mjs"))("playwright-core");
const { dropAndSave, fingerprint, sha, PROD } = await import(pathToFileURL(join(e2e, "lib.mjs")));
const [folder, how] = process.argv.slice(2);
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);
const browser = await chromium.launch({ channel: "msedge", headless: false });
log("Edge", browser.version());
const context = await browser.newContext({ acceptDownloads: true, reducedMotion: "reduce" });
const page = await context.newPage();
page.on("pageerror", (e) => log("PAGEERROR", e.message));
page.on("console", (m) => log("page:", m.text()));
await page.addInitScript(() => {
  try { Object.defineProperty(window, "showSaveFilePicker", { value: undefined, configurable: true }); } catch {}
  const create = navigator.credentials.create.bind(navigator.credentials);
  const input = crypto.subtle.digest("SHA-256", new TextEncoder().encode("FILEKEY-v1/prf-input/identity"));
  navigator.credentials.create = async (options) => {
    options.publicKey.extensions = { prf: { eval: { first: await input } } };
    const made = await create(options);
    const { enabled, results } = made.getClientExtensionResults().prf ?? {};
    console.log("made a passkey:", JSON.stringify({ enabled, key: !!results?.first }));
    return made;
  };
});
try {
  await page.goto(PROD + "/web/", { waitUntil: "domcontentloaded", timeout: 60000 });
  await page.waitForSelector('button:has-text("Create")', { timeout: 60000 });
  // The site asks for passkeys on its own when it opens, and takes one request at a time.
  await page.waitForTimeout(3000);
  if (how === "create") {
    await page.locator('button:has-text("Create")').first().click();
    await page.waitForSelector(".msg_clickable", { timeout: 60000 });
    if (!(await page.locator("body.fk-authed").count())) await page.locator(".msg_clickable").last().click();
  } else {
    await page.locator('button:has-text("Unlock")').first().click();
  }
  await page.waitForSelector("body.fk-authed", { timeout: 60000 });
  log("signed in, passkey code", await fingerprint(page));
  const theirs = join(folder, "from FileKey.bin.filekey");
  if (existsSync(theirs)) {
    const opened = await dropAndSave(page, theirs);
    log(sha(opened.bytes) === sha(readFileSync(join(folder, "original.bin"))) ? "PASS" : "FAIL", "the site opens FileKey's file", opened.name, opened.bytes.length);
  }
  const made = await dropAndSave(page, join(folder, "from the site.bin"));
  log("locked", made.name, made.bytes.length);
  writeFileSync(join(folder, "from the site.bin.filekey"), made.bytes);
} catch (e) {
  log("FAILED", e.message.split("\n")[0]);
  log("the page says", (await page.locator("body").innerText().catch(() => "")).slice(-900).replace(/\s+/g, " "));
}
await browser.close();
