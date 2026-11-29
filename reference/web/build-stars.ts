// Fills in the GitHub star count on the homepage (web/index.html) when the site is built, so the badge
// stays current while visitors never contact GitHub: the number is part of the page itself.
// Vercel runs this first (vercel.json: `bun run build:vercel`). A plain `bun run build:web` leaves the
// page alone, so local builds never change a tracked file. Run it by hand (bun run web/build-stars.ts)
// to refresh the number committed in index.html, which is what the page shows when GitHub can't be
// reached during a build. It never fails the build: any trouble keeps the number already there.
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const REPO = "RockwellShah/filekey";
const PAGE = join(dirname(fileURLToPath(import.meta.url)), "index.html");

// GitHub's short form (488, 1.2k, 12k), rounded down so it never shows more stars than there are.
export function shortCount(n: number): string {
  if (n < 1000) return String(n);
  const k = Math.floor(n / 100) / 10;
  return (k >= 10 ? Math.floor(k) : k) + "k";
}

// The badge's visible number and its spoken label. Null when the markup isn't exactly as expected.
export function fillStars(html: string, n: number): string | null {
  const shown = /(<span class="gh-n">)[^<]*(<\/span>)/g;
  const label = /(aria-label="FileKey on GitHub, )[\d,]+ stars?(")/g;
  if ((html.match(shown) || []).length !== 1 || (html.match(label) || []).length !== 1) return null;
  return html
    .replace(shown, `$1${shortCount(n)}$2`)
    .replace(label, `$1${n.toLocaleString("en-US")} ${n === 1 ? "star" : "stars"}$2`);
}

async function main() {
  const html = readFileSync(PAGE, "utf8");
  let n: unknown;
  try {
    const res = await fetch(`https://api.github.com/repos/${REPO}`, {
      headers: { accept: "application/vnd.github+json", "user-agent": "filekey-build" },
      signal: AbortSignal.timeout(10_000),
    });
    if (!res.ok) throw new Error(`GitHub answered ${res.status}`);
    n = ((await res.json()) as { stargazers_count?: unknown }).stargazers_count;
  } catch (e) {
    console.warn(`stars: ${e instanceof Error ? e.message : e}; kept the number already in web/index.html`);
    return;
  }
  if (typeof n !== "number" || !Number.isSafeInteger(n) || n < 0) {
    console.warn(`stars: GitHub sent an odd count (${JSON.stringify(n)}); kept the number already in web/index.html`);
    return;
  }
  const out = fillStars(html, n);
  if (out === null) {
    console.warn("stars: the badge markup in web/index.html changed, so nothing was filled in (update web/build-stars.ts)");
    return;
  }
  if (out !== html) writeFileSync(PAGE, out);
  console.log(`stars: ${n} on the homepage (${shortCount(n)})`);
}

if (import.meta.main) {
  try {
    await main();
  } catch (e) {
    console.warn("stars: skipped,", e instanceof Error ? e.message : e);
  }
}
