#!/usr/bin/env node

import { readFile, readdir, stat } from "node:fs/promises";
import { extname, join, relative, resolve } from "node:path";
import process from "node:process";

const repositoryRoot = resolve(new URL("../..", import.meta.url).pathname);
const roots = [
  "apps/mellon_v2_flutter",
  "services/mellon_control_plane",
  "crates/mellon_protocol",
  "crates/mellon_host_agent",
  "packages/mellon_protocol/schema",
  "packages/mellon_protocol_dart",
];

const sourceExtensions = new Set([
  ".dart",
  ".json",
  ".js",
  ".mjs",
  ".rs",
  ".toml",
  ".yaml",
  ".yml",
]);

const forbiddenText = [
  ["Matrix Dart import", /package:matrix\//],
  ["Vodozemac dependency", /(?:flutter_)?vodozemac/i],
  ["Olm dependency", /(?:^|[\s'"/:_-])(?:olm|libolm)(?:[\s'"/:_-]|$)/i],
  ["MXC URI", /mxc:\/\//i],
  ["Matrix client endpoint", /_matrix\//i],
  ["Matrix namespace", /org\.matrix|m\.(?:room|space|thread)(?:\.|["'])/i],
  ["Matrix public domain", /matrix\.to|matrix\.org/i],
  ["Matrix SDK type", /\b(?:MatrixFile|MatrixEvent|MatrixClient|MatrixRoom|Timeline)\b/],
  ["legacy thread query", /(?:\?|&|queryParameters[^\n]{0,80})thread(?:=|["'])/i],
  ["legacy root package dependency", /package:fluffychat\//],
];

const forbiddenPackages = new Set([
  "matrix",
  "matrix_api_lite",
  "flutter_vodozemac",
  "vodozemac",
  "olm",
  "libolm",
]);

const files = [];
async function walk(path) {
  let entries;
  try {
    entries = await readdir(path, { withFileTypes: true });
  } catch (error) {
    if (error?.code === "ENOENT") return;
    throw error;
  }
  for (const entry of entries) {
    if (["build", ".dart_tool", "target", "node_modules"].includes(entry.name)) {
      continue;
    }
    const child = join(path, entry.name);
    if (entry.isDirectory()) await walk(child);
    else if (sourceExtensions.has(extname(entry.name)) || entry.name === "pubspec.lock") {
      files.push(child);
    }
  }
}

for (const root of roots) await walk(join(repositoryRoot, root));

const failures = [];
for (const path of files) {
  // This test is the in-package equivalent of this gate and therefore contains
  // the forbidden tokens as data. It scans only production manifests/source.
  if (path.endsWith("/test/architecture_test.dart")) continue;
  if ((await stat(path)).size > 2 * 1024 * 1024) continue;
  const text = await readFile(path, "utf8");
  const display = relative(repositoryRoot, path);
  for (const [name, pattern] of forbiddenText) {
    const match = pattern.exec(text);
    if (match) failures.push(`${display}: ${name}: ${match[0]}`);
  }
  if (path.endsWith("pubspec.lock")) {
    for (const packageName of text.matchAll(/^  ([a-zA-Z0-9_]+):$/gm)) {
      if (forbiddenPackages.has(packageName[1])) {
        failures.push(`${display}: forbidden resolved package ${packageName[1]}`);
      }
    }
  }
  if (path.endsWith("pubspec.yaml")) {
    const dependencyNames = text.matchAll(/^  ([a-zA-Z0-9_]+):(?:\s|$)/gm);
    for (const dependency of dependencyNames) {
      if (forbiddenPackages.has(dependency[1])) {
        failures.push(`${display}: forbidden dependency ${dependency[1]}`);
      }
    }
    if (/path:\s*(?:\.\.\/){2,}(?:\s|$)/m.test(text) && !/mellon_protocol_dart/.test(text)) {
      failures.push(`${display}: suspicious path dependency outside v2 packages`);
    }
  }
}

if (failures.length > 0) {
  console.error("Matrix-free architecture gate failed:\n" + failures.join("\n"));
  process.exit(1);
}

console.log(`Matrix-free architecture gate passed (${files.length} files scanned).`);
