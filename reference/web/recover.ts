// FileKey — Recovery Tool: the entry for the single self-contained recover.html, which people keep, and for the same
// tool as a page of the site, /recovery/, which "Decrypt with Recovery Code…" in the app's menu opens.
//
// Break-glass utility: decrypt your .filekey files using your RECOVERY CODE alone —
// no passkey, no account, no server — even if filekey.app no longer exists. It reuses
// the exact audited core (src/), so it decrypts byte-for-byte what FileKey produced:
//
//     recovery code  ->  master_prk  ->  deriveIdentity(file's namespace)  ->  decrypt
//
// Everything runs locally; recover.html makes zero network requests (enforced by its CSP).
// Bundled into web/recover.html by web/build-recover.ts. The page is in web/build-pages.ts.
import {
  decodeRecoveryAuto,
  deriveIdentity,
  Namespace,
  NamespaceSet,
  FileKeyError,
  type Metadata,
} from "../src/index.js";
import { decryptBlob } from "./blob-decrypt.js";
import { problemWith, tidyCode } from "./typed-code.js";

const LOGO = `<svg viewBox="0 0 22 27" fill="#1377F9" width="26" height="32" aria-hidden="true"><path d="M21.9873 8.81596C21.9827 8.75523 21.9678 8.69679 21.9506 8.63607C21.9334 8.57648 21.9174 8.51919 21.8899 8.46419C21.8807 8.44471 21.8796 8.42409 21.8693 8.40461C19.9924 5.27768 17.349 2.63298 14.2221 0.757408C14.2037 0.74595 14.182 0.74595 14.1625 0.735638C14.1086 0.708138 14.0525 0.692095 13.9929 0.674909C13.931 0.657721 13.8715 0.64168 13.8084 0.638242C13.7878 0.638242 13.7706 0.62793 13.75 0.62793H5.5C2.46693 0.62793 0 3.09492 0 6.12793V20.7946C0 23.8277 2.46699 26.2946 5.5 26.2946H16.5C19.5331 26.2946 22 23.8276 22 20.7946V8.87793C22 8.85616 21.9896 8.83773 21.9873 8.81596ZM19.3748 7.96116H18.3332C16.312 7.96116 14.6666 6.31573 14.6666 4.29449V3.25292C16.4793 4.55459 18.073 6.14839 19.3748 7.96116ZM16.4999 24.4612H5.49992C3.47867 24.4612 1.83325 22.8157 1.83325 20.7945V6.12783C1.83325 4.10658 3.47867 2.46116 5.49992 2.46116H12.8332V4.29449C12.8332 7.32756 15.3002 9.79449 18.3332 9.79449H20.1666V20.7945C20.1666 22.8157 18.5212 24.4612 16.4999 24.4612ZM14.6666 14.5462V12.5444C14.6666 10.5232 13.0212 8.87777 10.9999 8.87777C8.97867 8.87777 7.33325 10.5232 7.33325 12.5444V14.5462C6.26877 14.9266 5.49992 15.9338 5.49992 17.1278V19.8778C5.49992 21.3937 6.73397 22.6278 8.24992 22.6278H13.7499C15.2659 22.6278 16.4999 21.3937 16.4999 19.8778V17.1278C16.4999 15.9338 15.7311 14.9266 14.6666 14.5462ZM9.16658 12.5444C9.16658 11.5338 9.98929 10.7111 10.9999 10.7111C12.0105 10.7111 12.8332 11.5338 12.8332 12.5444V14.3778H9.16658V12.5444ZM14.6666 19.8778C14.6666 20.3831 14.2552 20.7944 13.7499 20.7944H8.24992C7.74459 20.7944 7.33325 20.3831 7.33325 19.8778V17.1278C7.33325 16.6224 7.74459 16.2111 8.24992 16.2111H13.7499C14.2552 16.2111 14.6666 16.6224 14.6666 17.1278V19.8778Z"/></svg>`;

