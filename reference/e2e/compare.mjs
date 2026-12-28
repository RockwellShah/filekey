// Compares what two addresses of the site send, file by file: status, headers and bytes. It only reads. For the move from Vercel
// to Cloudflare: an address switches when the copy that takes over sends the same as the one that visitors get.
//
//   bun run build:site && node e2e/compare.mjs https://go.filekey.app https://try.filekey.app      (in reference/)
//
// The build only says which addresses there are: every file of the site, every redirect and one wrong address. What is known to
// differ and does no harm is left out, each with its reason below. So whatever this prints is worth a look, and it ends with 0
// only when there's nothing.
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

const reference = join(import.meta.dirname, "..");
const sites = process.argv.slice(2);
if (sites.length !== 2) throw new Error("node compare.mjs <first address> <second address>");

/** What says more about the network than about the file. Vercel lets other websites' scripts read every file, which nothing of ours needs. */
const NOISE = /^(date|age|etag|last-modified|server|server-timing|via|nel|report-to|alt-svc|vary|connection|keep-alive|transfer-encoding|content-length|content-encoding|accept-ranges|priority|cf-.*|x-vercel-.*|x-matched-path|access-control-allow-origin)$/;

const found = new Map(); // what's worth a look, and where
const differs = (what, path) => found.set(what, [...(found.get(what) ?? []), path]);

/** The headers that count. */
function headersOf(site, path, answer) {
  const sent = Object.fromEntries([...answer.headers].filter(([name]) => !NOISE.test(name)));
  // A redirect counts for where it leads. Browsers don't use the rest of it.
  if (answer.status >= 300 && answer.status < 400) return { location: new URL(sent.location, site + path).href.replace(site, "") };
  // Search engines get filekey.app and nothing else.
  if (/noindex/.test(sent["x-robots-tag"]) === (site === "https://filekey.app")) differs(`x-robots-tag: ${sent["x-robots-tag"] ?? "none"}, from ${site}`, path);
  delete sent["x-robots-tag"];
  // Vercel has the old name for scripts. Cloudflare doesn't say which text encoding a file has: the pages do, the source can't.
  sent["content-type"] = sent["content-type"]?.replace("application/javascript", "text/javascript");
  if (path !== "/source.txt") sent["content-type"] = sent["content-type"]?.replace(/; ?charset=utf-8/i, "");
  // Cloudflare keeps images from Vercel with the rules of an older release. They only count for pages and scripts.
  if (!/^text\/(html|javascript)$/.test(sent["content-type"])) delete sent["content-security-policy"];
  // Vercel says "inline" to every file, which is what browsers do anyway.
  if (sent["content-disposition"]?.startsWith("inline")) delete sent["content-disposition"];
  // Cloudflare adds its own lines to this one, and its own time to keep it.
  if (path === "/robots.txt") delete sent["cache-control"];
  return sent;
}

/**
 * A page without what others put into it on the way: Cloudflare hides mail addresses when Vercel has the site, and Vercel adds
 * its toolbar on go. The number of GitHub stars is from the minute of each build, so it doesn't count either. /source.txt has
 * it too.
 */
function asWritten(page) {
  const plain = (hex) => Buffer.from(hex, "hex").subarray(1).map((byte) => byte ^ parseInt(hex.slice(0, 2), 16)).toString();
  return page
    .replace(/\/cdn-cgi\/l\/email-protection#([0-9a-f]+)/g, (_, hex) => `mailto:${plain(hex)}`)
    .replace(/<(?:span|a)[^>]* data-cfemail="([0-9a-f]+)"[^>]*>.*?<\/(?:span|a)>/g, (_, hex) => plain(hex))
    .replace(/<script[^>]* src="(?:\/cdn-cgi\/scripts\/|https:\/\/vercel\.live\/)[^"]*"[^>]*><\/script>/g, "")
    .replace(/<!--\/?email_off-->/g, "")
    .replace(/(<span class="gh-n">|aria-label="FileKey on GitHub, )[\d.,k]+( stars?)?/g, "$1");
}

/** Every address that a redirect is for: one for each way to fill in its brackets. */
function ways(source) {
  const [brackets, inside] = source.match(/\(([^()]*)\)/) ?? [];
  if (!brackets) return [source.replaceAll("\\", "")];
  const filled = inside === ".*" ? ["some/page"] : inside === "/?" ? ["", "/"] : inside.split("|");
  return filled.flatMap((way) => ways(source.replace(brackets, () => way)));
}

const files = readdirSync(join(reference, "web"), { recursive: true, withFileTypes: true })
  .filter((file) => file.isFile())
  .map((file) => join(file.parentPath, file.name).slice(join(reference, "web").length))
  .filter((path) => !["/_headers", "/_redirects", "/404.html"].includes(path))
  .map((path) => path.replace(/\/index\.html$/, "/"));
const { redirects } = JSON.parse(readFileSync(join(reference, "vercel.json"), "utf8"));
/** The addresses, and the status that each has to answer with: a fault that both copies share would make no difference. */
const expected = new Map([
  ...files.map((path) => [path, 200]),
  ...redirects.flatMap(({ source, permanent }) => ways(source).map((path) => [path, permanent ? 308 : 307])),
  ["/no-such-page", 404],
]);

async function get(site, path, again = 2) {
  let answer, body;
  try {
    answer = await fetch(site + path, { redirect: "manual", signal: AbortSignal.timeout(60_000) });
    if (answer.status >= 500 && again) throw new Error(`${answer.status}`);
    body = Buffer.from(await answer.arrayBuffer());
  } catch (error) {
    if (!again) return { status: String(error.cause?.code ?? error.message) };
    await new Promise((done) => setTimeout(done, 1_000));
    return get(site, path, again - 1);
  }
  const headers = headersOf(site, path, answer);
  if (/^text\/(html|plain)/.test(headers["content-type"])) body = Buffer.from(asWritten(body.toString()));
  return { status: answer.status, headers, body };
}

const queue = [...expected.keys()].sort();
await Promise.all(Array.from({ length: 6 }, async () => {
  for (let path; (path = queue.shift()); ) {
    const [one, two] = await Promise.all(sites.map((site) => get(site, path)));
    if (one.status !== two.status) { differs(`status: ${one.status} and ${two.status}`, path); continue; }
    if (one.status !== expected.get(path)) { differs(`status: ${one.status} from both, not ${expected.get(path)}`, path); continue; }
    if (!one.headers.location && !one.body.equals(two.body)) differs("content", path);
    for (const name of new Set([...Object.keys(one.headers), ...Object.keys(two.headers)]))
      if (one.headers[name] !== two.headers[name]) differs(`${name}: ${one.headers[name] ?? "none"}\n${" ".repeat(name.length + 4)}${two.headers[name] ?? "none"}`, path);
  }
}));

const different = new Set([...found.values()].flat());
console.log(`${expected.size} addresses, ${expected.size - different.size} the same at ${sites.join(" and ")}`);
for (const [what, paths] of found) {
  const where = [...new Set(paths)].sort();
  console.log(`\n  ${what}\n    at ${where.length === expected.size ? "every address" : where.length > 8 ? `${where.slice(0, 8).join(", ")} and ${where.length - 8} more` : where.join(", ")}`);
}
process.exit(different.size ? 1 : 0);
