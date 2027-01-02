// Shared helpers for the FileKey differential E2E harness (virtual-passkey driven, headless).
import { chromium } from "playwright-core";
import { readFileSync } from "node:fs";
import { createHash } from "node:crypto";
import { pathToFileURL } from "node:url";

export const CHROME = process.env.FILEKEY_E2E_CHROME || chromium.executablePath(); // the one that belongs to this playwright-core
/** To try local builds instead: serve one or both (`PORT=8787 bun run serve`) and put their addresses here. */
export const STAGING = process.env.FILEKEY_E2E_STAGING || "https://go.filekey.app";
export const PROD = process.env.FILEKEY_E2E_PROD || "https://filekey.app";
export const VAUTH = { protocol: "ctap2", ctap2Version: "ctap2_1", transport: "internal", hasResidentKey: true, hasUserVerification: true, hasPrf: true, isUserVerified: true, automaticPresenceSimulation: true };

export const sha = (b) => createHash("sha256").update(b).digest("hex");
export const isFKEY = (b) => b.length >= 4 && b[0] === 0x46 && b[1] === 0x4b && b[2] === 0x45 && b[3] === 0x59;

/** Validate the 12-byte FileKey header (magic + version) and return the suite byte. Throws on anything
 *  malformed, so a wrong/empty/truncated capture can never silently pass a suite-byte assertion. */
export function parseHeader(bytes) {
  if (!bytes || bytes.length < 12) throw new Error(`capture too short for a FileKey header (${bytes ? bytes.length : 0} bytes)`);
  if (!isFKEY(bytes)) throw new Error(`missing FKEY magic: ${[...bytes.slice(0, 4)].map((x) => x.toString(16)).join(" ")}`);
  if (bytes[4] !== 0x01) throw new Error(`unexpected format_version 0x${bytes[4].toString(16)}`);
  return { version: bytes[4], suite: bytes[5] };
}
export const suiteByte = (bytes) => parseHeader(bytes).suite;

export async function launch() {
  return chromium.launch({ headless: true, executablePath: CHROME });
}

/** One context = one identity = one virtual authenticator (RP-ID filekey.app). */
export async function newSession(browser, onLog = () => {}) {
  const context = await browser.newContext({ acceptDownloads: true, reducedMotion: "reduce" });
  const page = await context.newPage();
  await page.addInitScript(() => { try { Object.defineProperty(window, "showSaveFilePicker", { value: undefined, configurable: true }); } catch {} });
  page.on("pageerror", (e) => onLog("PAGEERROR:", e.message));
  const client = await context.newCDPSession(page);
  await client.send("WebAuthn.enable");
  const { authenticatorId } = await client.send("WebAuthn.addVirtualAuthenticator", { options: VAUTH });
  return { context, page, client, authenticatorId };
}

/** The app's address on a FileKey site: /web/ since the homepage took over / , or / on a site that still
 *  serves the app there (prod until the move ships), so the same suite runs against either layout. */
export async function appUrl(site) {
  const base = site.replace(/\/+$/, "");
  try {
    const r = await fetch(base + "/web/", { signal: AbortSignal.timeout(15000) });
    if (r.ok) return base + "/web/";
  } catch {}
  return base + "/";
}

// ---- the app ----
// Since 1.14 the app is one box (#box, and its data-at says which step it shows). Before that it was a chat. One site can be
// ahead of the other, so everything here works with both.

const isBox = async (page) => (await page.locator("#box").count()) > 0;
const boxAt = (page, steps, timeout = 45000) => page.waitForSelector(steps.map((step) => `#box[data-at="${step}"]`).join(), { timeout }).then((box) => box.getAttribute("data-at"));

/** Opens a FileKey site's app. Given a bare site (https://go.filekey.app), it finds the app's address first. */
export async function openApp(page, url) {
  if (new URL(url).pathname === "/") url = await appUrl(url);
  await page.goto(url, { waitUntil: "domcontentloaded", timeout: 60000 });
  await page.waitForSelector('#box[data-at], button:has-text("Unlock"), button:has-text("Create")', { timeout: 60000 });
}

/** Signs in. `create: true` makes a passkey first, which is a new identity; otherwise it takes the one that's there. */
export async function auth(page, { create }) {
  if (await isBox(page)) return void (await boxLink(page, { create }));
  if (create) {
    await page.locator('button:has-text("Create")').first().click();
    await page.waitForSelector('button:has-text("Unlock"), .msg_clickable', { timeout: 45000 });
  }
  if (!(await page.locator("body.fk-authed").count())) {
    const u = page.locator('button:has-text("Unlock")');
    if (await u.count()) await u.first().click();
    else await page.locator(".msg_clickable").first().click();
  }
  await page.waitForSelector("body.fk-authed", { timeout: 45000 });
}

