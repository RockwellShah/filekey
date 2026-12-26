// Renders the social share cards, 2000×1050 each:
//   og-card.html     -> web/og.png      the site's card (the homepage, the web app and the legal pages point at it)
//   og-card-mac.html -> web/mac/og.png  the Mac page's card: the lockup over the film's right-click moment
//   og-card-windows.html -> web/windows/og.png  the Windows page's card: the same, in File Explorer
//   og-card-linux.html -> web/linux/og.png  the Linux page's card: the same, in Ubuntu's file manager
// The site card self-fits (it scales the logo + wordmark to its share of the card width after fonts load),
// so we wait for its data-fitted signal; the others wait for their fonts and their scene image (data-ready).
// All refuse to render if Inter didn't load: a fallback-font wordmark is exactly the bug this script
// exists to prevent.
// Re-run after changing any card:
//   bun run gen:og      (or: node e2e/gen-og.mjs)
import { chromium } from "playwright-core";
import { writeFileSync } from "node:fs";
import { fileURLToPath, pathToFileURL } from "node:url";
import { dirname, join } from "node:path";
import { CHROME } from "./lib.mjs";

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, "..");
const OUT_W = 2000, OUT_H = 1050; // must match the og:image width/height meta tags

// Reuse the e2e Chrome-for-Testing binary (lib.mjs pins the revision and honors
// FILEKEY_E2E_CHROME); fall back to system Chrome. Log the pick so a fallback
// render is visible in the output (the committed cards depend on the browser used).
const candidates = [CHROME, "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"];

let browser;
for (const executablePath of candidates) {
  try { browser = await chromium.launch({ headless: true, executablePath }); console.log("gen-og: using " + executablePath); break; } catch { /* try next */ }
}
if (!browser) { console.error("gen-og: no Chromium/Chrome binary found"); process.exit(1); }
const fail = async (msg) => { console.error(msg); await browser.close(); process.exit(1); };

// The scene must have loaded (a missing og-card-…-scene.png would leave a card with just the lockup).
async function hasScene(page) {
  const r = await page.evaluate(() => {
    const img = document.querySelector(".scene"), row = document.querySelector(".row"), logo = document.querySelector(".logo");
    return { ready: document.documentElement.dataset.ready, scene: img ? img.naturalWidth : 0, row: row ? row.offsetWidth : 0, logo: logo ? logo.getBoundingClientRect().width : 0 };
  });
  if (r.ready !== "1" || !r.scene || !r.row || !r.logo)
    return `scene or lockup missing (ready=${r.ready}, scene=${r.scene}px, row=${r.row}px, logo=${r.logo}px)`;
}

const CARDS = [
  {
    html: "og-card.html", out: ["web", "og.png"], ready: "html[data-fitted]",
    // The card's fit script scales the lockup to its data-width share of the card; a blank or
    // unfitted render (zero-width row, broken SVG) must never be written silently.
    check: async (page) => {
      const fit = await page.evaluate(() => {
        const row = document.querySelector(".row"), logo = document.querySelector(".logo");
        const want = row ? parseFloat(row.dataset.width) * document.body.clientWidth : 0;
        return { row: row ? row.offsetWidth : 0, logo: logo ? logo.getBoundingClientRect().width : 0, want };
      });
      if (!fit.row || !fit.logo || !fit.want || Math.abs(fit.row - fit.want) / fit.want > 0.01)
        return `lockup did not fit (row=${fit.row}px, logo=${fit.logo}px, want=${fit.want}px)`;
    },
  },
  { html: "og-card-mac.html", out: ["web", "mac", "og.png"], ready: "html[data-ready]", check: hasScene },
  { html: "og-card-windows.html", out: ["web", "windows", "og.png"], ready: "html[data-ready]", check: hasScene },
  { html: "og-card-linux.html", out: ["web", "linux", "og.png"], ready: "html[data-ready]", check: hasScene },
];

const page = await browser.newPage({ viewport: { width: 1200, height: 630 }, deviceScaleFactor: OUT_W / 1200 });
for (const card of CARDS) {
  await page.goto(pathToFileURL(join(root, card.html)).href, { waitUntil: "load" });
  await page.waitForSelector(card.ready, { state: "attached" });
  if (!(await page.evaluate(() => document.fonts.check("600 100px Inter"))))
    await fail(`gen-og: Inter did not load (check the @font-face path in ${card.html})`);
  const problem = await card.check(page);
  if (problem) await fail(`gen-og: ${card.html}: ${problem}`);
  const buf = await page.screenshot({ type: "png" });
  // PNG IHDR sanity check: bytes 16–23 are big-endian width, height.
  const w = buf.readUInt32BE(16), h = buf.readUInt32BE(20);
  if (w !== OUT_W || h !== OUT_H) await fail(`gen-og: ${card.html} rendered ${w}×${h}, expected ${OUT_W}×${OUT_H}`);
  writeFileSync(join(root, ...card.out), buf);
  console.log(`gen-og: wrote ${card.out.join("/")} (${OUT_W}×${OUT_H}, ${(buf.length / 1024).toFixed(0)} KB)`);
}
await browser.close();
