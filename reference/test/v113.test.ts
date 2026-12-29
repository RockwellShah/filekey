// v113.filekey.app, the kept FileKey 1.13, sends each new visitor to /web/v113/ for the contacts that they saved here before 1.14
// (web/v113.js). Without that page, all of them would end in "Page not found".
import { test, expect } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const read = (file: string) => readFileSync(join(import.meta.dir, "../web", file), "utf8");
const V113 = "https://v113.filekey.app/web/";
const NUMBER = "3f2b8c1e-5d4a-4c6b-9e7f-1a2b3c4d5e6f";
const [one, other] = ["0123456789abcdef".repeat(2), "fedcba9876543210".repeat(2)];

/** Where the page sends somebody who comes with this behind the #, and whose browser keeps this for filekey.app. */
function wayBack(hash: string, kept: Record<string, string> | null): string | undefined {
  let to: string | undefined;
  const window = {
    location: { hash, replace: (address: string) => { to = address; } },
    get localStorage() {
      if (!kept) throw new Error("blocked");
      return Object.defineProperty({ ...kept }, "getItem", { value: (key: string) => kept[key] ?? null });
    },
  };
  new Function("window", read("v113.js"))(window);
  return to;
}

test("the page is there, and has its script", () => {
  expect(read("web/v113/index.html")).toContain('<script src="/v113.js"></script>');
});

test("every passkey's contacts go back to v113, with the number it brought", () => {
  const kept = { "filekey-theme": "dark", [`filekey.contacts.${one}`]: "RktFWQ+/==", [`filekey.contacts.${one}.bak`]: "old", [`filekey.contacts.${other}`]: "RktFWQ" };
  expect(wayBack("#" + NUMBER, kept)).toBe(`${V113}#contacts=${NUMBER};${one}=RktFWQ+/==;${other}=RktFWQ`);
});

test("who has none, or a browser that keeps nothing, goes back with the number alone", () => {
  expect(wayBack("#" + NUMBER, { "filekey-theme": "dark" })).toBe(`${V113}#contacts=${NUMBER}`);
  expect(wayBack("#" + NUMBER, null)).toBe(`${V113}#contacts=${NUMBER}`);
});

test("without a number, the page gives nothing away, and it leads nowhere but to v113", () => {
  const kept = { [`filekey.contacts.${one}`]: "RktFWQ" };
  for (const hash of ["", "#", "#here", "#" + NUMBER.toUpperCase(), `#${NUMBER};more`, "#javascript:alert(1)", "#https://example.com/"]) expect(wayBack(hash, kept)).toBe(V113);
});
