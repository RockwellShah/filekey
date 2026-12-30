// Every file of v1.filekey.app, from two places: is it the same? Written for its move from Vercel to Cloudflare in December 2026.
//
//   node v1-files.mjs https://v1.filekey.app https://filekey-v1.<account's name>.workers.dev
//   node v1-files.mjs https://v1.filekey.app                                       only against the list below
//
// Prints what differs, and ends with 1 if a file isn't the one in the list, or if a header that matters isn't there.
import { createHash } from "node:crypto";

const places = process.argv.slice(2).map((a) => a.replace(/\/+$/, ""));
if (!places.length) throw new Error("node v1-files.mjs <address> [another address]");

const page = "3d6f9a1e713ba51e22f17efaefbf3dc347389c30800dabcd42a6b70d18e938f0", hours = "public, max-age=14400, must-revalidate";
/** What v1.filekey.app had on December 29, 2026: address, SHA-256, kind, and how long browsers keep it. */
const files = [
  ["/", page, "text/html; charset=utf-8", "public, max-age=0, must-revalidate"],
  ["/?pub=0", page, "text/html; charset=utf-8", "public, max-age=0, must-revalidate"],
  ["/index.html", page, "text/html; charset=utf-8", "public, max-age=0, must-revalidate"],
  ["/sw.js", "747b8b37490ee12cc311257eb541b4b5e7ae182f50235573a8d34fa9aa823aca", /javascript/, ""],
  ["/manifest.json", "9d1aa827b49c085dc2fa9bcd873199c8603e61d8a0ce582329fa4e3bcc5e3ae9", /^application\/json/, ""],
  ["/logo.svg", "f5baf1d9c2bf3341528b0bd6444ed9fc6ced7aade9fb08012eae0f9c957a79db", "image/svg+xml", hours],
  ["/imgs/main_card.png", "da419d696af7cdaeadb0690e1a4129264bb2d24699c575a2021b7c83714a3718", "image/png", hours],
  ["/fonts/inter_variable.ttf", "66b463921eb49aeb981e3138f679407345ec19becec56b3236b6bdde20e975b5", "font/ttf", hours],
  ["/source.txt", "1ffa44abfd51c7ce5f88e31b6ee06440a7042f814721ed10adfcb9e221be91de", "text/plain; charset=utf-8", ""],
];
/** What goes along with every file. */
const always = {
  "strict-transport-security": "max-age=63072000; includeSubDomains; preload",
  "x-content-type-options": "nosniff",
  "referrer-policy": "no-referrer",
  "x-frame-options": "DENY",
  "permissions-policy": "publickey-credentials-get=(self), publickey-credentials-create=(self), camera=(), microphone=(), geolocation=(), payment=()",
};
/** Only to look at. Some never were there. */
const others = ["/index", "/robots.txt", "/favicon.ico", "/nothing-here", "/fonts/", "/imgs", "/_headers", "/_redirects", "/README.md", "/LICENSE", "/.well-known/webauthn", "/.well-known/apple-app-site-association"];
const names = ["server", "content-type", "cache-control", "content-encoding", "location", "x-robots-tag", "content-security-policy", "access-control-allow-origin", "vary", "accept-ranges", ...Object.keys(always)];

async function get(address, more = {}) {
  const answer = await fetch(address, { redirect: "manual", signal: AbortSignal.timeout(60_000), ...more });
  const bytes = Buffer.from(await answer.arrayBuffer());
  return { status: answer.status, bytes: bytes.length, hash: createHash("sha256").update(bytes).digest("hex"), headers: answer.headers, start: bytes.subarray(0, 90).toString("latin1").replace(/\s+/g, " ") };
}
const right = (is, should) => should === "" || (should instanceof RegExp ? should.test(is ?? "") : is === should);
let wrong = 0;
const complain = (what) => { wrong++; console.log(`  WRONG  ${what}`); };

for (const [path, hash, kind, kept] of files) {
  const got = await Promise.all(places.map((p) => get(p + path)));
  console.log(`${path}  ${got.map((g) => `${g.status}, ${g.bytes} bytes, ${g.hash.slice(0, 8)}…`).join("  |  ")}`);
  for (const [i, g] of got.entries()) {
    if (g.status !== 200) complain(`${places[i]}${path}: ${g.status}`);
    if (g.hash !== hash) complain(`${places[i]}${path}: not the file in the list (${g.hash})`);
    if (!right(g.headers.get("content-type"), kind)) complain(`${places[i]}${path}: content-type ${g.headers.get("content-type")} instead of ${kind}`);
    if (!right(g.headers.get("cache-control"), kept)) complain(`${places[i]}${path}: cache-control ${g.headers.get("cache-control")} instead of ${kept}`);
    for (const [name, value] of Object.entries(always)) if (g.headers.get(name) !== value) complain(`${places[i]}${path}: ${name}: ${g.headers.get(name)}`);
  }
  if (got.length > 1) for (const name of names) { const [a, b] = got.map((g) => g.headers.get(name)); if (a !== b) console.log(`  ${name}: ${a}  |  ${b}`); }
}

console.log("\nOnly to look at:");
for (const path of others) {
  const got = await Promise.all(places.map((p) => get(p + path)));
  console.log(`${path}  ${got.map((g) => `${g.status}${g.headers.get("location") ? ` to ${g.headers.get("location")}` : ""}, ${g.headers.get("content-type")}, ${g.bytes} bytes: ${JSON.stringify(g.start)}`).join("  |  ")}`);
}
for (const [i, place] of places.entries()) {
  const tag = (await get(`${place}/`)).headers.get("etag"), again = await get(`${place}/`, { headers: { "if-none-match": tag } }), head = await get(`${place}/`, { method: "HEAD" });
  console.log(`${place}/: asked again with its ETag: ${again.status}, only the headers: ${head.status}`);
  const all = [...(await get(`${place}/`)).headers].map(([n]) => n).filter((n) => !names.includes(n)).join(", ");
  console.log(`  other headers: ${all}`);
  const plain = await get(`${place.replace(/^https:/, "http:")}/index.html?a=b`).catch((e) => ({ status: String(e.cause ?? e), headers: new Headers() }));
  console.log(`  over http: ${plain.status} ${plain.headers.get("location") ?? ""}`);
}
console.log(wrong ? `\n${wrong} WRONG` : "\nALL OK: every file is the one in the list, with the headers that matter");
process.exit(wrong ? 1 : 0);
