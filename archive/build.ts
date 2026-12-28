// Puts together site/, everything that v113.filekey.app serves: the web app 1.13.2, without filekey.app's other pages.
// In reference/: bun install --frozen-lockfile && bun run build:web && bun ../archive/build.ts
import { createHash } from "node:crypto";
import { cpSync, readFileSync, rmSync } from "node:fs";
import { join } from "node:path";

const web = join(import.meta.dir, "../reference/web");
const site = join(import.meta.dir, "site");

/** What does the work, byte for byte as filekey.app had it on 2026-12-28. Another version of Bun would write it differently. */
const SAME_AS_LIVE = {
  "dist/app.js": "f4838cbadcfd707ba200fe0cd8a288b3b1998be0213ddef8a88fd9a94669b08e",
  "dist/worker.js": "4d7905c43bfef52f4fd1c0c4c955930b83760004e81a04eb56a6fa8e3b31a78c",
  "recover.html": "b2151b69e36ce7d792c3d676a3881515298d4b337f5b8f6b41fe3ec5a0511187",
};
for (const [file, live] of Object.entries(SAME_AS_LIVE))
  if (createHash("sha256").update(readFileSync(join(web, file))).digest("hex") !== live)
    throw new Error(`${file} isn't the one that filekey.app had. Bun is ${Bun.version}, it was built with 1.3.14.`);

const FILES = [
  ...Object.keys(SAME_AS_LIVE), "version.json", "source.txt",
  "web/index.html", "older.js", "sw.js", "manifest.json", "404.html", "robots.txt", "_headers", "_redirects",
  "fonts/inter.woff2", "logo.svg", "icon.svg", "icon-192.png", "icon-512.png", "apple-touch-icon.png", "favicon.ico",
];
rmSync(site, { recursive: true, force: true });
for (const file of FILES) cpSync(join(web, file), join(site, file));
console.log(`${FILES.length} files in archive/site`);
