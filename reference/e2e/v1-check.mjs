// The original FileKey at v1.filekey.app, before and after its address switches from Vercel to Cloudflare: does what people have
// there still work? Written for that switch in December 2026.
//
//   REHEARSE=https://filekey-v1.<account's name>.workers.dev node v1-check.mjs      plays it: from the switch on, that copy answers
//   node v1-check.mjs <marker file> [minutes to wait, 60]                           the real one: waits until the marker file is there
//
// Next to it, it needs a clone of the repository called filekey, with `npm ci` done in reference/e2e/. A rehearsal also needs openssl.
//
// It uses the page in a browser profile of its own, with a made-up passkey: makes a passkey, encrypts and opens files, also one for
// a share key, and leaves the tab open. After the switch it goes on with that tab, loads it again, takes it offline, and then comes
// back as somebody without anything saved. It ends with 0 if everything works, 1 if not, and 2 if the marker never came.
//
// Passkeys belong to filekey.app, so the page needs its real address. For a rehearsal, this browser therefore takes a small server on
// this computer for v1.filekey.app. That one asks the real address first, and from the switch on the copy.
import { CHROME, newSession, sha } from "./filekey/reference/e2e/lib.mjs";
import { chromium } from "./filekey/reference/e2e/node_modules/playwright-core/index.mjs";
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { execFileSync } from "node:child_process";
import { randomBytes } from "node:crypto";
import { createServer } from "node:https";
import { join } from "node:path";

const V1 = "https://v1.filekey.app", { REHEARSE, BEFORE = V1 } = process.env; // BEFORE=<address>: who answers first in a rehearsal, to try this script itself
const [marker, minutes = "60"] = process.argv.slice(2);
if (!REHEARSE && !marker) throw new Error("node v1-check.mjs <marker file> [minutes to wait], or REHEARSE=<address of the copy>");

const say = (...what) => console.log(new Date().toTimeString().slice(0, 8), ...what);
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const first = (e) => String(e?.message ?? e).split("\n")[0].slice(0, 220);
const must = (true_, otherwise) => { if (!true_) throw new Error(otherwise); };
const checks = [];
async function check(name, run) {
  try {
    const detail = await run();
    checks.push({ name, ok: true });
    say(`  [OK]   ${name}${detail ? `: ${detail}` : ""}`);
  } catch (e) {
    checks.push({ name, ok: false });
    say(`  [FAIL] ${name}: ${first(e)}`);
  }
}

const dir = mkdtempSync(join(import.meta.dirname, "run-"));
const make = (name, bytes) => { const path = join(dir, name); writeFileSync(path, bytes); return { name, path, hash: sha(bytes) }; };
const small = make("from before.txt", randomBytes(4096)), another = make("from after.txt", randomBytes(5000)), big = make("big.bin", randomBytes(12 * 1024 * 1024));

// ---- what happens on the way ----

let phase = "before";
const answers = [], errors = [];
const short = (url) => url.replace(V1, "").slice(0, 120);
function watch(context) {
  context.on("response", async (response) => {
    const url = response.url(), at = phase;
    if (response.fromServiceWorker() || !url.startsWith(V1)) return;
    const headers = await response.allHeaders().catch(() => ({}));
    answers.push({ at, url: short(url), status: response.status(), server: headers["x-vercel-id"] ? "Vercel" : /cloudflare/i.test(headers.server ?? "") ? "Cloudflare" : headers.server ?? "?", who: response.request().serviceWorker() ? " (service worker)" : "" });
  });
  context.on("requestfailed", (request) => /^https?:/.test(request.url()) && phase !== "offline" && errors.push(`${phase}: request failed: ${short(request.url())} ${request.failure()?.errorText}`));
  context.on("console", (message) => message.type() === "error" && phase !== "offline" && errors.push(`${phase}: console: ${message.text().slice(0, 200)}`));
  context.on("weberror", (e) => errors.push(`${phase}: error: ${first(e.error())}`));
}
const nameOf = (headers) => (headers.get("x-vercel-id") ? "Vercel" : /cloudflare/i.test(headers.get("server") ?? "") ? "Cloudflare" : headers.get("server") ?? "?");
const whoAnswers = async (at = V1) => { const { headers, status } = await fetch(`${at}/`, { cache: "no-store" }); return `${nameOf(headers)} (${status})`; };

