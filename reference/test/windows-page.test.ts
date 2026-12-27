// The Windows page offers FileKey from the Microsoft Store and, in the menu next to that, as an .exe from GitHub.
import { test, expect } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const page = readFileSync(join(import.meta.dir, "../web/windows/index.html"), "utf8");
const menu = page.match(/<details class="dl-pick">[\s\S]*?<\/details>/)?.[0] ?? "";

test("the download menu has the Store, as the button does, and the .exe that Details names", () => {
  const store = page.match(/<a class="btn btn-primary dl-main" href="([^"]+)"/)?.[1];
  const [, exe, version] = page.match(/<dd>(FileKey\S+\.exe) ([0-9.]+), [0-9.]+ MB<code class="sha">[0-9a-f]{64}<\/code>/) ?? [];
  expect(store).toStartWith("https://apps.microsoft.com/detail/");
  expect([...menu.matchAll(/<a class="dl-opt" href="([^"]+)"/g)].map((m) => m[1]!)).toEqual([
    store!,
    `https://github.com/RockwellShah/filekey/releases/download/windows-${version}/${exe}`,
  ]);
});

test("choosing the .exe leads to a question that's there", () => {
  const id = menu.match(/ data-then="#([^"]+)"/)?.[1];
  const questions = page.match(/<details class="q">[\s\S]*?<\/details>/g) ?? [];
  expect(questions.filter((q) => q.includes(` id="${id}"`)).length).toBe(1);
});
