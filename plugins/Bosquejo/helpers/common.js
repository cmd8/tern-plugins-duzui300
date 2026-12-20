"use strict";

const path = require("path");

const IS_WIN = process.platform === "win32";

const KIND_BY_EXT = Object.assign(Object.create(null), {
  ts: "code",
  tsx: "code",
  js: "code",
  jsx: "code",
  mjs: "code",
  cjs: "code",
  luau: "code",
  lua: "code",
  rs: "code",
  go: "code",
  py: "code",
  java: "code",
  kt: "code",
  c: "code",
  cpp: "code",
  h: "code",
  hpp: "code",
  cs: "code",
  rb: "code",
  php: "code",
  swift: "code",
  sh: "code",
  bash: "code",
  ps1: "code",
  sql: "code",
  vue: "code",
  svelte: "code",
  css: "code",
  scss: "code",
  less: "code",
  html: "code",
  xml: "code",
  zig: "code",

  md: "doc",
  mdx: "doc",
  txt: "doc",
  rst: "doc",
  adoc: "doc",
  org: "doc",
  pdf: "doc",

  png: "media",
  jpg: "media",
  jpeg: "media",
  gif: "media",
  webp: "media",
  svg: "media",
  bmp: "media",
  ico: "media",
  avif: "media",
  mp4: "media",
  webm: "media",
  mov: "media",
  mp3: "media",
  wav: "media",
  ogg: "media",
  flac: "media",
  glb: "media",
  gltf: "media",

  json: "config",
  jsonc: "config",
  toml: "config",
  yaml: "config",
  yml: "config",
  ini: "config",
  env: "config",
  conf: "config",
  cfg: "config",
  lock: "config",
  editorconfig: "config",
  gitignore: "config",
  npmrc: "config",
  dockerfile: "config",
  makefile: "config",
});

function toPosix(p) {
  return p.replace(/\\/g, "/");
}

function normalizeRootInput(rawRoot) {
  if (IS_WIN && typeof rawRoot === "string" && /^[a-zA-Z]:$/.test(rawRoot)) {
    return `${rawRoot}\\`;
  }
  return rawRoot;
}

function isStrictlyInside(rootReal, targetPath) {
  const rel = path.relative(rootReal, targetPath);
  if (!rel || rel === "." || rel === ".." || rel.startsWith(".." + path.sep) || rel.startsWith("../")) {
    return false;
  }
  if (path.isAbsolute(rel)) return false;
  return true;
}

function classifyFile(name) {
  const lower = name.toLowerCase();
  if (lower === "dockerfile" || lower.startsWith("dockerfile.")) {
    return { ext: "dockerfile", kind: "config" };
  }
  if (lower === "makefile" || lower === "gnumakefile") {
    return { ext: "makefile", kind: "config" };
  }
  if (lower === ".gitignore") {
    return { ext: "gitignore", kind: "config" };
  }
  if (lower === ".editorconfig") {
    return { ext: "editorconfig", kind: "config" };
  }
  if (lower === ".npmrc") {
    return { ext: "npmrc", kind: "config" };
  }
  if (lower === ".env" || lower.startsWith(".env.")) {
    return { ext: "env", kind: "config" };
  }

  const dotIdx = lower.lastIndexOf(".");
  const ext = dotIdx > 0 ? lower.slice(dotIdx + 1) : "";
  if (
    !ext &&
    (lower.startsWith(".eslintrc") || lower.startsWith(".prettierrc"))
  ) {
    return { ext: "", kind: "config" };
  }
  return { ext, kind: KIND_BY_EXT[ext] || "other" };
}

function mapGitStatus(x, y) {
  if (x === "?" && y === "?") return "U";
  if (x === "!" && y === "!") return null;
  if (x === "U" || y === "U" || (x === "A" && y === "A") || (x === "D" && y === "D")) {
    return "M";
  }
  if (x === "R") return "R";
  if (y === "D" || x === "D") return "D";
  if (x === "A" || y === "A") return "A";
  if (x === "M" || y === "M" || x === "T" || y === "T" || x === "C") {
    return "M";
  }
  return null;
}

function fail(error) {
  process.stdout.write(JSON.stringify({ ok: false, error }) + "\n");
  process.exit(0);
}

module.exports = {
  IS_WIN,
  KIND_BY_EXT,
  toPosix,
  normalizeRootInput,
  isStrictlyInside,
  classifyFile,
  mapGitStatus,
  fail,
};
