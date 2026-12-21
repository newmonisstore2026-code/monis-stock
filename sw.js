// New Monis Production Stocks - service worker: lets the app open with no internet.
// Change VERSION whenever you upload new app files.
const VERSION = "nm-stock-v2.13.0";
const SHELL = ["./", "./index.html", "./styles.css", "./app.js", "./config.js", "./code128.js",
  "./manifest.webmanifest", "./icon-192.png", "./icon-512.png"];

self.addEventListener("install", (e) => {
  self.skipWaiting();
  e.waitUntil(caches.open(VERSION).then((c) => c.addAll(SHELL.map((u) => new Request(u, { cache: "reload" })))));
});

self.addEventListener("activate", (e) => {
  e.waitUntil(
    caches.keys()
      .then((keys) => Promise.all(keys.filter((k) => k !== VERSION).map((k) => caches.delete(k))))
      .then(() => self.clients.claim())
  );
});

// App files: answer from the cache at once (works offline), and refresh the cache
// in the background when online. Database calls (other domain) are never cached.
self.addEventListener("fetch", (e) => {
  const req = e.request;
  const url = new URL(req.url);
  if (req.method !== "GET" || url.origin !== self.location.origin) return;
  const key = req.mode === "navigate" ? "./index.html" : req;
  e.respondWith(
    caches.open(VERSION).then(async (cache) => {
      const cached = await cache.match(key, { ignoreSearch: true });
      const network = fetch(req)
        .then((res) => { if (res && res.ok) cache.put(key, res.clone()); return res; })
        .catch(() => null);
      if (cached) return cached;
      const res = await network;
      return res || new Response("Offline", { status: 503, headers: { "Content-Type": "text/plain" } });
    })
  );
});
