// Builds the site's Terms, Privacy and License pages from the Markdown in reference/pages/, and its Changelog from
// web/version.json, into web/<path>/index.html, plus web/sitemap.xml, and checks that web/version.json has release notes.
// Zero runtime JS on the pages except /blog.js (the site's theme switch). Hand-rolled Markdown
// (no deps): we write every page, so the supported subset is enough.
// Run: bun run web/build-pages.ts  (also invoked by build:web)
// The guide to encrypting files with a passkey (pages/passkey-encryption.md) is one of those pages too, for people who
// look that up. It has a button under its title.
// And /recovery/, which "Decrypt with Recovery Code…" in the app's menu opens: the recovery tool (recover.ts) in the site's
// look.
import { readFileSync, writeFileSync, mkdirSync, readdirSync } from "node:fs";
import { fileURLToPath } from "node:url";
import { dirname, join } from "node:path";

const webDir = dirname(fileURLToPath(import.meta.url));
const pagesSrc = join(webDir, "..", "pages");
const SITE = "https://filekey.app";

const INFO = '<svg viewBox="0 0 24 24" width="16" height="16" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" aria-hidden="true"><circle cx="12" cy="12" r="9"/><path d="M12 8h.01M12 11v5"/></svg>';

function esc(s: string): string {
  return s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
}
// Inline formatting. Split on backtick-delimited code spans (capturing group -> odd
// indices hold code content), so links/bold never reach inside code. No placeholders.
function inline(text: string): string {
  const parts = text.split(/`([^`]+)`/);
  let out = "";
  for (let k = 0; k < parts.length; k++) {
    if (k % 2 === 1) { out += '<code class="md-code">' + esc(parts[k]) + "</code>"; continue; }
    let t = esc(parts[k]);
    t = t.replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (_m, label, url) => '<a href="' + url.replace(/"/g, "&quot;") + '">' + label + "</a>");
    t = t.replace(/\*\*([^*]+)\*\*/g, "<strong>$1</strong>");
    out += t;
  }
  return out;
}
function isBlockStart(l: string): boolean { return /^(#{2,3}\s|```|>\s?|---+\s*$|[-*]\s+|\d+\.\s+|\|)/.test(l); }
function splitRow(l: string): string[] { return l.trim().replace(/^\|/, "").replace(/\|$/, "").split("|").map((s) => s.trim()); }

