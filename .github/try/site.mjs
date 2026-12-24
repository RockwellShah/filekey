// The website as someone sees it: creates a passkey, unlocks with it, and says what the page says.
//   node site.mjs firefox|chrome|msedge GECKODRIVER [unlock]     unlock: only that, with a passkey that's already there
import { spawn } from "node:child_process";
import { createRequire } from "node:module";
import { join } from "node:path";
const [which, geckodriver, only] = process.argv.slice(2);
const log = (...a) => console.log(new Date().toISOString().slice(11, 19), ...a);
const pause = (ms) => new Promise((done) => setTimeout(done, ms));
const SITE = "https://filekey.app/web/";
async function chromium() {
  const e2e = join(import.meta.dirname, "../../reference/e2e");
  const { chromium } = createRequire(join(e2e, "lib.mjs"))("playwright-core");
  const browser = await chromium.launch(process.env.TRIAL_BROWSER ? JSON.parse(process.env.TRIAL_BROWSER) : { channel: which, headless: false });
  log(which, browser.version());
  const page = await browser.newPage();
  if (process.env.TRIAL_DEVICE) {
    const client = await page.context().newCDPSession(page);
    await client.send("WebAuthn.enable");
    await client.send("WebAuthn.addVirtualAuthenticator", { options: JSON.parse(process.env.TRIAL_DEVICE) });
  }
  page.on("console", (m) => log("the page's console:", m.text().slice(0, 400)));
  await page.goto(SITE);
  return {
    open: () => page.goto(SITE),
    read: (js) => page.evaluate(`(async () => { ${js} })()`),
    press: (xpath) => page.locator("xpath=" + xpath).first().click(),
    photo: async () => (await page.screenshot()).toString("base64"),
    close: () => browser.close(),
  };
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
  await ask("POST", at + "/url", { url: SITE });
  return {
    open: () => ask("POST", at + "/url", { url: SITE }),
    read: (js) => ask("POST", at + "/execute/async", { script: `const done = arguments[arguments.length - 1]; (async () => { ${js} })().then(done, (e) => done("" + e));`, args: [] }),
    press: async (xpath) => {
      const found = await ask("POST", at + "/elements", { using: "xpath", value: xpath });
      if (!found.length) throw new Error("nothing at " + xpath);
      await ask("POST", at + "/element/" + Object.values(found[0])[0] + "/click", {});
    },
    photo: () => ask("GET", at + "/screenshot"),
    close: () => ask("DELETE", at),
  };
}
let page;
const text = () => page.read(`return document.body.innerText.replace(/\\s+/g, " ").trim();`);
// Waits until the page's text fits, and says all of it.
async function says(what, wanted, seconds = 100) {
  let now = "";
  for (const end = Date.now() + seconds * 1000; Date.now() < end; await pause(500)) {
    now = await text();
    const found = now.match(wanted);
    if (found) { log(`PAGE ${what}: ${now.slice(0, 1500)}`); return found[0]; }
  }
  log(`PAGE ${what}, which never came: ${now.slice(0, 1500)}`);
}
try {
  page = await (which === "firefox" ? firefox() : chromium());
  await says("opens", /Create/, 40);
  log("SITE", await page.read(`const v = await (await fetch("/version.json", { cache: "no-store" })).json(); return v.current + " by " + (await fetch("/version.json", { cache: "no-store" })).headers.get("server");`));
  const after = only ? "not asked" : await (async () => {
    await page.press("//button[contains(normalize-space(.), 'Create')]");
    return says("after Create", /Failed to create|doesn't support PRF|needs a passkey with PRF|Now tap to unlock/);
  })();
  const unlocked = async () => {
    for (let i = 0; i < 120 && !(await page.read(`return document.body.classList.contains("fk-authed");`)); i++) await pause(500);
    log("PAGE after Unlock:", (await text()).slice(0, 1500));
    return (await page.read(`return document.body.classList.contains("fk-authed") ? document.querySelector("#acct_identity")?.textContent ?? "no code" : "not unlocked";`)).replace(/\s+/g, " ").trim();
  };
  let code = "none", again = "none";
  // A passkey that was turned down is tried with Unlock too.
  if (after && !/Failed/.test(after)) {
    await pause(1500);
    if (/Now tap/.test(after)) {
      await page.press("//span[contains(@class, 'msg_clickable')][contains(., 'tap to unlock')]");
      code = await unlocked();
    }
    await page.open();
    await says("opens again", /Create/, 40);
    await pause(3000);
    await page.press("//button[contains(normalize-space(.), 'Unlock')]");
    again = await unlocked();
  }
  log("RESULT", which, JSON.stringify({ afterCreate: after ?? "nothing", unlocked: code, again }));
  await pause(1000);
  const photo = await page.photo();
  for (let at = 0; at < photo.length; at += 60000) console.log(`PHOTO ${process.env.PHOTO_NAME} ${photo.slice(at, at + 60000)}`);
  await page.close();
} catch (e) { log("FAILED", e.stack); }
process.exit(0);
