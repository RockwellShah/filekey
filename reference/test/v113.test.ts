// v113.filekey.app, the kept FileKey 1.13, gets the contacts that people saved here before 1.14 from the page /web/v113/ (web/v113.js):
// in an invisible frame, or, where that sees nothing, by coming here itself and going straight back.
import { test, expect } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const read = (file: string) => readFileSync(join(import.meta.dir, "..", file), "utf8");
const V113 = "https://v113.filekey.app";
const NUMBER = "3f2b8c1e-5d4a-4c6b-9e7f-1a2b3c4d5e6f";
const [one, other] = ["0123456789abcdef".repeat(2), "fedcba9876543210".repeat(2)];
const kept = { "filekey-theme": "dark", [`filekey.contacts.${one}`]: "RktFWQ+/==", [`filekey.contacts.${one}.bak`]: "old", [`filekey.contacts.${other}`]: "RktFWQ" };
const unreadable = { ...kept, [`filekey.contacts.${other}`]: null };
const lists = [`${one}=RktFWQ+/==`, `${other}=RktFWQ`];

/** What a browser keeps for filekey.app. With null instead, it doesn't let the page look, and a list that's null can't be read. */
type Kept = Record<string, string | null> | null;

/** What the page does in such a browser. */
function open(storage: Kept, { hash = "", framed = false } = {}) {
  const did: { goes?: string; says?: unknown; to?: string } = {};
  const fail = () => { throw new Error("blocked"); };
  const window: Record<string, unknown> = {
    location: { hash, replace: (address: string) => { did.goes = address; } },
    get localStorage() {
      if (!storage) return fail();
      return Object.defineProperty({ ...storage }, "getItem", { value: (key: string) => storage[key] ?? fail() });
    },
  };
  window.parent = framed ? { postMessage: (says: unknown, to: string) => Object.assign(did, { says, to }) } : window;
  new Function("window", read("web/v113.js"))(window);
  return did;
}

test("the page is there with its script, and v113 is the only one that may frame it", () => {
  expect(read("web/web/v113/index.html")).toContain('<script src="/v113.js"></script>');
  const [site, page, ...more] = [...read("web/_headers").matchAll(/^ +Content-Security-Policy: (.*)$/gm)].map((line) => line[1]!);
  expect(more).toBeEmpty();
  expect(site).toContain("frame-ancestors 'none'");
  expect(page).toBe(site!.replace("frame-ancestors 'none'", `frame-ancestors ${V113}`)); // the rest is what every page has
});

test("in a frame, it tells v113, and nobody else, every passkey's contacts", () => {
  expect(open(kept, { framed: true })).toEqual({ says: { seen: true, lists }, to: V113 });
  expect(open({ "filekey-theme": "dark" }, { framed: true })).toEqual({ says: { seen: true, lists: [] }, to: V113 });
});

test("a frame that sees nothing says so: it's empty in Safari, whatever filekey.app has", () => {
  const nothing: Kept[] = [{}, { "from-an-extension": "1" }, null, unreadable];
  for (const storage of nothing) expect(open(storage, { framed: true })).toEqual({ says: { seen: false, lists: [] }, to: V113 });
});

test("who comes from v113 goes back with the contacts, and with the number that v113 brought", () => {
  expect(open(kept, { hash: "#" + NUMBER })).toEqual({ goes: `${V113}/web/#contacts=${[NUMBER, ...lists].join(";")}` });
  expect(open({}, { hash: "#" + NUMBER })).toEqual({ goes: `${V113}/web/#contacts=${NUMBER}` });
});

test("without the number, v113 knows that it didn't work", () => {
  const long = { [`filekey.contacts.${one}`]: "x".repeat(1e6) };
  for (const storage of [null, unreadable, long]) expect(open(storage, { hash: "#" + NUMBER })).toEqual({ goes: `${V113}/web/#contacts=` });
});

test("who comes without a number gets nothing, and it leads nowhere but to v113", () => {
  for (const hash of ["", "#", "#here", "#" + NUMBER.toUpperCase(), `#${NUMBER};more`, "#javascript:alert(1)", "#https://example.com/"])
    expect(open(kept, { hash })).toEqual({ goes: `${V113}/web/` });
});
