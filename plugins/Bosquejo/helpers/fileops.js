"use strict";

const fs = require("fs");
const path = require("path");
const { execFileSync } = require("child_process");

const {
  IS_WIN,
  toPosix,
  normalizeRootInput,
  isStrictlyInside,
  classifyFile,
  mapGitStatus,
  fail,
} = require("./common");

const MAX_PREVIEW_BYTES = 96 * 1024;
const BINARY_PROBE_BYTES = 8 * 1024;
const MAX_UNTRACKED_DIFF_BYTES = 64 * 1024;
const MAX_DIFF_MARKS = 500;
const GIT_TIMEOUT_MS = 3000;
const TRACKED_DIFF_STATUSES = new Set(["M", "A", "D", "R"]);
const HUNK_HEADER_RE = /^@@ -\d+(?:,\d+)? \+(\d+)(?:,(\d+))? @@/;
const MARK_TONE_PRIORITY = { error: 1, success: 2, warning: 3 };

const WINDOWS_RESERVED_NAME_RE = /^(?:con|prn|aux|nul|com[1-9]|lpt[1-9])(?:\.|$)/i;

const MEDIA_EXTS = new Set([
  "png",
  "jpg",
  "jpeg",
  "gif",
  "webp",
  "svg",
  "bmp",
  "ico",
  "avif",
  "pdf",
  "mp4",
  "webm",
  "mp3",
  "wav",
  "glb",
  "gltf",
]);

function ok(payload) {
  process.stdout.write(JSON.stringify(Object.assign({ ok: true }, payload)) + "\n");
  process.exit(0);
}

function isSamePath(a, b) {
  return IS_WIN ? a.toLowerCase() === b.toLowerCase() : a === b;
}

function isInsideOrEqual(rootReal, targetPath) {
  return isSamePath(rootReal, targetPath) || isStrictlyInside(rootReal, targetPath);
}

function resolveRoot(rawRoot) {
  if (!rawRoot || typeof rawRoot !== "string") {
    fail("Missing required <root> directory argument");
  }
  let absRoot;
  try {
    absRoot = path.resolve(normalizeRootInput(rawRoot));
  } catch (err) {
    fail(`Invalid root path: ${err.message}`);
  }
  let rootStat;
  try {
    rootStat = fs.statSync(absRoot);
  } catch {
    fail(`Root directory does not exist: ${rawRoot}`);
  }
  if (!rootStat.isDirectory()) {
    fail(`Root path is not a directory: ${rawRoot}`);
  }
  try {
    return fs.realpathSync(absRoot);
  } catch {
    return absRoot;
  }
}

function parseRelPath(rawRelPath, options) {
  const forbidGit = Boolean(options && options.forbidGit);
  if (typeof rawRelPath !== "string" || rawRelPath.length === 0) {
    fail("Target relative path is required");
  }
  if (rawRelPath.includes("\0")) {
    fail("Invalid NUL byte in path");
  }

  const normalized = rawRelPath.replace(/\\/g, "/").replace(/\/+$/, "");
  if (!normalized || normalized === "." || normalized === "..") {
    fail("Refusing root or dot path target");
  }
  if (normalized.startsWith("/") || /^[a-zA-Z]:/.test(normalized)) {
    fail("Target path must be relative to root");
  }

  const segments = normalized.split("/");
  for (let i = 0; i < segments.length; i++) {
    const seg = segments[i];
    if (!seg || seg === "." || seg === "..") {
      fail("Path traversal segments are not allowed");
    }
    if (seg.includes(":")) {
      fail("Invalid ':' character in path");
    }
  }

  if (forbidGit && segments.some((s) => s.toLowerCase() === ".git")) {
    fail("Refusing operation inside .git");
  }

  return { relPath: segments.join("/"), segments };
}

function resolveContainedTarget(rootReal, rawRelPath, options) {
  const forbidGit = Boolean(options && options.forbidGit);
  const { relPath, segments } = parseRelPath(rawRelPath, options);
  const absCandidate = path.resolve(rootReal, ...segments);

  if (!isStrictlyInside(rootReal, absCandidate)) {
    fail("Resolved target escapes root directory");
  }

  let parentReal;
  try {
    parentReal = fs.realpathSync(path.dirname(absCandidate));
  } catch (err) {
    if (err && err.code === "ENOENT") {
      fail(`Target does not exist: ${relPath}`);
    }
    fail("Cannot resolve parent directory");
  }
  if (!isInsideOrEqual(rootReal, parentReal)) {
    fail("Parent directory resolves outside root");
  }

  const canonicalPath = path.join(parentReal, path.basename(absCandidate));
  if (!isStrictlyInside(rootReal, canonicalPath)) {
    fail("Resolved target escapes root directory");
  }
  if (
    forbidGit &&
    toPosix(path.relative(rootReal, canonicalPath))
      .split("/")
      .some((s) => s.toLowerCase() === ".git")
  ) {
    fail("Refusing operation inside .git");
  }

  let lstat;
  try {
    lstat = fs.lstatSync(canonicalPath);
  } catch {
    fail(`Target does not exist: ${relPath}`);
  }

  const followSymlink = Boolean(options && options.followSymlink);
  let targetReal = canonicalPath;
  if (followSymlink || !lstat.isSymbolicLink()) {
    try {
      targetReal = fs.realpathSync(canonicalPath);
    } catch {
      fail(`Cannot resolve target path: ${relPath}`);
    }
    if (!isStrictlyInside(rootReal, targetReal)) {
      fail("Resolved target escapes root directory");
    }
  }

  return { relPath, segments, absCandidate, parentReal, targetReal, lstat };
}

