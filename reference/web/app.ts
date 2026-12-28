// FileKey's web app: one box on one page. You drop files into it, your passkey encrypts or decrypts them, and you save them.
//
// This file connects the parts and has what the browser does around the box: dropping and choosing files, the menu, and
// saying that there's a new version.
//   flow.ts   which step comes next
//   words.ts  what each step says
//   view.ts   draws it
//   keys.ts, crypt.ts, save.ts   passkeys, encryption (in worker.ts for big files), and getting files out
import { decodeShareKey, encodeShareKey, NamespaceSet, type DecodedShareKey } from "../src/index.js";
import { collectFromDrop, collectFromInput } from "./bundle.js";
import { decrypt, encrypt, kindOf } from "./crypt.js";
import { Flow, type Action, type Outside, type Step } from "./flow.js";
import { recoveryCode, unlock } from "./keys.js";
import { canSend, onTouch, saveFile, sendFile, tooBigFor } from "./save.js";
import versions from "./version.json";
import { el, icon, View } from "./view.js";
import { checkSupport, deploymentRpId, enrollPasskey, prfBrowserSupport } from "./webauthn.js";
import { screenOf, type Screen } from "./words.js";

const $ = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const RP_ID = deploymentRpId();

// ---- what the browser remembers (flow.ts says what the notes are for) ----

const recall = (key: string) => {
  try {
    return localStorage.getItem(key);
  } catch {
    return null; // The browser keeps nothing for this page. Everything works, it's just always the first visit.
  }
};
const note = (key: string, value: string) => {
  try {
    localStorage.setItem(key, value);
  } catch {}
};
const created = (): number[] => {
  try {
    const list: unknown = JSON.parse(recall("filekey.created") ?? "[]");
    return Array.isArray(list) ? list.filter((at) => typeof at === "number") : [];
  } catch {
    return [];
  }
};

// ---- the link that opened this page, if it's one to send files with: /web/#to=<share key> ----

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

const outside: Outside = {
  canPrf: () => canPrf,
  async focused() {
    // A phone takes a moment to come back from choosing a file, and so does a computer from its passkey window.
    for (let i = 0; i < 16 && !document.hasFocus(); i++) await new Promise((done) => setTimeout(done, 50));
    return document.hasFocus();
  },
  createPasskey: enrollPasskey,
  unlock, recoveryCode, kindOf, encrypt, decrypt, saveFile, canSend, sendFile, tooBigFor,
  linkOf: ({ staticPkRaw, namespace }) => `${location.origin}/web/#to=${encodeShareKey(staticPkRaw, namespace)}`,
  canSendLink: canShare,
  oldSite: RP_ID.includes(".") ? `v1.${RP_ID}` : "v1.filekey.app",
  notes: {
    created,
    addCreated: (at) => note("filekey.created", JSON.stringify([...created(), at])),
    has: (name) => recall(`filekey.${name}`) === "1",
    set: (name) => note(`filekey.${name}`, "1"),
  },
  now: Date.now,
};

const files = $<HTMLInputElement>("files"), folder = $<HTMLInputElement>("folder"), how = $<HTMLButtonElement>("how");
const where = { guest, touch: matchMedia("(hover: none)").matches && onTouch(), folders: "webkitdirectory" in folder };
let shown: Screen;

const view = new View($("box"), press);
const flow = new Flow(outside, link, draw, home);

function draw(): void {
  shown = screenOf(flow.step, where);
  view.show(flow.step, shown);
  document.querySelectorAll<HTMLButtonElement>("#menu [data-does]").forEach((item) => (item.disabled = !flow.free));
  how.disabled = flow.busy;
  showNotice();
}

function press(action: Action): void {
  switch (action) {
    case "files": return files.click();
    case "folder": return folder.click();
    case "copy": return void copy(shown.code ?? shown.link ?? "");
    case "sendLink": return void navigator.share({ url: shown.link }).catch(() => {});
    default: flow.act(action);
  }
}

how.addEventListener("click", () => press("how"));

async function copy(text: string): Promise<void> {
  try {
    await navigator.clipboard.writeText(text);
  } catch (e) {
    return console.error("FileKey: copying failed.", e);
  }
  view.confirm("copy", "Copied");
  $("says").textContent = "Copied";
  setTimeout(() => ($("says").textContent = ""), 1600);
}

