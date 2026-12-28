#!/usr/bin/env node
// Stamps the offline service worker of a Flutter web build.
//
// Usage: node scripts/stamp_sw.mjs build/web
//
// Run after `flutter build web` and before uploading build/web. It:
// - hashes every file the app needs (SHA-256) and derives the build version
//   from those hashes and the sw.js template;
// - writes the version and the precache manifest into build/web/sw.js;
// - replaces build/web/flutter_service_worker.js with a cleanup worker that
//   removes the legacy Flutter service worker and its caches.
// No dependencies beyond Node itself.

import { createHash } from 'node:crypto';
import { copyFileSync, existsSync, readdirSync, readFileSync, writeFileSync } from 'node:fs';
import { dirname, join, relative, sep } from 'node:path';
import { fileURLToPath } from 'node:url';

const VERSION_PLACEHOLDER = "'__SW_VERSION__'";
const PRECACHE_PLACEHOLDER = '[/*__SW_PRECACHE__*/]';

// Paths (relative to the build dir, '/'-separated) that are not precached.
const EXCLUDE = [
  /^sw\.js$/, // never cached by itself
  /^flutter_service_worker\.js$/, // legacy worker, replaced below
  /(^|\/)\./, // dotfiles (.last_build_id etc.)
  /\.(map|symbols)$/, // debug info
  /^canvaskit\/(skwasm|wimp)[^/]*$/, // renderers a JS (non-wasm) build does not load
];

function fail(message) {
  console.error(`stamp_sw: ${message}`);
  process.exit(1);
}

function sha256(data) {
  return createHash('sha256').update(data).digest('hex');
}

function walk(dir) {
  const files = [];
  for (const entry of readdirSync(dir, { withFileTypes: true })) {
    const full = join(dir, entry.name);
    if (entry.isDirectory()) files.push(...walk(full));
    else if (entry.isFile()) files.push(full);
  }
  return files;
}

function replaceOnce(source, placeholder, value) {
  const parts = source.split(placeholder);
  if (parts.length !== 2) {
    fail(`expected exactly one ${placeholder} in sw.js, found ${parts.length - 1} (already stamped?)`);
  }
  return parts.join(value);
}

const buildDir = process.argv[2];
if (!buildDir) fail('usage: node scripts/stamp_sw.mjs <build/web>');
const swPath = join(buildDir, 'sw.js');
if (!existsSync(swPath)) fail(`${swPath} not found; is web/sw.js missing?`);

const entries = walk(buildDir)
  .map((full) => relative(buildDir, full).split(sep).join('/'))
  .filter((path) => !EXCLUDE.some((re) => re.test(path)))
  .sort()
  .map((path) => {
    const data = readFileSync(join(buildDir, path));
    return { url: path, sha256: sha256(data), size: data.length };
  });

if (!entries.some((entry) => entry.url === 'index.html')) fail('index.html is not in the build');
if (!entries.some((entry) => entry.url === 'main.dart.js')) fail('main.dart.js is not in the build');

const template = readFileSync(swPath, 'utf8');
const version = sha256(
  [`sw.js:${sha256(template)}`, ...entries.map((entry) => `${entry.url}:${entry.sha256}`)].join('\n'),
).slice(0, 16);

const manifest = JSON.stringify(entries.map(({ url, sha256: hash }) => ({ url, sha256: hash })));
let stamped = replaceOnce(template, VERSION_PLACEHOLDER, `'${version}'`);
stamped = replaceOnce(stamped, PRECACHE_PLACEHOLDER, manifest);
writeFileSync(swPath, stamped);

const scriptDir = dirname(fileURLToPath(import.meta.url));
copyFileSync(
  join(scriptDir, 'sw', 'flutter_service_worker.cleanup.js'),
  join(buildDir, 'flutter_service_worker.js'),
);

const totalBytes = entries.reduce((sum, entry) => sum + entry.size, 0);
console.log(
  `stamp_sw: version ${version}, ${entries.length} files, ` +
    `precache ${(totalBytes / 1024 / 1024).toFixed(1)} MiB`,
);
