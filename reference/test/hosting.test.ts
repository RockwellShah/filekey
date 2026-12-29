// Vercel reads the site's headers and redirects from vercel.json, Cloudflare from web/_headers and web/_redirects. As long as
// both are here, a change to one belongs in the other too. When the site has left Vercel, vercel.json can go, and so can the
// first test with what only that one needs.
import { test, expect } from "bun:test";
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

type Rule = { source: string; has?: { value: string }[] };
type Redirect = Rule & { destination: string; permanent: boolean };
type Headers = Rule & { headers: { key: string; value: string }[] };
/** Where a visitor is sent, or else the headers that come with the file. */
type Answer = string | Record<string, string>;

const reference = join(import.meta.dir, "..");
const read = (name: string) => readFileSync(join(reference, name), "utf8");
const lines = (name: string) => read(name).split("\n").filter((line) => line.trim() && !line.startsWith("#"));
const vercel: { redirects: Redirect[]; headers: Headers[] } = JSON.parse(read("vercel.json"));
const redirects = lines("web/_redirects").map((line) => line.split(/\s+/) as [from: string, to: string, status: string]);
/** The rules in web/_headers, each with its lines. Cloudflare goes through them in the order of their addresses, not of the file. */
const headers = lines("web/_headers").join("\n").split(/\n(?! )/).map((rule) => rule.split(/\n */) as [address: string, ...lines: string[]])
  .sort(([one], [other]) => (one < other ? -1 : 1));

/** What Vercel answers. */
function onVercel(host: string, path: string): Answer {
  const fits = ({ source, has = [] }: Rule) => new RegExp(`^${source}$`).test(path) && has.every(({ value }) => value === host);
  const away = vercel.redirects.find(fits);
  if (away) return `${away.permanent ? 308 : 307} ${away.destination}`;
  const sent: Record<string, string> = { "Cache-Control": "public, max-age=0, must-revalidate" };
  // These need no rule: the first comes from filekey.app's settings at Cloudflare, which Vercel's answers pass through, the others
  // from Vercel itself.
  if (/^\/fonts\/|\.(svg|webp|jpg|png|mp4)$/.test(path)) sent["Cache-Control"] = "public, max-age=14400, must-revalidate";
  if (path === "/mac/FileKey.dmg") sent["Content-Type"] = "application/x-apple-diskimage";
  if (path === "/source.txt") sent["Content-Type"] = "text/plain; charset=utf-8";
  for (const { key, value } of vercel.headers.filter(fits).flatMap((rule) => rule.headers)) sent[key] = value;
  return sent;
}

/** What Cloudflare answers. There, a later rule's header is added to an earlier one's, and "!" drops what's there before. */
function onCloudflare(host: string, path: string): Answer {
  const fits = (rule: string, address: string) =>
    new RegExp(`^${rule.replace(/[.+?^$()[\]{}|\\]/g, "\\$&").replaceAll("*", ".*").replace(/:[a-z]+/g, "[^/.]+")}$`).test(address);
  const away = redirects.find(([from, , status]) => status !== "200" && fits(from, path));
  if (away) return `${away[2]} ${away[1]}`;
  const sent: Record<string, string> = {};
  for (const [address, ...rule] of headers) {
    if (!fits(address, address.startsWith("/") ? path : `https://${host}${path}`)) continue;
    for (const line of rule) if (line.startsWith("! ")) delete sent[line.slice(2)];
    for (const line of rule) {
      const [, name, value] = line.match(/^([\w-]+): (.+)$/) ?? [];
      if (name) sent[name] = sent[name] ? `${sent[name]}, ${value}` : value!;
    }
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
  const asked = new Set(["/no/such/page"]);
  for (const file of readdirSync(join(reference, "web"), { recursive: true, withFileTypes: true }))
    if (file.isFile()) asked.add(join(file.parentPath, file.name).slice(join(reference, "web").length).replace(/\/index\.html$/, "/"));
  for (const { source } of [...vercel.redirects, ...vercel.headers])
    for (const address of addresses(source)) {
      expect(address).toMatch(new RegExp(`^${source}$`)); // or the comparison would miss this rule
      asked.add(address);
    }
  for (const [address] of [...redirects, ...headers]) if (address.startsWith("/")) asked.add(address.replace("*", "some/page"));
  asked.delete("/recover"); // Vercel has nothing there (see below)
  for (const host of ["filekey.app", "go.filekey.app"])
    for (const path of asked) expect({ address: host + path, gets: onCloudflare(host, path) }).toEqual({ address: host + path, gets: onVercel(host, path) });
});

test("on Cloudflare, the pages with an ending in their address keep it", () => {
  for (const page of ["/recover", "/selftest"]) expect(redirects).toContainEqual([`${page}.html`, page, "200"]);
  // They're there without it too. The recovery tool only works once it's downloaded.
  for (const address of ["/recover", "/recover.html"])
    expect(onCloudflare("filekey.app", address)).toHaveProperty("Content-Disposition", 'attachment; filename="filekey-recovery.html"');
});

test("on Cloudflare, a wrong address gets the page that says so", () => {
  expect(read("wrangler.jsonc")).toContain('"not_found_handling": "404-page"'); // Vercel shows web/404.html by itself
});

test("search engines are kept away from every address on Cloudflare but filekey.app", () => {
  for (const host of ["go.filekey.app", "try.filekey.app", "filekey.rockwellshah.workers.dev", "filekey-staging.rockwellshah.workers.dev"])
    expect(onCloudflare(host, "/web/")).toHaveProperty("X-Robots-Tag", "noindex, nofollow");
  expect(onCloudflare("filekey.app", "/web/")).not.toHaveProperty("X-Robots-Tag");
});

test("the homepage and the Mac page have a video each, from the one other address that they may load it from", () => {
  const allowed = read("web/_headers").match(/media-src (\S+);/)?.[1];
  const videos = ["web/index.html", "web/mac/index.html"].map((page) => read(page).match(/<video src="([^"]+)"/)?.[1]);
  for (const video of videos) expect(video).toStartWith(`${allowed}/`);
  expect(videos[0]).not.toBe(videos[1]!);
});
