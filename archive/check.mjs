// Tries v113.filekey.app in a browser of its own, with made-up passkeys, next to filekey.app and the version on staging: the
// same keys everywhere, files that open in every direction, sharing, contacts from filekey.app, the recovery code, no connection,
// and the page itself.
//   FK=<reference/e2e of a checkout of staging, after `npm ci` there>  node check.mjs [group ...]
// LOCAL=1 leads the three names to servers on this machine instead, to try a change before it's published. They have to speak
// https at the ports below (`wrangler dev --local-protocol https`). SPKI is a file with the fingerprint of their certificate.
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomBytes, randomFillSync } from "node:crypto";
import { pathToFileURL } from "node:url";
import { createRequire } from "node:module";
const FK = process.env.FK;
const lib = await import(pathToFileURL(join(FK, "lib.mjs")).href);
const { chromium } = createRequire(join(FK, "lib.mjs"))("playwright-core");
const { newSession, gotoAndAuth, openApp, auth, shareKey, dropAndSave, dropExpectFail, sha, suiteByte } = lib;

const OLD = "https://v113.filekey.app", LIVE = process.env.LIVE || "https://filekey.app", NEXT = process.env.NEXT || "https://go.filekey.app";
const LOCAL = process.env.LOCAL === "1";
const PORTS = { "v113.filekey.app": 8113, "filekey.app": 8132, "go.filekey.app": 8114 };
const args = LOCAL ? ["--no-proxy-server", `--ignore-certificate-errors-spki-list=${readFileSync(process.env.SPKI, "utf8").trim()}`,
  "--host-resolver-rules=" + Object.entries(PORTS).map(([h, p]) => `MAP ${h}:443 127.0.0.1:${p}`).join(", ") + ", MAP * ~NOTFOUND, EXCLUDE 127.0.0.1"] : [];
const launchOptions = { headless: true, executablePath: lib.CHROME, args };

const results = [];
const check = (what, ok, detail = "") => { results.push(!!ok); console.log(`${ok ? "PASS" : "FAIL"}  ${what}${detail ? "  | " + detail : ""}`); };
const dir = mkdtempSync(join(tmpdir(), "fk-archive-"));
const mk = (name, bytes) => { const p = join(dir, name); writeFileSync(p, bytes); return { name, p, bytes, hash: sha(bytes) }; };
const put = (folder, { name, bytes }) => { mkdirSync(join(dir, folder), { recursive: true }); const p = join(dir, folder, name); writeFileSync(p, bytes); return p; };
const big = (n) => { const b = Buffer.allocUnsafe(n); for (let o = 0; o < n; o += 65536) randomFillSync(b, o, Math.min(65536, n - o)); return b; };
const small = mk("note.txt", randomBytes(4096)), empty = mk("empty.dat", Buffer.alloc(0)), uni = mk("机密-документ-αβγ.txt", randomBytes(2048));
const one = mk("one.txt", randomBytes(1500)), two = mk("two.txt", randomBytes(2500));
const large = mk("large.bin", big(65 * 1024 * 1024));