/** Stands in for v1.filekey.app in this browser, and passes on what `from` answers. */
const door = { from: BEFORE, asked: [] };
async function openDoor() {
  const [key, cert] = ["key.pem", "cert.pem"].map((name) => join(dir, name));
  execFileSync("openssl", ["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-keyout", key, "-out", cert, "-days", "2", "-subj", "/CN=v1.filekey.app"], { stdio: "ignore" });
  door.server = createServer({ key: readFileSync(key), cert: readFileSync(cert) }, async (request, response) => {
    if (phase === "offline") return request.destroy();
    const at = phase, asked = Object.fromEntries(["accept", "if-none-match", "if-modified-since", "range", "service-worker"].filter((name) => request.headers[name]).map((name) => [name, request.headers[name]]));
    try {
      const answer = await fetch(door.from + request.url, { method: request.method, headers: asked, redirect: "manual" });
      const bytes = Buffer.from(await answer.arrayBuffer());
      const headers = Object.fromEntries([...answer.headers].filter(([name]) => !["content-encoding", "content-length", "transfer-encoding", "connection", "keep-alive", "alt-svc"].includes(name)));
      door.asked.push({ at, url: request.url, status: answer.status, server: nameOf(answer.headers), who: asked["service-worker"] ? " (the browser, for the service worker)" : "" });
      response.writeHead(answer.status, answer.status === 304 ? headers : { ...headers, "content-length": bytes.length }).end(bytes);
    } catch (e) {
      errors.push(`${at}: ${door.from}${request.url} didn't answer: ${first(e)}`);
      response.writeHead(502).end();
    }
  });
  await new Promise((done) => door.server.listen(0, "127.0.0.1", done));
  return [`--host-resolver-rules=MAP v1.filekey.app 127.0.0.1:${door.server.address().port}`, "--ignore-certificate-errors", "--no-proxy-server"];
}

// ---- the page ----

const said = (page, text, timeout = 30_000) => page.waitForFunction((t) => document.getElementById("main_inner")?.innerText.includes(t), text, { timeout });
const count = (page, text) => page.evaluate((t) => document.getElementById("main_inner").innerText.split(t).length - 1, text);
/** With a click on it, the page asks the service worker for its letter, and puts that at the end. */
async function version(page) {
  const shown = () => page.evaluate(() => document.getElementById("version_number_ele").textContent.trim());
  for (let i = 0; i < 20 && !/\d[a-z]$/.test(await shown()); i++) { await page.evaluate(() => document.getElementById("version_number_ele").click()); await sleep(250); }
  must(/\d[a-z]$/.test(await shown()), `the service worker didn't say its letter, only "${await shown()}"`);
  return shown();
}
const saves = 'span.dl_action[id^="file_id_"]:not([id$="_share"])';
/** The page is there, and its text is written out. */
async function opens(page) {
  await page.waitForSelector("#clickable_load_seckey", { timeout: 60_000 });
  await said(page, "your existing filekey.", 60_000);
}
async function authenticates(page, selector = "#clickable_load_seckey") {
  await page.locator(selector).last().click();
  await said(page, "Filekey authenticated. Now drag and drop files to encrypt or decrypt them!");
}
/** Gives the page a file, and takes what it offers to save. What it offered before goes away first: it names its Save buttons after
 *  what's in the file, so the same file twice gives two of the same name, and only the first one works. */
