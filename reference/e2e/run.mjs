// FileKey suite-0x02 full differential E2E suite. Headless, virtual-passkey (zero fingerprints),
// real deployed prod (filekey.app) + staging (go.filekey.app).
// Run: node run.mjs   (exit 0 = all critical cells pass)
// The gate EXPECTS prod to emit suite 0x02 (the steady state since 1.12.1); a prod that
// emits 0x01 reads as a rollback and fails loudly. For a future staged migration where
// staging is deliberately ahead of prod, run with EXPECT_PROD_SUITE=0x01 to re-enable
// the old-prod differential assertions (fail-closed reject of the newer suite).
import { launch, newSession, gotoAndAuth, shareKey, boxLink, firstVisit, backupKey, recover, dropAndSave, dropExpectFail, sendThroughLink, sha, suiteByte, isFKEY, STAGING, PROD } from "./lib.mjs";
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { randomBytes, randomFillSync } from "node:crypto";

const results = [];
const record = (name, critical, pass, detail = "") => {
  results.push({ name, critical, pass });
  console.log(`  [${pass ? "PASS" : "FAIL"}] ${name}${detail ? " — " + detail : ""}`);
};

const dir = mkdtempSync(join(tmpdir(), "fk-run-"));
const mk = (name, bytes) => { const p = join(dir, name); writeFileSync(p, bytes); return { name, p, bytes, hash: sha(bytes) }; };
const save = (name, bytes) => { const p = join(dir, name); writeFileSync(p, bytes); return p; };
const bigBuf = (n) => { const b = Buffer.allocUnsafe(n); for (let o = 0; o < n; o += 65536) randomFillSync(b, o, Math.min(65536, n - o)); return b; };

const small = mk("note.txt", randomBytes(4096));
const empty = mk("empty.dat", Buffer.alloc(0));
const uni = mk("机密-документ-αβγ-long-name-test.txt", randomBytes(2048));
const b1 = mk("one.txt", randomBytes(1500)), b2 = mk("two.txt", randomBytes(2500));
const big = mk("bigfile.bin", bigBuf(65 * 1024 * 1024));
mkdirSync(join(dir, "Photos", "more"), { recursive: true });
const f1 = mk("Photos/one.jpg", randomBytes(1700)), f2 = mk("Photos/more/two.jpg", randomBytes(2700));

let workers = 0; // Web Workers that Alice's page has started (large files go to web/crypt-worker.ts)
async function selfRoundtrip(page, fx, expectName, { timeout } = {}) {
  const atFirst = workers;
  const enc = await dropAndSave(page, fx.p, { timeout });
  const halfway = workers;
  const suite = suiteByte(enc.bytes);
  const encPath = save(enc.name, enc.bytes);
  const dec = await dropAndSave(page, encPath, { timeout });
  const nameOk = expectName ? dec.name === fx.name : true;
  return { suite, magic: isFKEY(enc.bytes), match: sha(dec.bytes) === fx.hash, nameOk, encName: enc.name, decName: dec.name, encBytes: enc.bytes, decBytes: dec.bytes, workers: [halfway - atFirst, workers - halfway] };
}
/** Files or a folder -> one .zip -> encrypted (suite 0x02) and decrypted again: does it hold exactly what went in? */
async function zipRoundtrip(page, paths, expected, options) {
  const enc = await dropAndSave(page, paths, options);
  const dec = await dropAndSave(page, save(enc.name, enc.bytes));
  const { unzipSync } = await import("fflate");
  const entries = unzipSync(new Uint8Array(dec.bytes));
  const names = Object.keys(entries).sort();
  const ok = suiteByte(enc.bytes) === 0x02 && names.join() === Object.keys(expected).sort().join() && names.every((name) => sha(Buffer.from(entries[name])) === expected[name].hash);
  return { ok, detail: `${enc.name} (suite 0x${suiteByte(enc.bytes).toString(16)}) -> ${dec.name}: ${names.join(", ")}` };
}

