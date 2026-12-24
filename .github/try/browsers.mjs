// What a browser gets from Windows Hello: at filekey.app as it is, and asked in both ways for a passkey's key.
import { createRequire } from "node:module";
import { pathToFileURL } from "node:url";
import { join } from "node:path";
const e2e = join(import.meta.dirname, "../../reference/e2e");
const { chromium } = createRequire(join(e2e, "lib.mjs"))("playwright-core");
const { gotoAndAuth, fingerprint, PROD } = await import(pathToFileURL(join(e2e, "lib.mjs")));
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
try {
  await gotoAndAuth(page, PROD, { create: true });
  log("the site as it is: signed in, passkey code", await fingerprint(page));
} catch (e) {
  log("the site as it is: FAILED", e.message.split("\n")[0]);
  log("the page says", (await page.locator("body").innerText().catch(() => "")).slice(0, 1500));
}
try {
  log("can do:", JSON.stringify(await page.evaluate(async () => (await PublicKeyCredential.getClientCapabilities?.()) ?? null)));
  log("asked with the input:", JSON.stringify(await page.evaluate(ask, [true])));
  log("asked without the input:", JSON.stringify(await page.evaluate(ask, [false])));
} catch (e) { log("FAILED", e.message); }
await browser.close();