async function use(page, path) {
  await page.evaluate(() => { for (const e of document.querySelectorAll(".std_dl_outer")) e.remove(); });
  await page.setInputFiles("#file_input", path);
  await page.waitForSelector(saves, { timeout: 60_000 });
  const [download] = await Promise.all([page.waitForEvent("download", { timeout: 30_000 }), page.click(saves)]);
  return { name: download.suggestedFilename(), bytes: readFileSync(await download.path()) };
}
async function encrypts(page, file) {
  const { name, bytes } = await use(page, file.path);
  must(name === `${file.name}.filekey`, `it's called ${name}`);
  must(!bytes.includes(readFileSync(file.path).subarray(0, 64)), "it isn't encrypted");
  const path = join(dir, `${Date.now()}-${name}`); // the name inside the page comes from the file, so keep the ending
  writeFileSync(path, bytes);
  return path;
}
async function decrypts(page, path, file) {
  must(path, "there's nothing to open");
  const { name, bytes } = await use(page, path);
  must(name.endsWith(file.name) && sha(bytes) === file.hash, `not the same as before (${name}, ${bytes.length} bytes)`);
}
/** The menu shows it. */
async function shareKey(page) {
  await page.evaluate(() => document.getElementById("chiz_get_public_key").click());
  await said(page, "Your share key is a public key");
  await page.waitForFunction(() => /[0-9a-f]{266}/.test(document.getElementById("main_inner").innerText), null, { timeout: 30_000 });
  return page.evaluate(() => document.getElementById("main_inner").innerText.match(/[0-9a-f]{266}/)[0]);
}
/** Encrypts the last file on the page for a share key, which is this passkey's own one here. */
async function shares(page, key) {
  await page.locator('span.dl_action[id$="_share"]').last().click();
  await page.waitForSelector("#pub_key_textarea", { timeout: 30_000 });
  await page.fill("#pub_key_textarea", key);
  const [download] = await Promise.all([page.waitForEvent("download", { timeout: 30_000 }), page.locator("#confirm_pub_key").click()]);
  const name = download.suggestedFilename(), path = join(dir, name);
  must(name.endsWith(".shared_filekey"), `it's called ${name}`);
  writeFileSync(path, readFileSync(await download.path()));
  return path;
}
const serviceWorker = (page) => page.evaluate(async () => {
  const { active } = await navigator.serviceWorker.ready;
  while (active.state !== "activated" || !navigator.serviceWorker.controller) await new Promise((done) => setTimeout(done, 100));
  const kept = await (await caches.open("v1")).keys();
  return `${new URL(active.scriptURL).pathname} is ${active.state}, and keeps ${kept.map((r) => new URL(r.url).pathname).join(", ")}`;
});
const font = (page) => page.evaluate(async () => { await document.fonts.ready; return [...document.fonts].filter((f) => f.status === "loaded").map((f) => f.family).join(); });

// ---- here we go ----

