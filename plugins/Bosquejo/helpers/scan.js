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

const DEFAULT_MAX_FILES = 12000;
const MAX_DIRS = 6000;
const GIT_TIMEOUT_MS = 3000;

const DEFAULT_IGNORE_DIRS = new Set([
  ".git",
  "node_modules",
  "dist",
  "build",
  "target",
  ".next",
  ".nuxt",
  ".venv",
  "venv",
  "__pycache__",
  ".cache",
  "coverage",
  ".turbo",
  ".parcel-cache",
]);

const ALLOWED_HIDDEN_EXACT = new Set([
  ".env.example",
  ".gitignore",
  ".editorconfig",
]);

const ALLOWED_HIDDEN_PREFIXES = [".eslintrc", ".prettierrc"];

function normalizeRootOutput(resolvedRoot) {
  const posix = toPosix(resolvedRoot);
  if (/^[a-zA-Z]:\/$/.test(posix) || posix === "/") {
    return posix;
  }
  return posix.replace(/\/+$/, "");
}

function getRootName(resolvedRoot, normalizedRoot) {
  const base = path.basename(resolvedRoot);
  if (base) return base;
  const trimmed = normalizedRoot.replace(/\/+$/, "");
  return trimmed || "/";
}

function isAllowedHiddenFile(name) {
  const lower = name.toLowerCase();
  if (ALLOWED_HIDDEN_EXACT.has(lower)) return true;
  for (let i = 0; i < ALLOWED_HIDDEN_PREFIXES.length; i++) {
    if (lower.startsWith(ALLOWED_HIDDEN_PREFIXES[i])) return true;
  }
  return false;
}

function escapeRegexChar(ch) {
  return ch.replace(/[.+^${}()|[\]\\]/g, "\\$&");
}

function globToRegexBody(pattern) {
  let out = "";
  let i = 0;
  const len = pattern.length;
  while (i < len) {
    if (pattern.startsWith("**/", i)) {
      out += "(?:.*/)?";
      i += 3;
      continue;
    }
    if (pattern.startsWith("/**/", i)) {
      out += "(?:/|/.+/)";
      i += 4;
      continue;
    }
    if (pattern.startsWith("/**", i) && i + 3 === len) {
      out += "(?:/.*)?";
      i += 3;
      continue;
    }
    if (pattern.startsWith("**", i)) {
      out += ".*";
      i += 2;
      continue;
    }
    const ch = pattern[i];
    if (ch === "*") {
      out += "[^/]*";
      i += 1;
    } else if (ch === "?") {
      out += "[^/]";
      i += 1;
    } else if (ch === "[") {
      let j = i + 1;
      if (j < len && (pattern[j] === "!" || pattern[j] === "^")) j += 1;
      if (j < len && pattern[j] === "]") j += 1;
      while (j < len && pattern[j] !== "]") j += 1;
      if (j < len) {
        let cls = pattern.slice(i + 1, j);
        if (cls.startsWith("!")) cls = "^" + cls.slice(1);
        out += "[" + cls + "]";
        i = j + 1;
      } else {
        out += "\\[";
        i += 1;
      }
    } else if (ch === "\\" && i + 1 < len) {
      out += escapeRegexChar(pattern[i + 1]);
      i += 2;
    } else {
      out += escapeRegexChar(ch);
      i += 1;
    }
  }
  return out;
}

function parseGitignore(rootDir) {
  const ignorePath = path.join(rootDir, ".gitignore");
  let content;
  try {
    content = fs.readFileSync(ignorePath, "utf8");
  } catch {
    return [];
  }

  const rules = [];
  const lines = content.split("\n");
  for (let i = 0; i < lines.length; i++) {
    let line = lines[i].replace(/\r$/, "").replace(/(?<!\\)\s+$/, "");
    if (!line || line.startsWith("#")) continue;

    let negated = false;
    if (line.startsWith("!")) {
      negated = true;
      line = line.slice(1);
    } else if (line.startsWith("\\#") || line.startsWith("\\!")) {
      line = line.slice(1);
    }
    if (!line) continue;

    let dirOnly = false;
    if (line.endsWith("/")) {
      dirOnly = true;
      line = line.replace(/\/+$/, "");
    }
    if (!line) continue;

    let anchored = false;
    if (line.startsWith("/")) {
      anchored = true;
      line = line.slice(1);
    } else if (line.includes("/")) {
      anchored = true;
    }

    const body = globToRegexBody(line);
    const source = anchored ? `^${body}$` : `(?:^|/)${body}$`;
    try {
      rules.push({ negated, dirOnly, regex: new RegExp(source) });
    } catch {
      continue;
    }
  }
  return rules;
}

