const scopeUrl = new URL(self.registration.scope);
const CACHE_PREFIX = `icloud-photos-backup-web-${encodeURIComponent(scopeUrl.pathname)}:`;
const CACHE_NAME = `${CACHE_PREFIX}v1`;
const SHELL_FILES = [
  "./index.html",
  "./styles.css",
  "./app.js",
  "./manifest.webmanifest",
  "./icons/icon-192.png",
  "./icons/icon-512.png",
  "./icons/apple-touch-icon.png",
];

const appShellUrl = new URL("./index.html", scopeUrl);
const scopeRootPath = scopeUrl.pathname;
const indexPath = appShellUrl.pathname;

function isRequestInsideScope(requestUrl) {
  return requestUrl.origin === scopeUrl.origin && requestUrl.pathname.startsWith(scopeUrl.pathname);
}

function isKnownShellNavigation(requestUrl) {
  return requestUrl.pathname === scopeRootPath || requestUrl.pathname === indexPath;
}

self.addEventListener("install", (event) => {
  event.waitUntil(
    caches
      .open(CACHE_NAME)
      .then((cache) =>
        cache.addAll(
          SHELL_FILES.map((file) => new Request(new URL(file, scopeUrl), { cache: "reload" })),
        ),
      ),
  );
});

self.addEventListener("activate", (event) => {
  event.waitUntil(
    caches
      .keys()
      .then((cacheNames) =>
        Promise.all(
          cacheNames
            .filter((cacheName) => cacheName.startsWith(CACHE_PREFIX) && cacheName !== CACHE_NAME)
            .map((cacheName) => caches.delete(cacheName)),
        ),
      )
      .then(() => self.clients.claim()),
  );
});

self.addEventListener("fetch", (event) => {
  const { request } = event;
  const requestUrl = new URL(request.url);

  if (request.method !== "GET" || !isRequestInsideScope(requestUrl)) {
    return;
  }

  if (request.mode === "navigate") {
    if (!isKnownShellNavigation(requestUrl)) {
      return;
    }

    event.respondWith(
      caches.open(CACHE_NAME).then(async (cache) => {
        const cachedShell = await cache.match(appShellUrl);
        if (cachedShell) {
          return cachedShell;
        }

        try {
          return await fetch(request);
        } catch {
          return Response.error();
        }
      }),
    );
    return;
  }

  event.respondWith(
    caches
      .open(CACHE_NAME)
      .then((cache) => cache.match(request))
      .then((cachedResponse) => cachedResponse || fetch(request)),
  );
});
