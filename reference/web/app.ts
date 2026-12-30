// FileKey's web app: one box on one page. You drop files into it, your passkey encrypts or decrypts them, and you save them.
//
// This file connects the parts and has what the browser does around the box: dropping and choosing files, the menu, and
// saying that there's a new version.
//   flow.ts   which step comes next
//   words.ts  what each step says
//   view.ts   draws it
//   keys.ts, crypt.ts, save.ts   passkeys, encryption (in crypt-worker.ts for big files), and getting files out
import { decodeShareKey, encodeShareKey, NamespaceSet, type DecodedShareKey } from "../src/index.js";
import { collectFromDrop, collectFromInput, type BundleItem } from "./bundle.js";
import { decrypt, encrypt, kindOf } from "./crypt.js";
import { Flow, type Action, type Outside, type Step } from "./flow.js";
import { codeOf, recoveryCode, unlock } from "./keys.js";
import { keysIn, makeRecoveryFile } from "./recovery-file.js";
import { canSend, onTouch, saveFile, sendFile, tidying, tooBigFor } from "./save.js";
import versions from "./version.json";
import { el, icon, View } from "./view.js";
import { checkSupport, deploymentRpId, enrollPasskey, prfBrowserSupport } from "./webauthn.js";
import { screenOf, type Screen } from "./words.js";

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const RP_ID = deploymentRpId();

// ---- what the browser remembers (flow.ts says what the notes are for) ----

/** What the browser didn't keep. Some keep nothing for this page: everything works there, it's just always the first visit. */
const kept = new Map<string, string>();
const recall = (key: string) => {
  try {
    return kept.get(key) ?? localStorage.getItem(key);
  } catch {
    return null;
  }
};
const note = (key: string, value: string) => {
  try {
    localStorage.setItem(key, value);
    kept.delete(key);
  } catch {
    kept.set(key, value);
  }
};
/** Everything in a list of notes. */
const recallAll = <T extends number | string>(key: string, is: (one: unknown) => one is T): T[] => {
  try {
    const list: unknown = JSON.parse(recall(key) ?? "[]");
    return Array.isArray(list) ? list.filter(is) : [];
  } catch {
    return [];
  }
};
const created = () => recallAll("filekey.created", (at) => typeof at === "number");
const names = () => recallAll("filekey.names", (name) => typeof name === "string");
const backups = () => recallAll("filekey.backups", (id) => typeof id === "string");

// ---- the link that opened this page, if it's one to send files with: /web/#to=<share key> ----

/** With another link in this place, what's dropped here would still be for the person whose link opened the page. */
const address = location.href;
const to = new URLSearchParams(location.hash.slice(1)).get("to");
const guest = to !== null;
let link: DecodedShareKey | null = null;
let home: Step = { at: "start" };
const stuck = (what: "notSecure" | "noPasskeys" | "badLink"): Step => ({ at: "trouble", what, why: { to: "encrypt", name: "" } });

const { secureContext, webauthn } = checkSupport();
if (!secureContext) home = stuck("notSecure");
else if (guest) {
  try {
    link = decodeShareKey(to, new NamespaceSet([RP_ID]));
  } catch {
    home = stuck("badLink");
  }
} else if (!webauthn) home = stuck("noPasskeys");

// ---- the box ----

const canPrf = prfBrowserSupport();
const canShare = () => onTouch() && typeof navigator.share === "function";

const touch = matchMedia("(hover: none)").matches && onTouch();