function mdToHtml(md: string): string {
  const lines = md.replace(/\r\n/g, "\n").split("\n");
  const out: string[] = [];
  let i = 0;
  while (i < lines.length) {
    const line = lines[i];
    if (/^\s*$/.test(line)) { i++; continue; }
    if (/^```/.test(line)) {
      i++; const buf: string[] = [];
      while (i < lines.length && !/^```/.test(lines[i])) { buf.push(lines[i]); i++; }
      i++; out.push('<pre class="md-pre"><code>' + esc(buf.join("\n")) + "</code></pre>"); continue;
    }
    const h = line.match(/^(#{2,3})\s+(.*)$/);
    if (h) { const lvl = h[1].length; out.push("<h" + lvl + ">" + inline(h[2].trim()) + "</h" + lvl + ">"); i++; continue; }
    if (/^---+\s*$/.test(line)) { out.push("<hr>"); i++; continue; }
    if (/^>\s?/.test(line)) {
      const buf: string[] = [];
      while (i < lines.length && /^>\s?/.test(lines[i])) { buf.push(lines[i].replace(/^>\s?/, "")); i++; }
      out.push('<div class="md-note"><span class="md-note-ic">' + INFO + "</span><div>" + mdToHtml(buf.join("\n")) + "</div></div>"); continue;
    }
    if (/^\|.*\|\s*$/.test(line) && i + 1 < lines.length && /^\|[\s:|-]+\|\s*$/.test(lines[i + 1])) {
      const header = splitRow(line); i += 2; const rows: string[][] = [];
      while (i < lines.length && /^\|.*\|\s*$/.test(lines[i])) { rows.push(splitRow(lines[i])); i++; }
      const thead = "<thead><tr>" + header.map((c) => "<th>" + inline(c) + "</th>").join("") + "</tr></thead>";
      const tbody = "<tbody>" + rows.map((r) => "<tr>" + r.map((c) => "<td>" + inline(c) + "</td>").join("") + "</tr>").join("") + "</tbody>";
      out.push('<div class="md-table-wrap"><table class="md-table">' + thead + tbody + "</table></div>"); continue;
    }
    if (/^[-*]\s+/.test(line)) {
      const items: string[] = [];
      while (i < lines.length && /^[-*]\s+/.test(lines[i])) { items.push(inline(lines[i].replace(/^[-*]\s+/, ""))); i++; }
      out.push('<ul class="md-ul">' + items.map((it) => "<li>" + it + "</li>").join("") + "</ul>"); continue;
    }
    if (/^\d+\.\s+/.test(line)) {
      const items: string[] = [];
      while (i < lines.length && /^\d+\.\s+/.test(lines[i])) { items.push(inline(lines[i].replace(/^\d+\.\s+/, ""))); i++; }
      out.push('<ol class="md-ol">' + items.map((it) => "<li>" + it + "</li>").join("") + "</ol>"); continue;
    }
    // Consume the current line unconditionally so the loop always advances. A line
    // that starts with "|" but isn't a valid table is a block-start with no handler;
    // without this seed, i would never advance and the build would hang.
    const buf: string[] = [lines[i]]; i++;
    while (i < lines.length && !/^\s*$/.test(lines[i]) && !isBlockStart(lines[i])) { buf.push(lines[i]); i++; }
    out.push("<p>" + inline(buf.join(" ")) + "</p>");
  }
  return out.join("\n");
}

function parse(raw: string): { meta: Record<string, string>; body: string } {
  const m = raw.match(/^---\n([\s\S]*?)\n---\n?([\s\S]*)$/);
  if (!m) return { meta: {}, body: raw };
  const meta: Record<string, string> = {};
  for (const line of m[1].split("\n")) {
    const mm = line.match(/^([a-zA-Z0-9_]+):\s*(.*)$/);
    if (!mm) continue;
    let v = mm[2].trim();
    if (v.length >= 2 && ((v[0] === '"' && v.endsWith('"')) || (v[0] === "'" && v.endsWith("'")))) v = v.slice(1, -1);
    meta[mm[1]] = v;
  }
  return { meta, body: m[2] };
}
// Reduce a frontmatter slug/path segment to a safe clean-URL token: lowercase
// alphanumerics and hyphens only. Neutralizes "../", quotes, and anything else
// that could escape the output directory or inject into href/XML/sitemap.
function slugify(s: string): string { return s.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "") || "post"; }

type Page = { title: string; description: string; path: string; html: string; button?: string };

// ---- The site's look, taken from the homepage on every build ----
// The pages wear the homepage's styles, header and footer, read from web/index.html each time they're built,
// so they can't drift from the rest of the site. On Vercel, build-stars.ts runs first, so the header's GitHub
// star count matches the homepage's.
const home = readFileSync(join(webDir, "index.html"), "utf8");
function fromHome(start: string, end: string, what: string): string {
  const i = home.indexOf(start), j = home.indexOf(end, i);
  if (i < 0 || j < 0) { console.error("build-pages: can't find the homepage's " + what + " in web/index.html"); process.exit(1); }
  return home.slice(i, j + end.length);
}
const HOME_CSS = fromHome("<style>", "</style>", "styles").slice("<style>".length, -"</style>".length);
// The skip link and header. Links to a spot on the homepage get the homepage's address in front, and the comments go.
const HEADER = fromHome('<a class="skip"', "</header>", "header")
  .replace(/[ \t]*<!--[\s\S]*?-->\n?/g, "")
  .replace(/href="#(?!main")/g, 'href="/#');
const FOOTER = fromHome('<footer class="ft">', "</footer>", "footer");