// ---- files ----

for (const input of [files, folder]) {
  input.addEventListener("change", () => {
    if (input.files?.length) void flow.add(Promise.resolve(collectFromInput(input.files)));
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
    if (!e.dataTransfer?.types.includes("Files")) return;
    e.preventDefault();
    if (flow.free) return hold(600);
    e.dataTransfer.dropEffect = "none";
  });
}
window.addEventListener("dragleave", (e) => {
  if (held && !e.relatedTarget) hold(120); // probably out of the window
});
window.addEventListener("drop", (e) => {
  if (!e.dataTransfer?.types.includes("Files")) return;
  e.preventDefault(); // or the browser would open them
  hold(0);
  void flow.add(collectFromDrop(e.dataTransfer));
});

// ---- the menu and the header ----

const menu = $("menu"), menuButton = $("menuBtn"), cover = $("cover");
const menuOpen = () => !cover.hidden;
function openMenu(open: boolean): void {
  menuButton.setAttribute("aria-expanded", String(open));
  cover.hidden = !open;
}
menuButton.addEventListener("click", () => openMenu(!menuOpen()));
cover.addEventListener("click", () => openMenu(false));
menu.addEventListener("click", (e) => {
  const item = (e.target as Element).closest<HTMLElement>("a, button");
  if (!item) return;
  openMenu(false);
  if (item.dataset.does) press(item.dataset.does as Action);
});
for (const part of [menuButton, menu]) {
  part.addEventListener("focusout", ({ relatedTarget: next }) => {
    if (next instanceof Node && next !== menuButton && !menu.contains(next)) openMenu(false);
  });
}

window.addEventListener("keydown", (e) => {
  if (e.key !== "Escape") return;
  if (menuOpen()) {
    openMenu(false);
    menuButton.focus();
  } else if (flow.step.at !== "ready") flow.close(); // what isn't saved yet only goes away with the X
});
$("brand").addEventListener("click", (e) => {
  if (e.metaKey || e.ctrlKey || e.shiftKey) return; // it opens in another tab or window
  e.preventDefault();
  if (!flow.unsaved) flow.restart();
});
document.querySelector(".skip")!.addEventListener("click", (e) => {
  e.preventDefault();
  view.focus();
});
$("version").textContent = versions.current;
window.addEventListener("hashchange", () => location.reload()); // somebody's link was opened in this tab

// ---- new versions ----
// Every reload gets the newest version anyway (see sw.js). This only says so: in a tab that has been open since before it
// came out, and once to those who have been here before.

const SEEN = "filekey-seen-version";
let news: HTMLElement[] = [];

function showNotice(): void {
  $("notice").hidden = !news.length || !["start", "saved", "sent"].includes(flow.step.at);
}

function tell(text: string, action: HTMLElement): void {
  const later = el("button", { class: "notice-x", type: "button", "aria-label": "Close" }, icon("close"));
  news = [el("span", "", text), action, later];
  for (const button of [action, later]) button.addEventListener("click", () => { news = []; showNotice(); });
  $("notice").replaceChildren(...news);
  showNotice();
}

let told = false;
async function checkVersion(): Promise<void> {
  if (told) return;
  let latest: string | undefined;
  try {
    latest = (await (await fetch("/version.json", { cache: "no-store" })).json()).current;
  } catch {} // offline
  if (told) return;
  const { current } = versions;
  if (latest && latest !== current) {
    told = true;
    const update = el("button", { type: "button" }, "Update");
    update.addEventListener("click", () => location.reload());
    return tell("A new version of FileKey is ready.", update);
  }
  const seen = recall(SEEN);
  note(SEEN, current);
  if (seen && seen !== current) {
    told = true;
    tell("FileKey was updated.", el("a", { href: "/changelog/", target: "_blank" }, "What’s New"));
  }
}

// ---- here we go ----

document.body.classList.toggle("guest", guest);
draw();
void checkVersion();
document.addEventListener("visibilitychange", () => {
  if (document.visibilityState === "visible") void checkVersion();
});
if ("serviceWorker" in navigator) navigator.serviceWorker.register("/sw.js").catch(() => {}); // it works offline, and can be installed
