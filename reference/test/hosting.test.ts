// Vercel reads the site's headers and redirects from vercel.json, Cloudflare from web/_headers and web/_redirects. As long as
// both are here, a change to one belongs in the other too. When the site has left Vercel, vercel.json and this test can go.
import { test, expect } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

type Rule = { source: string; has?: { value: string }[] };
type Redirect = Rule & { destination: string; permanent: boolean };
type Headers = Rule & { headers: { key: string; value: string }[] };
/** Where a visitor is sent, or else the headers that come with the file. */
type Answer = string | Record<string, string>;

const read = (name: string) => readFileSync(join(import.meta.dir, "..", name), "utf8");
const lines = (name: string) => read(name).split("\n").filter((line) => line.trim() && !line.startsWith("#"));
const vercel: { redirects: Redirect[]; headers: Headers[] } = JSON.parse(read("vercel.json"));
const redirects = lines("web/_redirects").map((line) => line.split(/\s+/) as [from: string, to: string, status: string]);
const headers = lines("web/_headers");

/** What Vercel answers. */
function onVercel(host: string, path: string): Answer {
  const fits = ({ source, has = [] }: Rule) => new RegExp(`^${source}$`).test(path) && has.every(({ value }) => value === host);
  const away = vercel.redirects.find(fits);
  if (away) return `${away.permanent ? 308 : 307} ${away.destination}`;
  const sent: Record<string, string> = { "Cache-Control": "public, max-age=0, must-revalidate" };
  // These need no rule: the first comes from filekey.app's settings at Cloudflare, which Vercel's answers pass through, the others
  // from Vercel itself.
  if (/^\/fonts\/|\.(svg|webp|jpg|png)$/.test(path)) sent["Cache-Control"] = "public, max-age=14400, must-revalidate";
  if (path === "/mac/FileKey.dmg") sent["Content-Type"] = "application/x-apple-diskimage";
  if (path === "/source.txt") sent["Content-Type"] = "text/plain; charset=utf-8";
  for (const { key, value } of vercel.headers.filter(fits).flatMap((rule) => rule.headers)) sent[key] = value;
  return sent;
}

/** What Cloudflare answers. There, a second rule's header is added to the first one's, and "!" drops what's there. */
function onCloudflare(host: string, path: string): Answer {
  const fits = (rule: string, address: string) =>
    new RegExp(`^${rule.replace(/[.+?^$()[\]{}|\\]/g, "\\$&").replaceAll("*", ".*").replace(/:[a-z]+/g, "[^/.]+")}$`).test(address);
  const away = redirects.find(([from, , status]) => status !== "200" && fits(from, path));
  if (away) return `${away[2]} ${away[1]}`;
  const sent: Record<string, string> = {};
  let here = false;
  for (const line of headers) {
    const [, name, value] = line.match(/^ +([\w-]+): (.+)$/) ?? [];
    if (!line.startsWith(" ")) here = fits(line, line.startsWith("/") ? path : `https://${host}${path}`);
    else if (here && name) sent[name] = sent[name] ? `${sent[name]}, ${value}` : value!;
    else if (here) delete sent[line.replace(/^ +! /, "")];
  }
  return { "Cache-Control": "public, max-age=0, must-revalidate", ...sent };
}

/** Addresses that a rule in vercel.json is for: one for each way to fill in its brackets. */
function addresses(source: string): string[] {
  const [brackets, inside] = source.match(/\(([^()]*)\)/) ?? [];
  if (!brackets) return [source.replaceAll("\\", "")];
  const ways = inside === ".*" ? ["", "some/page"] : inside === "/?" ? ["", "/"] : inside!.split("|");
  return ways.flatMap((way) => addresses(source.replace(brackets, () => way)));
}

test("Cloudflare answers every address the way Vercel does", () => {
  const asked = new Set(["/", "/web/", "/no/such/page"]);
  for (const { source } of [...vercel.redirects, ...vercel.headers])
    for (const address of addresses(source)) {
      expect(address).toMatch(new RegExp(`^${source}$`)); // or the comparison would miss this rule
      asked.add(address);
    }
  for (const rule of [...redirects.map(([from]) => from), ...headers.filter((line) => line.startsWith("/"))]) asked.add(rule.replace("*", "some/page"));
  for (const host of ["filekey.app", "go.filekey.app"])
    for (const path of asked) expect({ address: host + path, gets: onCloudflare(host, path) }).toEqual({ address: host + path, gets: onVercel(host, path) });
});

test("on Cloudflare, the pages with an ending in their address keep it", () => {
  for (const page of ["/recover", "/selftest"]) expect(redirects).toContainEqual([`${page}.html`, page, "200"]);
});

test("search engines are kept away from every address on Cloudflare but filekey.app", () => {
  for (const host of ["go.filekey.app", "try.filekey.app", "filekey.rockwellshah.workers.dev", "filekey-staging.rockwellshah.workers.dev"])
    expect(onCloudflare(host, "/web/")).toHaveProperty("X-Robots-Tag", "noindex, nofollow");
  expect(onCloudflare("filekey.app", "/web/")).not.toHaveProperty("X-Robots-Tag");
});

test("the videos come from the one other address that the pages may load them from", () => {
  const allowed = read("vercel.json").match(/media-src (\S+);/)?.[1];
  for (const page of ["web/index.html", "web/mac/index.html"]) expect(read(page).match(/<video src="([^"]+)"/)?.[1]).toStartWith(`${allowed}/`);
});