(async () => {
  const browser = await launch();
  let stagingSmallEnc; // a suite-0x02 file, reused for the forward path + wrong-identity
  let prodSmallEncPath; // a prod-made file (0x01 or 0x02), reused for cross-deploy compat
  let alice, bob; // their share keys, which tell their identities apart
  let harnessError = null;
  try {
    // Deploy-surface check: the static assets the head/manifest declare must actually be
    // served. Guards the iOS favicon fix and the og card (the og:image meta tags declare
    // 2000x1050; gen-og.mjs enforces that at build time, this enforces it at serve time).
    console.log("== Static assets (staging) ==");
    try {
      const assets = ["/favicon.ico", "/apple-touch-icon.png", "/icon-192.png", "/icon-512.png", "/og.png", "/mac/og.png", "/windows/og.png", "/linux/og.png"];
      const checks = [];
      let ogDetail = "";
      for (const path of assets) {
        const res = await fetch(STAGING + path, { signal: AbortSignal.timeout(15000) });
        const type = res.headers.get("content-type") || "";
        const cc = res.headers.get("cache-control") || "";
        let ok = res.status === 200 && type.startsWith("image/");
        // The icons ship with a vercel.json Cache-Control rule; assert it actually matched
        // (a silently non-matching path pattern would leave them on max-age=0 forever).
        if (!path.endsWith("/og.png")) ok = ok && cc.includes("max-age=86400");
        const PNG_DIMS = { "/og.png": [2000, 1050], "/mac/og.png": [2000, 1050], "/windows/og.png": [2000, 1050], "/linux/og.png": [2000, 1050], "/apple-touch-icon.png": [180, 180], "/icon-192.png": [192, 192], "/icon-512.png": [512, 512] };
        if (PNG_DIMS[path] && ok) {
          const b = Buffer.from(await res.arrayBuffer());
          const w = b.length >= 24 ? b.readUInt32BE(16) : 0, h = b.length >= 24 ? b.readUInt32BE(20) : 0;
          if (path.endsWith("/og.png")) ogDetail += `, ${path.slice(1, -4).replace("/", " ")} ${w}x${h}`;
          ok = w === PNG_DIMS[path][0] && h === PNG_DIMS[path][1];
        }
        checks.push({ path, ok, why: `${res.status} ${type}${cc ? " cc=" + cc : ""}` });
      }
      record("static assets served (icons + og card)", true, checks.every((c) => c.ok), checks.map((c) => `${c.path}=${c.ok ? "ok" : c.why}`).join(", ") + ogDetail);
    } catch (e) {
      record("static assets served (icons + og card)", true, false, "fetch failed: " + String((e && e.message) || e).slice(0, 120));
    }

    // Site layout: the homepage at /, the app at /web/ (installed copies start and stay there), the Mac
    // download and its update file at /mac/. The page's printed version, build and SHA-256 must match what's served,
    // and so must latest.json's sha256 (Install in the app takes only a download with that SHA-256).
    console.log("== Site layout (staging) ==");
    try {
      const get = (p, o = {}) => fetch(STAGING + p, { signal: AbortSignal.timeout(30000), ...o });
      const fails = [];
      const home = await (await get("/")).text();
      if (!home.includes('src="/home.js"') || home.includes('rel="manifest"')) fails.push("/ is not the homepage (or links install settings)");
      const app = await get("/web/");
      const appHtml = await app.text();
      if (!app.ok || !appHtml.includes('rel="manifest"') || !appHtml.includes("/dist/app.js")) fails.push(`/web/ is not the app (${app.status})`);
      if (appHtml.includes("/cdn-cgi/")) fails.push("Cloudflare puts something of its own on /web/"); // for one, a script for each address (see "email_off" there)
      const redir = await get("/web", { redirect: "manual" });
      if (![301, 308].includes(redir.status) || !(redir.headers.get("location") || "").endsWith("/web/")) fails.push(`/web does not redirect to /web/ (${redir.status})`);
      const m = await (await get("/manifest.json")).json();
      if (m.id !== "/" || m.start_url !== "/web/" || m.scope !== "/web/") fails.push("manifest " + JSON.stringify({ id: m.id, start_url: m.start_url, scope: m.scope }));
      const sw = await (await get("/sw.js")).text();
      if (!sw.includes('"/web/"') || !sw.includes('"/home.js"')) fails.push("sw.js does not precache /web/ and /home.js");
      const homeJs = await get("/home.js");
      if (!homeJs.ok || !(await homeJs.text()).includes('"/web/"')) fails.push("home.js missing or not forwarding to /web/");
      const latest = await (await get("/mac/latest.json")).json();
      const macPage = await (await get("/mac/")).text();
      const shaOnPage = (macPage.match(/<code class="sha">([0-9a-f]{64})<\/code>/) || [])[1];
      const [, versionOnPage, buildOnPage] = macPage.match(/<dd>([0-9.]+) \((\d{8}\.\d{4})\)<\/dd>/) || [];
      const versionUpTop = (macPage.match(/Version ([0-9.]+) <span class="dot"/) || [])[1];
      const urlOk = (() => { try { const u = new URL(latest.url); return u.protocol === "https:" && (u.hostname === "filekey.app" || u.hostname.endsWith(".filekey.app")); } catch { return false; } })();
      if (!latest.version || !/^\d{8}\.\d{4}$/.test(latest.build || "") || !urlOk) fails.push("latest.json " + JSON.stringify(latest));
      if (buildOnPage !== latest.build || versionOnPage !== latest.version || versionUpTop !== latest.version) fails.push(`/mac/ shows version ${versionOnPage} (${versionUpTop} up top), build ${buildOnPage}; latest.json says ${latest.version}, ${latest.build}`);
      const dmg = Buffer.from(await (await get("/mac/FileKey.dmg")).arrayBuffer());
      if (dmg.length < 1e6 || sha(dmg) !== shaOnPage) fails.push(`FileKey.dmg (${dmg.length} bytes, sha ${sha(dmg).slice(0, 12)}) does not match the SHA-256 on /mac/ (${(shaOnPage || "none").slice(0, 12)})`);
      if (latest.sha256 !== sha(dmg)) fails.push(`latest.json's sha256 (${String(latest.sha256 || "none").slice(0, 12)}) is not FileKey.dmg's (${sha(dmg).slice(0, 12)})`);
      record("site layout: homepage at /, app at /web/, Mac download + update file at /mac/", true, fails.length === 0, fails.join("; ") || `${latest.version} build ${latest.build}, dmg ${dmg.length} bytes`);
    } catch (e) {
      record("site layout: homepage at /, app at /web/, Mac download + update file at /mac/", true, false, "fetch failed: " + String((e && e.message) || e).slice(0, 120));
    }

    // The Windows page: its version and build must match its latest.json, its links to the Microsoft Store must all go to a
    // page that's there, and the .exe must be in GitHub's list of the release's files, with the version and the SHA-256
    // printed on the page.
    console.log("== Windows page (staging) ==");
    try {
      const get = (p, o = {}) => fetch(p, { signal: AbortSignal.timeout(30000), ...o });
      const fails = [];
      const page = await (await get(STAGING + "/windows/")).text();
      const latest = await (await get(STAGING + "/windows/latest.json")).json();
      const [, version, build] = page.match(/<dd>([0-9.]+) \((\d{8}\.\d{4})\)/) || [];
      const versionUpTop = (page.match(/Version ([0-9.]+) <span class="dot"/) || [])[1];
      if (!version || latest.version !== version || latest.build !== build || versionUpTop !== version) fails.push(`the page shows version ${version} (${versionUpTop} up top), build ${build}; latest.json says ${latest.version}, ${latest.build}`);
      if (latest.url !== "https://filekey.app/windows/") fails.push("latest.json's url is " + latest.url);
      const links = [...page.matchAll(/href="(https:\/\/apps\.microsoft\.com\/[^"]+)"/g)].map((m) => m[1]);
      if (links.length !== 4 || new Set(links).size !== 1) fails.push(`${links.length} links to the Store, not 4 of the same`);
      const store = await get(links[0]);
      if (!store.ok || !(await store.text()).includes("FileKey")) fails.push(`${links[0]} isn't FileKey's page (${store.status})`);
      const exes = [...page.matchAll(/href="(https:\/\/github\.com\/RockwellShah\/filekey\/releases\/download\/([^/"]+)\/([^/"]+))"/g)];
      const [, name, exeVersion, sum] = page.match(/<dd>(FileKey[^ <]+\.exe) ([0-9.]+), [0-9.]+ MB<code class="sha">([0-9a-f]{64})<\/code>/) || [];
      if (exes.length !== 1 || exes[0][2] !== `windows-${exeVersion}` || exes[0][3] !== name) fails.push(`${exes.length} links to the .exe (${exes.map((m) => m[2] + "/" + m[3])}), and ${name} ${exeVersion} under Details`);
      const release = await (await get(`https://api.github.com/repos/RockwellShah/filekey/releases/tags/windows-${exeVersion}`)).json();
      const exe = (release.assets || []).find((a) => a.name === name);
      if (!exe || exe.digest !== "sha256:" + sum) fails.push(`${name}'s SHA-256 on the page isn't GitHub's (${exe && exe.digest})`);
      record("Windows page: version, update file, links to the Store and the .exe", true, fails.length === 0, fails.join("; ") || `${version} build ${build}, ${links[0]}, ${name} ${exeVersion}`);
    } catch (e) {
      record("Windows page: version, update file, links to the Store and the .exe", true, false, "fetch failed: " + String((e && e.message) || e).slice(0, 120));
    }

    // The Linux page: its version and build must match its latest.json, and each package it links to must be in GitHub's
    // list of the release's files, with the SHA-256 printed on the page.
    console.log("== Linux page (staging) ==");
    try {
      const get = (p, o = {}) => fetch(p, { signal: AbortSignal.timeout(30000), ...o });
      const fails = [];
      const page = await (await get(STAGING + "/linux/")).text();
      const latest = await (await get(STAGING + "/linux/latest.json")).json();
      const [, version, build] = page.match(/<dd>([0-9.]+) \((\d{8}\.\d{4})\)/) || [];
      const versionUpTop = (page.match(/Version ([0-9.]+) <span class="dot"/) || [])[1];
      if (!version || latest.version !== version || latest.build !== build || versionUpTop !== version) fails.push(`the page shows version ${version} (${versionUpTop} up top), build ${build}; latest.json says ${latest.version}, ${latest.build}`);
      if (latest.url !== "https://filekey.app/linux/") fails.push("latest.json's url is " + latest.url);
      const links = [...page.matchAll(/href="(https:\/\/github\.com\/RockwellShah\/filekey\/releases\/download\/([^/"]+)\/([^/"]+))"/g)];
      const sums = new Map([...page.matchAll(/<dd>(filekey[^,<]+), [0-9.]+ MB<code class="sha">([0-9a-f]{64})<\/code>/g)].map((m) => [m[1], m[2]]));
      if (links.length !== 6 || sums.size !== 6) fails.push(`${links.length} links and ${sums.size} SHA-256 sums, not 6`);
      const release = await (await get(`https://api.github.com/repos/RockwellShah/filekey/releases/tags/linux-${version}`)).json();
      const onGitHub = new Map((release.assets || []).map((a) => [a.name, a.digest]));
      for (const [, , tag, name] of links) {
        if (tag !== `linux-${version}`) fails.push(`${name} is from ${tag}`);
        if (!sums.has(name) || onGitHub.get(name) !== "sha256:" + sums.get(name)) fails.push(`${name}'s SHA-256 on the page isn't GitHub's (${onGitHub.get(name)})`);
      }
      record("Linux page: version, update file, packages on GitHub", true, fails.length === 0, fails.join("; ") || `${version} build ${build}, ${links.length} packages`);
    } catch (e) {
      record("Linux page: version, update file, packages on GitHub", true, false, "fetch failed: " + String((e && e.message) || e).slice(0, 120));
    }

    // The homepage offers each visitor the download for their system: /home.js recognizes it, and the page's styles show
    // the button and the film's picture that go with it. Phones and tablets get the Mac's. A big Android tablet asks for
    // desktop sites and then calls itself Linux, so there it's the touch screen that counts.
    console.log("== Homepage, by system (staging) ==");
    try {
      const chrome = "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36";
      const visitors = [
        ["Mac", "Macintosh; Intel Mac OS X 10_15_7", false, "/mac/FileKey.dmg", null],
        ["Windows", "Windows NT 10.0; Win64; x64", false, "/windows/", "/windows/right-click.webp"],
        ["Linux", "X11; Linux x86_64", false, "/linux/#download", "/linux/right-click.webp"],
        ["Android phone", "Linux; Android 10; K", true, "/mac/FileKey.dmg", null],
        ["Android tablet", "X11; Linux x86_64", true, "/mac/FileKey.dmg", null],
      ];
      const fails = [];
      for (const [who, system, touch, download, picture] of visitors) {
        const context = await browser.newContext({ userAgent: `Mozilla/5.0 (${system}) ${chrome}`, hasTouch: touch, isMobile: touch });
        const page = await context.newPage();
        await page.goto(STAGING + "/", { waitUntil: "load", timeout: 60000 });
        const shown = (selector, attribute) => page.locator(selector).evaluateAll((all, name) => all.filter((x) => x.getClientRects().length).map((x) => x.getAttribute(name)), attribute);
        const downloads = await shown(".dl-main", "href"), pictures = await shown(".film-still", "src");
        if (downloads.join() !== [download, download].join()) fails.push(`${who}: the buttons lead to ${downloads.join(" and ") || "nothing"}, not to ${download}`);
        if (pictures.join() !== (picture || "")) fails.push(`${who}: the film shows ${pictures.join(" and ") || "the Mac's picture"}`);
        await context.close();
      }
      record("homepage: the download for the visitor's system", true, fails.length === 0, fails.join("; ") || visitors.map((v) => v[0]).join(", "));
    } catch (e) {
      record("homepage: the download for the visitor's system", true, false, "failed: " + String((e && e.message) || e).slice(0, 120));
    }

    // The Mac page's video and the homepage's, each read from its page. Each has to answer a Range request with a
    // 206 of video/mp4 (Safari plays nothing without one), with its index (moov) ahead of the media so playing
    // starts at once, and its poster, the first thing on screen there, has to be a real image.
    for (const [what, pagePath] of [["Mac page video", "/mac/"], ["Homepage video", "/"]]) {
      console.log(`== ${what} (staging) ==`);
      try {
        const get = (p, o = {}) => fetch(new URL(p, STAGING + pagePath), { signal: AbortSignal.timeout(30000), ...o }); // the videos have an address of their own
        const fails = [];
        const page = await (await get(pagePath)).text();
        const video = (page.match(/<video\b[^>]*>/) || [""])[0];
        const src = (video.match(/\ssrc="([^"]+)"/) || [])[1], poster = (video.match(/\sposter="([^"]+)"/) || [])[1];
        let detail = "";
        if (!src || !poster) fails.push(`${pagePath} has no video with a poster (${video.slice(0, 80) || "no <video>"})`);
        else {
          const head = await get(src, { headers: { Range: "bytes=0-63" } });
          const type = head.headers.get("content-type") || "", range = head.headers.get("content-range") || "";
          const b = Buffer.from(await head.arrayBuffer());
          const total = Number((range.match(/\/(\d+)$/) || [])[1]);
          const ftyp = b.length >= 8 ? b.readUInt32BE(0) : 0;
          const next = b.length >= ftyp + 8 ? b.subarray(ftyp + 4, ftyp + 8).toString("latin1") : "";
          if (head.status !== 206 || !type.startsWith("video/mp4") || !(total > 1e6)) fails.push(`${src}: ${head.status} ${type || "no type"} ${range || "no Content-Range"}`);
          else if (b.subarray(4, 8).toString("latin1") !== "ftyp" || next !== "moov") fails.push(`${src}: index not up front (boxes ${b.subarray(4, 8).toString("latin1")}, ${next || "?"})`);
          const img = await get(poster);
          const itype = img.headers.get("content-type") || "", ibytes = (await img.arrayBuffer()).byteLength;
          if (!img.ok || !itype.startsWith("image/") || ibytes < 10000) fails.push(`${poster}: ${img.status} ${itype || "no type"} ${ibytes} bytes`);
          detail = `${src} ${total} bytes, poster ${ibytes} bytes`;
        }
        record(`${what}: range requests, index up front, poster`, true, fails.length === 0, fails.join("; ") || detail);
      } catch (e) {
        record(`${what}: range requests, index up front, poster`, true, false, "fetch failed: " + String((e && e.message) || e).slice(0, 120));
      }
    }

    // The scripts must revalidate on every load, so a deploy reaches returning visitors at once instead of
    // after a cached copy runs out. vercel.json sends Cache-Control: no-cache for them, but Cloudflare's
    // Browser Cache TTL rewrites cacheable files' headers to its own max-age (14400 on this zone). A no-cache
    // that comes through with a max-age added still passes, since browsers revalidate either way. If this
    // fails with that max-age and no no-cache, the fix belongs in a Cloudflare Cache Rule for filekey.app and
    // go.filekey.app only (Browser TTL: respect origin), not the zone-wide setting, which covers every host
    // on the zone.
    console.log("== Script caching (staging) ==");
    try {
      const scripts = ["/dist/app.js", "/dist/crypt-worker.js", "/dist/worker.js", "/sw.js", "/home.js", "/blog.js"];
      const bad = [];
      for (const path of scripts) {
        const res = await fetch(STAGING + path, { signal: AbortSignal.timeout(15000) });
        const cc = res.headers.get("cache-control") || "";
        if (!res.ok || !/(^|[,\s])no-cache($|[,\s])/i.test(cc)) bad.push(`${path}: ${res.status} cc=${cc || "none"}`);
      }
      record("scripts revalidate on every load (Cache-Control: no-cache)", true, bad.length === 0, bad.join("; ") || scripts.join(", "));
    } catch (e) {
      record("scripts revalidate on every load (Cache-Control: no-cache)", true, false, "fetch failed: " + String((e && e.message) || e).slice(0, 120));
    }

    // The homepage's GitHub star count is baked in by Vercel's build (web/build-stars.ts). The number
    // committed in web/index.html only shows when that step couldn't reach GitHub, so staging showing it
    // while GitHub's count differs means the step didn't run. Not critical: the badge is cosmetic.
    try {
      const starsIn = (html) => Number(((html.match(/aria-label="FileKey on GitHub, ([\d,]+) stars?"/) || [])[1] || "").replace(/,/g, ""));
      const served = starsIn(await (await fetch(STAGING + "/", { signal: AbortSignal.timeout(30000) })).text());
      const fallback = starsIn(readFileSync(new URL("../web/index.html", import.meta.url), "utf8"));
      let live = null;
      try {
        const gh = await fetch("https://api.github.com/repos/RockwellShah/filekey", { headers: { "user-agent": "filekey-e2e" }, signal: AbortSignal.timeout(10000) });
        if (gh.ok) live = (await gh.json()).stargazers_count;
      } catch {}
      const filled = served > 0 && (served !== fallback || live === null || live === fallback);
      record("homepage star count filled in by the build", false, filled, `shows ${served || "none"}, GitHub ${live ?? "unreachable"}, committed fallback ${fallback}`);
    } catch (e) {
      record("homepage star count filled in by the build", false, false, "fetch failed: " + String((e && e.message) || e).slice(0, 120));
    }

    // "Learn more" opens below the app's first screen, and the same link closes it again. Not critical: files work without it.
    console.log('== "Learn more" (staging) ==');
    try {
      const page = await browser.newPage();
      await page.goto(STAGING + "/web/", { waitUntil: "load", timeout: 60000 });
      const look = () => page.evaluate(() => {
        const link = document.querySelector("#learn"), { top, bottom } = link.getBoundingClientRect();
        return { open: document.querySelector("#more").checkVisibility(), says: link.ariaExpanded, linkInView: top > -2 && bottom < innerHeight + 2, y: Math.round(scrollY) };
      });
      const press = async () => {
        await page.click("#learn");
        await page.waitForTimeout(1000); // the page moves to it, or back
        return look();
      };
      const before = await look(), opened = await press(), closed = await press();
      const ok = !before.open && opened.open && opened.says === "true" && opened.linkInView && opened.y > 0 && JSON.stringify(closed) === JSON.stringify(before);
      record('"Learn more" opens, and the same link closes it', false, ok, JSON.stringify([before, opened, closed]));
      await page.close();
    } catch (e) {
      record('"Learn more" opens, and the same link closes it', false, false, "failed: " + String((e && e.message) || e).slice(0, 120));
    }

    console.log("== A new visitor's first file (staging) ==");
    try {
      const { encrypted, words, recovered, tool, decrypted } = await firstVisit(browser, small.p);
      const kept = await recover(browser, save(tool.name, tool.bytes), words, encrypted);
      const same = [decrypted, recovered, kept].map(({ name, bytes }) => name === small.name && sha(bytes) === small.hash);
      const ok = encrypted.name === small.name + ".filekey" && suiteByte(encrypted.bytes) === 0x02 && words.length === 24 && same.every(Boolean);
      record("a new visitor: file, passkey, the browser's save window, recovery code", true, ok, `${encrypted.name}, suite 0x${suiteByte(encrypted.bytes).toString(16)}, match=${same[0]}, ${words.length} words, match in /recovery/=${same[1]}, in ${tool.name}=${same[2]}`);
    } catch (e) {
      record("a new visitor: file, passkey, the browser's save window, recovery code", true, false, "failed: " + String((e && e.message) || e).slice(0, 120));
    }

    console.log("== A backup key, once the passkey is lost (staging) ==");
    for (const anyway of [false, true]) {
      const what = anyway ? "a backup key right where the passkey is, anyway" : "a backup key: set it up, lose the passkey, open a file with it";
      try {
        const { encrypted, recoveryFile, opened } = await backupKey(browser, small.p, anyway);
        const same = opened.name === small.name && sha(opened.bytes) === small.hash;
        const ok = same && recoveryFile.name === "FileKey recovery code.txt.filekey" && [encrypted, recoveryFile].every(({ bytes }) => suiteByte(bytes) === 0x02);
        record(what, true, ok, `${recoveryFile.name} ${recoveryFile.bytes.length} bytes, match=${same}`);
      } catch (e) {
        record(what, true, false, "failed: " + String((e && e.message) || e).slice(0, 120));
      }
    }

    console.log("== STAGING self-encryption (suite 0x02), Alice ==");
    const A = await newSession(browser);
    A.page.on("worker", () => workers++);
    await gotoAndAuth(A.page, STAGING, { create: true });
    alice = await shareKey(A.page);

    const rSmall = await selfRoundtrip(A.page, small);
    stagingSmallEnc = rSmall.encBytes;
    record("staging self round-trip: small", true, rSmall.magic && rSmall.suite === 0x02 && rSmall.match, `suite 0x${rSmall.suite.toString(16)}, bytes match=${rSmall.match}`);

    const rEmpty = await selfRoundtrip(A.page, empty);
    record("staging self round-trip: empty file", true, rEmpty.suite === 0x02 && rEmpty.match, `suite 0x${rEmpty.suite.toString(16)}, match=${rEmpty.match}`);

    const rUni = await selfRoundtrip(A.page, uni, true);
    record("staging self round-trip: unicode/long filename", true, rUni.suite === 0x02 && rUni.match && rUni.nameOk, `name restored=${rUni.nameOk} (${rUni.decName})`);

    const rBig = await selfRoundtrip(A.page, big, false, { timeout: 240000 });
    const workerRan = rBig.workers.every((n) => n > 0); // a Web Worker must have been created for the >=64 MiB path, both ways
    record("staging self round-trip: 65 MiB (worker path)", true, rBig.suite === 0x02 && rBig.match && workerRan, `suite 0x${rBig.suite.toString(16)}, match=${rBig.match}, workers=${rBig.workers.join(" there, ")} back`);

    const several = await zipRoundtrip(A.page, [b1.p, b2.p], { "one.txt": b1, "two.txt": b2 });
    const folder = await zipRoundtrip(A.page, join(dir, "Photos"), { "Photos/one.jpg": f1, "Photos/more/two.jpg": f2 }, { folder: true });
    record("staging self round-trip: folder/bundle", true, several.ok && folder.ok, `${several.detail}; ${folder.detail}`);

    console.log("== Cross-version differential (adapts to prod's deployed suite) ==");
    await gotoAndAuth(A.page, PROD, { create: false });
    const aliceOnProd = await shareKey(A.page);
    record("identity is the same on prod and staging", true, aliceOnProd === alice, `${aliceOnProd.slice(0, 18)}… == ${alice.slice(0, 18)}…`);

    // Prod must emit the suite we EXPECT (default 0x02, steady state). An unexpected
    // 0x01 here is a rollback to pre-PQ code, not a benign differential state; only an
    // explicit EXPECT_PROD_SUITE=0x01 (staged-migration mode) accepts it.
    const EXPECT_PROD_SUITE = parseInt(process.env.EXPECT_PROD_SUITE || "0x02", 16);
    const prodEnc = await dropAndSave(A.page, small.p);
    prodSmallEncPath = save(prodEnc.name.replace(".filekey", ".prod.filekey"), prodEnc.bytes);
    const prodSuite = suiteByte(prodEnc.bytes);
    const prodIsOld = prodSuite === 0x01;
    record("prod self-encryption suite matches the expected deploy state", true, prodSuite === EXPECT_PROD_SUITE, `suite 0x${prodSuite.toString(16)}, expected 0x${EXPECT_PROD_SUITE.toString(16)}${prodIsOld && EXPECT_PROD_SUITE === 0x01 ? " (staged-migration mode: staging ahead of prod)" : ""}`);

    // forward path: prod fed staging's 0x02 file. Old prod must fail closed; current prod must open it.
    const fcIs02 = suiteByte(stagingSmallEnc) === 0x02; // assert the cell's own input, not just inherit it
    const fcPath = save("incoming-0x02.filekey", stagingSmallEnc);
    if (prodIsOld) {
      const fc = await dropExpectFail(A.page, fcPath);
      let prodMsg = "";
      try { prodMsg = (await A.page.locator(".std_msg, .std_status").last().innerText({ timeout: 2000 })).replace(/\s+/g, " ").trim().slice(0, 80); } catch {}
      record("forward path: prod handles staging's 0x02 file correctly", true, fcIs02 && fc.processed && fc.rejected && !fc.newOutputCard && !fc.plaintextDownloaded, `input=0x02:${fcIs02}, old prod fail-closed: processed=${fc.processed}, rejected=${fc.rejected}, noCard=${!fc.newOutputCard}, userMsg="${prodMsg}"`);
    } else {
      const fwd = await dropAndSave(A.page, fcPath);
      record("forward path: prod handles staging's 0x02 file correctly", true, fcIs02 && sha(fwd.bytes) === small.hash, `input=0x02:${fcIs02}, current prod decrypts 0x02: bytes match=${sha(fwd.bytes) === small.hash}`);
    }

    // cross-deploy compat: staging (new) decrypts whatever prod produced (0x01 or 0x02)
    await gotoAndAuth(A.page, STAGING, { create: false });
    const decProd = await dropAndSave(A.page, prodSmallEncPath);
    record("cross-deploy compat: staging opens prod's file", true, sha(decProd.bytes) === small.hash, `prod suite 0x${prodSuite.toString(16)}, bytes match=${sha(decProd.bytes) === small.hash}`);

    console.log("== Second identity (Bob) ==");
    const B = await newSession(browser);
    await gotoAndAuth(B.page, STAGING, { create: true });
    bob = await shareKey(B.page);
    record("Bob is a distinct identity from Alice", false, bob !== alice, `${bob.slice(0, 18)}… != ${alice.slice(0, 18)}…`);

    // wrong identity: Bob cannot decrypt Alice's 0x02 file
    const wrong = await dropExpectFail(B.page, fcPath);
    record("wrong identity cannot decrypt a 0x02 self file", true, wrong.processed && wrong.rejected && !wrong.newOutputCard && !wrong.plaintextDownloaded, `processed=${wrong.processed}, rejected=${wrong.rejected}, noPlaintext=${!wrong.plaintextDownloaded}`);

    // What a link's visitor encrypts is suite 0x01 (HPKE), so this cell doubles as the deployed
    // legacy-decrypt gate: once prod is on 0x02, no differential cell mints a 0x01
    // file any more, and without this a broken 0x01 decryptor would strand every
    // pre-0x02 ciphertext while the suite stayed green. Critical for that reason.
    // One is the link that the page gives now. The other is one that people have already sent: to the homepage, from when the
    // app was there, and with a name.
    console.log("== Files through a link (suite 0x01 HPKE; also the deployed legacy-decrypt gate) ==");
    for (const [what, link] of [["a link", await boxLink(B.page)], ["an old link", `${STAGING}/#to=${bob}&name=Bob`]]) {
      try {
        if (!link.startsWith(`${STAGING}/`) || !link.includes(`#to=${bob}`)) throw new Error("it leads to " + link);
        const sent = await sendThroughLink(browser, link, small.p);
        const got = await dropAndSave(B.page, save(sent.name, sent.bytes));
        const ok = suiteByte(sent.bytes) === 0x01 && sha(got.bytes) === small.hash && got.name === small.name;
        record(`${what}: a visitor without a passkey -> Bob (suite 0x01)`, true, ok, `${sent.name}, suite 0x${suiteByte(sent.bytes).toString(16)}, match=${sha(got.bytes) === small.hash}`);
      } catch (e) {
        record(`${what}: a visitor without a passkey -> Bob (suite 0x01)`, true, false, "failed: " + String(e.message || e).slice(0, 120));
      }
    }
  } catch (e) {
    harnessError = String((e && e.stack) || e);
    console.error("HARNESS_ERROR:", harnessError);
  } finally {
    await browser.close();
    rmSync(dir, { recursive: true, force: true }); // ~130 MB of plaintext/ciphertext fixtures per run
  }

  // A trustworthy gate requires every expected critical cell to have RUN and passed. A mid-run exception
  // (harnessError) or a cell that never executed counts as FAIL, never a silent green.
  const EXPECTED_CRITICAL = [
    "static assets served (icons + og card)",
    "site layout: homepage at /, app at /web/, Mac download + update file at /mac/",
    "Windows page: version, update file, links to the Store and the .exe",
    "Linux page: version, update file, packages on GitHub",
    "homepage: the download for the visitor's system",
    "Mac page video: range requests, index up front, poster",
    "Homepage video: range requests, index up front, poster",
    "scripts revalidate on every load (Cache-Control: no-cache)",
    "a new visitor: file, passkey, the browser's save window, recovery code",
    "a backup key: set it up, lose the passkey, open a file with it",
    "a backup key right where the passkey is, anyway",
    "staging self round-trip: small",
    "staging self round-trip: empty file",
    "staging self round-trip: unicode/long filename",
    "staging self round-trip: 65 MiB (worker path)",
    "staging self round-trip: folder/bundle",
    "identity is the same on prod and staging",
    "prod self-encryption suite matches the expected deploy state",
    "forward path: prod handles staging's 0x02 file correctly",
    "cross-deploy compat: staging opens prod's file",
    "wrong identity cannot decrypt a 0x02 self file",
    "a link: a visitor without a passkey -> Bob (suite 0x01)",
    "an old link: a visitor without a passkey -> Bob (suite 0x01)",
  ];
  const ran = new Set(results.map((r) => r.name));
  const missing = EXPECTED_CRITICAL.filter((n) => !ran.has(n));

  console.log("\n================ RESULT MATRIX ================");
  for (const r of results) console.log(`  ${r.pass ? "✅" : "❌"} ${r.critical ? "[critical] " : "[extra]    "}${r.name}`);
  for (const n of missing) console.log(`  ❌ [critical] ${n} (NEVER RAN — counted as FAIL)`);
  const critFail = results.filter((r) => r.critical && !r.pass);
  const extraFail = results.filter((r) => !r.critical && !r.pass);
  console.log("==============================================");
  if (harnessError) console.log("HARNESS ERROR (suite did not complete): " + harnessError.split("\n")[0]);
  console.log(`critical: ${results.filter((r) => r.critical && r.pass).length}/${EXPECTED_CRITICAL.length} pass` + (critFail.length ? `  (FAILED: ${critFail.map((r) => r.name).join("; ")})` : "") + (missing.length ? `  (MISSING: ${missing.join("; ")})` : ""));
  console.log(`extra:    ${results.filter((r) => !r.critical && r.pass).length}/${results.filter((r) => !r.critical).length} pass` + (extraFail.length ? `  (failed: ${extraFail.map((r) => r.name).join("; ")})` : ""));
  const ok = !harnessError && missing.length === 0 && critFail.length === 0;
  console.log("SUITE: " + (ok ? "PASS (all critical cells ran and passed)" : "FAIL"));
  process.exitCode = ok ? 0 : 1;
})();