// What the pages add to the homepage's styles: the title on the left, held in view, and the text on the right,
// laid out like the homepage's FAQ, with its text styles.
const PAGE_CSS = `
/* ---- Terms, Privacy, License, Changelog (web/build-pages.ts) ---- */
.legal{display:grid;grid-template-columns:minmax(0,5fr) minmax(0,7fr);gap:clamp(32px,7vw,104px);align-items:start;padding-top:clamp(56px,10vh,112px);}
.legal-side{position:sticky;top:104px;}
.legal-side .btn{margin-top:26px;}
.legal h1{margin:0;font-size:clamp(1.8rem,1.25rem + 2.1vw,2.85rem);line-height:1.08;letter-spacing:-.035em;font-weight:600;text-wrap:balance;}
.md-body{max-width:40em;font-size:15.5px;line-height:1.6;color:var(--text);}
.md-body p{margin:0 0 18px;text-wrap:pretty;}
.md-body>:first-child{margin-top:0;}
.md-body h2{margin:36px 0 10px;font-size:19px;font-weight:600;line-height:1.3;letter-spacing:-.01em;color:var(--ink);}
.md-body h2 small{margin-left:10px;font-size:14px;font-weight:400;letter-spacing:0;color:var(--muted);}
.md-body h3{margin:28px 0 8px;font-size:16.5px;font-weight:600;line-height:1.35;color:var(--ink);}
.md-body ul,.md-body ol{margin:0 0 18px;padding-left:22px;}
.md-body li{margin-bottom:8px;}
.md-body strong{font-weight:600;color:var(--ink);}
.md-body hr{margin:28px 0;border:none;border-top:1px solid var(--border);}
.md-code{font-family:ui-monospace,SFMono-Regular,Menlo,monospace;font-size:.92em;background:var(--surface);padding:1px 6px;border-radius:5px;color:var(--ink);}
.md-pre{margin:0 0 18px;padding:12px 14px;border-radius:10px;background:var(--surface);overflow-x:auto;font:13.5px/1.5 ui-monospace,SFMono-Regular,Menlo,monospace;color:var(--ink);}
.md-pre code{font:inherit;}
.md-table-wrap{margin:6px 0 18px;overflow-x:auto;}
.md-table{width:100%;border:1px solid var(--border);border-radius:10px;border-spacing:0;font-size:14px;}
.md-table th{padding:9px 14px;border-bottom:1px solid var(--border);background:var(--surface);text-align:left;font-size:12.5px;font-weight:600;color:var(--muted);}
.md-table td{padding:10px 14px;border-bottom:1px solid var(--border);vertical-align:top;}
.md-table tr:last-child td{border-bottom:none;}
.md-note{display:flex;gap:11px;margin:0 0 20px;padding:14px 16px;border-left:3px solid var(--accent);background:var(--surface);}
.md-note-ic{flex:none;display:inline-flex;margin-top:1px;color:var(--accent);}
.md-note p:last-child{margin-bottom:0;}
@media (max-width:880px){
	.legal{grid-template-columns:minmax(0,1fr);gap:24px;}
	.legal-side{position:static;}
}
`;

function layout(o: { title: string; description: string; canonical: string; path: string; main: string; cls?: string; css?: string; script?: string }): string {
  return '<!doctype html>\n<html lang="en">\n<head>\n<meta charset="utf-8">\n<meta name="viewport" content="width=device-width, initial-scale=1">\n' +
    "<title>" + esc(o.title) + "</title>\n" +
    '<meta name="description" content="' + esc(o.description) + '">\n' +
    '<link rel="canonical" href="' + o.canonical + '">\n' +
    '<link rel="icon" href="/favicon.ico" sizes="16x16 32x32 48x48">\n' +
    '<link rel="icon" href="/logo.svg" type="image/svg+xml">\n' +
    '<link rel="apple-touch-icon" href="/apple-touch-icon.png">\n' +
    '<meta name="theme-color" content="#ffffff" media="(prefers-color-scheme: light)">\n' +
    '<meta name="theme-color" content="#0c0c0e" media="(prefers-color-scheme: dark)">\n' +
    '<meta property="og:type" content="website">\n' +
    '<meta property="og:site_name" content="FileKey">\n' +
    '<meta property="og:title" content="' + esc(o.title) + '">\n' +
    '<meta property="og:description" content="' + esc(o.description) + '">\n' +
    '<meta property="og:url" content="' + o.canonical + '">\n' +
    '<meta property="og:image" content="' + SITE + '/og.png">\n' +
    '<meta name="twitter:card" content="summary_large_image">\n' +
    '<meta name="twitter:title" content="' + esc(o.title) + '">\n' +
    '<meta name="twitter:description" content="' + esc(o.description) + '">\n' +
    '<meta name="twitter:image" content="' + SITE + '/og.png">\n' +
    '<link rel="preload" href="/fonts/inter.woff2" as="font" type="font/woff2" crossorigin>\n' +
    '<script src="/blog.js"></script>\n' + (o.script ? '<script type="module" src="' + o.script + '"></script>\n' : "") +
    "<style>" + HOME_CSS + PAGE_CSS + (o.css ?? "") + "</style>\n" +
    "</head>\n<body>\n" + HEADER + '\n\n<main id="main" class="legal wrap' + (o.cls ? " " + o.cls : "") + '">\n' + o.main + "\n</main>\n\n" +
    FOOTER.replace('<a href="' + o.path + '/">', '<a href="' + o.path + '/" aria-current="page">') + "\n</body>\n</html>\n";
}

function write(path: string, html: string) { mkdirSync(dirname(path), { recursive: true }); writeFileSync(path, html); }

