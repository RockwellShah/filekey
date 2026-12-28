import { afterAll, afterEach, describe, expect, spyOn, test } from "bun:test";
import { safeName, saveFile } from "../web/save.js";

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

  test("keeps the ending of a very long name, and never cuts a letter in two", () => {
    const long = safeName(`${"😀".repeat(300)}.pdf.filekey`);
    expect([...long]).toHaveLength(200);
    expect(long).toEndWith("😀.pdf.filekey");
    expect(long.isWellFormed()).toBe(true);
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
  /** A window for saving that works, or fails as told. */
  function place(fails: { pick?: string; write?: string } = {}) {
    const disk = { pieces: [] as number[], closed: false, aborted: false };
    const fail = (name?: string) => { if (name) throw Object.assign(new Error(name), { name }); };
    page.window = {
      showSaveFilePicker: async () => {
        fail(fails.pick);
        return {
          createWritable: async () => ({
            write: async (piece: Blob) => { fail(fails.write); disk.pieces.push(piece.size); },
            close: async () => { disk.closed = true; },
            abort: async () => { disk.aborted = true; },
          }),
        };
      },
    };
    return disk;
  }

  test("writes it where the person said, piece by piece", async () => {
    const disk = place();
    const seen: number[] = [];
    expect(await saveFile(blob, "a.bin", (done) => seen.push(done / MB), new AbortController().signal)).toBe("saved");
    expect(disk.pieces.map((size) => size / MB)).toEqual([32, 32, 6]);
    expect(seen).toEqual([0, 32, 64, 70]);
    expect(disk).toMatchObject({ closed: true, aborted: false });
    expect(clicked).toHaveLength(0);
  });

  test("closing the browser's window is a change of mind", async () => {
    place({ pick: "AbortError" });
    expect(await saveFile(blob, "a.bin", () => {}, new AbortController().signal)).toBe("cancelled");
    expect(clicked).toHaveLength(0);
  });

  test("giving up halfway leaves nothing behind", async () => {
    const disk = place();
    const quit = new AbortController();
    expect(await saveFile(blob, "a.bin", (done) => { if (done) quit.abort(); }, quit.signal)).toBe("cancelled");
    expect(disk).toMatchObject({ pieces: [32 * MB], closed: false, aborted: true });
    expect(clicked).toHaveLength(0);
  });

  test("if it can't be written there, or there's no window for it, the browser downloads it", async () => {
    // A failure with the same name as a change of mind is still a failure: Chrome's check for harmful files ends like that.
    for (const fails of [{ pick: "SecurityError" }, { write: "NoModificationAllowedError" }, { write: "AbortError" }]) {
      place(fails);
      expect(await saveFile(blob, "a.bin", () => {}, new AbortController().signal)).toBe("handed");
    }
    page.window = {};
    expect(await saveFile(blob, "a.bin", () => {}, new AbortController().signal)).toBe("handed");
    expect(clicked.map((a) => a.download)).toEqual(["a.bin", "a.bin", "a.bin", "a.bin"]);
  });
});
