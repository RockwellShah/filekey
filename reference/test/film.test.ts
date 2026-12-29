// The film on the homepage and the Mac page starts without the browser's controls, which on an iPhone shade the whole
// picture. web/blog.js brings them once someone wants them. This runs it on a page that has no more than the film.
import { test, expect } from "bun:test";
import { readFileSync } from "node:fs";
import { join } from "node:path";

const read = (file: string) => readFileSync(join(import.meta.dir, "../web", file), "utf8");
const script = read("blog.js");

class Element extends EventTarget {
  classes = new Set<string>();
  classList = { add: (...c: string[]) => c.forEach((x) => this.classes.add(x)), remove: (...c: string[]) => c.forEach((x) => this.classes.delete(x)) };
  focus() {}
}

/** The film as blog.js leaves it, with what a visitor and the browser do to it. */
function film({ fails = false } = {}) {
  const video = Object.assign(new Element(), {
    controls: true, paused: true, ended: false, tabIndex: -1, removeAttribute() {}, load() {},
    play() { video.paused = false; return fails ? Promise.reject(new Error("no film")) : Promise.resolve(); },
    pause() { video.paused = true; video.dispatchEvent(new Event("pause")); },
  });
  const watch = Object.assign(new Element(), { hidden: true });
  const box = Object.assign(new Element(), { querySelector: (s: string) => (s === "video" ? video : watch) });
  const document = {
    documentElement: { setAttribute() {}, removeAttribute() {} }, readyState: "complete", activeElement: null,
    getElementById: () => null, addEventListener() {}, querySelectorAll: (s: string) => (s === ".film-box" ? [box] : []),
  };
  new Function("document", "localStorage", "matchMedia", script)(document, { getItem: () => null }, () => ({ matches: false }));
  const send = (to: Element, type: string, props = {}) => { to.dispatchEvent(Object.assign(new Event(type), props)); };
  return {
    video, watch, box,
    /** A press of Watch in the middle of the film. detail is 0 from the keyboard and from screen readers. */
    start(detail = 1) { send(watch, "click", { detail, clientX: 200, clientY: 100 }); send(video, "playing"); },
    on: (type: string, props = {}) => send(video, type, props),
  };
}

test("the film starts without controls, and a tap on it brings them", () => {
  const { video, watch, box, start, on } = film();
  expect([video.controls, watch.hidden]).toEqual([false, false]);
  start();
  expect([video.controls, video.paused, box.classes.has("playing")]).toEqual([false, false, true]);
  on("click", { pointerType: "touch" });
  expect([video.controls, video.paused]).toEqual([true, false]);
});

test("a finger's tap doesn't stop it on an iPhone, which calls the click a mouse's", () => {
  const { video, start, on } = film();
  start();
  on("pointerdown", { pointerType: "touch" });
  on("click", { pointerType: "mouse" });
  expect([video.controls, video.paused]).toEqual([true, false]);
});

test("the button and the homepage's pictures make way once the film has loaded", () => {
  const { watch, box } = film();
  watch.dispatchEvent(Object.assign(new Event("click"), { detail: 1 }));
  expect([...box.classes]).toEqual(["starting"]);
  for (const page of ["index.html", "mac/index.html"]) {
    expect(read(page)).toContain(".film-box.playing .film-play{display:none;}");
    // Until then the button pulses, but not for people who don't want things to move.
    expect(read(page).split("(prefers-reduced-motion:reduce)")[1]).toContain(".film-box.starting .film-play{animation:none;");
  }
  expect(read("index.html")).toContain(".film-box.playing .film-still,");
});

test("a mouse brings the controls by moving, and stops the film with a click", () => {
  const moved = film();
  moved.start();
  moved.on("pointermove", { pointerType: "mouse", clientX: 203, clientY: 102 }); // the hand that just clicked
  expect(moved.video.controls).toBe(false);
  moved.on("pointermove", { pointerType: "mouse", clientX: 230, clientY: 120 });
  expect([moved.video.controls, moved.video.paused]).toEqual([true, false]);

  const clicked = film();
  clicked.start();
  clicked.on("pointerdown", { pointerType: "mouse" });
  clicked.on("click", { pointerType: "mouse" });
  expect([clicked.video.controls, clicked.video.paused]).toEqual([true, true]);
});

test("the keyboard and screen readers get the controls right away", () => {
  const { video, start } = film();
  start(0);
  expect(video.controls).toBe(true);
});

test("a key brings the controls, and the space bar stops the film as well", () => {
  for (const [key, stops] of [["Tab", false], [" ", true]] as const) {
    const { video, start, on } = film();
    start();
    on("keydown", { key });
    expect([video.controls, video.paused]).toEqual([true, stops]);
  }
});

test("a film that stops halfway, or can't be loaded, has its controls", async () => {
  const stopped = film();
  stopped.start();
  stopped.video.pause();
  expect(stopped.video.controls).toBe(true);

  const missing = film({ fails: true });
  missing.watch.dispatchEvent(Object.assign(new Event("click"), { detail: 1 }));
  await Promise.resolve();
  await Promise.resolve();
  expect([missing.video.controls, missing.box.classes.has("playing")]).toEqual([true, true]);
});

test("at the end it goes back to the button, and starts without controls again", () => {
  const { video, box, start, on } = film();
  start();
  on("click", { pointerType: "touch" });
  Object.assign(video, { ended: true, paused: true });
  on("pause");
  on("ended");
  expect([video.controls, box.classes.size]).toEqual([false, 0]);
  Object.assign(video, { ended: false });
  start();
  expect(video.controls).toBe(false);
});
