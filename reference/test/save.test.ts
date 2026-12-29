import { afterAll, afterEach, describe, expect, spyOn, test } from "bun:test";
import { canSend, downloadTime, safeName, saveFile, sendFile, tidying } from "../web/save.js";

const quiet = spyOn(console, "error").mockImplementation(() => {});
afterAll(() => quiet.mockRestore());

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

describe("sharing", () => {
  const real = Object.getOwnPropertyDescriptor(globalThis, "navigator")!;
  afterEach(() => void Object.defineProperty(globalThis, "navigator", real));

  /** It says that it can share any file, as all of them do. */
  function browser(vendor: "Apple Computer, Inc." | "Google Inc." | "", more: { canShare?: unknown; share?: () => Promise<void>; userAgent?: string } = {}) {
    const shared: File[] = [];
    const share = async ({ files }: { files: File[] }) => { shared.push(...files); await more.share?.(); };
    Object.defineProperty(globalThis, "navigator", { configurable: true, value: { vendor, userAgent: "", canShare: () => true, ...more, share } });
    return shared;
  }
  const of = (mb: number) => ({ size: mb * 1024 * 1024 }) as Blob;
  const NAMES = ["a.pdf.filekey", "a.pdf", "Holiday.JPG", "a.docx", "jpg", "a.jpg.exe", "a..pdf", "a...b.pdf"];
  const allowed = () => NAMES.filter((name) => canSend(new Blob(["x"]), name));

  test("Safari shares any file, unless it's so big that a phone's memory may not do", () => {
    browser("Apple Computer, Inc.");
    expect(allowed()).toEqual(NAMES);
    expect([250, 251].map((mb) => canSend(of(mb), "a.filekey"))).toEqual([true, false]);
  });

  test("Chrome says so too, but it only shares what's on its list, and not over 50 MB", () => {
    browser("Google Inc.");
    expect(allowed()).toEqual(["a.pdf", "Holiday.JPG"]);
    expect([50, 51].map((mb) => canSend(of(mb), "a.pdf"))).toEqual([true, false]);
  });

  test("not on Windows, which says that it's shared as soon as the share sheet opens", () => {
    browser("Google Inc.", { userAgent: "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/149.0.0.0 Safari/537.36" });
    expect(allowed()).toEqual([]);
  });

  test("not where the browser can't, says no, or doesn't get along with the question", () => {
    for (const canShare of [undefined, () => false, () => { throw new TypeError(); }]) {
      browser("", { canShare });
      expect(allowed()).toEqual([]);
    }
  });

  test("the file goes out with its name, and as what the browser takes it for", async () => {
    for (const [vendor, type] of [["Apple Computer, Inc.", "application/octet-stream"], ["Google Inc.", "image/jpeg"]] as const) {
      const shared = browser(vendor);
      expect(await sendFile(new Blob(["picture"], { type: "text/html" }), "Holiday.JPG")).toBe("sent");
      expect(shared.map(({ name, type }) => ({ name, type }))).toEqual([{ name: "Holiday.JPG", type }]);
      expect(await shared[0]!.text()).toBe("picture");
    }
  });

  test("closing the sheet isn't a failure", async () => {
    for (const [name, how] of [["AbortError", "cancelled"], ["NotAllowedError", "failed"]] as const) {
      browser("Apple Computer, Inc.", { share: async () => { throw Object.assign(new Error(name), { name }); } });
      expect(await sendFile(new Blob(["x"]), "a.filekey")).toBe(how);
    }
  });
});

