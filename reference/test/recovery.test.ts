// The page that "Decrypt with Recovery Code…" opens, /recovery/, and what it makes of a code that somebody types there. That a code
// opens the files it should is in blob-decrypt.test.ts, and the page itself is tried in the end-to-end checks (e2e/run.mjs).
import { describe, expect, test } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { decodeRecoveryAuto, encodeRecoveryBech32m, encodeRecoveryBip39, Namespace, NamespaceSet } from "../src/index.js";
import { problemWith, tidyCode } from "../web/typed-code.js";

const key = Uint8Array.from({ length: 32 }, (_, i) => i * 7);
const code = encodeRecoveryBip39(key), words = code.split(" ");
const sites = new NamespaceSet(["filekey.app"]);
/** The key that it stands for, if the page takes it. */
const opens = (typed: string) => problemWith(tidyCode(typed)) || decodeRecoveryAuto(tidyCode(typed), sites).masterPrk;

describe("a recovery code, typed or pasted", () => {
  test("may have capitals, numbers, commas, and lines of its own for each word", () => {
    for (const typed of [
      code, ` \n${code}\t`, code.toUpperCase(), words.join("\n"), words.join(", "), words.join("-"),
      words.map((word, i) => `${i + 1}. ${word[0]!.toUpperCase()}${word.slice(1)}`).join("\n"),
      words.map((word, i) => `${i + 1}${word}`).join("  "),
    ]) expect(opens(typed)).toEqual(key);
  });

  test("may be the short form, also when it was cut into lines", () => {
    const short = encodeRecoveryBech32m(key, new Namespace("filekey.app"));
    for (const typed of [short, short.toUpperCase(), ` ${short.slice(0, 30)}\n${short.slice(30)} `]) expect(opens(typed)).toEqual(key);
  });

  test("if it isn't right, the page says what to look for", () => {
    const but = (...wrong: string[]) => [...wrong, ...words.slice(wrong.length)].join(" ");
    expect(opens("")).toBe("Enter your recovery code.");
    expect(opens(" 1. 2. 3. ")).toBe("Enter your recovery code.");
    expect(opens(but("mannage"))).toBe("Check the spelling: “mannage” can't be in a recovery code.");
    expect(opens(but("mannage", "xyz", "Mannage"))).toBe("Check the spelling: “mannage”, “xyz” can't be in a recovery code.");
    expect(opens(`My FileKey recovery words are: ${code}`)).toBe("Check the spelling: “my”, “filekey”, “recovery” can't be in a recovery code.");
    expect(opens(words.slice(1).join(" "))).toBe("A recovery code has 24 words, and this has 23.");
    expect(opens(`${code} ${words[0]}`)).toBe("A recovery code has 24 words, and this has 25.");
    expect(opens(words.toReversed().join(" "))).toBe("One of the words is wrong, or they aren't in the right order.");
  });
});

test("the page has every field that the tool looks for, and asks for nothing else", () => {
  const read = (name: string) => readFileSync(join(import.meta.dir, "..", "web", name), "utf8");
  const sought = [...read("recover.ts").matchAll(/byId<\w+>\("(\w+)"\)/g)].map((found) => found[1]!);
  const page = read("build-pages.ts").match(/<h1>Decrypt with your recovery code<\/h1>[^`]*/)![0];
  const fields = [...page.matchAll(/ id="(\w+)"/g)].map((found) => found[1]!);
  expect(sought).toHaveLength(8);
  expect(fields.sort()).toEqual(sought.sort());
});