function isGitignored(rules, relPath, isDir) {
  if (rules.length === 0) return false;
  let ignored = false;
  for (let i = 0; i < rules.length; i++) {
    const rule = rules[i];
    if (rule.dirOnly && !isDir) continue;
    if (rule.regex.test(relPath)) {
      ignored = !rule.negated;
    }
  }
  return ignored;
}

function readGitStatus(resolvedRoot) {
  const result = {
    isGitRepo: false,
    exact: new Map(),
    lower: new Map(),
  };

  let topLevelRaw;
  try {
    topLevelRaw = execFileSync("git", ["rev-parse", "--show-toplevel"], {
      cwd: resolvedRoot,
      encoding: "utf8",
      timeout: GIT_TIMEOUT_MS,
      windowsHide: true,
      stdio: ["ignore", "pipe", "pipe"],
    }).trim();
  } catch {
    return result;
  }

  if (!topLevelRaw) return result;
  result.isGitRepo = true;

  let gitTopReal;
  try {
    gitTopReal = fs.realpathSync(path.resolve(topLevelRaw));
  } catch {
    gitTopReal = path.resolve(topLevelRaw);
  }

  let rootPrefix = "";
  const relFromTop = path.relative(gitTopReal, resolvedRoot);
  if (relFromTop && !relFromTop.startsWith("..") && !path.isAbsolute(relFromTop)) {
    rootPrefix = toPosix(relFromTop).replace(/\/+$/, "") + "/";
  }
  const rootPrefixLower = rootPrefix.toLowerCase();

  let porcelain;
  try {
    porcelain = execFileSync("git", ["status", "--porcelain=v1", "-z", "-uall"], {
      cwd: resolvedRoot,
      encoding: "utf8",
      timeout: GIT_TIMEOUT_MS,
      maxBuffer: 16 * 1024 * 1024,
      windowsHide: true,
      stdio: ["ignore", "pipe", "pipe"],
    });
  } catch {
    return result;
  }

  if (!porcelain) return result;
  const tokens = porcelain.split("\0");
  for (let i = 0; i < tokens.length; i++) {
    const entry = tokens[i];
    if (entry.length < 4) continue;
    const x = entry[0];
    const y = entry[1];
    const gitPath = entry.slice(3);

    // Porcelain v1 -z emits destination path followed by NUL-separated source path for renames/copies
    if (x === "R" || x === "C") {
      i += 1;
    }

    const status = mapGitStatus(x, y);
    if (!status) continue;

    let relPath = gitPath;
    if (rootPrefix) {
      if (IS_WIN) {
        if (!relPath.toLowerCase().startsWith(rootPrefixLower)) continue;
        relPath = relPath.slice(rootPrefix.length);
      } else {
        if (!relPath.startsWith(rootPrefix)) continue;
        relPath = relPath.slice(rootPrefix.length);
      }
    }
    relPath = relPath.replace(/\/+$/, "");
    if (!relPath) continue;

    result.exact.set(relPath, status);
    if (IS_WIN) {
      result.lower.set(relPath.toLowerCase(), status);
    }
  }

  return result;
}

function lookupGitStatus(gitInfo, relPath) {
  if (!gitInfo.isGitRepo) return null;
  const exact = gitInfo.exact.get(relPath);
  if (exact !== undefined) return exact;
  if (IS_WIN) {
    const ci = gitInfo.lower.get(relPath.toLowerCase());
    if (ci !== undefined) return ci;
  }
  return null;
}

function compareNamesCI(a, b) {
  const al = a.toLowerCase();
  const bl = b.toLowerCase();
  if (al < bl) return -1;
  if (al > bl) return 1;
  if (a < b) return -1;
  if (a > b) return 1;
  return 0;
}

