// The site's own links: between the homepage, the apps' pages and the pages made from reference/pages/ (web/build-pages.ts),
// and from the old blog's posts, which web/_redirects sends on. A page that moves shouldn't leave one of them behind.
import { test, expect } from "bun:test";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join } from "node:path";

const root = join(import.meta.dir, "..");
const read = (file: string) => readFileSync(join(root, file), "utf8");

const markdown = readdirSync(join(root, "pages")).map((f) => "pages/" + f);
const built = [...markdown.map((f) => read(f).match(/^path: (\/\S+)$/m)![1]! + "/"), "/recovery/"];
const builtFiles = ["/recover.html", "/source.txt"];
const ignored = read(".gitignore").split("\n"); // what the build makes, so an old copy of it doesn't count as a page
/** Where the old addresses lead. Lines that end in 200 lead nowhere else. */
const redirects = read("web/_redirects").split("\n").filter((line) => /^\/.* 30\d$/.test(line)).map((line) => {
  const [source, destination] = line.split(/\s+/) as [string, string];
  return { source, destination };
});

/** A page or file that's in web/, or that the build puts there. */
function exists(link: string): boolean {
  const path = link.replace(/[?#].*$/, "");
  if (built.includes(path) || builtFiles.includes(path)) return true;
  return !ignored.includes("web" + path) && existsSync(join(root, "web", path.endsWith("/") ? path + "index.html" : path));
}

test("every link from one of our pages to another leads somewhere", () => {
  const links = ["web/index.html", "web/mac/index.html", "web/windows/index.html", "web/linux/index.html", ...markdown].flatMap((file) =>
    [...read(file).matchAll(/href="(\/[^"]*)"|\]\((\/[^)]*)\)/g)].map((m) => ({ file, link: (m[1] ?? m[2])! })));
  expect(links.length).toBeGreaterThan(50);
  expect(links.filter(({ link }) => !exists(link))).toEqual([]);
});

test("git ignores every page that the build makes", () => {
  for (const path of built) expect(ignored).toContain("web" + path);
});

test("the homepage leads to the guide to encrypting files with a passkey", () => {
  expect(built).toContain("/passkey-encryption/");
  expect(read("web/index.html")).toContain('href="/passkey-encryption/"');
});

test("old posts that the guide replaces lead to it, and the rest of the old blog to Substack", () => {
  const to = (path: string) => redirects.find((r) => new RegExp("^" + r.source.replace("*", ".*") + "$").test(path))?.destination;
  expect(to("/blog/passkey-to-encryption-key/")).toBe("/passkey-encryption/");
  expect(to("/blog/what-happens-if-you-lose-your-passkey")).toBe("/passkey-encryption/");
  expect(to("/blog/filekey-vs-wetransfer/")).toBe("https://filekey.substack.com");
  expect(to("/blog/")).toBe("https://filekey.substack.com");
  expect(redirects.filter((r) => r.destination.startsWith("/") && !exists(r.destination))).toEqual([]);
});