// ---- Release notes check ----
// version.json is the single source for release notes: the Changelog page below is made from it, and the app reads its
// current version to say that there's a new one. The build FAILS if the current version has no notes, so a release can never ship
// without them.
let versionManifest: { current?: string; releases?: Record<string, { date?: string; notes?: string[] }> };
try {
  versionManifest = JSON.parse(readFileSync(join(webDir, "version.json"), "utf8"));
} catch (e) {
  console.error("build-pages: cannot read/parse web/version.json - " + (e as Error).message);
  process.exit(1);
}
const curVer = versionManifest.current;
const curNotes = (curVer ? versionManifest.releases?.[curVer]?.notes ?? [] : []).filter(Boolean);
if (!curVer || curNotes.length === 0) {
  console.error('build-pages: version.json "current" (' + (curVer ?? "unset") + ') has no release notes. Every release needs a changelog - add releases["' + curVer + '"].notes before shipping.');
  process.exit(1);
}

// ---- Pages (privacy, terms, license): each Markdown file names its own path ----
const pages: Page[] = [];
for (const f of readdirSync(pagesSrc).filter((f) => f.endsWith(".md")).sort()) {
  const { meta, body } = parse(readFileSync(join(pagesSrc, f), "utf8"));
  if (!meta.path) { console.error("build-pages: pages/" + f + " has no path in its front matter"); process.exit(1); }
  const safePath = "/" + meta.path.replace(/^\/+/, "").split("/").map(slugify).filter(Boolean).join("/");
  pages.push({ title: meta.title || "", description: meta.description || "", path: safePath, html: mdToHtml(body), button: meta.button });
}
// The web app's release notes, newest first. The app links to them after an update.
const releases = Object.entries(versionManifest.releases ?? {})
  .map(([version, { date = "", notes = [] }]) => ({ version, date, notes: notes.filter(Boolean) }))
  .sort((a, b) => b.date.localeCompare(a.date));
