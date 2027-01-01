import { createHash } from "node:crypto";
import { readFileSync, readdirSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
import { defineConfig, loadEnv } from "vite";
import { parseAccessConfiguration } from "./access-config.js";

const webRoot = dirname(fileURLToPath(import.meta.url));
const serviceWorkerTemplate = readFileSync(resolve(webRoot, "service-worker.js"), "utf8");
const requiredShellFiles = [
  "manifest.webmanifest",
  "icons/icon-192.png",
  "icons/icon-512.png",
  "icons/apple-touch-icon.png",
];

function listFiles(directory, prefix = "") {
  return readdirSync(directory, { withFileTypes: true }).flatMap((entry) => {
    const relativePath = prefix ? `${prefix}/${entry.name}` : entry.name;
    const absolutePath = resolve(directory, entry.name);
    return entry.isDirectory()
      ? listFiles(absolutePath, relativePath)
      : [relativePath];
  });
}

function precacheBuiltApplication() {
  return {
    name: "precache-built-photo-vault-application",
    apply: "build",
    closeBundle() {
      const outputRoot = resolve(webRoot, "dist");
      const outputFiles = listFiles(outputRoot);
      const applicationAssets = outputFiles
        .filter((fileName) => fileName.startsWith("assets/") && /\.(?:js|css)$/.test(fileName))
        .sort();
      if (applicationAssets.length === 0 || !applicationAssets.some((fileName) => fileName.endsWith(".js")) ||
          !applicationAssets.some((fileName) => fileName.endsWith(".css"))) {
        throw new Error("The built PWA shell is missing its application JavaScript or CSS.");
      }
      for (const fileName of ["index.html", ...requiredShellFiles]) {
        if (!outputFiles.includes(fileName)) {
          throw new Error(`The built PWA shell is missing ${fileName}.`);
        }
      }

      const shellFiles = [
        "./index.html",
        ...applicationAssets.map((fileName) => `./${fileName}`),
        ...requiredShellFiles.map((fileName) => `./${fileName}`),
      ];
      const buildHash = createHash("sha256");
      for (const shellPath of shellFiles) {
        buildHash.update(shellPath);
        const fileName = shellPath.slice(2);
        buildHash.update(readFileSync(resolve(outputRoot, fileName)));
      }
      const cacheVersion = buildHash.digest("hex").slice(0, 16);
      const cacheVersionPlaceholder = 'const CACHE_VERSION = "development";';
      const shellFilesPlaceholder = 'const SHELL_FILES = ["./index.html"];';
      if (!serviceWorkerTemplate.includes(cacheVersionPlaceholder) ||
          !serviceWorkerTemplate.includes(shellFilesPlaceholder)) {
        throw new Error("The service worker build placeholders are missing.");
      }
      const serviceWorker = serviceWorkerTemplate
        .replace(cacheVersionPlaceholder, `const CACHE_VERSION = ${JSON.stringify(cacheVersion)};`)
        .replace(shellFilesPlaceholder, `const SHELL_FILES = ${JSON.stringify(shellFiles, null, 2)};`);
      writeFileSync(resolve(outputRoot, "service-worker.js"), serviceWorker, "utf8");
    },
  };
}

export default defineConfig(({ mode }) => {
  const environment = loadEnv(mode, webRoot, "VITE_");
  const accessConfiguration = parseAccessConfiguration(
    environment.VITE_VAULT_ACCESS_API_ORIGIN,
    environment.VITE_VAULT_ACCESS_WEB_ORIGIN,
  );

  return {
    base: "./",
    publicDir: "public",
    define: {
      __VAULT_ACCESS_CONFIG__: JSON.stringify(accessConfiguration),
      __VAULT_TRANSPORT_MODE__: JSON.stringify(environment.VITE_VAULT_TRANSPORT || ""),
    },
    plugins: [precacheBuiltApplication()],
    build: {
      outDir: "dist",
      emptyOutDir: true,
    },
  };
});