function queryGitForFile(rootReal, absTarget) {
  let porcelain;
  try {
    porcelain = execFileSync(
      "git",
      ["status", "--porcelain=v1", "-z", "-uall", "--", absTarget],
      {
        cwd: rootReal,
        encoding: "utf8",
        timeout: GIT_TIMEOUT_MS,
        windowsHide: true,
        stdio: ["ignore", "pipe", "pipe"],
      }
    );
  } catch {
    return { isGitRepo: false, status: null };
  }

  let status = null;
  if (porcelain) {
    const tokens = porcelain.split("\0");
    for (let i = 0; i < tokens.length; i++) {
      const entry = tokens[i];
      if (entry.length < 4) continue;
      const x = entry[0];
      const y = entry[1];
      if (x === "R" || x === "C") {
        i += 1;
      }
      const mapped = mapGitStatus(x, y);
      if (mapped) {
        status = mapped;
        break;
      }
    }
  }
  return { isGitRepo: true, status };
}

function runGitDiff(rootReal, args) {
  try {
    return execFileSync("git", args, {
      cwd: rootReal,
      encoding: "utf8",
      timeout: GIT_TIMEOUT_MS,
      maxBuffer: 2 * 1024 * 1024,
      windowsHide: true,
      stdio: ["ignore", "pipe", "pipe"],
    });
  } catch {
    return "";
  }
}

function truncateUtf8Bytes(str, maxBytes) {
  const buf = Buffer.from(str, "utf8");
  if (buf.length <= maxBytes) return str;
  return buf.subarray(0, maxBytes).toString("utf8");
}

function synthesizeUntrackedDiff(relPath, text) {
  if (text.length === 0) {
    return `--- /dev/null\n+++ b/${relPath}\n`;
  }
  const normalized = text.replace(/\r\n/g, "\n");
  const endsWithNewline = normalized.endsWith("\n");
  const rawLines = endsWithNewline
    ? normalized.slice(0, -1).split("\n")
    : normalized.split("\n");
  const body = rawLines.map((line) => `+${line}`).join("\n");
  const suffix = endsWithNewline ? "\n" : "\n\\ No newline at end of file\n";
  return `--- /dev/null\n+++ b/${relPath}\n@@ -0,0 +1,${rawLines.length} @@\n${body}${suffix}`;
}

function countLines(text) {
  if (text.length === 0) return 0;
  let count = 0;
  for (let i = 0; i < text.length; i++) {
    if (text.charCodeAt(i) === 10) count += 1;
  }
  return text.charCodeAt(text.length - 1) === 10 ? count : count + 1;
}

function parseDiffMarks(diffText, totalLines) {
  if (!diffText || typeof diffText !== "string" || totalLines <= 0) {
    return [];
  }

  const marksByLine = new Map();
  let inHunk = false;
  let newLine = 1;
  let delCount = 0;
  let addLines = [];

  function setMark(line, tone) {
    if (line < 1 || line > totalLines) return;
    const prev = marksByLine.get(line);
    if (!prev || MARK_TONE_PRIORITY[tone] > MARK_TONE_PRIORITY[prev]) {
      marksByLine.set(line, tone);
    }
  }

  function flush() {
    if (addLines.length > 0 && delCount === 0) {
      for (let i = 0; i < addLines.length; i++) {
        setMark(addLines[i], "success");
      }
    } else if (addLines.length > 0 && delCount > 0) {
      const modCount = Math.min(addLines.length, delCount);
      for (let i = 0; i < modCount; i++) {
        setMark(addLines[i], "warning");
      }
      for (let i = modCount; i < addLines.length; i++) {
        setMark(addLines[i], "success");
      }
    } else if (delCount > 0 && totalLines > 0) {
      setMark(Math.max(1, Math.min(totalLines, newLine)), "error");
    }
    delCount = 0;
    addLines = [];
  }

  const rawLines = diffText.split(/\r?\n/);
  for (let i = 0; i < rawLines.length; i++) {
    const line = rawLines[i];
    const hunkMatch = HUNK_HEADER_RE.exec(line);
    if (hunkMatch) {
      flush();
      inHunk = true;
      newLine = Number(hunkMatch[1]);
      continue;
    }

    if (!inHunk) {
      continue;
    }

    if (line.startsWith("\\")) {
      continue;
    }
    if (line.startsWith("-")) {
      delCount += 1;
    } else if (line.startsWith("+")) {
      addLines.push(newLine);
      newLine += 1;
    } else if (line.startsWith(" ") || line === "") {
      flush();
      newLine += 1;
    } else {
      flush();
      inHunk = false;
    }
  }
  flush();

  const sortedLines = Array.from(marksByLine.keys()).sort((a, b) => a - b);
  const limit = Math.min(sortedLines.length, MAX_DIFF_MARKS);
  const marks = new Array(limit);
  for (let i = 0; i < limit; i++) {
    const line = sortedLines[i];
    marks[i] = { line, tone: marksByLine.get(line) };
  }
  return marks;
}

