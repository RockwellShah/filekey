// The homepage offers each visitor the download for their system: web/home.js recognizes Windows and Linux before the
// page is drawn, and web/index.html has a button and a picture for each. Everyone else gets what's for the Mac.
import { test, expect } from "bun:test";
import { existsSync, readFileSync } from "node:fs";
import { join } from "node:path";

const web = join(import.meta.dir, "../web");
const read = (file: string) => readFileSync(join(web, file), "utf8");
const home = read("index.html");
const script = read("home.js");

const CHROME = "(KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36";
const SAFARI = "(KHTML, like Gecko) Version/26.1 Safari/605.1.15";

/** Runs home.js for a visitor, and gives the system it puts on <html> for the styles (null: none, so the Mac's). */
function systemOf(userAgent: string, { touch = false } = {}): string | null {
  let system: string | null = null;
  const window = {
    navigator: { userAgent },
    location: { hash: "", search: "", replace() {} },
    matchMedia: (query: string) => ({ matches: query === "(pointer: coarse)" && touch }),
  };
  const document = {
    documentElement: { setAttribute(name: string, value: string) { if (name === "data-os") system = value; } },
    addEventListener() {},
  };
  new Function("window", "document", script)(window, document);
  return system;
}

test("Windows visitors get the Windows app", () => {
  expect(systemOf(`Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ${CHROME}`)).toBe("windows");
  expect(systemOf(`Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ${CHROME} Edg/143.0.0.0`)).toBe("windows");
  expect(systemOf("Mozilla/5.0 (Windows NT 10.0; Win64; x64; rv:146.0) Gecko/20100101 Firefox/146.0")).toBe("windows");
  expect(systemOf(`Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 ${CHROME} Edg/143.0.0.0`, { touch: true })).toBe("windows");
});

test("Linux visitors get the Linux app", () => {
  expect(systemOf(`Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 ${CHROME}`)).toBe("linux");
  expect(systemOf("Mozilla/5.0 (X11; Linux x86_64; rv:146.0) Gecko/20100101 Firefox/146.0")).toBe("linux");
  expect(systemOf("Mozilla/5.0 (X11; Ubuntu; Linux aarch64; rv:146.0) Gecko/20100101 Firefox/146.0")).toBe("linux");
  expect(systemOf(`Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/605.1.15 ${SAFARI}`)).toBe("linux"); // GNOME Web
});

test("everyone else gets the Mac app, phones and tablets too", () => {
  expect(systemOf(`Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 ${SAFARI}`)).toBeNull();
  expect(systemOf(`Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 ${SAFARI}`, { touch: true })).toBeNull(); // an iPad
  expect(systemOf("Mozilla/5.0 (iPhone; CPU iPhone OS 18_7 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.1 Mobile/15E148 Safari/604.1", { touch: true })).toBeNull();
  // Android says Linux too: with "Android" on phones, and without it on big tablets, where Chrome asks for desktop sites
  // (https://developer.chrome.com/blog/desktop-mode).
  expect(systemOf(`Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 ${CHROME}`, { touch: true })).toBeNull();
  expect(systemOf(`Mozilla/5.0 (Linux; Android 10; K) AppleWebKit/537.36 ${CHROME}`)).toBeNull();
  expect(systemOf(`Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 ${CHROME}`, { touch: true })).toBeNull();
  expect(systemOf(`Mozilla/5.0 (X11; CrOS x86_64 14541.0.0) AppleWebKit/537.36 ${CHROME}`)).toBeNull(); // Chromebooks and Googlebooks
  expect(systemOf("")).toBeNull();
});

test("both download buttons have all three systems, and lead to pages and files that exist", () => {
  const buttons = home.match(/<div class="dl">[\s\S]*?<\/details>/g) || [];
  expect(buttons.length).toBe(2);
  for (const button of buttons) {
    const main = [...button.matchAll(/<a class="btn btn-primary dl-main on-(\w+)" href="([^"]+)"/g)].map((m) => [m[1], m[2]]);
    expect(main).toEqual([["mac", "/mac/FileKey.dmg"], ["windows", "/windows/"], ["linux", "/linux/#download"]]);
    const menu = [...button.matchAll(/<a class="dl-opt" href="([^"]+)"/g)].map((m) => m[1]);
    expect(menu).toEqual(["/mac/FileKey.dmg", "/windows/", "/linux/"]);
  }
  expect(existsSync(join(web, "mac/FileKey.dmg"))).toBe(true);
  expect(existsSync(join(web, "windows/index.html"))).toBe(true);
  expect(read("linux/index.html")).toContain(' id="download"');
});

test("the film has a picture for each system", () => {
  const pictures = [...home.matchAll(/<img class="film-still on-(\w+)" src="([^"]+)"/g)];
  expect(pictures.map((m) => m[1])).toEqual(["windows", "linux"]);
  for (const m of pictures) expect(existsSync(join(web, m[2]!))).toBe(true);
});
