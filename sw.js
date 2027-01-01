// Opens fast and works without internet.
// App page: fresh copy when the network answers within 2.5 s, else the last copy on the phone.
// Script libraries (supabase, scanner): kept on the phone, loaded from the phone every time.
const C = "sg-v3";
const LIBS = ["https://cdn.jsdelivr.net/npm/@supabase/supabase-js@2.45.4/dist/umd/supabase.min.js", "https://cdn.jsdelivr.net/npm/html5-qrcode@2.3.8/html5-qrcode.min.js"];
self.addEventListener("install", e => { self.skipWaiting(); e.waitUntil(caches.open(C).then(c => Promise.all(["./", "index.html", "manifest.webmanifest", "icon-192.png", ...LIBS].map(u => c.add(u).catch(() => {}))))); });
self.addEventListener("activate", e => { e.waitUntil(caches.keys().then(k => Promise.all(k.filter(x => x !== C).map(x => caches.delete(x)))).then(() => self.clients.claim())); });
self.addEventListener("fetch", e => {
  if (e.request.method !== "GET") return;
  const u = new URL(e.request.url);
  if (u.hostname === "cdn.jsdelivr.net") {
    e.respondWith(caches.match(e.request).then(hit => hit || fetch(e.request).then(r => { if (r.ok) { const cp = r.clone(); caches.open(C).then(c => c.put(e.request, cp)); } return r; })));
    return;
  }
  if (u.origin !== location.origin) return;
  e.respondWith(new Promise(resolve => {
    let done = false;
    const fromCache = () => caches.match(e.request, { ignoreSearch: true }).then(h => h || caches.match("index.html"));
    const timer = setTimeout(() => fromCache().then(h => { if (h && !done) { done = true; resolve(h); } }), 2500);
    fetch(e.request, { cache: "no-cache" }).then(r => {
      if (r.ok) { const cp = r.clone(); caches.open(C).then(c => c.put(e.request, cp)); }
      clearTimeout(timer); if (!done) { done = true; resolve(r); }
    }).catch(() => { clearTimeout(timer); fromCache().then(h => { if (!done) { done = true; resolve(h || Response.error()); } }); });
  }));
});