const CSS = `
*{box-sizing:border-box}
body{margin:0;font-family:-apple-system,system-ui,"Segoe UI",Roboto,sans-serif;color:#0d0d0d;background:#fff;line-height:1.5;-webkit-font-smoothing:antialiased}
.wrap{max-width:640px;margin:0 auto;padding:44px 24px 96px}
.hd{display:flex;align-items:center;gap:11px;margin-bottom:8px}
.hd h1{font-size:22px;font-weight:700;margin:0;letter-spacing:-.02em}
.sub{color:#555;margin:0 0 30px;font-size:15px}
.step{margin:0 0 22px}
.step label{display:block;font-weight:600;font-size:14px;margin-bottom:7px}
.hint{color:#888;font-size:13px;margin:7px 0 0}
textarea,input[type=text]{width:100%;border:1px solid #0000001f;border-radius:10px;padding:12px 14px;font-size:15px;font-family:inherit;color:#0d0d0d;outline:none;background:#fff}
textarea{display:block;min-height:84px;padding-right:50px;resize:vertical;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;line-height:1.6}
.field{position:relative}
#eye,#files_list button{width:44px;height:44px;padding:0;border:none;border-radius:8px;background:none;color:#777;cursor:pointer;-webkit-tap-highlight-color:transparent}
#eye:hover,#files_list button:hover{color:#0d0d0d}
#eye svg,#files_list svg{display:block;margin:auto}
#eye{position:absolute;top:3px;right:3px}
textarea:focus,input[type=text]:focus{border-color:#1377f9aa}
#drop{border:1.5px dashed #c8c8ce;border-radius:12px;padding:26px;text-align:center;color:#666;cursor:pointer;background:#fbfbfd;font-size:14px}
#drop:hover{border-color:#9aa}
#drop.over{border-color:#1377F9;background:#1377f90d;color:#1377F9}
#files_list{list-style:none;padding:0;margin:12px 0 0}
#files_list li{display:flex;align-items:center;gap:8px;font-size:13px;color:#444;font-family:ui-monospace,SFMono-Regular,Menlo,monospace;word-break:break-all}
#files_list span{flex:1;padding:3px 0}
#files_list button{flex:none;height:28px;margin-right:3px}
@media (pointer:coarse){#files_list button{height:44px}}
#go{background:#1377F9;color:#fff;border:none;border-radius:10px;padding:13px 22px;font-size:15px;font-weight:600;cursor:pointer;font-family:inherit}
#go:hover{background:#0e63d6}
#go:disabled{opacity:.5;cursor:default}
#out{margin-top:24px;display:flex;flex-direction:column;gap:10px}
.res{border:1px solid #0000001a;border-radius:10px;padding:12px 14px;display:flex;align-items:center;gap:12px;font-size:14px}
.res.ok{background:#34c75914;border-color:#34c75955}
.res.err{background:#ff3b3010;border-color:#ff3b3055}
.res .name{flex-grow:1;word-break:break-all}
.res a{color:#1377F9;font-weight:600;text-decoration:none;white-space:nowrap;cursor:pointer}
.res a:hover{text-decoration:underline}
#msg{font-size:14px;color:#c1121f;margin:12px 0 0}
.note{margin-top:42px;font-size:12.5px;color:#999;border-top:1px solid #0000000f;padding-top:16px;line-height:1.6}
.note b{color:#666}
`;

const MARKUP = `
<div class="wrap">
  <div class="hd">${LOGO}<h1>FileKey · Offline Recovery</h1></div>
  <p class="sub">Decrypt your FileKey files with your <b>recovery code</b>. No passkey, no account, no server. Works even if filekey.app is gone. Everything happens on this device.</p>

  <div class="step">
    <label for="rec">1 &middot; Your recovery code</label>
    <div class="field"><textarea id="rec" spellcheck="false" autocapitalize="off" autocorrect="off" autocomplete="off" placeholder="Insert your 24 recovery words"></textarea><button id="eye" type="button"></button></div>
  </div>

  <div class="step">
    <label for="site">2 &middot; FileKey site</label>
    <input id="site" type="text" spellcheck="false" autocapitalize="off" autocorrect="off" autocomplete="off" value="filekey.app">
    <p class="hint">The site your files were encrypted on (usually filekey.app). Files are cryptographically bound to their site.</p>
  </div>

  <div class="step">
    <label>3 &middot; Your .filekey files</label>
    <div id="drop">Drop files here, or click to choose</div>
    <input id="picker" type="file" multiple hidden>
    <ul id="files_list"></ul>
  </div>

  <button id="go">Decrypt</button>
  <p id="msg" hidden></p>
  <div id="out"></div>

  <p class="note"><b>100% offline.</b> This page makes no network requests. Your recovery code and files never leave this device. It runs the same open-source cryptography as FileKey. Save this file somewhere safe; you don't need the internet to use it.</p>
</div>
`;

