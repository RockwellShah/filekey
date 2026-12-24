// What a browser makes of a new passkey on a security key: whether it says that this can do PRF, and whether the key itself does.
//   node touch.mjs msedge|chrome|firefox with|without     the PRF input while saving
import { spawn } from "node:child_process";
import { createRequire } from "node:module";
import { join } from "node:path";
const [which, how, geckodriver] = process.argv.slice(2);
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);
const pause = (ms) => new Promise((done) => setTimeout(done, ms));
const PLACE = "https://filekey.app/robots.txt";
const SCRIPT = `
const button = document.createElement("button");
button.id = "ask";
button.textContent = "Ask";
document.body.prepend(button);
button.onclick = async () => {
  const hex = (b) => (b ? [...new Uint8Array(b)].map((x) => x.toString(16).padStart(2, "0")).join("").slice(0, 16) : "none");
  const random = (n) => crypto.getRandomValues(new Uint8Array(n));
  const first = new Uint8Array(await crypto.subtle.digest("SHA-256", new TextEncoder().encode("FILEKEY-v1/prf-input/identity")));
  const told = {};
  try {
    const made = await navigator.credentials.create({ publicKey: {
      rp: { id: "filekey.app", name: "FileKey" },
      user: { id: random(16), name: "key", displayName: "key" },
      challenge: random(32),
      pubKeyCredParams: [{ type: "public-key", alg: -7 }, { type: "public-key", alg: -257 }],
      authenticatorSelection: { residentKey: "required", userVerification: "required" },
      timeout: 60000,
      extensions: { prf: ${how === "with" ? "{ eval: { first } }" : "{}"} },
    } });
    const prf = made.getClientExtensionResults().prf;
    const auth = new Uint8Array(made.response.getAuthenticatorData());
    told.create = { prf: prf ? { enabled: prf.enabled, key: hex(prf.results?.first) } : "none" };
    told.itself = String.fromCharCode(...auth).includes("hmac-secret\\xf5") + ", flags " + auth[32].toString(16) + ", " + auth.length + " bytes";
    const answer = await navigator.credentials.get({ publicKey: {
      rpId: "filekey.app", challenge: random(32), userVerification: "required", timeout: 60000,
      allowCredentials: [{ type: "public-key", id: made.rawId }],
      extensions: { prf: { eval: { first } } },
    } });
    told.signIn = { key: hex(answer.getClientExtensionResults().prf?.results?.first) };
  } catch (e) { told.failed = e.name + ": " + e.message; }
  window.told = JSON.stringify(told);
};`;
async function chromium() {
  const e2e = join(import.meta.dirname, "../../reference/e2e");
  const { chromium } = createRequire(join(e2e, "lib.mjs"))("playwright-core");
  const browser = await chromium.launch({ channel: which, headless: false });
  log(which, browser.version());
  const page = await browser.newPage();
  await page.goto(PLACE);
  await page.evaluate(SCRIPT);
  await page.click("#ask");
  return { told: () => page.evaluate("window.told"), close: () => browser.close() };
}
async function firefox() {
  spawn(geckodriver, ["--port", "4455"], { stdio: "ignore" });
  const ask = async (method, path, body) => {
    const answer = await fetch("http://127.0.0.1:4455" + path, { method, headers: body && { "content-type": "application/json" }, body: body && JSON.stringify(body) });
    const { value } = await answer.json();
    if (value?.error) throw new Error(value.error + ": " + value.message);
    return value;
  };
  for (let i = 0; i < 50; i++) { try { await ask("GET", "/status"); break; } catch { await pause(200); } }
  const { sessionId, capabilities } = await ask("POST", "/session", { capabilities: { alwaysMatch: { browserName: "firefox" } } });
  log(which, capabilities.browserVersion);
  const at = "/session/" + sessionId;
  const run = (script) => ask("POST", at + "/execute/sync", { script, args: [] });
  await ask("POST", at + "/url", { url: PLACE });
  await run(SCRIPT.replaceAll("window.told", "document.body.dataset.told"));
  const found = await ask("POST", at + "/element", { using: "css selector", value: "#ask" });
  await ask("POST", at + "/element/" + Object.values(found)[0] + "/click", {});
  return { told: () => run("return document.body.dataset.told"), close: () => ask("DELETE", at) };
}
try {
  const { told, close } = await (which === "firefox" ? firefox() : chromium());
  let what;
  for (let i = 0; i < 100 && !(what = await told()); i++) await pause(1000);
  log("RESULT", which, how, "the input:", what ?? "nothing");
  await close();
} catch (e) { log("FAILED", e.stack); }
process.exit(0);