function parsePreviewArgs(args) {
  let noGit = false;
  const positional = [];
  let afterDoubleDash = false;

  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (!afterDoubleDash && arg === "--") {
      afterDoubleDash = true;
      continue;
    }
    if (!afterDoubleDash && arg === "--no-git" && !noGit) {
      if (positional.length === 0 || (positional.length === 2 && i === args.length - 1)) {
        noGit = true;
        continue;
      }
    }
    positional.push(arg);
  }

  return { noGit, positional };
}

function handlePreview(args) {
  const { noGit, positional } = parsePreviewArgs(args);
  if (positional.length > 2) {
    fail("Unexpected extra arguments for preview");
  }

  const rootReal = resolveRoot(positional[0]);
  const target = resolveContainedTarget(rootReal, positional[1], {
    forbidGit: false,
    followSymlink: true,
  });

  let stat;
  try {
    stat = fs.statSync(target.targetReal);
  } catch {
    fail(`Cannot stat target: ${target.relPath}`);
  }
  if (!stat.isFile()) {
    fail(`Target is not a file: ${target.relPath}`);
  }

  const name = path.basename(target.absCandidate);
  const { ext, kind } = classifyFile(name);
  const isMedia = MEDIA_EXTS.has(ext);
  const shouldReadText = !isMedia || ext === "svg";

  let isBinary = false;
  let truncated = false;
  let lines = 0;
  let text = null;

  if (shouldReadText) {
    const toRead = Math.min(stat.size, MAX_PREVIEW_BYTES);
    const buf = Buffer.allocUnsafe(toRead);
    let bytesRead = 0;
    const fd = fs.openSync(target.targetReal, "r");
    try {
      while (bytesRead < toRead) {
        const n = fs.readSync(fd, buf, bytesRead, toRead - bytesRead, bytesRead);
        if (n <= 0) break;
        bytesRead += n;
      }
    } finally {
      fs.closeSync(fd);
    }

    const probeLen = Math.min(bytesRead, BINARY_PROBE_BYTES);
    if (buf.subarray(0, probeLen).includes(0)) {
      isBinary = true;
      truncated = false;
      lines = 0;
      text = null;
    } else {
      isBinary = false;
      truncated = stat.size > MAX_PREVIEW_BYTES;
      text = buf.toString("utf8", 0, bytesRead);
      lines = countLines(text);
    }
  }

  const gitInfo = noGit
    ? { isGitRepo: false, status: null }
    : queryGitForFile(rootReal, target.targetReal);
  let diff = null;
  let diffMarks = [];

  if (gitInfo.isGitRepo && shouldReadText && !isBinary && gitInfo.status !== null) {
    let rawDiff = "";
    if (TRACKED_DIFF_STATUSES.has(gitInfo.status)) {
      rawDiff = runGitDiff(rootReal, ["diff", "HEAD", "--", target.targetReal]);
      if (!rawDiff) {
        rawDiff = runGitDiff(rootReal, ["diff", "--cached", "--", target.targetReal]);
      }
      if (!rawDiff) {
        rawDiff = runGitDiff(rootReal, ["diff", "--", target.targetReal]);
      }
    } else if (
      gitInfo.status === "U" &&
      text !== null &&
      stat.size <= MAX_UNTRACKED_DIFF_BYTES
    ) {
      rawDiff = synthesizeUntrackedDiff(target.relPath, text);
    }
    if (rawDiff) {
      diffMarks = parseDiffMarks(rawDiff, lines);
      diff = truncateUtf8Bytes(rawDiff, MAX_PREVIEW_BYTES);
    }
  }

  ok({
    path: target.relPath,
    absPath: toPosix(target.targetReal),
    kind,
    isMedia,
    isBinary,
    truncated,
    size: stat.size,
    lines,
    mtimeMs: Math.trunc(stat.mtimeMs),
    text,
    diff,
    diffMarks,
    git: gitInfo.status,
  });
}

