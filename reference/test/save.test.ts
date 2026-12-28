import { afterAll, afterEach, describe, expect, spyOn, test } from "bun:test";
import { downloadTime, safeName, saveFile } from "../web/save.js";

describe("safeName", () => {
  test("has nothing in it that a name on disk can't have", () => {
    expect(safeName("../../etc/passwd")).toBe(".._.._etc_passwd");
    expect(safeName("a\\b\u0000\n.txt")).toBe("a_b.txt");
    expect(safeName("  ")).toBe("filekey-output");
  });

  test("doesn't let a name pretend to be another kind of file", () => {
    expect(safeName("photo\u202egpj.exe")).toBe("photogpj.exe");
    expect(safeName("\u2067אבג\u2069.pdf")).toBe("אבג.pdf");
    expect(safeName("\u200fשלום.pdf")).toBe("\u200fשלום.pdf"); // a mark that real names have
  });

  test("keeps the ending of a very long name, fits on a disk, and never cuts a letter in two", () => {
    for (const letter of ["a", "é", "本", "😀"]) {
      const long = safeName(`${letter.repeat(100_000)}.pdf.filekey`);
      expect(new TextEncoder().encode(long).length).toBeWithin(195, 241);
      expect(long).toEndWith(`${letter.repeat(28)}.pdf.filekey`);
      expect(long.isWellFormed()).toBe(true);
    }
    const fits = `${"a".repeat(188)}.pdf.filekey`;
    expect(safeName(fits)).toBe(fits);
  });
});