const outside: Outside = {
  canPrf: () => canPrf,
  touch,
  async focused() {
    // A phone takes a moment to come back from choosing a file, and so does a computer from its passkey window.
    for (let i = 0; i < 16 && !document.hasFocus(); i++) await new Promise((done) => setTimeout(done, 50));
    return document.hasFocus();
  },
  createPasskey: enrollPasskey,
  unlock, recoveryCode, codeOf, makeRecoveryFile, keysIn, kindOf, encrypt, decrypt, saveFile, canSend, sendFile, tooBigFor,
  linkOf: ({ staticPkRaw, namespace }) => `${location.origin}/web/#to=${encodeShareKey(staticPkRaw, namespace)}`,
  canSendLink: canShare,
  oldSite: RP_ID.includes(".") ? `v1.${RP_ID}` : "v1.filekey.app",
  notes: {
    created,
    addCreated: (at) => note("filekey.created", JSON.stringify([...created(), at])),
    names,
    addName: (name) => note("filekey.names", JSON.stringify([...names(), name])),
    backups,
    addBackup: (id) => note("filekey.backups", JSON.stringify([...backups(), id])),
    used: () => recall("filekey.used") === "1",
    setUsed: () => note("filekey.used", "1"),
  },
  now: Date.now,
};

const files = $<HTMLInputElement>("files"), folder = $<HTMLInputElement>("folder");
const where = { guest, touch, folders: "webkitdirectory" in folder };
let shown: Screen;

const view = new View($("box"), press, (name) => flow.type(name));
const flow = new Flow(outside, link, draw, home);

function draw(): void {
  shown = screenOf(flow.step, where);
  view.show(flow.step, shown);
  const start = flow.step.at === "start";
  $("about").hidden = !start;
  if (!start) {
    learn.setAttribute("aria-expanded", "false");
    more.hidden = true;
  }
  around();
}

/** What's around the box depends on whether something is under way in it. */
function around(): void {
  document.querySelectorAll<HTMLButtonElement>("#menu [data-does]").forEach((item) => (item.disabled = !flow.free));
  // Then the browser asks before it leaves the page, in words of its own.
  const asks = () => flow.unsaved || tidying();
  window.onbeforeunload = asks() ? () => asks() || undefined : null;
  showNotice();
}

function press(action: Action): void {
  switch (action) {
    case "files": return files.click();
    case "folder": return folder.click();
    case "copy": return void copy(shown.code ?? shown.link?.url ?? "");
    case "sendLink": return void sendLink(shown.link!.url);
    default:
      flow.act(action);
      around(); // the browser may be asking where to save it now, while the box still looks the same
  }
}

// "Learn more" opens below the first screen, and the page goes down to it. The same link closes it again.
const first = $("first"), learn = $("learn"), more = $("more");
const learning = () => learn.getAttribute("aria-expanded") === "true";
learn.addEventListener("click", () => {
  const open = !learning();
  learn.setAttribute("aria-expanded", String(open));
  if (open) more.hidden = false;
  const behavior = matchMedia("(prefers-reduced-motion: reduce)").matches ? "auto" : "smooth";
  if (open) learn.scrollIntoView({ behavior });
  else first.scrollIntoView({ behavior, block: "end" });
  fold();
});
/** Once it's closed, it goes as soon as the first screen is back. */
function fold(): void {
  if (!learning() && scrollY <= Math.max(0, first.offsetHeight - innerHeight) + 1) more.hidden = true;
}
window.addEventListener("scroll", fold);

async function copy(text: string): Promise<void> {
  const { step } = flow;
  let answer = "Copied";
  try {
    await navigator.clipboard.writeText(text);
  } catch (e) {
    console.error("FileKey: copying failed.", e);
    answer = "Couldn’t Copy";
  }
  if (flow.step !== step) return; // or it would be said of something else
  view.confirm("copy", answer);
  $("says").textContent = answer;
  setTimeout(() => ($("says").textContent = ""), 1600);
}

async function sendLink(url: string): Promise<void> {
  try {
    await navigator.share({ url });
  } catch (e) {
    if ((e as Error).name === "AbortError") return; // they changed their mind
    console.error("FileKey: sending the link failed, so it's copied instead.", e);
    void copy(url);
  }
}

// ---- files ----

