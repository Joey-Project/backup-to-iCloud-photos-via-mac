const scopeUrl = new URL(self.registration.scope);
const CACHE_PREFIX = `icloud-photos-backup-web-${encodeURIComponent(scopeUrl.pathname)}:`;
const CACHE_VERSION = "development";
const CACHE_NAME = `${CACHE_PREFIX}${CACHE_VERSION}`;
const SHELL_FILES = ["./index.html"];

const appShellUrl = new URL("./index.html", scopeUrl);
const scopeRootPath = scopeUrl.pathname;
const indexPath = appShellUrl.pathname;
const apiPath = new URL("./api/local-v1/", scopeUrl).pathname;

function isRequestInsideScope(requestUrl) {
  return requestUrl.origin === scopeUrl.origin && requestUrl.pathname.startsWith(scopeUrl.pathname);
}

function isKnownShellNavigation(requestUrl) {
  return requestUrl.pathname === scopeRootPath || requestUrl.pathname === indexPath;
}

function isApiRequest(request, requestUrl) {
  return requestUrl.pathname.startsWith(apiPath) || request.headers.has("authorization");
}

function isCacheableResponse(response) {
  if (!response.ok || response.type !== "basic") return false;
  const cacheControl = response.headers.get("cache-control") ?? "";
  return !/(?:^|[,\s])(?:no-store|private)(?:[,\s]|$)/i.test(cacheControl);
}

self.addEventListener("install", (event) => {
  event.waitUntil(
    // This build-time list is exact; Cache Storage intentionally stores these assets even when the receiver marks them no-store.
    caches.open(CACHE_NAME).then((cache) =>
      cache.addAll(SHELL_FILES.map((file) => new Request(new URL(file, scopeUrl), { cache: "reload" }))),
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
  if (request.method !== "GET" || !isRequestInsideScope(requestUrl) || isApiRequest(request, requestUrl)) {
    return;
  }

  if (request.mode === "navigate") {
    if (!isKnownShellNavigation(requestUrl)) return;
    event.respondWith(
      caches.open(CACHE_NAME).then(async (cache) => {
        try {
          const response = await fetch(request);
          if (isCacheableResponse(response)) await cache.put(appShellUrl, response.clone());
          return response;
        } catch {
          return (await cache.match(appShellUrl)) ?? Response.error();
        }
      }),
    );
    return;
  }

  event.respondWith(
    caches.open(CACHE_NAME).then(async (cache) => {
      const cachedResponse = await cache.match(request);
      if (cachedResponse) return cachedResponse;
      try {
        const response = await fetch(request);
        if (isCacheableResponse(response)) await cache.put(request, response.clone());
        return response;
      } catch {
        return Response.error();
      }
    }),
  );
});