describe("saveFile", () => {
  const page = globalThis as unknown as Record<string, unknown>;
  const before = { window: page.window, document: page.document };
  const quiet = spyOn(console, "error").mockImplementation(() => {});
  let clicked: { download: string }[] = [];
  page.document = { createElement: () => ({ href: "", download: "", click() { clicked.push(this as never); } }) };
  afterEach(() => { clicked = []; });
  afterAll(() => {
    Object.assign(page, before);
    quiet.mockRestore();
  });

  const MB = 1024 * 1024;
  const blob = new Blob([new Uint8Array(70 * MB)]);
  const on = new AbortController().signal;
  /**
   * A window for saving that works, or fails as told. Like Chrome, it makes an empty file, or empties the one that's there.
   * "never" is a disk that doesn't answer any more, such as one on the network that's gone. "late" is one that's just very slow.
   */
  function place(fails: { pick?: string; open?: string; write?: string; close?: string; tidy?: string } = {}) {
    const disk = { pieces: [] as number[], closed: false, aborted: false, there: false };
    const fail = (name?: string): void | Promise<never> => {
      if (name === "never") return new Promise<never>(() => {});
      if (name === "late") return new Promise((done) => setTimeout(done, 2200)) as Promise<never>;
      if (name) throw Object.assign(new Error(name), { name });
    };
    const size = () => (disk.closed ? disk.pieces.reduce((sum, n) => sum + n, 0) : 0);
    page.window = {
      showSaveFilePicker: async () => {
        await fail(fails.pick);
        disk.there = true;
        return {
          name: "chosen.bin",
          getFile: async () => { await fail(fails.tidy); return { size: size() }; },
          remove: async () => { disk.there = false; },
          createWritable: async () => {
            await fail(fails.open);
            return {
              write: async (piece: Blob) => { await fail(fails.write); disk.pieces.push(piece.size); },
              close: async () => { await fail(fails.close); disk.closed = true; },
              abort: async () => { await fail(fails.tidy); disk.aborted = true; },
            };
          },
        };
      },
    };
    return disk;
  }

  test("writes it where the person said, piece by piece, and knows what they've called it", async () => {
    const disk = place();
    const seen: number[] = [];
    expect(await saveFile(blob, "a.bin", (done) => seen.push(done / MB), on)).toEqual({ how: "saved", name: "chosen.bin" });
    expect(disk.pieces.map((size) => size / MB)).toEqual([32, 32, 6]);
    expect(seen).toEqual([0, 32, 64, 70]);
    expect(disk).toMatchObject({ closed: true, aborted: false, there: true });
    expect(clicked).toHaveLength(0);
  });

  test("an empty file is a file, too", async () => {
    const disk = place();
    expect(await saveFile(new Blob([]), "a.bin", () => {}, on)).toMatchObject({ how: "saved" });
    expect(disk).toMatchObject({ closed: true, there: true });
  });

  test("closing the browser's window is a change of mind", async () => {
    place({ pick: "AbortError" });
    expect(await saveFile(blob, "a.bin", () => {}, on)).toEqual({ how: "cancelled", name: "a.bin" });
    expect(clicked).toHaveLength(0);
  });

  test("giving up halfway leaves nothing behind, not even an empty file", async () => {
    const disk = place();
    const quit = new AbortController();
    expect(await saveFile(blob, "a.bin", (done) => { if (done) quit.abort(); }, quit.signal)).toMatchObject({ how: "cancelled", emptied: true });
    expect(disk).toEqual({ pieces: [32 * MB], closed: false, aborted: true, there: false });
    expect(clicked).toHaveLength(0);
  });

  test("without a window for it, the browser downloads it", async () => {
    for (const pick of ["SecurityError", "NotAllowedError", "TypeError"]) {
      place({ pick });
      expect(await saveFile(blob, "a.bin", () => {}, on)).toEqual({ how: "handed", name: "a.bin" });
    }
    page.window = {};
    expect(await saveFile(blob, "b.bin", () => {}, on)).toEqual({ how: "handed", name: "b.bin" });
    expect(clicked.map((a) => a.download)).toEqual(["a.bin", "a.bin", "a.bin", "b.bin"]);
  });

  test("if it can't be written there, the browser downloads it instead, and no empty file stays behind", async () => {
    // A failure with the same name as a change of mind is still a failure: Chrome's check for harmful files ends like that. And
    // Chrome makes the file before it says what was chosen, so where that isn't allowed, it's the window that fails.
    for (const fails of [{ write: "NoModificationAllowedError" }, { write: "AbortError" }, { close: "AbortError" }, { pick: "NoModificationAllowedError" }]) {
      const disk = place(fails);
      expect(await saveFile(blob, "a.bin", () => {}, on)).toEqual({ how: "instead", name: "a.bin" });
      expect(disk).toMatchObject({ closed: false, there: false });
    }
    expect(clicked.map((a) => a.download)).toEqual(["a.bin", "a.bin", "a.bin", "a.bin"]);
  });

  test("Cancel works while the disk doesn't answer", async () => {
    for (const fails of [{ open: "never" }, { write: "never" }, { close: "never" }]) {
      const disk = place(fails);
      const quit = new AbortController();
      const seen: number[] = [];
      setTimeout(() => quit.abort(), 20);
      expect(await saveFile(new Blob(["abc"]), "a.bin", (done) => seen.push(done), quit.signal)).toEqual({ how: "cancelled", name: "a.bin", emptied: true });
      expect(seen[0]).toBe(0); // that's when the page shows a Cancel
      expect(disk).toMatchObject({ closed: false, there: false });
    }
    expect(clicked).toHaveLength(0);
  });

  test("whoever gave up while the disk was still making the file gets nothing, whatever it says in the end", async () => {
    for (const answer of ["a place", "NoModificationAllowedError"]) {
      const quit = new AbortController();
      const disk = place();
      const pick = (page.window as { showSaveFilePicker: () => Promise<unknown> }).showSaveFilePicker;
      page.window = {
        showSaveFilePicker: async () => {
          quit.abort();
          if (answer !== "a place") throw Object.assign(new Error(answer), { name: answer });
          return pick();
        },
      };
      let shown = 0;
      expect(await saveFile(blob, "a.bin", () => shown++, quit.signal)).toMatchObject({ how: "cancelled" });
      expect(disk).toMatchObject({ pieces: [], there: false });
      expect(shown).toBe(0);
    }
    expect(clicked).toHaveLength(0);
  });

  test("cancelled while the browser is finishing it, it goes away once it's there, and what's saved there next comes after that", async () => {
    // Finishing a big file takes Chrome seconds. It can't be stopped, and until then the file can't be removed either.
    const disk = { file: "", busy: 0, happened: [] as string[] };
    const finish: (() => void)[] = [];
    let n = 0;
    const handle = (at: typeof disk) => ({
      name: "a.bin", at,
      isSameEntry: async (other: { at: unknown }) => other.at === at,
      getFile: async () => ({ size: at.file.length }),
      remove: async () => {
        if (at.busy) throw new Error("busy");
        at.file = "";
        at.happened.push("removed");
      },
      createWritable: async () => {
        const mine = `${++n}`;
        let written = "";
        at.busy++;
        at.happened.push(`${mine} begins`);
        return {
          write: async (piece: Blob) => { written += await piece.text(); },
          close: async () => {
            await new Promise<void>((done) => finish.push(done));
            at.busy--;
            at.file = written;
            at.happened.push(`${mine} is there`);
          },
          abort: async () => {},
        };
      },
    });
    const save = (text: string, at = disk, quit = new AbortController()) => {
      page.window = { showSaveFilePicker: async () => handle(at) };
      return { quit, saved: saveFile(new Blob([text]), "a.bin", () => {}, quit.signal) };
    };
    const moment = () => new Promise((done) => setTimeout(done, 10));

    const first = save("one");
    await moment();
    first.quit.abort();
    expect(await first.saved).toEqual({ how: "cancelled", name: "a.bin", emptied: true }); // without waiting for it
    // Anywhere else, the next one doesn't have to wait.
    const elsewhere = { ...disk, happened: [] as string[] };
    const other = save("other", elsewhere);
    const second = save("two");
    await moment();
    expect(elsewhere.happened).toEqual(["2 begins"]);
    expect(disk.happened).toEqual(["1 begins"]);
    while (finish.length) {
      finish.shift()!();
      await moment();
    }
    expect((await other.saved).how).toBe("saved");
    expect((await second.saved).how).toBe("saved");
    expect(disk.happened).toEqual(["1 begins", "1 is there", "removed", "3 begins", "3 is there"]);
    expect([disk.file, elsewhere.file]).toEqual(["two", "other"]);
    expect(clicked).toHaveLength(0);
  });

  test("a slow disk doesn't hold up the download, and when it answers, what's there by then stays", async () => {
    const disk = place({ write: "NotFoundError", tidy: "late" });
    expect(await saveFile(new Blob(["abc"]), "a.bin", () => {}, on)).toEqual({ how: "instead", name: "a.bin" });
    expect(clicked.map((a) => a.download)).toEqual(["a.bin"]);
    await new Promise((done) => setTimeout(done, 400));
    expect(disk.there).toBe(true); // it may be what the person has saved there since
  }, 10_000);

  test("a download gets a minute, and more if it's big", () => {
    expect([0, 60 * MB, 61 * MB, 100 * MB + 1, 5000 * MB].map((bytes) => downloadTime(bytes) / 1000)).toEqual([60, 60, 61, 101, 600]);
  });
});