export async function gotoAndAuth(page, url, { create }) {
  await openApp(page, url);
  await auth(page, { create });
}

/** Creates a passkey, where the box asks which one it should be. If the site then asks for its name (go.filekey.app does so
 *  before filekey.app), it gets this one, or the one that's in the field already. */
async function createPasskey(page, name) {
  await page.click('#box [data-does="create"]');
  if ((await boxAt(page, ["name", "link", "ready"])) !== "name") return;
  if (!name) return page.click('#box [data-does="make"]');
  await page.fill("#box .called", name);
  await page.press("#box .called", "Enter");
}

/** The link for getting files from others, as the box gives it. It's also how these tests sign in there: the box asks for a
 *  passkey when something needs one, and the link does without a file. */
export async function boxLink(page, { create = false } = {}) {
  await page.click("#menuBtn");
  await page.click('#menu [data-does="link"]');
  if ((await boxAt(page, ["which", "link"])) === "which") await (create ? createPasskey(page) : page.click('#box [data-does="use"]'));
  await boxAt(page, ["link"]);
  const link = await page.locator("#box .url").inputValue();
  await page.click('#box [data-does="close"]');
  await page.waitForSelector('#box:not([data-at="link"])'); // back to whatever was there before
  return link;
}

/** The share key of whoever is signed in. It's made from the identity's public key, so the same key means the same identity. */
export async function shareKey(page) {
  let text;
  if (await isBox(page)) text = await boxLink(page);
  else {
    await page.click("#acct_icon_container");
    await page.click("#chiz_get_public_key");
    await page.waitForFunction(() => /fkey1[a-z0-9]{50,}/i.test(document.body.innerText), null, { timeout: 15000 });
    text = await page.locator("body").innerText();
  }
  const key = (text.match(/fkey1[a-z0-9]{50,}/i) || [])[0];
  if (!key) throw new Error("no share key in " + JSON.stringify(text.slice(0, 120)));
  return key;
}

async function giveBox(page, filePaths, input = "#files") {
  if (["trouble", "ready"].includes(await page.locator("#box").getAttribute("data-at"))) await page.click('#box [data-does="close"]'); // the file before is still there
  await page.setInputFiles(input, filePaths);
}

/** Once it's saved, the box may stay as it is. But then nothing is lost any more by leaving the page. */
const boxSaved = (page, timeout = 45000) => page.waitForFunction(() => window.onbeforeunload === null, null, { timeout });

const captured = async (download) => ({ name: download.suggestedFilename(), bytes: readFileSync(await download.path()) });

/** Saves what's ready in the box, as a download. */
async function saveBox(page, timeout) {
  const [download] = await Promise.all([page.waitForEvent("download", { timeout }), page.click('#box [data-does="save"]')]);
  await boxSaved(page);
  return captured(download);
}

/** Picks one of the lines under Recovery in the menu. */
async function fromRecovery(page, line) {
  await page.click("#menuBtn");
  await page.click('#menu [data-opens="recoveryMenu"]');
  await page.click(`#recoveryMenu ${line}`);
}

/** Upload file(s) -> wait for the result -> click its Save -> capture the output bytes.
 *  Works for both encrypt (upload plaintext) and decrypt (upload .filekey): same UI mechanics.
 *  `folder: true` takes a path to a folder, and needs the box. */
export async function dropAndSave(page, filePaths, { timeout = 120000, folder = false } = {}) {
  const paths = Array.isArray(filePaths) ? filePaths : [filePaths];
  if (await isBox(page)) {
    await giveBox(page, folder ? filePaths : paths, folder ? "#folder" : "#files");
    if ((await boxAt(page, ["ready", "trouble"], timeout)) === "trouble") throw new Error("the box says: " + (await page.locator("#box .now:not(.drop)").innerText()));
    return saveBox(page, timeout);
  }
  const before = await page.locator(".std_download").count();
  await page.setInputFiles("#file_input", paths);
  await page.waitForFunction((n) => document.querySelectorAll(".std_download").length > n, before, { timeout });
  await page.waitForSelector(".std_download .save_act", { timeout });
  const [download] = await Promise.all([
    page.waitForEvent("download", { timeout }),
    page.locator(".std_download .save_act").last().click(),
  ]);
  return captured(download);
}

/** A new visitor's first file, in the order that people do it: the file comes first, then the passkey, with a name of their own,
 *  then the browser's window for saving. No other test here opens that window. It can't be operated from here, so a stand-in takes
 *  its place, which saves in the page's own private folder. After that, they get their recovery code from the menu, and try it with
 *  "Decrypt with Recovery Code…". Returns what was saved, encrypted and decrypted again, the code's words, what they opened, and
 *  the recovery tool, from the link next to them. */