let code = 1;
const browser = await chromium.launch({ headless: true, executablePath: CHROME, args: REHEARSE ? await openDoor() : [] });
try {
  const { context, page, client } = await newSession(browser);
  watch(context);
  let asked = 0; client.on("WebAuthn.credentialAsserted", () => asked++);
  say(`Before the switch. ${V1} comes from ${await whoAnswers(BEFORE)}.`);
  let old, shared, later, was;
  await check("the page opens", async () => { await page.goto(`${V1}/`, { waitUntil: "load", timeout: 60_000 }); await opens(page); });
  await check("a new passkey, and signing in with it", async () => {
    await page.click("#int_msg_clickable_gen_passkey");
    await page.waitForSelector("#clickable_load_seckey_from_gen_pk", { timeout: 30_000 });
    await authenticates(page, "#clickable_load_seckey_from_gen_pk");
    must(asked === 1, `the passkey was asked ${asked} times`);
  });
  await check("encrypts a file, for afterwards", async () => { old = await encrypts(page, small); });
  await check("encrypts it for a share key, for afterwards", async () => { shared = await shares(page, await shareKey(page)); });
  await check("opens both", async () => { await decrypts(page, old, small); await decrypts(page, shared, small); });
  await check("the service worker is active", () => serviceWorker(page));
  await check("the version it shows", async () => (was = await version(page)));
  await page.evaluate(() => { window.openSinceBefore = true; });
  if (checks.some(({ ok }) => !ok)) throw new Error("it doesn't even work before the switch");

  if (REHEARSE) {
    door.from = REHEARSE;
    say(`After the switch, as a rehearsal: ${REHEARSE} answers for ${V1}, which is ${await whoAnswers(REHEARSE)}.`);
  } else {
    phase = "waiting";
    say(`The tab is open. Waiting for ${marker}, up to ${minutes} minutes.`);
    for (const until = Date.now() + Number(minutes) * 60_000; !existsSync(marker); await sleep(1000)) if (Date.now() > until) { code = 2; throw new Error("the marker never came"); }
    say(`After the switch. ${V1} comes from ${await whoAnswers()}.`);
  }

  phase = "after, the old tab";
  await check("old tab: opens the file from before", () => decrypts(page, old, small));
  await check("old tab: opens the one for the share key", () => decrypts(page, shared, small));
  await check("old tab: encrypts another file and opens it", async () => { later = await encrypts(page, another); await decrypts(page, later, another); });
  await check("old tab: 12 MB, there and back", async () => decrypts(page, await encrypts(page, big), big));
  await check("it hasn't been loaded again so far", async () => must(await page.evaluate(() => window.openSinceBefore === true), "it has"));

  phase = "after, loaded again";
  asked = 0;
  await check("loaded again: the page from its offline copy, and the passkey", async () => {
    await page.reload({ waitUntil: "load", timeout: 60_000 });
    must(!(await page.evaluate(() => window.openSinceBefore === true)), "it's still the old page");
    await opens(page); await authenticates(page);
    must(asked === 1, `the passkey was asked ${asked} times`);
  });
  await check("loaded again: opens all three", async () => { await decrypts(page, old, small); await decrypts(page, shared, small); await decrypts(page, later, another); });
  await check("the service worker looks for a new version and finds none", async () => {
    const found = await page.evaluate(async () => { const r = await navigator.serviceWorker.getRegistration(); await r.update(); return Boolean(r.installing || r.waiting); });
    must(!found, "it found one");
    await sleep(1500);
    must((await count(page, "A new version of FileKey is available")) === 0, "the page says that a new version is available");
  });
  await check("the same version as before", async () => { const now = await version(page); must(now === was, `${now} instead of ${was}`); return now; });

  phase = "offline";
  await check("offline: loads again, and opens the file from before", async () => {
    await context.setOffline(true);
    try { await page.reload({ waitUntil: "load", timeout: 60_000 }); await opens(page); await authenticates(page); await decrypts(page, old, small); } finally { await context.setOffline(false); }
  });

  phase = "after, nothing saved";
  await check("somebody new: nothing saved, so everything comes from the server", async () => {
    await page.evaluate(async () => { for (const r of await navigator.serviceWorker.getRegistrations()) await r.unregister(); for (const name of await caches.keys()) await caches.delete(name); });
    await page.goto("about:blank"); await client.send("Network.clearBrowserCache");
    const upTo = answers.length;
    await page.goto(`${V1}/`, { waitUntil: "load", timeout: 60_000 }); await opens(page);
    const which = await serviceWorker(page); await sleep(500);
    must(answers.slice(upTo).some(({ url, status }) => url === "/" && status === 200), "the page didn't come from the server");
    return which;
  });
  await check("somebody new: the font is there", async () => { const f = await font(page); must(f.includes("inter_variable"), `only ${f || "none"}`); return f; });
  await check("somebody new: the same version", async () => { await sleep(1500); const now = await version(page); must(now === was, `${now} instead of ${was}`); return now; });
  await check("somebody new: opens the files from before with their passkey", async () => { await authenticates(page); await decrypts(page, old, small); await decrypts(page, shared, small); await decrypts(page, later, another); });
  await check("/index.html is the page too", async () => { const other = await context.newPage(); const answer = await other.goto(`${V1}/index.html`, { waitUntil: "load" }); must(answer.status() === 200 && new URL(other.url()).pathname === "/index.html", `${answer.status()} ${other.url()}`); await opens(other); await other.close(); });
  await sleep(1000);
  phase = "closing";
  code = checks.every(({ ok }) => ok) ? 0 : 1;
} catch (e) {
  if (code !== 2) code = 1;
  say(`Stopped: ${first(e)}`);
} finally {
  await browser.close();
  door.server?.closeAllConnections(); door.server?.close();
  rmSync(dir, { recursive: true, force: true });
}

if (REHEARSE) answers.splice(0, answers.length, ...door.asked); // it knows better: it also sees what the browser asks by itself
for (const at of new Set(answers.map((a) => a.at))) console.log(`\nAnswers for ${V1}, ${at}:\n  ${[...new Set(answers.filter((a) => a.at === at).map((a) => `${a.url} ${a.status} ${a.server}${a.who}`))].join("\n  ")}`);
console.log(`\nErrors in the console and failed requests: ${errors.length ? "\n  " + [...new Set(errors)].join("\n  ") : "none"}`);
console.log(`\n${code === 0 ? "ALL OK" : code === 2 ? "NOT RUN: the marker never came" : "SOMETHING FAILED"}: ${checks.filter(({ ok }) => ok).length} of ${checks.length} checks`);
process.exit(code);