describe("saveFile", () => {
  const page = globalThis as unknown as Record<string, unknown>;
  const before = { window: page.window, document: page.document };
  let clicked: { download: string }[] = [], left: string[] = [];
  page.document = { createElement: () => ({ href: "", download: "", click() { clicked.push(this as never); } }) };
  afterEach(() => { [clicked, left] = [[], []]; });
  afterAll(() => void Object.assign(page, before));

  const MB = 1024 * 1024;
  const blob = new Blob([new Uint8Array(70 * MB)]);
  const on = new AbortController().signal;
  const save = (what: Blob | string, onProgress: (done: number) => void = () => {}, signal = on, toDownloads = false) =>
    saveFile(typeof what === "string" ? new Blob([what]) : what, "a.bin", onProgress, signal, toDownloads, says(left));
  const says = (list: string[]) => (name: string) => {
    list.push(name);
    return () => void list.splice(list.indexOf(name), 1);
  };
  const moment = (ms = 10) => new Promise((done) => setTimeout(done, ms));
  const error = (name: string) => Object.assign(new Error(name), { name });

  /**
   * A window for saving that works, or fails as told. Like Chrome, it makes an empty file, or empties the one that's there.
   * "never" is a disk that doesn't answer any more, such as one on the network that's gone. "soon" just takes a while.
   */
  function place(fails: { pick?: string; open?: string; write?: string; close?: string; abort?: string; remove?: string } = {}) {
    const disk = { pieces: [] as number[], closed: false, aborted: false, there: false };
    const fail = async (name?: string): Promise<void> => {
      if (name === "never") await new Promise(() => {});
      if (name?.startsWith("soon")) await moment(40);
      if (name && name !== "soon") throw error(name);
    };
    const size = () => (disk.closed ? disk.pieces.reduce((sum, n) => sum + n, 0) : 0);
    page.window = {
      showSaveFilePicker: async () => {
        await fail(fails.pick);
        disk.there = true;
        return {
          name: "chosen.bin",
          isSameEntry: async () => false,
          getFile: async () => ({ size: size() }),
          remove: fails.remove === "missing" ? undefined : async () => { await fail(fails.remove); disk.there = false; },
          createWritable: async ({ mode }: { mode: string }) => {
            expect(mode).toBe("exclusive");
            await fail(fails.open);
            return {
              write: async (piece: Blob) => { await fail(fails.write); disk.pieces.push(piece.size); },
              close: async () => { await fail(fails.close); disk.closed = true; },
              abort: async () => { await fail(fails.abort); disk.aborted = true; },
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
    expect(await save(blob, (done) => seen.push(done / MB))).toEqual({ how: "saved", name: "chosen.bin" });
    expect(disk.pieces.map((size) => size / MB)).toEqual([32, 32, 6]);
    expect(seen).toEqual([0, 32, 64, 70]);
    expect(disk).toMatchObject({ closed: true, aborted: false, there: true });
    expect(clicked).toHaveLength(0);
  });

  test("an empty file is a file, too", async () => {
    const disk = place();
    expect(await save("")).toMatchObject({ how: "saved" });
    expect(disk).toMatchObject({ closed: true, there: true });
  });

  test("closing the browser's window is a change of mind", async () => {
    place({ pick: "AbortError" });
    expect(await save(blob)).toEqual({ how: "cancelled", name: "a.bin" });
    expect(clicked).toHaveLength(0);
  });

  test("giving up halfway leaves nothing behind, not even an empty file, and until that's gone, the page has something to do", async () => {
    for (const what of [blob, "abc"]) { // the first piece of it, or all of it
      const disk = place();
      const quit = new AbortController();
      expect(tidying()).toBe(false);
      expect(await save(what, (done) => { if (done) quit.abort(); }, quit.signal)).toEqual({ how: "cancelled", name: "chosen.bin", emptied: true });
      expect(tidying()).toBe(true);
      await moment();
      expect(disk).toEqual({ pieces: [what === blob ? 32 * MB : 3], closed: false, aborted: true, there: false });
      expect(tidying()).toBe(false);
    }
    expect([clicked, left]).toEqual([[], []]);
  });

  test("without a window for it, or if they want that, the browser downloads it", async () => {
    for (const pick of ["SecurityError", "NotAllowedError", "TypeError"]) {
      place({ pick });
      expect(await save(blob)).toEqual({ how: "handed", name: "a.bin" });
    }
    const disk = place();
    expect(await save(blob, undefined, on, true)).toEqual({ how: "handed", name: "a.bin" });
    expect(disk.there).toBe(false); // it didn't ask
    page.window = {};
    expect(await save(blob)).toEqual({ how: "handed", name: "a.bin" });
    expect(clicked.map((a) => a.download)).toEqual(["a.bin", "a.bin", "a.bin", "a.bin", "a.bin"]);
  });

  test("if it can't be written there, it doesn't go anywhere else, and no empty file stays behind", async () => {
    // A failure with the same name as a change of mind is still a failure: Chrome's check for harmful files ends like that.
    for (const fails of [{ open: "NoModificationAllowedError" }, { write: "NoModificationAllowedError" }, { write: "AbortError" }, { close: "AbortError" }]) {
      const disk = place(fails);
      expect(await save(blob)).toEqual({ how: "failed", name: "chosen.bin", emptied: true });
      await moment();
      expect(disk).toMatchObject({ closed: false, there: false });
    }
    // Chrome makes the file before it says what was chosen. Where that isn't allowed, it's the window that fails, and what's there stays.
    place({ pick: "NoModificationAllowedError" });
    expect(await save(blob)).toEqual({ how: "failed", name: "a.bin" });
    expect([clicked, left]).toEqual([[], []]);
  });

  test("Cancel works while the disk doesn't answer", async () => {
    for (const fails of [{ open: "never" }, { write: "never" }, { close: "never" }]) {
      const disk = place(fails);
      const quit = new AbortController();
      const seen: number[] = [];
      setTimeout(() => quit.abort(), 20);
      expect(await save("abc", (done) => seen.push(done), quit.signal)).toEqual({ how: "cancelled", name: "chosen.bin", emptied: true });
      expect(seen[0]).toBe(0); // that's when the page shows a Cancel
      expect(disk.closed).toBe(false);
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
          if (answer !== "a place") throw error(answer);
          return pick();
        },
      };
      let shown = 0;
      expect(await save(blob, () => shown++, quit.signal)).toMatchObject({ how: "cancelled" });
      await moment();
      expect(disk).toMatchObject({ pieces: [], there: false });
      expect(shown).toBe(0);
    }
    expect(clicked).toHaveLength(0);
  });

  /**
   * A place that's locked the way Chrome does it, for all tabs: while it's being written, it can't be written or deleted by
   * anybody else. Finishing it, or deleting it, can take until go() is called.
   */
  function lockedPlace(slow: "close" | "remove") {
    const disk = { file: "", locked: false, happened: [] as string[], /** Another tab, the moment it isn't locked any more. */ then: () => {} };
    const waits: (() => void)[] = [];
    const wait = (what: typeof slow) => (what === slow ? new Promise<void>((done) => waits.push(done)) : undefined);
    const lock = () => {
      if (disk.locked) throw error("NoModificationAllowedError");
      disk.locked = true;
    };
    let n = 0;
    return Object.assign(disk, {
      async go() {
        waits.shift()!();
        await moment();
      },
      choose() {
        page.window = {
          showSaveFilePicker: async () => ({
            name: "a.bin", disk,
            isSameEntry: async (other: { disk: unknown }) => other.disk === disk,
            getFile: async () => ({ size: disk.file.length }),
            remove: async () => {
              lock();
              await wait("remove");
              Object.assign(disk, { file: "", locked: false });
              disk.happened.push("deleted");
            },
            createWritable: async () => {
              lock();
              const mine = `${++n}`;
              let written = "";
              disk.happened.push(`${mine} begins`);
              return {
                write: async (piece: Blob) => { written += await piece.text(); },
                close: async () => {
                  await wait("close");
                  Object.assign(disk, { file: written, locked: false });
                  disk.happened.push(`${mine} is there`);
                  disk.then();
                },
                abort: async () => { disk.locked = false; },
              };
            },
          }),
        };
      },
    });
  }
  const saveIn = (disk: ReturnType<typeof lockedPlace>, text: string, quit = new AbortController(), onProgress?: () => void) => {
    disk.choose();
    return save(text, onProgress, quit.signal);
  };

  test("cancelled while the browser is finishing it, it stays, the page says so, and what's saved there next comes after that", async () => {
    // Finishing a big file takes Chrome seconds, and can't be stopped.
    const disk = lockedPlace("close"), elsewhere = lockedPlace("close");
    const quit = new AbortController();
    const first = saveIn(disk, "one", quit);
    await moment();
    quit.abort();
    expect(await Promise.race([first, moment(500)])).toEqual({ how: "cancelled", name: "a.bin", emptied: true }); // without waiting for it
    expect(left).toEqual(["a.bin"]);
    // Anywhere else, the next one doesn't have to wait.
    const other = saveIn(elsewhere, "other"), second = saveIn(disk, "two");
    await moment();
    expect(elsewhere.happened).toEqual(["1 begins"]);
    expect(disk.happened).toEqual(["1 begins"]);
    await elsewhere.go();
    await disk.go();
    expect([disk.file, disk.happened]).toEqual(["one", ["1 begins", "1 is there", "2 begins"]]);
    await disk.go();
    expect([(await other).how, (await second).how]).toEqual(["saved", "saved"]);
    expect([disk.file, elsewhere.file]).toEqual(["two", "other"]);
    expect([clicked, left]).toEqual([[], ["a.bin"]]);
  });

  test("so does that when it was cancelled earlier, and deleting the empty file takes long", async () => {
    const disk = lockedPlace("remove");
    const quit = new AbortController();
    expect((await saveIn(disk, "one", quit, () => quit.abort())).how).toBe("cancelled");
    const second = saveIn(disk, "two");
    await moment();
    await disk.go();
    expect((await second).how).toBe("saved");
    expect(disk.happened).toEqual(["1 begins", "deleted", "2 begins", "2 is there"]);
    expect(disk.file).toBe("two");
  });

  test("a place that another tab is saving in is left to it", async () => {
    const disk = lockedPlace("close");
    disk.locked = true;
    expect(await saveIn(disk, "mine")).toMatchObject({ how: "failed" });
    await moment();
    expect(disk.happened).toEqual([]);
  });

  test("what another tab has saved there since is never deleted, whatever size it is", async () => {
    for (const other of ["two", "something else"]) {
      const disk = lockedPlace("close");
      disk.then = () => (disk.file = other);
      const quit = new AbortController();
      const first = saveIn(disk, "one", quit);
      await moment();
      quit.abort();
      await first;
      await disk.go();
      expect([disk.file, disk.happened]).toEqual([other, ["1 begins", "1 is there"]]);
    }
  });

  test("cancelled so late that it may be there, the page gets to know what it's called, until it turns out that it isn't", async () => {
    const cases = ([
      // When it was cancelled, what's wrong with the disk, whether that's said at once and in the end, and whether it's there then.
      ["finishing", { close: "soon" }, true, true, true],
      ["finishing", { close: "never" }, true, true, true],
      ["finishing", { close: "soon, and fails" }, true, false, false],
      ["finishing", { close: "soon, and fails", remove: "NotFoundError" }, true, false, true],
      ["finishing", { close: "soon, and fails", remove: "NoModificationAllowedError" }, true, true, true],
      ["writing", { write: "soon" }, false, false, false],
      ["writing", { write: "soon", remove: "NoModificationAllowedError" }, false, false, true], // that's just an empty one
      ["writing", { write: "soon", remove: "missing" }, false, false, true],
    ] as const).map(([when, fails, now, end, there]) => {
      const disk = place(fails), said: string[] = [], quit = new AbortController();
      const saved = saveFile(new Blob(["abc"]), "a.bin", () => {}, quit.signal, false, says(said));
      setTimeout(() => quit.abort(), 15);
      return { fails, disk, saved, said, when, now, end, there };
    });
    for (const { saved, said, fails, now } of cases) {
      expect((await saved).how).toBe("cancelled");
      expect([fails, said]).toEqual([fails, now ? ["chosen.bin"] : []]);
    }
    await moment(100);
    for (const { said, fails, end, disk, there } of cases) expect([fails, said, disk.there]).toEqual([fails, end ? ["chosen.bin"] : [], there]);
    for (const { disk, when, fails } of cases) expect(disk.closed).toBe(when === "finishing" && "close" in fails && fails.close === "soon");
  });

  test("a slow disk doesn't hold anything up, and if something else is in that place by then, it stays", async () => {
    const [alone, taken] = [0, 1].map(() => {
      const disk = place({ write: "NotFoundError", abort: "soon" });
      return { disk, saved: save("abc") };
    });
    for (const { saved, disk } of [alone!, taken!]) expect([(await saved).how, disk.aborted]).toEqual(["failed", false]);
    Object.assign(taken!.disk, { pieces: [3], closed: true });
    await moment(100);
    expect([alone!.disk.there, taken!.disk.there]).toEqual([false, true]);
  });

  test("a download gets a minute, and more if it's big", () => {
    expect([0, 60 * MB, 61 * MB, 100 * MB + 1, 5000 * MB].map((bytes) => downloadTime(bytes) / 1000)).toEqual([60, 60, 61, 101, 600]);
  });
});