const when = (date: string) => new Date(date).toLocaleDateString("en-US", { month: "short", day: "numeric", year: "numeric", timeZone: "UTC" });
pages.push({
  title: "Changelog",
  description: "What's new in the FileKey web app, version by version.",
  path: "/changelog",
  html: releases.map(({ version, date, notes }) =>
    "<h2>" + esc(version) + (date ? " <small>" + when(date) + "</small>" : "") + '</h2>\n<ul class="md-ul">' + notes.map((n) => "<li>" + esc(n) + "</li>").join("") + "</ul>").join("\n"),
});
for (const pg of pages) {
  const button = pg.button ? inline(pg.button).replace("<a ", '<a class="btn btn-primary" ') + "\n" : ""; // [Label](/address/)
  const main = '<div class="legal-side">\n<h1>' + esc(pg.title) + "</h1>\n" + button + '</div>\n<div class="md-body">\n' + pg.html + "\n</div>";
  write(join(webDir, pg.path.replace(/^\//, ""), "index.html"), layout({ title: pg.title + " \u00b7 FileKey", description: pg.description, canonical: SITE + pg.path + "/", path: pg.path, main }));
}

// ---- For whoever has a recovery code, and no passkey ----
// The fields are the ones that recover.ts makes for the file that people keep (/recover.html), in the site's look.
write(join(webDir, "recovery", "index.html"), layout({
  title: "Decrypt with your recovery code \u00b7 FileKey",
  description: "Open your FileKey files with your 24-word recovery code, without your passkey. Everything happens on your device.",
  canonical: SITE + "/recovery/",
  path: "/recovery",
  script: "/dist/recover.js",
  css: `
/* ---- /recovery/ ---- */
.legal.rec{display:block;max-width:640px;padding-top:clamp(36px,9vh,96px);font-size:16px;line-height:1.55;color:var(--text);}
.rec h1,.rec h1+p{text-align:center;}
.rec h1{color:var(--ink);}
.rec h1+p{margin:14px 0 0;}
.rec label{display:block;margin:26px 0 8px;font-size:15px;line-height:1.4;font-weight:600;color:var(--ink);}
.rec textarea,.rec #drop{display:block;width:100%;margin:0;border-radius:16px;font:inherit;color:var(--ink);background:transparent;}
.rec textarea{min-height:108px;padding:14px 54px 14px 16px;border:1px solid var(--border-strong);resize:vertical;field-sizing:content;}
.rec textarea::placeholder{color:var(--muted);opacity:1;}
.rec .field{position:relative;}
.rec #eye{position:absolute;top:5px;right:5px;}
.rec #eye,.rec #files_list button{width:44px;height:44px;padding:0;border:0;border-radius:12px;background:none;color:var(--muted);cursor:pointer;-webkit-tap-highlight-color:transparent;}
.rec #eye svg,.rec #files_list svg{display:block;margin:auto;}
@media (hover:hover){.rec #eye:hover,.rec #files_list button:hover{color:var(--ink);}}
.rec #drop{min-height:80px;padding:16px;border:2px dashed var(--ant);color:var(--link);font-weight:500;cursor:pointer;}
.rec #drop.over{background:var(--lift);}
@media (hover:hover){.rec #drop:hover{background:var(--lift);}}
.rec .by-touch{display:none;}
@media (pointer:coarse){.rec .by-touch{display:inline;}.rec .by-mouse{display:none;}}
.rec #files_list{margin:10px 0 0;padding:0;list-style:none;}
.rec #files_list li{display:flex;align-items:center;gap:10px;}
.rec #files_list span{flex:1;min-width:0;padding:3px 0;overflow-wrap:anywhere;}
.rec #files_list button{flex:none;height:32px;margin-right:5px;}
@media (pointer:coarse){.rec #files_list button{height:44px;}}
.rec #go{width:100%;justify-content:center;margin-top:22px;padding:18px 20px;border-radius:14px;font-size:16px;font-variant-numeric:tabular-nums;}
.rec #go:disabled{opacity:.6;cursor:default;transform:none;box-shadow:none;}
.rec #msg{margin:14px 0 0;text-align:center;overflow-wrap:anywhere;}
.rec #out{display:grid;gap:10px;margin-top:22px;}
.rec #msg,.rec #out{scroll-margin-bottom:24px;}
.rec .res{display:flex;align-items:center;gap:14px;padding:14px 16px;border-radius:14px;background:var(--surface);}
.rec .res .name{flex:1;min-width:0;overflow-wrap:anywhere;}
.rec .res b{font-weight:600;color:var(--ink);}
.rec .res a{margin:-12px;padding:12px;font-weight:600;}
.rec #msg,.rec .res.err{color:var(--bad);}
:root{--bad:#c4202f;}
@media (prefers-color-scheme:dark){:root:not([data-theme]){--bad:#ff99a4;}}
:root[data-theme="dark"]{--bad:#ff99a4;}
`,
  cls: "rec",
  main: `<h1>Decrypt with your recovery code</h1>
<p>No passkey needed. Everything happens on this device.</p>
<noscript><p>This page needs JavaScript.</p></noscript>
<label for="rec">Your recovery code</label>
<div class="field"><textarea id="rec" rows="3" placeholder="Your 24 words" spellcheck="false" autocapitalize="off" autocorrect="off" autocomplete="off"></textarea><button id="eye" type="button"></button></div>
<label for="drop">Your .filekey files</label>
<button id="drop" type="button"><span class="by-mouse">Drop files here, or click to choose</span><span class="by-touch">Choose Files</span></button>
<input id="picker" type="file" multiple hidden>
<ul id="files_list"></ul>
<button class="btn btn-primary" id="go" type="button">Decrypt</button>
<p id="msg" role="alert" hidden></p>
<div id="out" aria-live="polite"></div>`,
}));

// ---- For an address that has no page ----
// Vercel takes this file by itself, Cloudflare because wrangler.jsonc says so.
write(join(webDir, "404.html"), layout({
  title: "Page not found \u00b7 FileKey",
  description: "This address has no page.",
  canonical: SITE + "/",
  path: "/404",
  main: '<h1>Page not found</h1>\n<div class="md-body">\n' +
    mdToHtml("The page may have moved, or there's a typo in the address. Go to the [homepage](/), or [use FileKey in your browser](/web/).") + "\n</div>",
}));

// ---- sitemap.xml ----
const locs = [SITE + "/", SITE + "/web/", SITE + "/mac/", SITE + "/windows/", SITE + "/linux/", ...pages.map((pg) => SITE + pg.path + "/")];
const sitemap = '<?xml version="1.0" encoding="UTF-8"?>\n<urlset xmlns="http://www.sitemaps.org/schemas/sitemap/0.9">\n' +
  locs.map((loc) => "  <url><loc>" + loc + "</loc></url>").join("\n") + "\n</urlset>\n";
writeFileSync(join(webDir, "sitemap.xml"), sitemap);

console.log("wrote " + pages.length + " pages (" + pages.map((pg) => pg.path).join(" ") + ") + sitemap.xml");