function createDirNode(relPath, name, parent, birthtimeMs, mtimeMs) {
  return {
    path: relPath,
    name,
    parent,
    childPaths: [],
    files: [],
    directCount: 0,
    totalFiles: 0,
    dirtyCount: 0,
    totalBytes: 0,
    latestMtimeMs: Math.trunc(mtimeMs || 0),
    birthtimeMs: Math.trunc(birthtimeMs || 0),
    depth: 1,
    composition: { code: 0, doc: 0, media: 0, config: 0, other: 0 },
  };
}

function parseArgs(argv) {
  let rawRoot = null;
  let includeHidden = false;
  let maxFiles = DEFAULT_MAX_FILES;

  for (let i = 0; i < argv.length; i++) {
    const arg = argv[i];
    if (arg === "--hidden") {
      includeHidden = true;
    } else if (arg.startsWith("--max-files=")) {
      const parsed = Number.parseInt(arg.slice("--max-files=".length), 10);
      if (Number.isFinite(parsed) && parsed > 0) {
        maxFiles = parsed;
      }
    } else if (arg === "--max-files" && i + 1 < argv.length) {
      const parsed = Number.parseInt(argv[++i], 10);
      if (Number.isFinite(parsed) && parsed > 0) {
        maxFiles = parsed;
      }
    } else if (!arg.startsWith("-") && rawRoot === null) {
      rawRoot = arg;
    }
  }

  return { rawRoot, includeHidden, maxFiles };
}

