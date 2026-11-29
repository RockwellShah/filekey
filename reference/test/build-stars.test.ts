// The homepage star badge filler (web/build-stars.ts): the short number, the spoken label, and the
// markup it expects to find in the real homepage.
import { test, expect } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { shortCount, fillStars } from "../web/build-stars.ts";

const home = readFileSync(join(import.meta.dir, "../web/index.html"), "utf8");

test("short count matches GitHub's style and never rounds up", () => {
  expect(shortCount(0)).toBe("0");
  expect(shortCount(488)).toBe("488");
  expect(shortCount(999)).toBe("999");
  expect(shortCount(1000)).toBe("1k");
  expect(shortCount(1099)).toBe("1k");
  expect(shortCount(1250)).toBe("1.2k");
  expect(shortCount(1999)).toBe("1.9k");
  expect(shortCount(12345)).toBe("12k");
});

test("fills the visible number and the label on the real homepage", () => {
  const out = fillStars(home, 1234)!;
  expect(out).not.toBeNull();
  expect(out).toContain('<span class="gh-n">1.2k</span>');
  expect(out).toContain('aria-label="FileKey on GitHub, 1,234 stars"');
  // Nothing else on the page changed.
  const strip = (s: string) =>
    s.replace(/<span class="gh-n">[^<]*<\/span>/, "").replace(/aria-label="FileKey on GitHub, [\d,]+ stars?"/, "");
  expect(strip(out)).toBe(strip(home));
  expect(fillStars(out, 1)).toContain('aria-label="FileKey on GitHub, 1 star"');
});

test("leaves the page alone when the markup isn't as expected", () => {
  expect(fillStars(home.replace('class="gh-n"', 'class="gh-count"'), 5)).toBeNull();
  expect(fillStars(home + '<span class="gh-n">1</span>', 5)).toBeNull();
});
