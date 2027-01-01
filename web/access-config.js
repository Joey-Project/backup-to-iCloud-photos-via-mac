export const ACCESS_API_PREFIX = "/api/access-v1/";
export const LOCAL_API_PREFIX = "/api/local-v1/";
export const PILOT_FIXTURE_SIZE = 475;
export const PILOT_FIXTURE_SHA256 = "d5a71e8d89040b8861be4ccb7e224beaafbc691a8b0920176a39018dd471d70f";

export function validateHttpsOrigin(value) {
  if (typeof value !== "string" || value.length === 0) {
    throw new TypeError("An HTTPS origin must be a non-empty string.");
  }

  let parsed;
  try {
    parsed = new URL(value);
  } catch {
    throw new TypeError("The value must be an exact HTTPS origin.");
  }
  if (parsed.protocol !== "https:" || parsed.origin !== value || parsed.pathname !== "/" ||
      parsed.search !== "" || parsed.hash !== "" || parsed.username !== "" || parsed.password !== "") {
    throw new TypeError("The value must be an exact HTTPS origin.");
  }
  return value;
}

export function parseAccessConfiguration(apiOrigin, webOrigin) {
  if (apiOrigin === undefined && webOrigin === undefined) return null;
  if (apiOrigin === undefined || webOrigin === undefined) {
    throw new TypeError("Both Access origins must be configured together.");
  }

  const normalizedApiOrigin = validateHttpsOrigin(apiOrigin);
  const normalizedWebOrigin = validateHttpsOrigin(webOrigin);
  if (normalizedApiOrigin === normalizedWebOrigin) {
    throw new TypeError("The Access API and web origins must be distinct.");
  }
  return { apiOrigin: normalizedApiOrigin, webOrigin: normalizedWebOrigin };
}

export function getTransportMode(accessConfiguration, locationOrigin, configuredMode = "") {
  if (configuredMode === "lan") return "lan";
  if (accessConfiguration && locationOrigin === accessConfiguration.webOrigin) return "access";

  let location;
  try {
    location = new URL(locationOrigin);
  } catch {
    return "unavailable";
  }
  if (location.origin !== locationOrigin || location.protocol !== "http:" || location.hostname !== "127.0.0.1") {
    return "unavailable";
  }
  return "local";
}

export function accessApiPathFromLocalPath(localPath) {
  if (typeof localPath !== "string" || !localPath.startsWith(LOCAL_API_PREFIX) || localPath.startsWith("//")) {
    throw new TypeError("Only local API routes can be mapped to the Access API.");
  }
  return `${ACCESS_API_PREFIX}${localPath.slice(LOCAL_API_PREFIX.length)}`;
}

export function accessLoginUrl(apiOrigin) {
  return `${validateHttpsOrigin(apiOrigin)}/access/login`;
}

export function accessQueueDatabaseName(apiOrigin) {
  return `home-photo-vault-upload-queue-access-${encodeURIComponent(validateHttpsOrigin(apiOrigin))}`;
}

export function isPilotFixtureManifest(sha256, size) {
  return sha256 === PILOT_FIXTURE_SHA256 && size === PILOT_FIXTURE_SIZE;
}

export function isAllowedTaskForTransport(transportMode, sha256, size, body = null, bundledFixture = null) {
  if (transportMode === "local" || transportMode === "lan") return true;
  if (transportMode !== "access" || !isPilotFixtureManifest(sha256, size)) return false;
  return body === null || (bundledFixture !== null && body === bundledFixture);
}