export async function firstVisit(browser, filePath) {
  const { context, page, client, authenticatorId } = await newSession(browser);
  try {
    await page.addInitScript(() => {
      const folder = () => navigator.storage.getDirectory();
      const value = async ({ suggestedName }) => (await folder()).getFileHandle((window.savedAs = suggestedName), { create: true });
      Object.defineProperty(window, "showSaveFilePicker", { value, configurable: true });
      // The browser checks a file before it's there, which takes a moment.
      const { close } = FileSystemWritableFileStream.prototype;
      FileSystemWritableFileStream.prototype.close = async function () {
        await new Promise((checked) => setTimeout(checked, 500));
        return close.call(this);
      };
      window.whatWasSaved = async () => {
        const file = await (await (await folder()).getFileHandle(window.savedAs)).getFile();
        return { name: file.name, bytes: Array.from(new Uint8Array(await file.arrayBuffer())) };
      };
    });
    await openApp(page, STAGING);
    const save = async () => {
      const title = await page.$("#box h1");
      await page.click('#box [data-does="save"]');
      await boxSaved(page);
      if (!(await title.evaluate((h1) => h1.isConnected))) throw new Error("the screen didn't stay as it was while saving");
      const { name, bytes } = await page.evaluate(() => window.whatWasSaved());
      return { name, bytes: Buffer.from(bytes) };
    };
    await page.setInputFiles("#files", filePath);
    await boxAt(page, ["which"]);
    await createPasskey(page, "My first passkey");
    await boxAt(page, ["ready"]);
    const { credentials: [passkey] } = await client.send("WebAuthn.getCredentials", { authenticatorId });
    if (passkey.userName !== "My first passkey") throw new Error(`the new passkey is called ${passkey.userName}`);
    const encrypted = await save();
    await fromRecovery(page, '[data-does="showCode"]');
    await boxAt(page, ["code"]);
    const words = await page.locator("#box ol li").allInnerTexts();
    const [download] = await Promise.all([page.waitForEvent("download"), page.click('#box a[href="/recover.html"]')]);
    const tool = await captured(download);
    await page.click('#box [data-does="close"]');
    const [tab] = await Promise.all([context.waitForEvent("page"), fromRecovery(page, 'a[href="/recovery/"]')]);
    const recovered = await openWithCode(tab, words, encrypted);
    await giveBox(page, { name: encrypted.name, mimeType: "", buffer: encrypted.bytes });
    await boxAt(page, ["ready"]);
    return { encrypted, words, recovered, tool, decrypted: await save() };
  } finally {
    await context.close();
  }
}

/** Someone who sets up a backup key, on a security key, or with `anyway` right where their passkey is, and then loses their passkey.
 *  Returns a file that was encrypted before that, the recovery file, and what the backup key opened with the two of them. */
export async function backupKey(browser, filePath, anyway = false) {
  const { context, page, client, authenticatorId } = await newSession(browser);
  try {
    await gotoAndAuth(page, STAGING, { create: true });
    const encrypted = await dropAndSave(page, filePath);
    await fromRecovery(page, '[data-does="backup"]');
    await boxAt(page, ["backup"]);
    await page.click('#box [data-does="setUp"]');
    await boxAt(page, ["name"]);
    const { credentials: [passkey] } = await client.send("WebAuthn.getCredentials", { authenticatorId });
    if (!anyway) {
      await client.send("WebAuthn.addVirtualAuthenticator", { options: { ...VAUTH, transport: "usb" } });
      await client.send("WebAuthn.setAutomaticPresenceSimulation", { authenticatorId, enabled: false }); // so the new one goes to the other
    }
    await page.click('#box [data-does="make"]');
    if (anyway) {
      await boxAt(page, ["trouble"]); // the browser won't save it there, and the box says why
      await page.click('#box [data-does="anyway"]');
    }
    await boxAt(page, ["ready"]);
    const recoveryFile = await saveBox(page);
    await page.click('#box [data-does="close"]');
    if (anyway) await client.send("WebAuthn.removeCredential", { authenticatorId, credentialId: passkey.credentialId });
    else await client.send("WebAuthn.removeVirtualAuthenticator", { authenticatorId });
    await fromRecovery(page, '[data-does="bring"]');
    await boxAt(page, ["bring"]);
    await page.setInputFiles("#files", [encrypted, recoveryFile].map(({ name, bytes }) => ({ name, mimeType: "", buffer: bytes })));
    await boxAt(page, ["ready"]);
    return { encrypted, recoveryFile, opened: await saveBox(page) };
  } finally {
    await context.close();
  }
}

