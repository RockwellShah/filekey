// FileKey reference — service worker.
// Precaches the app shell so FileKey installs as a PWA and runs fully offline
// (the crypto is all client-side). Strategy: network-first, so an online reload
// always gets fresh code, falling back to cache when offline.
//
// "Network" has to mean the server, not the browser's HTTP cache: Cloudflare's Browser Cache TTL stretches
// the scripts (/dist/*.js, /sw.js, /home.js, /blog.js) to max-age=14400, and a plain fetch(req) would
// serve that copy for up to 4 hours after a deploy (the Update button's reload included). So the shell is
// precached and subresources are fetched with cache: "no-cache", which revalidates every time (a cheap 304
// when nothing changed). vercel.json also sends Cache-Control: no-cache for those scripts. Navigations keep
// their own mode (HTML is served max-age=0, and a reload already revalidates), as do requests that set one
// (version.json is fetched no-store).
const CACHE = "filekey-ref-v10";
// The app lives at /web/, with /blog.js for its light and dark switch; / is the homepage. The homepage and /home.js
// are precached too: a copy installed before the app moved still starts at /, and home.js sends that launch on to
// /web/, so it must work offline.
// /dist/crypt-worker.js is precached so large-file (>=64MB) encrypt/decrypt works offline on first run, not
// only after a prior online large-file op network-cached it.
// /recovery/ and /dist/recover.js decrypt with a recovery code, and /recover.html is the same as a file for keeping.
const SHELL = ["/web/", "/blog.js", "/dist/app.js", "/dist/crypt-worker.js", "/recovery/", "/dist/recover.js", "/recover.html", "/manifest.json", "/icon.svg", "/logo.svg", "/fonts/inter.woff2", "/", "/home.js"];
// These aren't needed to encrypt or decrypt: the raster icons (~9 KB), and the pages that the menu opens (~125 KB). Each is
// precached if it can be, since a flaky fetch of one must never abort the whole shell upgrade (addAll is all-or-nothing).
const SHELL_OPTIONAL = [
  "/icon-192.png", "/icon-512.png", "/apple-touch-icon.png", "/favicon.ico",
  "/changelog/", "/terms/", "/privacy/", "/license/",
];

const revalidate = (url) => new Request(url, { cache: "no-cache" });

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE)
      .then((c) => c.addAll(SHELL.map(revalidate)).then(() => Promise.all(SHELL_OPTIONAL.map((url) => c.add(revalidate(url)).catch(() => {})))))
      .then(() => self.skipWaiting()),
  );
});

// Tabs that have been open since before 1.14 still ask for /dist/worker.js, also offline. The copy that's about to go has it.
async function keepOldWorker() {
  const worker = await caches.match("/dist/worker.js");
  if (worker) await (await caches.open(CACHE)).put("/dist/worker.js", worker);
}

self.addEventListener("activate", (event) => {
  event.waitUntil(
    keepOldWorker()
      .catch(() => {})
      .then(() => caches.keys())
      .then((keys) => Promise.all(keys.filter((k) => k !== CACHE).map((k) => caches.delete(k))))
      .then(() => self.clients.claim()),
  );
});

self.addEventListener("fetch", (event) => {
  const req = event.request;
  if (req.method !== "GET") return;
  const url = new URL(req.url);
  // Let cross-origin requests (e.g. the web font) go straight to the network.
  if (url.origin !== self.location.origin) return;
  // The Mac download (/mac/FileKey.dmg, about 2 MB) and the Mac page's video (/mac/video.mp4, about 12 MB) are
  // never worth keeping offline: pass them straight through. The video also needs its Range header, which the
  // copy made below (new Request(req, {...}) on a no-cors request) would drop, so it would arrive whole every time.
  if (/\.(dmg|mp4)$/.test(url.pathname)) return;
  const fresh = req.mode !== "navigate" && req.cache === "default" ? new Request(req, { cache: "no-cache" }) : req;
  // A page is the same whatever its address has after a "?", so there's one copy of it. With several, an old one could stay
  // behind and meet the new scripts when there's no connection.
  const key = req.mode === "navigate" ? url.pathname : req;
  event.respondWith(
    fetch(fresh)
      .then((resp) => {
        if (resp.status >= 500) throw resp; // a server that's down is as good as no connection
        // Only cache a complete, successful response. Caching a 404 would poison the offline shell
        // with an error page; status===200 also skips 206 partials (range requests for the font/media).
        // version.json asks for no-store: offline, a copy could promise an update that can't be had.
        if (resp.ok && resp.status === 200 && req.cache !== "no-store") {
          const copy = resp.clone();
          caches.open(CACHE).then((c) => c.put(key, copy));
        }
        return resp;
      })
      .catch((failed) =>
        caches.match(key).then((cached) => {
          if (cached) return cached;
          // Offline and uncached: the app's address gets the app, whatever comes after it, and
          // the homepage's gets the homepage. The policy and Mac pages are their own documents, so
          // don't pass another page off as them; a missed sub-resource gets a real error, not the wrong page.
          const path = url.pathname;
          if (req.mode === "navigate" && /^\/web(\/|$)/.test(path)) return caches.match("/web/");
          if (req.mode === "navigate" && (path === "/" || path === "/index.html")) return caches.match("/");
          return failed instanceof Response ? failed : new Response("offline", { status: 504, statusText: "Offline" });
        }),
      ),
  );
});