// The page brings these fields along, in the site's own look.
if (!document.getElementById("rec")) {
  const style = document.createElement("style");
  style.textContent = CSS;
  document.head.appendChild(style);
  document.body.innerHTML = MARKUP;
}

const byId = <T extends HTMLElement>(id: string) => document.getElementById(id) as T;
const recEl = byId<HTMLTextAreaElement>("rec");
const eyeEl = byId<HTMLButtonElement>("eye");
const siteEl = document.getElementById("site") as HTMLInputElement | null; // the page doesn't ask: it's the site that it's on
const dropEl = byId<HTMLElement>("drop");
const pickerEl = byId<HTMLInputElement>("picker");
const listEl = byId<HTMLElement>("files_list");
const outEl = byId<HTMLElement>("out");
const msgEl = byId<HTMLElement>("msg");
const goEl = byId<HTMLButtonElement>("go");

const chosen: File[] = [];

const escapeHtml = (s: string) =>
  s.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;").replace(/"/g, "&quot;");
// The number and its unit stay on one line.
const fmtSize = (n: number) => (n < 1024 ? `${n}\u00a0B` : n < 1048576 ? `${(n / 1024).toFixed(1)}\u00a0KB` : n < 1073741824 ? `${(n / 1048576).toFixed(1)}\u00a0MB` : `${(n / 1073741824).toFixed(2)}\u00a0GB`);
// Also strip Unicode bidi override/isolate controls (U+202A–202E, U+2066–2069): a sender-controlled
// filename can otherwise use RLO to disguise its extension on display/save (e.g. "x<RLO>gpj.exe").
const sanitize = (n: string) => (n.replace(/[\u202a-\u202e\u2066-\u2069]/g, "").replace(/[/\\]/g, "_").replace(/[\x00-\x1f]/g, "").trim() || "decrypted").slice(0, 200);

const icon = (path: string, size: number) =>
  `<svg viewBox="0 0 24 24" width="${size}" height="${size}" fill="none" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" aria-hidden="true"><path d="${path}"/></svg>`;

function addFiles(fl: FileList | null) {
  for (const file of Array.from(fl ?? [])) {
    chosen.push(file);
    const li = document.createElement("li"), x = document.createElement("button");
    li.innerHTML = `<span>${escapeHtml(file.name)} &middot; ${fmtSize(file.size)}</span>`;
    x.type = "button";
    x.setAttribute("aria-label", `Remove ${file.name}`);
    x.innerHTML = icon("M6 6l12 12M18 6 6 18", 20);
    x.addEventListener("click", () => {
      chosen.splice(chosen.indexOf(file), 1);
      // With the keyboard, the next X is at hand then.
      if (x.matches(":focus-visible")) ((li.nextElementSibling ?? li.previousElementSibling)?.querySelector("button") ?? dropEl).focus();
      li.remove();
    });
    li.append(x);
    listEl.append(li);
  }
}
function setMsg(t: string) {
  msgEl.textContent = t;
  msgEl.hidden = !t;
  if (t) msgEl.scrollIntoView({ block: "nearest" });
}