/** Another link has been opened in this tab, and the page is about to load again for it. Until then it takes nothing more in. */
function take(collect: () => BundleItem[] | Promise<BundleItem[]>): void {
  if (location.href !== address) return location.reload();
  void flow.add(Promise.resolve(collect()));
}

for (const input of [files, folder]) {
  input.addEventListener("change", () => {
    if (input.files?.length) take(() => collectFromInput(input.files!));
    input.value = ""; // so that the same file can be chosen again
  });
}

// Files can be dropped anywhere on the page. While they're held over it, the browser says so again and again; when that
// stops, they've left.
let held: ReturnType<typeof setTimeout> | undefined;
function hold(ms: number): void {
  clearTimeout(held);
  held = ms ? setTimeout(() => hold(0), ms) : undefined;
  document.body.classList.toggle("dragging", ms > 0);
}
for (const type of ["dragenter", "dragover"] as const) {
  window.addEventListener(type, (e) => {
    e.preventDefault(); // or the browser would open what's dropped, a link say, in place of this page
    if (flow.free && e.dataTransfer?.types.includes("Files")) hold(600);
    else if (e.dataTransfer) e.dataTransfer.dropEffect = "none";
  });
}
window.addEventListener("dragleave", (e) => {
  if (held && !e.relatedTarget) hold(120); // probably out of the window
});
window.addEventListener("drop", (e) => {
  e.preventDefault();
  hold(0);
  openMenu(false);
  if (e.dataTransfer?.types.includes("Files")) take(() => collectFromDrop(e.dataTransfer!));
});

// ---- the menu and the header ----

const menu = $("menu"), menuButton = $("menuBtn"), cover = $("cover");
const menuOpen = () => !cover.hidden;
/** The menu's own lines, or the ones that "Recovery" has. */
function showLevel(id: string): void {
  menu.querySelectorAll<HTMLElement>(".level").forEach((level) => (level.hidden = level.id !== id));
}
function openMenu(open: boolean): void {
  menuButton.setAttribute("aria-expanded", String(open));
  cover.hidden = !open;
  menu.classList.remove("slides");
  if (open) showLevel("mainMenu"); // and not when it closes: it's still there for a moment then
}
menuButton.addEventListener("click", () => openMenu(!menuOpen()));
cover.addEventListener("click", () => openMenu(false));
menu.addEventListener("click", (e) => {
  const item = (e.target as Element).closest<HTMLElement>("a, button");
  if (!item) return;
  const { does, opens } = item.dataset;
  if (opens) {
    menu.classList.add("slides");
    showLevel(opens);
    // The keyboard comes along: to the line that leads back, or to the one that has just been left. With a click, that doesn't show.
    menu.querySelector<HTMLElement>(".level:not([hidden]) [data-opens]")!.focus({ focusVisible: !e.detail } as FocusOptions);
    return;
  }
  openMenu(false);
  if (does) press(does as Action);
});
for (const part of [menuButton, menu]) {
  part.addEventListener("focusout", ({ relatedTarget: next }) => {
    if (next instanceof Node && next !== menuButton && !menu.contains(next)) openMenu(false);
  });
}

window.addEventListener("keydown", (e) => {
  if (e.key !== "Escape" || e.isComposing) return;
  if (menuOpen()) {
    openMenu(false);
    menuButton.focus();
  } else if (view.at !== "ready") flow.close(); // what isn't saved yet only goes away with its own button
});
const brand = $<HTMLAnchorElement>("brand");
if (guest) {
  // They may want to know what FileKey is. If there's something that isn't saved, the browser asks first.
  brand.href = "/";
  brand.setAttribute("aria-label", "FileKey home");
} else {
  brand.addEventListener("click", (e) => {
    if (e.metaKey || e.ctrlKey || e.shiftKey) return; // it opens in another tab or window
    e.preventDefault();
    if (!flow.busy && !flow.unsaved) flow.reset();
  });
}
document.querySelector(".skip")!.addEventListener("click", (e) => {
  e.preventDefault();
  view.focus();
});
$("version").textContent = versions.current;
// Somebody's link was opened in this tab. It's a page of its own, so this one is loaded again, but not while it has something
// that would be gone then. Its own address comes back instead, or it would look like that person's page and encrypt for another.
window.addEventListener("hashchange", () => {
  if (location.href === address) return; // there were two, one right after the other, and this is about the first
  if (!flow.unsaved) return location.reload();
  history.replaceState(null, "", address);
  tell("Finish with this file first, then open the link again.", null, true);
});

