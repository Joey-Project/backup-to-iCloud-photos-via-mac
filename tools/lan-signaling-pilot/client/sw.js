const CACHE_NAME = "home-photo-vault-lan-probe-v1";
const SHELL_PATHS = ["", "index.html", "styles.css", "client.mjs", "manifest.webmanifest"];

function shellUrls() {
  return SHELL_PATHS.map(path => new URL(path, self.registration.scope).href);
}

self.addEventListener("install", event => {
  event.waitUntil(caches.open(CACHE_NAME).then(cache => cache.addAll(shellUrls())));
  self.skipWaiting();
});

self.addEventListener("activate", event => {
  event.waitUntil(Promise.all([
    self.clients.claim(),
    caches.keys().then(names => Promise.all(names
      .filter(name => name.startsWith("home-photo-vault-lan-probe-") && name !== CACHE_NAME)
      .map(name => caches.delete(name))))
  ]));
});

self.addEventListener("fetch", event => {
  const request = event.request;
  if (request.method !== "GET") return;
  const url = new URL(request.url);
  if (url.origin !== self.location.origin) return;
  const allowed = shellUrls();
  if (!allowed.includes(url.href)) return;
  event.respondWith(caches.open(CACHE_NAME).then(async cache => {
    const cached = await cache.match(request);
    if (cached) return cached;
    const response = await fetch(request);
    if (response.ok) await cache.put(request, response.clone());
    return response;
  }));
});
