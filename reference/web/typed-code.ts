// A recovery code the way that people type it, or paste it from their notes. For recover.ts.
import { wordlist } from "@scure/bip39/wordlists/english.js";
import { decodeRecoveryBip39 } from "../src/index.js";

/** FileKey has a second, shorter form of the code, which isn't made of words. */
const inWords = (code: string) => !/^fkeyrec1/i.test(code);

/** Without what isn't part of it: capitals, numbers in front of the words, commas, and lines. */
export function tidyCode(typed: string): string {
  const code = typed.trim();
  return inWords(code) ? (code.toLowerCase().match(/[a-z]+/g) ?? []).join(" ") : code.replace(/\s+/g, "");
}

/** What's wrong with a tidy code, in words that help to find the mistake. "" if it's nothing that can be told by looking at it. */
export function problemWith(code: string): string {
  if (!code) return "Enter your recovery code.";
  if (!inWords(code)) return "";
  const words = code.split(" "), unknown = [...new Set(words.filter((word) => !wordlist.includes(word)))];
  if (unknown.length) return `Check the spelling: ${unknown.slice(0, 3).map((word) => `“${word}”`).join(", ")} can't be in a recovery code.`;
  if (words.length !== 24) return `A recovery code has 24 words, and this has ${words.length}.`;
  try {
    decodeRecoveryBip39(code).fill(0); // the key isn't needed for this
    return "";
  } catch {
    return "One of the words is wrong, or they aren't in the right order.";
  }
}