/** Everything that goes wrong on a page, or that it asks another address for. */
const watch = (page, name, log) => {
  page.on("pageerror", (e) => log.push(`${name}: ${e.message}`));
  page.on("console", (m) => { if (m.type() === "error") log.push(`${name}: console: ${m.text()}`); });
  page.on("response", (r) => { if (r.status() >= 400) log.push(`${name}: ${r.status()} ${r.url()}`); });
  page.on("request", (r) => { const { origin, protocol } = new URL(r.url()); if (/^http/.test(protocol) && ![OLD, LIVE, NEXT].includes(origin)) log.push(`${name}: asks ${r.url()}`); });
};
const same = (got, fx) => sha(got.bytes) === fx.hash && got.name === fx.name;
const short = (key) => key.slice(0, 16) + "…";
/** Opens v113. A first visit asks filekey.app for contacts, so this waits until that's over. */
const visit = async (page, path = "/web/") => {
  await page.goto(OLD + path, { waitUntil: "commit" }).catch((e) => { if (!/interrupted by another navigation|ERR_ABORTED/.test(e.message)) throw e; });
  await page.waitForFunction((site) => location.origin === site && !document.documentElement.classList.contains("older_waiting") && !document.querySelector("iframe") && /Unlock|Create/.test(document.body?.innerText), OLD);
};
const old = async (page, { create = false, path } = {}) => { await visit(page, path); await auth(page, { create }); };
const onClick = async (page, event, locator) => (await Promise.all([page.waitForEvent(event), locator.click()]))[0];
/** Contacts, in the menu of 1.13. */
const contactsOf = async (page) => {
  await page.click("#acct_icon_container"); await page.click("#chiz_contacts");
  const button = (text) => page.locator(".contacts_add").filter({ hasText: text }).last();
  await button("Import").waitFor();
  return { names: () => page.locator(".contact_name").allInnerTexts(), export: () => onClick(page, "download", button("Export")), async import(path) { await (await onClick(page, "filechooser", button("Import"))).setFiles(path); const said = page.locator("text=/Imported \\d+ contact/").last(); await said.waitFor(); return said.innerText(); } };
};