// The eye in the field is open while the code can be read there. A tap crosses it out, and then there are dots.
const EYE = "M2.75 12C4.95 8.05 8.05 5.75 12 5.75s7.05 2.3 9.25 6.25c-2.2 3.95-5.3 6.25-9.25 6.25S4.95 15.95 2.75 12ZM12 9.1a2.9 2.9 0 1 0 0 5.8 2.9 2.9 0 0 0 0-5.8Z";
const EYE_CROSSED_OUT = "M16.87 16.87c-1.44.9-3.07 1.38-4.87 1.38-3.95 0-7.05-2.3-9.25-6.25 1.2-2.15 2.66-3.81 4.38-4.87M9.48 6.09c.8-.23 1.64-.34 2.52-.34 3.95 0 7.05 2.3 9.25 6.25-.73 1.31-1.56 2.44-2.49 3.37M14.05 14.05a2.9 2.9 0 0 1-4.1-4.1M4 4l16 16";
let hidden = false;
function drawEye() {
  // The dots are so close together that they don't need more lines than the words, and the field stays as high as it is: nothing moves.
  Object.assign(recEl.style, hidden
    ? { webkitTextSecurity: "disc", letterSpacing: "-.1em", minHeight: `${recEl.getBoundingClientRect().height}px` }
    : { webkitTextSecurity: "", letterSpacing: "", minHeight: "" });
  eyeEl.setAttribute("aria-label", hidden ? "Show the code" : "Hide the code");
  eyeEl.innerHTML = icon(hidden ? EYE_CROSSED_OUT : EYE, 24);
}
if ("webkitTextSecurity" in recEl.style) drawEye(); // Firefox has it too, since 2023
else eyeEl.remove();
eyeEl.addEventListener("click", () => { hidden = !hidden; drawEye(); });
eyeEl.addEventListener("mousedown", (ev) => ev.preventDefault()); // whoever is typing can go on

dropEl.addEventListener("click", () => pickerEl.click());
pickerEl.addEventListener("change", () => { addFiles(pickerEl.files); pickerEl.value = ""; });
// Files can be dropped anywhere: next to the box, the browser would open them, and what was typed here would be gone.
for (const e of ["dragenter", "dragover", "dragleave", "drop"]) document.addEventListener(e, (ev) => {
  const { dataTransfer } = ev as DragEvent;
  if (!dataTransfer?.types.includes("Files")) return;
  ev.preventDefault();
  dropEl.classList.toggle("over", e === "dragenter" || e === "dragover");
  if (e === "drop") addFiles(dataTransfer.files);
});
goEl.addEventListener("click", () => void run());

/** The code doesn't stay here any longer than the app shows one (CODE_STAYS in flow.ts), counted from the last thing that somebody did. */
const CODE_STAYS = 15 * 60_000;
let used = Date.now();
for (const e of ["pointerdown", "keydown", "input", "change", "drop"]) addEventListener(e, () => { used = Date.now(); }, { capture: true });
function forgetCode() {
  if (!recEl.value) return;
  recEl.value = "";
  setMsg(""); // it can have some of the words
}
const lapse = () => { if (Date.now() - used >= CODE_STAYS) forgetCode(); };
setInterval(lapse, 5000);
document.addEventListener("visibilitychange", lapse); // in a tab that sleeps, no timer runs
// Whoever goes back to this page later doesn't find the code there, either.
addEventListener("pagehide", forgetCode);

