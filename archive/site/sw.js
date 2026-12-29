// FileKey reference — service worker.
// Precaches the app shell so FileKey installs as a PWA and runs fully offline
// (the crypto is all client-side). Strategy: network-first, so an online reload
// always gets fresh code, falling back to cache when offline.
//
// "Network" has to mean the server, not the browser's HTTP cache. So the shell is precached and subresources are
// fetched with cache: "no-cache", which revalidates every time (a cheap 304 when nothing changed). Navigations keep
// their own mode (HTML is served max-age=0, and a reload already revalidates), as do requests that set one
// (version.json is fetched no-store).
const CACHE = "filekey-ref-v9";
// This copy has no homepage: / only leads to the app at /web/, here as on the server (web/_redirects).
// /dist/worker.js is precached so large-file (>=64MB) encrypt/decrypt works offline on first run, not
// only after a prior online large-file op network-cached it.
const SHELL = ["/web/", "/dist/app.js", "/dist/worker.js", "/recover.html", "/manifest.json", "/icon.svg", "/logo.svg", "/fonts/inter.woff2", "/older.js"];
// The raster icons (~9 KB) are cosmetic offline, so they precache best-effort: a flaky
// icon fetch must never abort the whole shell upgrade (addAll is all-or-nothing).
const SHELL_OPTIONAL = ["/icon-192.png", "/icon-512.png", "/apple-touch-icon.png", "/favicon.ico"];

const revalidate = (urls) => urls.map((u) => new Request(u, { cache: "no-cache" }));

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches.open(CACHE)
      .then((c) => c.addAll(revalidate(SHELL)).then(() => c.addAll(revalidate(SHELL_OPTIONAL)).catch(() => {})))
      .then(() => self.skipWaiting()),
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches.keys()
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
  const fresh = req.mode !== "navigate" && req.cache === "default" ? new Request(req, { cache: "no-cache" }) : req;
  // A page is kept under its path alone. The rest of the address can be somebody's contacts on their way here (older.js).
  const key = req.mode === "navigate" ? url.pathname : req;
  event.respondWith(
    fetch(fresh)
      .then((resp) => {
        // Only cache a complete, successful response. Caching a 404/500 would poison the offline shell
        // with an error page; status===200 also skips 206 partials (range requests for the font/media).
        if (resp.ok && resp.status === 200) {
          const copy = resp.clone();
          caches.open(CACHE).then((c) => c.put(key, copy));
        }
        return resp;
      })
      .catch(() =>
        caches.match(key).then((cached) => {
          if (cached) return cached;
          // Offline and uncached: the app's address gets the app, and / leads there. A missed sub-resource gets a real 504, not
          // the wrong page.
          const path = url.pathname;
          if (req.mode === "navigate" && /^\/web(\/|$)/.test(path)) return caches.match("/web/");
          if (req.mode === "navigate" && path === "/") return Response.redirect("/web/");
          return new Response("offline", { status: 504, statusText: "Offline" });
        }),
      ),
  );
});
