// Fills in the GitHub star count in the header of the homepage (web/index.html) and of the apps' pages (in web/web/,
// web/mac/, web/windows/ and web/linux/) when the site is built, so the badge stays current while visitors never contact
// GitHub: the number is part of the page itself. The Terms, Privacy, License and Changelog pages copy the homepage's header
// when web/build-pages.ts runs after this, so they show the same number.
// Vercel and GitHub run this first (`bun run build:site`). A plain `bun run build:web` leaves the
// pages alone, so local builds never change a tracked file. Run it by hand (bun run web/build-stars.ts)
// to refresh the numbers committed in the pages, which is what they show when GitHub can't be
// reached during a build. It never fails the build: any trouble keeps the number already there.
import { readFileSync, writeFileSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const REPO = "RockwellShah/filekey";
const WEB = dirname(fileURLToPath(import.meta.url));
export const PAGES = ["index.html", "web/index.html", "mac/index.html", "windows/index.html", "linux/index.html"]; // under web/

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
  let n: unknown;
  try {
    const res = await fetch(`https://api.github.com/repos/${REPO}`, {
      headers: {
        accept: "application/vnd.github+json",
        "user-agent": "filekey-build",
        // Without a key GitHub answers 60 times an hour for each address, and its own machines share theirs (.github/workflows/site.yml).
        ...(process.env.GITHUB_TOKEN && { authorization: `Bearer ${process.env.GITHUB_TOKEN}` }),
      },
      signal: AbortSignal.timeout(10_000),
    });
    if (!res.ok) throw new Error(`GitHub answered ${res.status}`);
    n = ((await res.json()) as { stargazers_count?: unknown }).stargazers_count;
  } catch (e) {
    console.warn(`stars: ${e instanceof Error ? e.message : e}; kept the numbers already in the pages`);
    return;
  }
  if (typeof n !== "number" || !Number.isSafeInteger(n) || n < 0) {
    console.warn(`stars: GitHub sent an odd count (${JSON.stringify(n)}); kept the numbers already in the pages`);
    return;
  }
  const count = n;
  // Each page on its own, so trouble with one still fills the other.
  for (const page of PAGES) {
    try {
      const path = join(WEB, page);
      const html = readFileSync(path, "utf8");
      const out = fillStars(html, count);
      if (out === null) {
        console.warn(`stars: the badge markup in web/${page} changed, so nothing was filled in there (update web/build-stars.ts)`);
        continue;
      }
      if (out !== html) writeFileSync(path, out);
      console.log(`stars: ${count} on web/${page} (${shortCount(count)})`);
    } catch (e) {
      console.warn(`stars: skipped web/${page},`, e instanceof Error ? e.message : e);
    }
  }
}

if (import.meta.main) {
  try {
    await main();
  } catch (e) {
    console.warn("stars: skipped,", e instanceof Error ? e.message : e);
  }
}