function validateNewName(rawNewName) {
  if (typeof rawNewName !== "string") {
    fail("New name is required");
  }
  if (/[. ]$/.test(rawNewName)) {
    fail("New name cannot end with a dot or space");
  }
  const trimmed = rawNewName.trim();
  if (!trimmed) {
    fail("New name cannot be empty");
  }
  if (trimmed === "." || trimmed === "..") {
    fail("New name cannot be '.' or '..'");
  }
  if (trimmed.toLowerCase() === ".git") {
    fail("New name cannot be '.git'");
  }
  if (trimmed.includes("/") || trimmed.includes("\\")) {
    fail("New name cannot contain path separators");
  }
  if (/[<>:"|?*\x00-\x1f]/.test(trimmed)) {
    fail("New name contains invalid filename characters");
  }
  if (/[. ]$/.test(trimmed)) {
    fail("New name cannot end with a dot or space");
  }
  if (WINDOWS_RESERVED_NAME_RE.test(trimmed)) {
    fail("New name cannot be a Windows reserved device name");
  }
  return trimmed;
}

function handleRename(args) {
  const rootReal = resolveRoot(args[0]);
  const target = resolveContainedTarget(rootReal, args[1], {
    forbidGit: true,
    followSymlink: false,
  });
  const newName = validateNewName(args[2]);

  const sourceAbs = path.join(target.parentReal, path.basename(target.absCandidate));
  const destAbs = path.join(target.parentReal, newName);

  if (!isStrictlyInside(rootReal, destAbs)) {
    fail("Destination escapes root directory");
  }

  const parentRel = target.segments.slice(0, -1);
  const newRelPath = parentRel.length > 0 ? `${parentRel.join("/")}/${newName}` : newName;

  if (target.relPath === newRelPath) {
    fail("Destination already exists");
  }

  const isCaseOnlyRename =
    (IS_WIN || process.platform === "darwin") &&
    target.relPath.toLowerCase() === newRelPath.toLowerCase();

  if (!isCaseOnlyRename) {
    let destExists = false;
    try {
      fs.lstatSync(destAbs);
      destExists = true;
    } catch (err) {
      if (err.code !== "ENOENT") {
        fail(`Cannot check destination: ${err.message}`);
      }
    }
    if (destExists) {
      fail(`Destination already exists: ${newRelPath}`);
    }
  }

  const isDir = target.lstat.isDirectory();
  try {
    fs.renameSync(sourceAbs, destAbs);
  } catch (err) {
    fail(`Rename failed: ${err.message}`);
  }

  ok({
    oldPath: target.relPath,
    newPath: newRelPath,
    isDir,
  });
}

function parseDeleteArgs(args) {
  let confirmed = false;
  const positional = [];
  let afterDoubleDash = false;

  for (let i = 0; i < args.length; i++) {
    const arg = args[i];
    if (!afterDoubleDash && arg === "--") {
      afterDoubleDash = true;
      continue;
    }
    if (!afterDoubleDash && arg === "--confirm-delete" && !confirmed) {
      if (positional.length === 0 || (positional.length === 2 && i === args.length - 1)) {
        confirmed = true;
        continue;
      }
    }
    positional.push(arg);
  }

  return { confirmed, positional };
}

function handleDelete(args) {
  const { confirmed, positional } = parseDeleteArgs(args);
  if (!confirmed) {
    fail("Delete refused: missing required --confirm-delete flag");
  }
  if (positional.length > 2) {
    fail("Unexpected extra arguments for delete");
  }

  const rootReal = resolveRoot(positional[0]);
  const target = resolveContainedTarget(rootReal, positional[1], {
    forbidGit: true,
    followSymlink: false,
  });

  const targetAbs = path.join(target.parentReal, path.basename(target.absCandidate));
  const isDir = target.lstat.isDirectory();
  try {
    fs.rmSync(targetAbs, { recursive: true, force: false });
  } catch (err) {
    fail(`Delete failed: ${err.message}`);
  }

  ok({
    deletedPath: target.relPath,
    isDir,
  });
}

function main() {
  const argv = process.argv.slice(2);
  const subcommand = argv[0];
  const rest = argv.slice(1);

  if (subcommand === "preview") {
    handlePreview(rest);
  } else if (subcommand === "rename") {
    handleRename(rest);
  } else if (subcommand === "delete") {
    handleDelete(rest);
  } else {
    fail(`Unknown subcommand: ${subcommand || "(none)"}`);
  }
}

main();