/** Someone who has lost their passkey, in the recovery tool, with the words that were shown and a file. The eye hides the words, and an X takes a wrong file out. */
async function openWithCode(page, words, { name, bytes }) {
  await page.fill("#rec", words.join(" "));
  const looks = () => page.$eval("#rec", (field) => getComputedStyle(field).webkitTextSecurity);
  for (const wanted of ["disc", "none", "disc"]) {
    await page.click("#eye");
    if (await looks() !== wanted) throw new Error(`the eye in the recovery code's field: ${await looks()} instead of ${wanted}`);
  }
  await page.setInputFiles("#picker", [{ name: "wrong.txt", mimeType: "", buffer: Buffer.from("no") }, { name, mimeType: "", buffer: bytes }]);
  await page.click("#files_list li:first-child button");
  await page.click("#go");
  await page.waitForSelector("#out .res, #msg:not([hidden])", { timeout: 60000 });
  if (!(await page.locator("#out .ok").count()) || (await page.locator("#out .err").count())) throw new Error("the recovery tool says: " + (await page.locator("#out, #msg").allInnerTexts()).join(" ").trim());
  const [download] = await Promise.all([page.waitForEvent("download"), page.click("#out .ok a")]);
  const opened = await captured(download);
  // A quarter of an hour later, and back from another tab, the code isn't there any more.
  await page.clock.install();
  await page.clock.fastForward(15 * 60_000);
  await page.evaluate(() => document.dispatchEvent(new Event("visibilitychange")));
  if (await page.inputValue("#rec")) throw new Error("the recovery code is still there after a quarter of an hour");
  return opened;
}

/** The same in the file for keeping, opened from the disk and without a connection. */
export async function recover(browser, toolPath, words, encrypted) {
  const context = await browser.newContext({ acceptDownloads: true, offline: true });
  try {
    const page = await context.newPage();
    await page.goto(pathToFileURL(toolPath).href);
    await page.fill("#site", new URL(STAGING).hostname);
    return await openWithCode(page, words, encrypted);
  } finally {
    await context.close();
  }
}

/** Upload a file that SHOULD fail to decrypt. Returns positive evidence so a silent no-op can't pass:
 *  `processed` (the file was actually ingested) AND `rejected` (a visible failure message appeared), plus
 *  `newOutputCard`/`plaintextDownloaded` which MUST be false. A real fail-closed cell requires
 *  processed && rejected && !newOutputCard && !plaintextDownloaded. */
export async function dropExpectFail(page, filePath, ms = 20000) {
  let downloaded = false;
  const onDl = () => { downloaded = true; };
  page.on("download", onDl);
  try {
    if (await isBox(page)) {
      await giveBox(page, filePath);
      const step = await boxAt(page, ["trouble", "ready"], ms).catch(() => "");
      const says = await page.locator("#box .now:not(.drop)").innerText();
      await page.waitForTimeout(2000); // allow any (erroneous) result or download to appear
      const now = await page.locator("#box").getAttribute("data-at");
      return { processed: step !== "", rejected: step === "trouble" && /didn.t open|can.t be opened/i.test(says), newOutputCard: now === "ready", plaintextDownloaded: downloaded };
    }
    const cardsBefore = await page.locator(".std_download").count();
    const uploadsBefore = await page.locator(".std_uploaded").count();
    await page.setInputFiles("#file_input", filePath);
    const processed = await page
      .waitForFunction((n) => document.querySelectorAll(".std_uploaded").length > n, uploadsBefore, { timeout: ms })
      .then(() => true).catch(() => false);
    const rejected = await page
      .waitForFunction(() => /unsupported|corrupt|couldn'?t|can'?t|failed to (unlock|open|decrypt)|different filekey site|with this key|wrong/i.test(document.body.innerText), null, { timeout: ms })
      .then(() => true).catch(() => false);
    await page.waitForTimeout(2000); // allow any (erroneous) output card/download to appear
    const newOutputCard = (await page.locator(".std_download").count()) > cardsBefore;
    return { processed, rejected, newOutputCard, plaintextDownloaded: downloaded };
  } finally {
    page.off("download", onDl);
  }
}

/** Somebody's link, opened by a visitor who has never been here and has no passkey: they encrypt a file for whoever the link
 *  belongs to, and save it to send it to them. */
export async function sendThroughLink(browser, link, filePath) {
  const context = await browser.newContext({ acceptDownloads: true, reducedMotion: "reduce" });
  try {
    const page = await context.newPage();
    await page.addInitScript(() => { try { Object.defineProperty(window, "showSaveFilePicker", { value: undefined, configurable: true }); } catch {} });
    await page.goto(link, { waitUntil: "load", timeout: 60000 });
    await page.waitForSelector("body.guest #box[data-at='start']", { timeout: 45000 }); // an old link goes through the homepage first
    return await dropAndSave(page, filePath);
  } finally {
    await context.close();
  }
}
