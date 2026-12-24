// What a browser gets from Windows Hello: at filekey.app as it is, and asked in both ways for a passkey's key.
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";
import { readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
const e2e = join(import.meta.dirname, "../../reference/e2e");
const { chromium } = createRequire(join(e2e, "lib.mjs"))("playwright-core");
const { dropAndSave, fingerprint, sha, PROD } = await import(pathToFileURL(join(e2e, "lib.mjs")));
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);
const browser = await chromium.launch({ channel: process.argv[2], headless: false });
log(process.argv[2], browser.version());
const page = await (await browser.newContext({ reducedMotion: "reduce" })).newPage();
page.on("pageerror", (e) => log("PAGEERROR", e.message));
page.on("console", (m) => log("page:", m.text()));
const ask = async ([evalAtCreation]) => {
  const hex = (b) => (b ? [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("").slice(0, 16) : "none");
  const random = (n) => crypto.getRandomValues(new Uint8Array(n));
  const first = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode("FILEKEY-v1/prf-input/identity")));
  const told = {};
  try {
    const made = await navigator.credentials.create({ publicKey: {
      rp: { id: "filekey.app", name: "FileKey" },
      user: { id: random(16), name: evalAtCreation ? "with the input" : "without the input", displayName: "FileKey" },
      challenge: random(32),
      pubKeyCredParams: [{ type: "public-key", alg: -7 }, { type: "public-key", alg: -257 }],
      authenticatorSelection: { residentKey: "required", userVerification: "required" },
      timeout: 60000,
      extensions: { prf: evalAtCreation ? { eval: { first } } : {} },
    } });
    const its = made.getClientExtensionResults().prf;
    told.create = { enabled: its?.enabled, key: hex(its?.results?.first) };
    const answer = await navigator.credentials.get({ publicKey: {
      rpId: "filekey.app", challenge: random(32), userVerification: "required", timeout: 60000,
      allowCredentials: [{ type: "public-key", id: made.rawId }],
      extensions: { prf: { eval: { first } } },
    } });
    told.signIn = { key: hex(answer.getClientExtensionResults().prf?.results?.first) };
  } catch (e) { told.failed = `${e.name}: ${e.message}`; }
  return told;
};
// The website, with a passkey that it creates: as it is, and as it would be if it gave the input for the key at once.
async function wholeSite(fixed) {
  const its = await (await browser.newContext({ acceptDownloads: true, reducedMotion: "reduce" })).newPage();
  its.on("console", (m) => log("page:", m.text()));
  its.on("pageerror", (e) => log("PAGEERROR", e.message));
  await its.addInitScript((fixed) => {
    try { Object.defineProperty(window, "showSaveFilePicker", { value: undefined, configurable: true }); } catch {}
    const create = navigator.credentials.create.bind(navigator.credentials);
    const input = crypto.subtle.digest("SHA-256", new TextEncoder().encode("FILEKEY-v1/prf-input/identity"));
    navigator.credentials.create = async (options) => {
      if (fixed) options.publicKey.extensions = { prf: { eval: { first: await input } } };
      console.log("asks for", JSON.stringify(Object.keys(options.publicKey.extensions.prf)));
      const made = await create(options);
      const { enabled, results } = made.getClientExtensionResults().prf ?? {};
      console.log("got", JSON.stringify({ enabled, key: !!results?.first }));
      return made;
    };
  }, fixed);
  try {
    // One request at a time: the site has one of its own when it opens.
    await its.goto(PROD, { waitUntil: "domcontentloaded" });
    await its.waitForSelector('button:has-text("Create")', { timeout: 60000 });
    await its.waitForTimeout(3000);
    await its.locator('button:has-text("Create")').first().click();
    const link = its.locator(".msg_clickable");
    for (let i = 0; i < 60 && !(await link.count()); i++) await its.waitForTimeout(1000);
    log("the page says", (await its.locator("body").innerText()).slice(-400).replace(/\s+/g, " "));
    if (fixed) {
      await link.last().click();
      await its.waitForSelector("body.fk-authed", { timeout: 45000 });
      log("signed in, passkey code", await fingerprint(its));
      const secret = join(process.argv[3], "secret.bin");
      const made = await dropAndSave(its, secret);
      writeFileSync(secret + ".filekey", made.bytes);
      const opened = await dropAndSave(its, secret + ".filekey");
      log("encrypted and decrypted, the same:", sha(opened.bytes) === sha(readFileSync(secret)));
    }
  } catch (e) {
    log("FAILED", e.message.split("\n")[0]);
    log("the page says", (await its.locator("body").innerText().catch(() => "")).slice(-600).replace(/\s+/g, " "));
  }
  await its.context().close();
}
log("--- the site as it is"); await wholeSite(false);
log("--- the site, asking for the key at once"); await wholeSite(true);
await page.goto(PROD, { waitUntil: "domcontentloaded" });
await page.waitForTimeout(3000);
try {
  log("asked with the input:", JSON.stringify(await page.evaluate(ask, [true])));
  log("asked without the input:", JSON.stringify(await page.evaluate(ask, [false])));
} catch (e) { log("FAILED", e.message); }
await browser.close();