const groups = {
  /** Somebody who has a passkey from filekey.app. */
  async passkeyFromLive(browser, log) {
    const { page, context } = await newSession(browser); watch(page, "from live", log);
    await gotoAndAuth(page, LIVE + "/web/", { create: true });
    const key = await shareKey(page);
    const fromLive = put("live", await dropAndSave(page, small.p));
    await old(page);
    const keyOld = await shareKey(page);
    check("a passkey made on filekey.app gives the same key on v113", key === keyOld, `${short(key)} = ${short(keyOld)}`);
    check("v113 opens a file from filekey.app", same(await dropAndSave(page, fromLive), small));
    const fromOld = put("old", await dropAndSave(page, small.p));
    await gotoAndAuth(page, LIVE + "/web/", { create: false });
    check("filekey.app opens a file from v113", same(await dropAndSave(page, fromOld), small));
    await gotoAndAuth(page, NEXT + "/web/", { create: false });
    const keyNext = await shareKey(page);
    check("staging has the same key", key === keyNext, short(keyNext));
    check("staging opens a file from v113", same(await dropAndSave(page, fromOld), small));
    const fromNext = put("next", await dropAndSave(page, small.p));
    await old(page);
    check("v113 opens a file from staging", same(await dropAndSave(page, fromNext), small));
    await context.close();
  },
  /** Somebody who makes their first passkey on v113. */
  async passkeyFromOld(browser, log) {
    const { page, context } = await newSession(browser); watch(page, "from v113", log);
    const workers = []; page.on("worker", (w) => workers.push(w.url()));
    await old(page, { create: true, path: "/" });
    check("v113.filekey.app leads to /web/", page.url() === OLD + "/web/", page.url());
    const key = await shareKey(page);
    for (const [what, fx, timeout] of [["a small file", small], ["an empty file", empty], ["a name in other scripts", uni], ["65 MiB, in the background script", large, 240000]]) {
      const enc = await dropAndSave(page, fx.p, { timeout });
      const got = await dropAndSave(page, put("self", enc), { timeout });
      check(`v113 encrypts and decrypts ${what}`, same(got, fx) && suiteByte(enc.bytes) === 2, enc.name);
    }
    check("the background script is v113's own", workers.length > 0 && workers.every((w) => w.startsWith(OLD + "/dist/worker.js")), [...new Set(workers)].join());
    const enc = await dropAndSave(page, [one.p, two.p]);
    const zip = await dropAndSave(page, put("self", enc));
    const { unzipSync } = createRequire(join(FK, "lib.mjs"))("fflate");
    const entries = unzipSync(new Uint8Array(zip.bytes));
    check("v113 encrypts and decrypts two files as one .zip", sha(Buffer.from(entries["one.txt"])) === one.hash && sha(Buffer.from(entries["two.txt"])) === two.hash, `${enc.name}: ${Object.keys(entries).join(", ")}`);
    const fromOld = put("old2", await dropAndSave(page, small.p));
    await gotoAndAuth(page, NEXT + "/web/", { create: false });
    check("a passkey made on v113 works on staging", key === (await shareKey(page)) && same(await dropAndSave(page, fromOld), small));
    await gotoAndAuth(page, LIVE + "/web/", { create: false });
    check("a passkey made on v113 works on filekey.app", key === (await shareKey(page)) && same(await dropAndSave(page, fromOld), small));
    await context.close();
  },
  /** "Send me a file" links, share keys and contacts: what the new version no longer has. */
  async sharing(browser, log) {
    const [B, A] = await Promise.all([newSession(browser), newSession(browser)]);
    watch(B.page, "Bob", log); watch(A.page, "Alice", log);
    await openApp(A.page, LIVE + "/web/");
    const start = (await A.page.locator("#box").count()) ? OLD : LIVE; // filekey.app itself has contacts up to 1.13.2
    await Promise.all([old(B.page, { create: true }), start === OLD ? old(A.page, { create: true }) : gotoAndAuth(A.page, LIVE + "/web/", { create: true })]);
    const bob = await shareKey(B.page);
    // Alice encrypts for Bob's share key, and saves him as a contact.
    await A.page.setInputFiles("#file_input", small.p);
    await A.page.locator(".std_download .share_act").last().click();
    await A.page.locator(".pub_key_textarea").fill(bob);
    await A.page.locator(".confirm_pub_key").filter({ hasText: "Confirm" }).first().click();
    const saveShared = async (page) => {
      const button = page.locator(".confirm_pub_key").filter({ hasText: "Save" }).last();
      await button.waitFor({ timeout: 45000 });
      const d = await onClick(page, "download", button);
      return { name: d.suggestedFilename(), bytes: readFileSync(await d.path()) };
    };
    const forBob = await saveShared(A.page);
    await A.page.fill("#nickname_input", "Bob"); await A.page.click("#nickname_save");
    await A.page.waitForSelector('text=Saved "Bob" to your contacts.');
    check(`a file encrypted for Bob's share key on ${new URL(start).host} opens for Bob on v113`, same(await dropAndSave(B.page, put("bob", forBob)), small), forBob.name);
    const file = await (await contactsOf(A.page)).export();
    const contacts = put("contacts", { name: "filekey-contacts.json", bytes: readFileSync(await file.path()) });
    check("contacts can be exported", readFileSync(contacts, "utf8").includes(bob), `${new URL(start).host}: ${file.suggestedFilename()}`);
    // Alice on v113. When she started there, somebody else takes her contacts.
    const taker = start === LIVE ? A : await newSession(browser);
    if (taker !== A) watch(taker.page, "Carol", log);
    await old(taker.page, { create: taker !== A });
    let list = await contactsOf(taker.page);
    const said = (await list.names()).length ? "they came along by themselves" : await list.import(contacts);
    await old(taker.page); list = await contactsOf(taker.page);
    check("v113 takes them as a file, and keeps them", /Imported 1 contact|by themselves/.test(said) && (await list.names()).join().includes("Bob"), said);
    if (taker !== A) await taker.context.close();
    await old(A.page);
    const wrong = await dropExpectFail(A.page, put("alice", forBob));
    check("a file for Bob doesn't open for anybody else", wrong.processed && wrong.rejected && !wrong.newOutputCard && !wrong.plaintextDownloaded);
    const note = log.findIndex((l) => l.startsWith("Alice: console: FileKey: decrypt failed") && l.includes("AEAD authentication failed")); // the app's own note about that attempt
    if (note >= 0) log.splice(note, 1);
    // Bob's link.
    await B.page.click("#acct_icon_container"); await B.page.click("#chiz_sendlink");
    await B.page.waitForFunction(() => /#to=fkey1/.test(document.body.innerText));
    const link = (await B.page.locator("body").innerText()).match(/https:\/\/\S+#to=fkey1[a-z0-9]+/)[0];
    check("v113's link for getting files leads to v113", link === `${OLD}/web/#to=${bob}`, link.slice(0, 50) + "…");
    const guest = await browser.newContext({ acceptDownloads: true, reducedMotion: "reduce" });
    const page = await guest.newPage(); watch(page, "guest", log);
    await page.addInitScript(() => Object.defineProperty(window, "showSaveFilePicker", { value: undefined, configurable: true }));
    await page.goto(link); await page.waitForSelector("text=Send a secure file.");
    await page.setInputFiles("#file_input", two.p);
    const sent = await saveShared(page);
    check("a visitor without a passkey encrypts for Bob through his link", same(await dropAndSave(B.page, put("bob", sent)), two), sent.name);
    const there = await page.locator("#older a").getAttribute("href");
    check("the line at the top passes the link on", there === `https://filekey.app/web/#to=${bob}`, there.slice(0, 50) + "…");
    await page.goto(there.replace("https://filekey.app", NEXT)); // staging, as filekey.app will be once 1.14 is there
    await page.waitForSelector("body.guest #box[data-at='start']");
    await page.setInputFiles("#files", one.p); await page.waitForSelector('#box[data-at="ready"]');
    const d = await onClick(page, "download", page.locator('#box [data-does="save"]'));
    const viaNext = { name: d.suggestedFilename(), bytes: readFileSync(await d.path()) };
    check("staging takes the passed-on link, and v113 opens what comes from it", same(await dropAndSave(B.page, put("bob", viaNext)), one), viaNext.name);
    await page.goto(OLD + "/web/#to=" + bob + "&name=Bob");
    check("an old link with a name is passed on whole", (await page.locator("#older a").getAttribute("href")) === `https://filekey.app/web/#to=${bob}&name=Bob`);
    await guest.close(); await A.context.close(); await B.context.close();
  },
  /** Contacts that somebody saved on filekey.app before 1.14. The list comes from v113 and is put where 1.13.2 had it. */
  async contacts(browser, log) {
    const { page, context } = await newSession(browser); watch(page, "contacts", log);
    const way = []; page.on("framenavigated", (frame) => { if (frame === page.mainFrame()) way.push(frame.url()); });
    const asked = []; page.on("request", (r) => { if (r.url().startsWith(LIVE)) asked.push(r.url()); });
    const lists = () => page.evaluate(() => Object.fromEntries(Object.entries(localStorage).filter(([key]) => key.startsWith("filekey.contacts."))));
    const again = async (path) => { await page.goto("about:blank"); way.length = asked.length = 0; await visit(page, path); };
    await old(page, { create: true });
    const people = put("people", { name: "people.json", bytes: Buffer.from(JSON.stringify([{ key: await shareKey(page), nickname: "Зоя 机密" }])) });
    await (await contactsOf(page)).import(people);
    const saved = await lists();
    await page.evaluate(() => localStorage.clear());
    await page.goto(LIVE + "/version.json"); await page.evaluate((lists) => { for (const [key, list] of Object.entries(lists)) localStorage.setItem(key, list); }, saved);
    const came = async () => Object.keys(saved).length === 1 && JSON.stringify(await lists()) === JSON.stringify(saved);
    await again("/");
    check("on a first visit, the contacts from filekey.app come along, still encrypted, and nobody leaves v113", (await came()) && way.join() === OLD + "/web/", asked.join());
    await auth(page, { create: false });
    check("and v113 shows them", (await (await contactsOf(page)).names()).join() === "Зоя 机密");
    await again(); check("the next visit asks filekey.app for nothing", asked.length === 0);
    // A stranger's link. What v113 noted about the first visit is still there the first time, and gone the second time.
    const [[key, list]] = Object.entries(saved);
    for (const [number, forget] of [["here", (key) => localStorage.removeItem(key)], ["3f2b8c1e-5d4a-4c6b-9e7f-1a2b3c4d5e6f", () => localStorage.clear()]]) {
      await page.evaluate(forget, key); await again(`/web/#contacts=${number};${key.slice(-32)}=${list}`);
      check("a stranger's link can't put contacts into v113", Object.keys(await lists()).length === 0 && page.url() === OLD + "/web/", number);
    }
    // Safari gives a frame of filekey.app an empty storage of its own. So v113 goes there and comes back.
    await context.addInitScript((site) => { if (window !== top && location.origin === site) { const none = Object.create({ getItem: () => null }); Object.defineProperty(window, "localStorage", { get: () => none }); } }, LIVE);
    await again("/");
    check("like in Safari, a first visit goes to filekey.app and straight back with them", (await came()) && way.length === 4 && way[1].startsWith(LIVE + "/web/v113/#") && page.url() === OLD + "/web/", way.map((url) => url.slice(0, 48)).join("  ->  "));
    await again(); check("and the next one doesn't", asked.length === 0 && (await came()));
    const copies = await page.evaluate(async () => (await (await caches.open("filekey-ref-v9")).keys()).map((r) => r.url));
    check("the offline copies don't have them in their addresses", copies.length > 0 && !copies.some((url) => url.includes("#")), `${copies.length} copies`);
    await context.close();
  },
  /** The recovery code, and the tool that opens files with it, from the disk and without a connection. */
  async recovery(browser, log) {
    const { page, context } = await newSession(browser); watch(page, "recovery", log);
    await old(page, { create: true });
    const enc = await dropAndSave(page, small.p);
    await page.click("#acct_icon_container"); await page.click("#chiz_recovery");
    await page.locator(".msg_clickable").filter({ hasText: "Show it" }).click();
    await page.waitForSelector("text=Your recovery code.");
    const words = await page.waitForFunction(() => [...document.querySelectorAll("p")].map((p) => p.textContent.trim()).find((t) => /^([a-z]+ ){23}[a-z]+$/.test(t))).then((h) => h.jsonValue());
    const [d] = await Promise.all([page.waitForEvent("download"), page.click('a[href="/recover.html"]')]);
    const toolBytes = readFileSync(await d.path());
    const tool = put("tool", { name: "tool.html", bytes: toolBytes });
    check("v113 hands out the recovery tool as a file", toolBytes.length > 600000, `${d.suggestedFilename()}, ${sha(toolBytes).slice(0, 12)}`);
    const off = await browser.newContext({ acceptDownloads: true, offline: true });
    const p = await off.newPage();
    await p.goto(pathToFileURL(tool).href);
    await p.fill("#rec", words);
    const site = await p.inputValue("#site");
    await p.setInputFiles("#picker", { name: enc.name, mimeType: "", buffer: enc.bytes });
    await p.click("#go"); await p.waitForSelector("#out .res, #msg:not([hidden])", { timeout: 60000 });
    const [r] = await Promise.all([p.waitForEvent("download"), p.click("#out .ok a")]);
    check("the recovery tool opens a file from v113 with the words, offline", same({ name: r.suggestedFilename(), bytes: readFileSync(await r.path()) }, small), `site: ${site}`);
    await off.close(); await context.close();
  },
  /** Without a connection, after one visit. */
  async offline(browser, log) {
    const { page, context } = await newSession(browser);
    await old(page, { create: true });
    const key = await shareKey(page);
    await page.evaluate(() => navigator.serviceWorker.ready);
    await page.waitForFunction(async () => (await (await caches.open("filekey-ref-v9")).keys()).length >= 13);
    const kept = await page.evaluate(async () => (await (await caches.open("filekey-ref-v9")).keys()).map((r) => new URL(r.url).pathname).sort());
    await context.setOffline(true);
    watch(page, "offline", log);
    await visit(page, "/");
    check("offline, v113.filekey.app still leads to the app", page.url() === OLD + "/web/", kept.join(" "));
    await visit(page, "/web/?from=somewhere");
    check("offline, an address with something added gets the app", (await page.locator("#older a").count()) === 1);
    await old(page);
    check("offline, the passkey gives the same key", key === (await shareKey(page)));
    for (const [what, fx] of [["a small file", small], ["65 MiB", large]]) {
      const enc = await dropAndSave(page, fx.p, { timeout: 240000 });
      check(`offline, v113 encrypts and decrypts ${what}`, same(await dropAndSave(page, put("off", enc), { timeout: 240000 }), fx));
    }
    const font = await page.evaluate(() => document.fonts.check("16px Inter") && [...document.fonts].some((f) => f.family.includes("Inter") && f.status === "loaded"));
    check("offline, the font is there", font);
    const lines = log.filter((l) => l.startsWith("offline")); for (const l of lines) log.splice(log.indexOf(l), 1);
    const odd = lines.filter((l) => !/version\.json|ERR_INTERNET_DISCONNECTED|504|Failed to load resource/.test(l));
    check("offline, nothing fails but the look for a newer version", odd.length === 0, [...new Set(lines)].join(" ; ").slice(0, 300));
    await context.close();
  },
  /** The page itself: the line at the top, installing, the menu, the changelog, files of the original version. */
  async page(browser, log) {
    const { page, context, client } = await newSession(browser); watch(page, "page", log);
    await old(page, { create: true });
    const head = await page.evaluate(() => ({ title: document.title, robots: document.querySelector('meta[name="robots"]').content, canonical: document.querySelector('link[rel="canonical"]')?.href ?? null, line: document.querySelector("#older").innerText.replace(/\s+/g, " ").trim(), href: document.querySelector("#older a").href }));
    check("title, line and link", head.title === "FileKey 1.13 (older version)" && head.line === "This is FileKey 1.13, an older version. Go to the current one" && head.href === "https://filekey.app/web/" && head.robots === "noindex, nofollow" && !head.canonical, JSON.stringify(head));
    const manifest = await client.send("Page.getAppManifest");
    const { installabilityErrors } = await client.send("Page.getInstallabilityErrors");
    const m = JSON.parse(manifest.data);
    check("can be installed, as FileKey 1.13", m.name === "FileKey 1.13" && m.short_name === "FileKey 1.13" && installabilityErrors.filter((e) => e.errorId !== "in-incognito").length === 0 && manifest.errors.length === 0, JSON.stringify(installabilityErrors));
    await page.waitForTimeout(1500);
    check("no notice of an update", !/is available|What's new|Updated to/i.test(await page.locator("#main_inner").innerText()));
    await page.click("#chiz_icon_container"); await page.waitForTimeout(700);
    const menu = await page.evaluate(() => { const r = document.querySelector("#chiz_menu_inner").getBoundingClientRect(), b = document.querySelector("#older").getBoundingClientRect(); return { menuTop: r.top, menuBottom: r.bottom, line: b.bottom, high: innerHeight }; });
    check("the menu opens below the line", menu.menuTop >= menu.line && menu.menuBottom <= menu.high, JSON.stringify(menu));
    await page.screenshot({ path: process.env.SHOTS ? join(process.env.SHOTS, "menu.png") : join(dir, "menu.png") });
    const [source] = await Promise.all([context.waitForEvent("page"), page.click('a[href="/source.txt"]')]);
    await source.waitForLoadState();
    const text = await source.evaluate(() => ({ type: document.contentType, charset: document.characterSet, text: document.body.innerText.slice(0, 200) }));
    check("Source Code shows the source", text.type === "text/plain" && text.charset === "UTF-8" && /v1\.13\.2 ·/.test(text.text), text.text.split("\n")[1]);
    await source.close();
    await page.click("#chiz_icon_container").catch(() => {}); await page.waitForTimeout(700);
    if (!(await page.locator("#chiz_changelog").isVisible())) { await page.click("#chiz_icon_container"); await page.waitForTimeout(700); }
    await page.click("#chiz_changelog"); await page.waitForSelector('h2:has-text("Changelog")'); await page.waitForTimeout(2500);
    const top = await page.evaluate(() => ({ heading: [...document.querySelectorAll("h2")].find((h) => h.textContent === "Changelog").getBoundingClientRect().top, header: document.querySelector("#logo_container").getBoundingClientRect().bottom }));
    check("the changelog's heading isn't under the header", top.heading >= top.header - 1, JSON.stringify(top));
    await page.screenshot({ path: process.env.SHOTS ? join(process.env.SHOTS, "changelog.png") : join(dir, "changelog.png") });
    await page.setInputFiles("#file_input", { name: "old.filekey", mimeType: "", buffer: randomBytes(3000) });
    await page.waitForSelector("text=earlier version of FileKey");
    check("files of the original version are sent to v1.filekey.app", (await page.locator('a[href="https://v1.filekey.app"]').count()) > 0);
    await page.goto(OLD + "/mac/"); 
    check("other addresses say that there's nothing", (await page.locator("h1").innerText()) === "Page not found" && (await page.locator('a[href="/web/"]').count()) === 1);
    const i = log.findIndex((l) => /404 .*\/mac\//.test(l)); if (i >= 0) log.splice(i, 1);
    const j = log.findIndex((l) => /page: console: .*404/.test(l)); if (j >= 0) log.splice(j, 1);
    await visit(page);
    await page.click("#older a"); await page.waitForURL(LIVE + "/web/");
    check("the line's link leads to filekey.app/web/", page.url() === LIVE + "/web/");
    await visit(page);
    const places = () => page.evaluate(() => ["#older", "#logo_container"].map((part) => { const { top, height } = document.querySelector(part).getBoundingClientRect(); return part === "#older" ? height : top; }).join());
    const open = await places(); await page.click("#older_close"); const closed = await places();
    await page.reload(); await page.waitForSelector('button:has-text("Unlock")');
    check("the line's X closes it, also for the next visit, and the page moves up", open === "40,40" && closed === "0,0" && (await places()) === "0,0", `${open} to ${closed}`);
    await context.close();
  },
};

const wanted = process.argv.slice(2).length ? process.argv.slice(2) : Object.keys(groups);
const started = Date.now();
{ // which version is where
  const browser = await chromium.launch(launchOptions), page = await browser.newPage(), at = [];
  for (const site of [OLD, LIVE, NEXT]) { await page.goto(site + "/version.json"); at.push(`${new URL(site).host} has ${JSON.parse(await page.locator("body").innerText()).current}`); }
  console.log(at.join(", ")); await browser.close();
}
try {
  await Promise.all(wanted.map(async (name) => {
    const log = [];
    const browser = await chromium.launch(launchOptions);
    try { await groups[name](browser, log); check(`${name}: no errors, nothing asked of other addresses`, log.length === 0, [...new Set(log)].join(" ; ").slice(0, 600)); }
    catch (e) { check(`${name}: ran to the end`, false, String(e.stack || e).split("\n").slice(0, 6).join(" / ") + " ; " + [...new Set(log)].join(" ; ").slice(0, 400)); }
    finally { await browser.close(); }
  }));
} finally { rmSync(dir, { recursive: true, force: true }); }
console.log(`${results.filter(Boolean).length} of ${results.length} passed in ${Math.round((Date.now() - started) / 1000)} s`);
process.exitCode = results.every(Boolean) ? 0 : 1;
