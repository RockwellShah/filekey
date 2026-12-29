// What was open before an address of the site switched from Vercel to Cloudflare: does it still work afterwards? Written for
// go.filekey.app's switch on 2026-12-28.
//
//   node open-tabs.mjs <marker file> [minutes to wait, 60]
//   FILEKEY_E2E_STAGING=https://filekey.app node open-tabs.mjs <marker file>      once the web app there is the one box, too
//
// Next to it, it needs a clone of the repository called filekey, at the version that's live, with `npm ci` done in reference/e2e/.
//
// Opens the web app, the homepage and the Mac page in a browser profile of its own, with a made-up passkey, and leaves them open.
// Once the marker file is there, it uses all three as they are, without loading them again, and then loads the web app again.
// It ends with 0 if everything works, 1 if something doesn't, and 2 if the marker never came.
//
// REHEARSE=https://try.filekey.app plays the switch: from the marker on, that address answers instead.
import { launch, newSession, gotoAndAuth, dropAndSave, sha, suiteByte, STAGING } from "./filekey/reference/e2e/lib.mjs";
import { existsSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { randomBytes, randomFillSync } from "node:crypto";
import { join } from "node:path";

const [marker, minutes = "60"] = process.argv.slice(2);
if (!marker) throw new Error("node open-tabs.mjs <marker file> [minutes to wait]");
const REHEARSE = process.env.REHEARSE;

const time = () => new Date().toTimeString().slice(0, 8);
const say = (...what) => console.log(time(), ...what);
const sleep = (ms) => new Promise((done) => setTimeout(done, ms));
const first = (e) => String(e?.message ?? e).split("\n")[0].slice(0, 200);

const checks = [];
/** Runs one check. It returns what it found out, and throws if something is wrong. The others go on either way. */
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
const must = (true_, otherwise) => { if (!true_) throw new Error(otherwise); };

const dir = mkdtempSync(join(import.meta.dirname, "run-"));
const put = (name, bytes) => { const path = join(dir, name); writeFileSync(path, bytes); return path; };
const make = (name, bytes) => ({ name, path: put(name, bytes), hash: sha(bytes) });
const small = make("from before.txt", randomBytes(4096));
const another = make("from after.txt", randomBytes(5000));
// The page encrypts small files by itself. From 64 MiB on it gets a script from the site first (/dist/crypt-worker.js), and an old
// tab gets it from whichever server is there by then.
const big = make("big.bin", randomFillSync(Buffer.allocUnsafe(65 * 1024 * 1024)));

// ---- what happens on the way ----

let phase = "before";
const answers = []; // from servers. What the service worker hands to a page isn't one, but what it asks a server for is.
const errors = [];
const tabs = new Map(); // page -> its name
const nameOf = (page) => tabs.get(page) ?? "a tab";
function whose(request) {
  if (request.serviceWorker()) return "service worker";
  try { return nameOf(request.frame().page()); } catch { return "a tab"; }
}
const short = (url) => url.replace(STAGING, "").slice(0, 160);
const web = (url) => /^https?:/.test(url);
const error = (who, what) => errors.push({ phase, who, what: what.replace(/\s+/g, " ").slice(0, 300) });

const askedIn = new WeakMap(); // request -> the phase it was made in
function watchContext(context) {
  context.on("request", (request) => askedIn.set(request, phase));
  context.on("response", async (response) => {
    const request = response.request(), url = response.url(), at = askedIn.get(request) ?? phase;
    if (response.fromServiceWorker() || !web(url)) return;
    const answer = { phase: at, who: whose(request), url: short(url), status: response.status(), server: "?" };
    answers.push(answer);
    const headers = await response.allHeaders().catch(() => ({}));
    answer.server = headers["x-vercel-id"] ? "Vercel" : /cloudflare/i.test(headers.server ?? "") ? "Cloudflare" : headers.server ?? "?";
    if (headers.date && Date.now() - Date.parse(headers.date) > 60_000) answer.server = "the browser's own cache";
  });
  context.on("requestfailed", (request) => {
    if (!web(request.url())) return;
    const why = request.failure()?.errorText ?? "?";
    // A browser stops getting a video as soon as it has enough of it for now.
    if (request.resourceType() === "media" && why === "net::ERR_ABORTED") return;
    error(whose(request), `request failed: ${short(request.url())} ${why}`);
  });
  context.on("console", (message) => message.type() === "error" && error(nameOf(message.page()), `console: ${message.text()} (${short(message.location().url ?? "")})`));
  context.on("weberror", (e) => error(nameOf(e.page()), `error: ${first(e.error())}`));
  context.on("serviceworker", (worker) => worker.on("console", (message) => message.type() === "error" && error("service worker", `console: ${message.text()}`)));
}

/** Who answers for the address right now, asked without the browser. */
async function whoAnswers() {
  const { headers, status } = await fetch(`${STAGING}/version.json`, { cache: "no-store", signal: AbortSignal.timeout(20_000) });
  return `${headers.get("x-vercel-id") ? "Vercel" : "Cloudflare"} (${status})`;
}

// ---- the web app ----

/** Gives the app a file and saves what comes out. If it asks which passkey, it's the one that's there. */
async function use(page, path) {
  let done = false;
  const answer = (async () => {
    while (!done) {
      const button = page.locator('#box[data-at="which"] [data-does="use"], #box[data-at="ask"] [data-does="use"]').first();
      if (await button.isVisible().catch(() => false)) await button.click({ timeout: 2000 }).catch(() => {});
      await sleep(200);
    }
  })();
  try {
    return await dropAndSave(page, path);
  } finally {
    done = true;
    await answer;
  }
}
async function encrypts(page, file) {
  const { name, bytes } = await use(page, file.path);
  must(name === `${file.name}.filekey`, `it's called ${name}`);
  must(suiteByte(bytes) === 0x02, `suite 0x${suiteByte(bytes).toString(16)}`);
  return put(name, bytes);
}
async function decrypts(page, path, file) {
  must(path, "there's nothing to decrypt");
  const { name, bytes } = await use(page, path);
  must(name === file.name && sha(bytes) === file.hash, `not the same as before (${name}, ${bytes.length} bytes)`);
}

/** Waits until the service worker is active and this page goes through it, and says which one it is. */
const serviceWorker = (page) => page.evaluate(async () => {
  const { active } = await navigator.serviceWorker.ready;
  while (active.state !== "activated" || !navigator.serviceWorker.controller) await new Promise((done) => setTimeout(done, 100));
  return `${new URL(active.scriptURL).pathname} is ${active.state}, with ${(await caches.keys()).join(", ")}`;
});

// ---- the videos ----

const film = (page) => page.locator(".film-box video");
/** Until it has gone on for two seconds from there, with pictures. */
async function goesOn(page, from, seconds) {
  let now;
  for (const until = Date.now() + seconds * 1000; Date.now() < until; await sleep(200)) {
    now = await film(page).evaluate((v) => ({ src: v.currentSrc, at: v.currentTime, length: v.duration, size: `${v.videoWidth}x${v.videoHeight}`, frames: v.getVideoPlaybackQuality().totalVideoFrames, error: v.error?.message ?? "" }));
    must(!now.error, `${now.error} (${now.src})`);
    if (now.at > from + 2 && now.frames > 20) return now;
  }
  throw new Error(`it's at second ${now.at.toFixed(1)} after ${seconds} s, with ${now.frames} pictures (${short(now.src) || "no address"})`);
}
async function plays(page) {
  await page.click(".film-play", { timeout: 15_000 });
  const { src, length, size } = await goesOn(page, 0, 30);
  return `${short(src)}, ${size}, ${length.toFixed(1)} s long`;
}
/** As if somebody clicked near the end. A server has to send parts of a file for that. If it can't, the video just plays on. */
async function jumps(page) {
  const near = Math.floor(await film(page).evaluate((v) => v.duration)) - 10;
  must(near > 15, "there's no video to jump in");
  await film(page).evaluate((v, to) => { v.currentTime = to; }, near);
  await goesOn(page, near, 8);
  await film(page).evaluate((v) => v.pause());
  return `to second ${near}`;
}

// ---- here we go ----

let code = 1;
const browser = await launch();
try {
  const { context, page: app, client } = await newSession(browser);
  watchContext(context);
  tabs.set(app, "web app");
  let asked = 0;
  client.on("WebAuthn.credentialAsserted", () => asked++);

  say(`Before the switch. ${STAGING} comes from ${await whoAnswers()}.`);
  let old, later;
  await check("web app: a new passkey", () => gotoAndAuth(app, `${STAGING}/web/`, { create: true }));
  await check("web app: encrypts a file, for afterwards", async () => { old = await encrypts(app, small); });
  await check("web app: the service worker is active", () => serviceWorker(app));
  const [home, mac] = [await context.newPage(), await context.newPage()];
  tabs.set(home, "homepage").set(mac, "Mac page");
  await check("homepage and Mac page: open", async () => {
    await home.goto(`${STAGING}/`, { waitUntil: "load", timeout: 60_000 });
    await mac.goto(`${STAGING}/mac/`, { waitUntil: "load", timeout: 60_000 });
  });
  // A click on the logo takes the tab back to its start. The app asks for the passkey for every job, so afterwards it does, too.
  await check("web app: back at its start", async () => {
    await app.click("#brand");
    await app.waitForSelector('#box[data-at="start"]', { timeout: 10_000 });
  });
  for (const tab of tabs.keys()) await tab.evaluate(() => { window.openSinceBefore = true; });
  const sinceBefore = (tab) => tab.evaluate(() => window.openSinceBefore === true);
  if (checks.some(({ ok }) => !ok)) throw new Error("it doesn't even work before the switch");

  phase = "waiting";
  say(`Three tabs are open. Waiting for ${marker}, up to ${minutes} minutes.`);
  for (const until = Date.now() + Number(minutes) * 60_000; !existsSync(marker); await sleep(1000)) {
    if (Date.now() < until) continue;
    code = 2;
    throw new Error("the marker never came");
  }

  phase = "after";
  if (REHEARSE) {
    await context.route(`${STAGING}/**`, async (route) => {
      const response = await route.fetch({ url: route.request().url().replace(STAGING, REHEARSE), maxRedirects: 0 });
      await route.fulfill({ response });
    });
    say(`After the switch, as a rehearsal: ${REHEARSE} answers for ${STAGING}.`);
  } else say(`After the switch. ${STAGING} comes from ${await whoAnswers()}.`);
  asked = 0;
  await check("old web app tab: decrypts the file from before", async () => {
    await decrypts(app, old, small);
    must(asked > 0, "the passkey wasn't asked for");
    return "with the passkey";
  });
  await check("old web app tab: encrypts another file", async () => { later = await encrypts(app, another); });
  await check("old web app tab: a big file, there and back", async () => decrypts(app, await encrypts(app, big), big));
  await Promise.all([[home, "homepage's old tab"], [mac, "Mac page's old tab"]].map(async ([tab, which]) => {
    await check(`${which}: Watch plays the video`, () => plays(tab));
    await check(`${which}: a click near the video's end jumps there`, () => jumps(tab));
  }));
  await check("none of the three has been loaded again so far", async () => {
    for (const tab of tabs.keys()) must(await sinceBefore(tab), `${nameOf(tab)}: it has`);
  });

  phase = "after, loaded again";
  asked = 0;
  await check("web app, loaded again", async () => {
    await app.reload({ waitUntil: "load", timeout: 60_000 });
    await app.waitForSelector("#box[data-at]", { timeout: 30_000 });
    must(!(await sinceBefore(app)), "it's still the old page");
    return serviceWorker(app);
  });
  await check("web app, loaded again: decrypts the file from before", () => decrypts(app, old, small));
  await check("web app, loaded again: decrypts the one from afterwards", async () => {
    await decrypts(app, later, another);
    must(asked > 0, "the passkey wasn't asked for");
  });
  await check("the service worker can look for a new version of itself", () => app.evaluate(async () => {
    const registration = await navigator.serviceWorker.getRegistration();
    await registration.update();
    return registration.installing || registration.waiting ? "there is one" : "it's the same";
  }));
  await sleep(1500); // for what's still on its way
  phase = "closing";
  code = checks.every(({ ok }) => ok) ? 0 : 1;
} catch (e) {
  if (code !== 2) code = 1;
  say(`Stopped: ${first(e)}`);
} finally {
  await browser.close();
  rmSync(dir, { recursive: true, force: true });
}

// ---- what there was ----

const site = answers.filter(({ url }) => url.startsWith("/"));
for (const now of ["before", "waiting", "after", "after, loaded again"]) {
  const these = site.filter((answer) => answer.phase === now);
  if (!these.length) continue;
  console.log(`\nAnswers for ${STAGING}, ${now}: ${these.length}`);
  for (const server of new Set(these.map((answer) => answer.server))) {
    const paths = these.filter((answer) => answer.server === server).map(({ who, url, status }) => `${url} ${status}${who === "service worker" ? " (service worker)" : ""}`);
    console.log(`  ${server}, ${paths.length}: ${[...new Set(paths)].join(", ")}`);
  }
}
const others = answers.filter(({ url }) => !url.startsWith("/"));
if (others.length) console.log(`\nAnswers from other addresses:\n${[...new Set(others.map(({ phase, who, url, status, server }) => `  ${phase}, ${who}: ${url} ${status} ${server}`))].join("\n")}`);
const bad = answers.filter(({ status }) => status >= 400);
console.log(`\nAnswers with an error status: ${bad.length || "none"}`);
for (const { phase, who, url, status, server } of bad) console.log(`  ${phase}, ${who}: ${url} ${status} ${server}`);
const listed = errors.filter((one) => one.phase !== "closing");
console.log(`\nErrors in the console and failed requests: ${listed.length || "none"}`);
for (const [line, times] of listed.reduce((all, { phase, who, what }) => all.set(`  ${phase}, ${who}: ${what}`, (all.get(`  ${phase}, ${who}: ${what}`) ?? 0) + 1), new Map())) console.log(line + (times > 1 ? ` (${times} times)` : ""));
console.log(`\n${code === 0 ? "ALL OK" : code === 2 ? "NOT RUN: the marker never came" : "SOMETHING FAILED"}: ${checks.filter(({ ok }) => ok).length} of ${checks.length} checks`);
process.exit(code);