// Canonicalize a pasted site to a bare lowercase host (handles https://host/path, ports, trailing dot).
function canonSite(s: string): string {
  const host = s.trim().toLowerCase().replace(/^[a-z]+:\/\//, "").replace(/[/:?#].*$/, "").replace(/\.$/, "");
  // Match the app's deploymentRpId normalization (registrable domain) so a file encrypted on a
  // subdomain deployment recovers under the same namespace the app used to encrypt it.
  if (host === "localhost") return host;
  const parts = host.split(".");
  return parts.length > 2 ? parts.slice(-2).join(".") : host;
}

function download(blob: Blob, name: string) {
  const a = document.createElement("a");
  a.href = URL.createObjectURL(blob);
  a.download = name;
  a.click();
  // The browser reads the Blob after click() returns, so keep the URL valid for a while: about 1 s per MB,
  // at least a minute and at most ten (the same allowance as the app's own save).
  setTimeout(() => URL.revokeObjectURL(a.href), Math.min(600_000, Math.max(60_000, Math.ceil(blob.size / 1048576) * 1000)));
}

function addOk(srcName: string, meta: Metadata, plaintext: Blob) {
  const name = sanitize(meta.filename || srcName.replace(/\.filekey$/i, "") || "decrypted");
  const row = document.createElement("div");
  row.className = "res ok";
  row.innerHTML = `<span class="name">✓ <b>${escapeHtml(name)}</b> &middot; ${fmtSize(plaintext.size)}</span>`;
  const a = document.createElement("a");
  a.textContent = "Download";
  a.href = "#"; // or the keyboard wouldn't get to it
  a.addEventListener("click", (ev) => { ev.preventDefault(); download(plaintext, name); });
  row.appendChild(a);
  outEl.appendChild(row);
}
function addErr(srcName: string, e: unknown) {
  const code = e instanceof FileKeyError ? e.code : "";
  const why =
    code === "wrong_namespace" ? `encrypted for a different site${siteEl ? " (set the correct domain in step 2)" : ""}`
    : code === "bad_magic" ? "not an encrypted FileKey file"
    : code === "truncated" ? "not a complete FileKey file"
    : code === "auth_failed" ? "couldn't decrypt (wrong recovery code, or this file wasn't encrypted for you)"
    : code === "out_of_space" ? "decrypted, but this browser ran out of room to keep it (try a normal window, not a private one, or free up disk space)"
    : (e as Error).message || "couldn't read this file";
  const row = document.createElement("div");
  row.className = "res err";
  row.innerHTML = `<span class="name">✗ ${escapeHtml(srcName)}: ${escapeHtml(why)}</span>`;
  outEl.appendChild(row);
}

async function run() {
  setMsg("");
  outEl.innerHTML = "";
  const code = tidyCode(recEl.value);
  const siteRaw = siteEl ? siteEl.value.trim() : location.hostname;
  const site = canonSite(siteRaw);
  const problem = problemWith(code);
  if (problem) { setMsg(problem); return; }
  if (!chosen.length) { setMsg("Add at least one .filekey file."); return; }

  let nsSet: NamespaceSet;
  try { nsSet = new NamespaceSet([site]); }
  catch { setMsg(`"${siteRaw}" isn't a valid site domain.`); return; }

  let masterPrk: Uint8Array;
  try { masterPrk = decodeRecoveryAuto(code, nsSet).masterPrk; }
  catch (e) {
    setMsg((e as FileKeyError).code === "wrong_namespace"
      ? `That recovery code is for a different site.${siteEl ? " Set the correct domain in step 2." : ""}`
      : `That doesn't look like a valid recovery code: ${(e as Error).message}`);
    return;
  }

  goEl.disabled = true;
  goEl.textContent = "Decrypting…";
  // Big files take a while, so show how far the current one has got (repainted at most every 100 ms).
  let painted = 0;
  const progress = (done: number, total: number) => {
    const now = Date.now();
    if (now - painted < 100) return;
    painted = now;
    goEl.textContent = `Decrypting… ${fmtSize(done)} of ${fmtSize(total)}`;
  };
  // One after the other. What's added meanwhile comes too, and what's taken out before its turn doesn't.
  const done = new Set<File>();
  for (let f; (f = chosen.find((file) => !done.has(file))); done.add(f)) {
    let copy: Uint8Array | undefined; // each identity has one of masterPrk
    try {
      // Streamed, so files bigger than memory open: read in slices, plaintext kept as Blob parts. Still
      // all-or-nothing: decryptBlob returns only after the whole file authenticated, and throws (offering
      // nothing) on a wrong key, tampering, or truncation.
      const res = await decryptBlob(f, nsSet, async (ns: Namespace) => {
        const identity = await deriveIdentity(masterPrk, ns);
        copy = identity.masterPrk;
        return identity;
      }, progress);
      addOk(f.name, res.metadata, res.blob);
    } catch (e) {
      addErr(f.name, e);
    } finally {
      copy?.fill(0);
    }
  }
  masterPrk.fill(0);
  goEl.disabled = false;
  goEl.textContent = "Decrypt";
  outEl.scrollIntoView({ block: "nearest" });
}

// Defensive: Web Crypto needs a secure context. file:// IS a secure context in major desktop
// browsers, but if one ever withholds it for local files, fail loudly instead of cryptically.
if (typeof crypto === "undefined" || !crypto.subtle) {
  setMsg("Your browser disabled secure crypto for local files. Open this page over http(s)/localhost (e.g. run a local server in this folder), or try Chrome or Firefox.");
  goEl.disabled = true;
}
