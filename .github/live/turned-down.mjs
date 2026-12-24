// The live filekey.app in Edge turns down a new Windows Hello passkey. Can the person go on with that one, by Unlock?
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const e2e = join(import.meta.dirname, "../../reference/e2e");
const { chromium } = createRequire(join(e2e, "lib.mjs"))("playwright-core");
const { dropAndSave, fingerprint, PROD } = await import(pathToFileURL(join(e2e, "lib.mjs")));
const [folder] = process.argv.slice(2);
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);
const browser = await chromium.launch({ channel: "msedge", headless: false });
log("Edge", browser.version());
const context = await browser.newContext({ acceptDownloads: true, reducedMotion: "reduce" });
const page = await context.newPage();
page.on("pageerror", (e) => log("PAGEERROR", e.message));
page.on("console", (m) => log("page:", m.text()));
// It only listens: the site asks as it always does.
await page.addInitScript(() => {
  try { Object.defineProperty(window, "showSaveFilePicker", { value: undefined, configurable: true }); } catch {}
  const { create, get } = navigator.credentials;
  navigator.credentials.create = async (options) => {
    console.log("asks for a new passkey with", JSON.stringify(Object.keys(options.publicKey.extensions?.prf ?? {})));
    const made = await create.call(navigator.credentials, options);
    const { enabled, results } = made.getClientExtensionResults().prf ?? {};
    console.log("made a passkey:", JSON.stringify({ enabled, key: !!results?.first }));
    return made;
  };
  navigator.credentials.get = async (options) => {
    const answer = await get.call(navigator.credentials, options);
    console.log("signed in, with a key:", !!answer.getClientExtensionResults().prf?.results?.first);
    return answer;
  };
});
const says = async () => (await page.locator("body").innerText().catch(() => "")).slice(-700).replace(/\s+/g, " ");
try {
  await page.goto(PROD + "/web/", { waitUntil: "domcontentloaded", timeout: 60000 });
  await page.waitForSelector('button:has-text("Create")', { timeout: 60000 });
  await page.waitForTimeout(3000);
  await page.locator('button:has-text("Create")').first().click();
  await page.waitForFunction(() => /passkey with PRF|supports PRF/.test(document.body.innerText) || document.querySelector(".msg_clickable"), null, { timeout: 60000 });
  await page.waitForTimeout(1500);
  log("the page says", await says());
  await page.goto(PROD + "/web/", { waitUntil: "domcontentloaded", timeout: 60000 });
  await page.waitForSelector('button:has-text("Unlock")', { timeout: 60000 });
  await page.waitForTimeout(3000);
  await page.locator('button:has-text("Unlock")').first().click();
  await page.waitForSelector("body.fk-authed", { timeout: 60000 });
  log("PASS signed in with it, passkey code", await fingerprint(page));
  const made = await dropAndSave(page, join(folder, "from the site.bin"));
  log("locked", made.name, made.bytes.length);
  writeFileSync(join(folder, "from the site.bin.filekey"), made.bytes);
} catch (e) {
  log("FAILED", e.message.split("\n")[0]);
  log("the page says", await says());
}
await browser.close();