function main() {
  const startMs = Date.now();
  const { rawRoot, includeHidden, maxFiles } = parseArgs(process.argv.slice(2));

  if (!rawRoot) {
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
    fail(`Root path does not exist: ${rawRoot}`);
  }

  if (!rootStat.isDirectory()) {
    fail(`Root path is not a directory: ${rawRoot}`);
  }

  let resolvedRoot;
  try {
    resolvedRoot = fs.realpathSync(absRoot);
  } catch {
    resolvedRoot = absRoot;
  }

  const normalizedRoot = normalizeRootOutput(resolvedRoot);
  const rootName = getRootName(resolvedRoot, normalizedRoot);
  const gitignoreRules = parseGitignore(resolvedRoot);
  const gitInfo = readGitStatus(resolvedRoot);

  const nodes = Object.create(null);
  const rootNode = createDirNode(
    "",
    rootName,
    null,
    rootStat.birthtimeMs,
    rootStat.mtimeMs
  );
  nodes[""] = rootNode;

  const queue = [{ relPath: "", absPath: resolvedRoot }];
  const visitOrder = [""];
  let totalFiles = 0;
  let totalDirs = 1;
  let truncated = false;

  for (let q = 0; q < queue.length; q++) {
    const current = queue[q];
    const node = nodes[current.relPath];

    let entries;
    try {
      entries = fs.readdirSync(current.absPath);
    } catch {
      continue;
    }
    entries.sort(compareNamesCI);

    for (let i = 0; i < entries.length; i++) {
      const name = entries[i];
      if (name.toLowerCase() === ".git" || name === ".DS_Store") continue;

      const absChild = path.join(current.absPath, name);
      let lstat;
      try {
        lstat = fs.lstatSync(absChild);
      } catch {
        continue;
      }

      const isSymlink = lstat.isSymbolicLink();
      let isDir = lstat.isDirectory();
      let isFile = lstat.isFile();
      let fileStat = lstat;

      if (isSymlink) {
        try {
          const targetStat = fs.statSync(absChild);
          if (targetStat.isDirectory()) continue;
          if (targetStat.isFile()) {
            const realChild = fs.realpathSync(absChild);
            if (!isStrictlyInside(resolvedRoot, realChild)) continue;
            isFile = true;
            fileStat = targetStat;
          } else {
            continue;
          }
        } catch {
          continue;
        }
      }

      if (isDir && DEFAULT_IGNORE_DIRS.has(name)) continue;

      if (!includeHidden && name.startsWith(".")) {
        if (isDir || !isAllowedHiddenFile(name)) continue;
      }

      const relChild = current.relPath ? `${current.relPath}/${name}` : name;
      if (isGitignored(gitignoreRules, relChild, isDir)) continue;

      if (isDir) {
        if (totalDirs >= MAX_DIRS) {
          truncated = true;
          continue;
        }
        const childNode = createDirNode(
          relChild,
          name,
          current.relPath,
          lstat.birthtimeMs,
          lstat.mtimeMs
        );
        nodes[relChild] = childNode;
        node.childPaths.push(relChild);
        queue.push({ relPath: relChild, absPath: absChild });
        visitOrder.push(relChild);
        totalDirs += 1;
      } else if (isFile) {
        if (totalFiles >= maxFiles) {
          truncated = true;
          continue;
        }
        const { ext, kind } = classifyFile(name);
        const git = lookupGitStatus(gitInfo, relChild);
        node.files.push({
          path: relChild,
          dir: current.relPath,
          name,
          ext,
          kind,
          size: fileStat.size,
          mtimeMs: Math.trunc(fileStat.mtimeMs),
          birthtimeMs: Math.trunc(fileStat.birthtimeMs || 0),
          git,
        });
        totalFiles += 1;
      }
    }
  }

  for (let i = visitOrder.length - 1; i >= 0; i--) {
    const dirPath = visitOrder[i];
    const node = nodes[dirPath];

    node.files.sort((a, b) => {
      const aDirty = a.git !== null ? 1 : 0;
      const bDirty = b.git !== null ? 1 : 0;
      if (aDirty !== bDirty) return bDirty - aDirty;
      if (a.mtimeMs !== b.mtimeMs) return b.mtimeMs - a.mtimeMs;
      return compareNamesCI(a.name, b.name);
    });

    node.directCount = node.files.length;
    let subTotalFiles = node.directCount;
    let subDirtyCount = 0;
    let subDepth = 1;
    let totalBytes = 0;
    let latestMtimeMs = node.latestMtimeMs;
    const comp = node.composition;

    for (let f = 0; f < node.files.length; f++) {
      const file = node.files[f];
      if (file.git !== null) subDirtyCount += 1;
      totalBytes += file.size;
      if (file.mtimeMs > latestMtimeMs) {
        latestMtimeMs = file.mtimeMs;
      }
      comp[file.kind] += 1;
    }

    for (let c = 0; c < node.childPaths.length; c++) {
      const child = nodes[node.childPaths[c]];
      subTotalFiles += child.totalFiles;
      subDirtyCount += child.dirtyCount;
      totalBytes += child.totalBytes;
      if (child.latestMtimeMs > latestMtimeMs) {
        latestMtimeMs = child.latestMtimeMs;
      }
      if (child.depth + 1 > subDepth) {
        subDepth = child.depth + 1;
      }
      comp.code += child.composition.code;
      comp.doc += child.composition.doc;
      comp.media += child.composition.media;
      comp.config += child.composition.config;
      comp.other += child.composition.other;
    }

    node.totalFiles = subTotalFiles;
    node.dirtyCount = subDirtyCount;
    node.depth = subDepth;
    node.totalBytes = totalBytes;
    node.latestMtimeMs = latestMtimeMs;

    node.childPaths.sort((aPath, bPath) => {
      const a = nodes[aPath];
      const b = nodes[bPath];
      const aDirty = a.dirtyCount > 0 ? 1 : 0;
      const bDirty = b.dirtyCount > 0 ? 1 : 0;
      if (aDirty !== bDirty) return bDirty - aDirty;
      if (a.totalFiles !== b.totalFiles) return b.totalFiles - a.totalFiles;
      return compareNamesCI(a.name, b.name);
    });
  }

  const dirs = visitOrder
    .map((dirPath) => {
      const n = nodes[dirPath];
      return {
        path: n.path,
        name: n.name,
        totalFiles: n.totalFiles,
        dirtyCount: n.dirtyCount,
      };
    })
    .sort((a, b) => {
      if (a.path === b.path) return 0;
      if (a.path === "") return -1;
      if (b.path === "") return 1;
      return a.path < b.path ? -1 : 1;
    });

  const payload = {
    ok: true,
    root: normalizedRoot,
    rootName,
    isGitRepo: gitInfo.isGitRepo,
    truncated,
    totalFiles: rootNode.totalFiles,
    totalDirs,
    totalDirty: rootNode.dirtyCount,
    scannedMs: Math.max(0, Date.now() - startMs),
    dirs,
    nodes,
  };

  process.stdout.write(JSON.stringify(payload) + "\n");
}

main();