// ---- new versions ----
// Every reload gets the newest version anyway (see sw.js). This only says so: in a tab that has been open since before it
// came out, and once to those who have been here before.

const SEEN = "filekey-seen-version";

/** What there is to say under the box, the newest first. They come one at a time, and each stays until it's closed. */
interface Notice { text: string; parts: Node[]; urgent: boolean }
let news: Notice[] = [], telling: Notice | undefined;

/**
 * `anew`: there's more to say, or they've just come back. Otherwise something new only comes up at the start: when a file is
 * saved or shared, the screen stays as it is, and so does what's here.
 */
function showNotice(anew = false): void {
  const { step, idle } = flow; // Update loads the page again
  const saving = step.at === "work" && step.doing === "saving";
  const now = news.find(({ urgent }) => urgent)
    ?? (idle && (anew || step.at === "start") ? news[0] : undefined)
    ?? (idle || saving ? news.find((one) => one === telling) : undefined);
  if (now === telling) return;
  telling = now;
  const notice = $("notice");
  notice.hidden = !now;
  notice.replaceChildren(...(now?.parts ?? [])); // only once it shows, so that screen readers read it out
}

/** Says it under the box, with a button if there's something to do: at once, or as soon as the box has nothing else to do. */
function tell(text: string, action: HTMLElement | null, urgent = false): void {
  const later = el("button", { class: "notice-x", type: "button", "aria-label": "Close" }, icon("close"));
  for (const button of [action, later]) {
    button?.addEventListener("click", () => {
      news = news.filter((other) => other.text !== text); // it may have been said twice
      showNotice(true);
    });
  }
  news.unshift({ text, parts: [el("span", "", text), action, later].filter((part) => part !== null), urgent });
  showNotice(true);
}

/** The version that they've been told about. */
let told = "";
async function checkVersion(): Promise<void> {
  let latest: string | undefined;
  try {
    latest = (await (await fetch("/version.json", { cache: "no-store" })).json()).current;
  } catch {} // offline
  const { current } = versions;
  if (latest && latest !== current) {
    if (latest === told) return;
    told = latest;
    const update = el("button", { type: "button" }, "Update");
    update.addEventListener("click", () => flow.idle && location.reload());
    return void tell("A new version of FileKey is ready.", update);
  }
  const seen = recall(SEEN);
  note(SEEN, current);
  if (seen && seen !== current) tell("FileKey was updated.", el("a", { href: "/changelog/", target: "_blank" }, "What’s New"));
}

// ---- here we go ----

document.body.classList.toggle("guest", guest);
document.body.classList.toggle("touch", touch);
document.body.classList.toggle("no-folders", !where.folders);
draw();
void checkVersion();
setInterval(() => flow.tick(), 5000);
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState !== "visible") return;
  flow.tick();
  showNotice(true);
  void checkVersion();
});
// The browser may keep a page that was left, or put one to sleep, and bring it back later as it was. The keys don't stay for that.
// Nor does a recovery code, once the page was left. In a tab that only sleeps it does: they may be writing it down somewhere else.
window.addEventListener("pagehide", () => flow.leave(), { capture: true });
window.addEventListener("freeze", () => flow.forget(), { capture: true });
if ("serviceWorker" in navigator) navigator.serviceWorker.register("/sw.js").catch(() => {}); // it works offline, and can be installed
