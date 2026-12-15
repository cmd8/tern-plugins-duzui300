import http from "node:http";
import fs from "node:fs";
import path from "node:path";
import os from "node:os";
import crypto from "node:crypto";
import { fileURLToPath } from "node:url";
import {
  parseTodoMarkdown,
  serializeTodoMarkdown,
  buildGraphPayload,
  toggleCard,
  updateCardText,
  moveCard,
  addCard,
  deleteCard,
  addLane,
} from "./markdown.mjs";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const APP_HTML_PATH = path.join(__dirname, "app.html");
const ASSETS_DIR = path.join(__dirname, "assets");

const args = process.argv.slice(2);
let dataDir = __dirname;
for (let i = 0; i < args.length; i++) {
  if (args[i] === "--data-dir" && args[i + 1]) {
    dataDir = args[i + 1];
    i++;
  }
}

try {
  fs.mkdirSync(dataDir, { recursive: true });
} catch {
  dataDir = __dirname;
}

const SESSION_TOKEN = crypto.randomBytes(16).toString("hex");
const MAX_BODY_BYTES = 1024 * 1024;
const CONFIG_FILE = path.join(dataDir, "config.json");
const INFO_FILE = path.join(dataDir, "server-info.json");
const IDLE_EXIT_MS = 10 * 60 * 1000;
let lastActivity = Date.now();
let shuttingDown = false;

// fileKey -> { watcher, clients: Set<res>, debounceTimer }
const watchRegistry = new Map();
// fileKey -> string[] (previous raw markdown snapshots for instant undo)
const undoStacks = new Map();
const MAX_UNDO = 30;

function normalizePath(p) {
  return path.resolve(String(p || ""));
}

function expandHome(raw) {
  const s = String(raw || "").trim();
  if (s === "~" || s.startsWith("~/") || s.startsWith("~\\")) {
    return path.join(os.homedir(), s.slice(1));
  }
  return s;
}

function isAllowedMarkdownFile(filePath) {
  if (!filePath || typeof filePath !== "string") return false;
  try {
    if (!path.isAbsolute(filePath)) return false;
    const resolved = normalizePath(filePath);
    if (!/\.md$/i.test(resolved)) return false;
    return fs.existsSync(resolved) && fs.statSync(resolved).isFile();
  } catch {
    return false;
  }
}

function loadConfig() {
  try {
    const raw = fs.readFileSync(CONFIG_FILE, "utf8");
    const parsed = JSON.parse(raw);
    return {
      activeFile: typeof parsed.activeFile === "string" ? parsed.activeFile : "",
      recentFiles: Array.isArray(parsed.recentFiles)
        ? parsed.recentFiles.filter((f) => typeof f === "string")
        : [],
    };
  } catch {
    return { activeFile: "", recentFiles: [] };
  }
}

function saveConfig(cfg) {
  try {
    const tmp = `${CONFIG_FILE}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(cfg, null, 2), "utf8");
    try {
      fs.renameSync(tmp, CONFIG_FILE);
    } catch {
      fs.writeFileSync(CONFIG_FILE, JSON.stringify(cfg, null, 2), "utf8");
      try { fs.unlinkSync(tmp); } catch {}
    }
  } catch {}
}

function recordConnectedFile(filePath) {
  const resolved = normalizePath(filePath);
  const cfg = loadConfig();
  cfg.activeFile = resolved;
  const deduped = [resolved, ...cfg.recentFiles.filter((f) => normalizePath(f).toLowerCase() !== resolved.toLowerCase())];
  cfg.recentFiles = deduped.slice(0, 12);
  saveConfig(cfg);
  return cfg;
}

function discoverCandidateFiles(extraDirs = []) {
  const cfg = loadConfig();
  const seen = new Set();
  const candidates = [];
  const addIfValid = (p, source) => {
    if (!isAllowedMarkdownFile(p)) return;
    const resolved = normalizePath(p);
    const key = resolved.toLowerCase();
    if (seen.has(key)) return;
    seen.add(key);
    candidates.push({
      path: resolved,
      name: path.basename(resolved),
      dir: path.dirname(resolved),
      source,
      active: cfg.activeFile && normalizePath(cfg.activeFile).toLowerCase() === key,
    });
  };

  if (cfg.activeFile) addIfValid(cfg.activeFile, "active");
  for (const r of cfg.recentFiles) addIfValid(r, "recent");

  // Search ancestor directories of the plugin + extraDirs for standard TODO boards
  const boardNames = ["TODO.md", "TASKS.md", "BOARD.md", "KANBAN.md"];
  const searchDirs = new Set(extraDirs.filter(Boolean));
  let cur = __dirname;
  for (let i = 0; i < 6; i++) {
    searchDirs.add(cur);
    const parent = path.dirname(cur);
    if (parent === cur) break;
    cur = parent;
  }
  for (const dir of searchDirs) {
    for (const name of boardNames) {
      addIfValid(path.join(dir, name), "discovered");
    }
  }
  return candidates;
}

function resolveTargetFile(requestedFile) {
  if (typeof requestedFile === "string" && requestedFile.trim() !== "") {
    const requested = expandHome(requestedFile);
    return isAllowedMarkdownFile(requested) ? normalizePath(requested) : null;
  }
  const cfg = loadConfig();
  if (cfg.activeFile && isAllowedMarkdownFile(cfg.activeFile)) {
    return normalizePath(cfg.activeFile);
  }
  const discovered = discoverCandidateFiles();
  if (discovered.length > 0) {
    return discovered[0].path;
  }
  return null;
}

function pinsFileFor(filePath) {
  const hash = crypto.createHash("sha1").update(normalizePath(filePath).toLowerCase()).digest("hex").slice(0, 12);
  return path.join(dataDir, `pins-${hash}.json`);
}

function loadPins(filePath) {
  try {
    const raw = fs.readFileSync(pinsFileFor(filePath), "utf8");
    const parsed = JSON.parse(raw);
    return parsed && typeof parsed === "object" ? parsed : {};
  } catch {
    return {};
  }
}

function savePins(filePath, pins) {
  try {
    const target = pinsFileFor(filePath);
    const tmp = `${target}.${process.pid}.tmp`;
    fs.writeFileSync(tmp, JSON.stringify(pins, null, 2), "utf8");
    try {
      fs.renameSync(tmp, target);
    } catch {
      fs.writeFileSync(target, JSON.stringify(pins, null, 2), "utf8");
      try { fs.unlinkSync(tmp); } catch {}
    }
  } catch {}
}

function atomicWriteMarkdown(filePath, content) {
  const tmp = `${filePath}.todocanvas.${process.pid}.tmp`;
  fs.writeFileSync(tmp, content, "utf8");
  try {
    fs.renameSync(tmp, filePath);
  } catch {
    fs.writeFileSync(filePath, content, "utf8");
    try { fs.unlinkSync(tmp); } catch {}
  }
}

function contentHash(raw) {
  return crypto.createHash("sha256").update(raw).digest("hex").slice(0, 16);
}

// Each entry remembers the content hash the mutation produced, so undo never
// overwrites edits made outside TodoCanvas after the mutation.
function pushUndo(filePath, rawContent, afterHash) {
  const key = normalizePath(filePath).toLowerCase();
  const stack = undoStacks.get(key) || [];
  stack.push({ raw: rawContent, afterHash });
  if (stack.length > MAX_UNDO) stack.shift();
  undoStacks.set(key, stack);
}

function readGraph(filePath) {
  const resolved = normalizePath(filePath);
  const raw = fs.readFileSync(resolved, "utf8");
  const hash = contentHash(raw);
  const doc = parseTodoMarkdown(raw);
  const pins = loadPins(resolved);
  const payload = buildGraphPayload(doc, resolved, pins);
  payload.hash = hash;
  payload.fileDir = path.dirname(resolved);
  const stack = undoStacks.get(resolved.toLowerCase()) || [];
  payload.canUndo = stack.length > 0;
  return payload;
}

function broadcastGraph(filePath) {
  const key = normalizePath(filePath).toLowerCase();
  const entry = watchRegistry.get(key);
  if (!entry || entry.clients.size === 0) return;
  try {
    const payload = readGraph(filePath);
    const frame = `event: graph\ndata: ${JSON.stringify(payload)}\n\n`;
    for (const res of entry.clients) {
      try {
        res.write(frame);
      } catch {
        entry.clients.delete(res);
      }
    }
  } catch {}
}

function subscribeSse(filePath, res) {
  const resolved = normalizePath(filePath);
  const key = resolved.toLowerCase();
  let entry = watchRegistry.get(key);
  if (!entry) {
    entry = { clients: new Set(), watcher: null, debounceTimer: null };
    try {
      const dir = path.dirname(resolved);
      const base = path.basename(resolved).toLowerCase();
      entry.watcher = fs.watch(dir, (_eventType, filename) => {
        if (filename && filename.toLowerCase() !== base) return;
        clearTimeout(entry.debounceTimer);
        entry.debounceTimer = setTimeout(() => broadcastGraph(resolved), 160);
      });
    } catch {
      entry.watcher = null;
    }
    watchRegistry.set(key, entry);
  }
  entry.clients.add(res);

  res.on("close", () => {
    entry.clients.delete(res);
    if (entry.clients.size === 0) {
      clearTimeout(entry.debounceTimer);
      if (entry.watcher) {
        try { entry.watcher.close(); } catch {}
      }
      watchRegistry.delete(key);
    }
  });
}

function checkToken(req, urlObj) {
  const provided = String(req.headers["x-todocanvas-token"] || urlObj.searchParams.get("token") || "");
  if (provided.length !== SESSION_TOKEN.length) return false;
  return crypto.timingSafeEqual(Buffer.from(provided), Buffer.from(SESSION_TOKEN));
}

function sendJson(res, status, obj) {
  if (res.headersSent) {
    res.destroy();
    return;
  }
  const body = JSON.stringify(obj);
  res.writeHead(status, {
    "Content-Type": "application/json; charset=utf-8",
    "Cache-Control": "no-store",
    "Content-Length": Buffer.byteLength(body),
  });
  res.end(body);
}

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on("data", (chunk) => {
      size += chunk.length;
      if (size > MAX_BODY_BYTES) {
        reject(new Error("Request body too large"));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      try {
        const text = Buffer.concat(chunks).toString("utf8");
        resolve(text ? JSON.parse(text) : {});
      } catch {
        reject(new Error("Invalid JSON body"));
      }
    });
    req.on("error", reject);
  });
}

const server = http.createServer(async (req, res) => {
  lastActivity = Date.now();
  try {
    const urlObj = new URL(req.url || "/", "http://127.0.0.1");

    if (req.method === "GET" && urlObj.pathname === "/") {
      const html = fs.readFileSync(APP_HTML_PATH, "utf8");
      res.writeHead(200, {
        "Content-Type": "text/html; charset=utf-8",
        "Cache-Control": "no-store",
      });
      res.end(html);
      return;
    }

    if (req.method === "GET" && urlObj.pathname === "/health") {
      sendJson(res, 200, { ok: true });
      return;
    }

    if (req.method === "GET" && urlObj.pathname.startsWith("/assets/")) {
      const name = urlObj.pathname.slice("/assets/".length);
      const extMatch = name.match(/^[a-z0-9-]+\.(png|jpe?g|webp)$/i);
      if (!extMatch) {
        sendJson(res, 404, { error: "Asset not found" });
        return;
      }
      const assetPath = path.join(ASSETS_DIR, name);
      if (!fs.existsSync(assetPath)) {
        sendJson(res, 404, { error: "Asset not found" });
        return;
      }
      const ext = extMatch[1].toLowerCase();
      const mime = ext === "png" ? "image/png" : ext === "webp" ? "image/webp" : "image/jpeg";
      const buf = fs.readFileSync(assetPath);
      res.writeHead(200, {
        "Content-Type": mime,
        "Cache-Control": "public, max-age=3600",
        "Content-Length": buf.length,
      });
      res.end(buf);
      return;
    }

    if (!checkToken(req, urlObj)) {
      sendJson(res, 401, { error: "Unauthorized" });
      return;
    }

    if (req.method === "GET" && urlObj.pathname === "/api/files") {
      const cwd = urlObj.searchParams.get("cwd") || "";
      const files = discoverCandidateFiles(cwd ? [cwd] : []);
      const cfg = loadConfig();
      sendJson(res, 200, { activeFile: cfg.activeFile, files });
      return;
    }

    if (req.method === "POST" && urlObj.pathname === "/api/connect") {
      const body = await readJsonBody(req);
      const rawPath = expandHome(String(body.file || "").trim().replace(/^["']|["']$/g, ""));
      if (!isAllowedMarkdownFile(rawPath)) {
        sendJson(res, 404, { error: `Markdown file not found: ${rawPath || "(empty)"}` });
        return;
      }
      const resolved = normalizePath(rawPath);
      recordConnectedFile(resolved);
      sendJson(res, 200, readGraph(resolved));
      return;
    }

    if (req.method === "GET" && urlObj.pathname === "/api/graph") {
      const requested = urlObj.searchParams.get("file") || "";
      const resolved = resolveTargetFile(requested);
      if (!resolved) {
        if (requested.trim() !== "") {
          sendJson(res, 404, { error: `Markdown file not found: ${requested}` });
          return;
        }
        sendJson(res, 200, { empty: true, files: discoverCandidateFiles() });
        return;
      }
      recordConnectedFile(resolved);
      sendJson(res, 200, readGraph(resolved));
      return;
    }

    if (req.method === "GET" && urlObj.pathname === "/events") {
      const requested = urlObj.searchParams.get("file") || "";
      const resolved = resolveTargetFile(requested);
      if (!resolved) {
        sendJson(res, 404, { error: "No Markdown file connected" });
        return;
      }
      const graph = readGraph(resolved);
      res.writeHead(200, {
        "Content-Type": "text/event-stream; charset=utf-8",
        "Cache-Control": "no-cache, no-transform",
        Connection: "keep-alive",
      });
      res.write(`event: graph\ndata: ${JSON.stringify(graph)}\n\n`);
      subscribeSse(resolved, res);
      return;
    }

    if (req.method === "POST" && urlObj.pathname === "/api/undo") {
      const body = await readJsonBody(req);
      const resolved = resolveTargetFile(body.file || "");
      if (!resolved) {
        sendJson(res, 404, { error: "Markdown file not found" });
        return;
      }
      const key = resolved.toLowerCase();
      const stack = undoStacks.get(key) || [];
      if (stack.length === 0) {
        const payload = readGraph(resolved);
        payload.undone = false;
        sendJson(res, 200, payload);
        return;
      }
      const currentRaw = fs.readFileSync(resolved, "utf8");
      const currentHash = contentHash(currentRaw);
      let snapshot = null;
      let skipped = 0;
      while (stack.length > 0) {
        const entry = stack.pop();
        if (entry && typeof entry === "object" && entry.afterHash === currentHash) {
          snapshot = entry;
          break;
        }
        skipped++;
      }
      if (stack.length === 0) {
        undoStacks.delete(key);
      }
      if (!snapshot) {
        const payload = readGraph(resolved);
        payload.undone = false;
        payload.stale = skipped > 0;
        sendJson(res, 200, payload);
        return;
      }
      atomicWriteMarkdown(resolved, snapshot.raw);
      broadcastGraph(resolved);
      const payload = readGraph(resolved);
      payload.undone = true;
      sendJson(res, 200, payload);
      return;
    }

    if (req.method === "POST" && urlObj.pathname === "/api/mutate") {
      const body = await readJsonBody(req);
      const resolved = resolveTargetFile(body.file || "");
      if (!resolved) {
        sendJson(res, 404, { error: "Markdown file not found" });
        return;
      }
      const action = String(body.action || "");

      if (action === "pin") {
        const pins = loadPins(resolved);
        if (typeof body.cardId === "string" && Number.isFinite(body.x) && Number.isFinite(body.y)) {
          pins[body.cardId] = { x: Math.round(body.x), y: Math.round(body.y) };
          savePins(resolved, pins);
        }
        sendJson(res, 200, { ok: true });
        return;
      }

      if (action === "unpin") {
        const pins = loadPins(resolved);
        if (body.cardId === "*") {
          savePins(resolved, {});
        } else if (typeof body.cardId === "string") {
          delete pins[body.cardId];
          savePins(resolved, pins);
        }
        sendJson(res, 200, readGraph(resolved));
        return;
      }

      const raw = fs.readFileSync(resolved, "utf8");
      const doc = parseTodoMarkdown(raw);
      let changed = false;
      let createdId = null;
      let createdLaneId = null;
      let editedId = null;
      let editedOldId = null;

      if (action === "toggle") {
        changed = toggleCard(doc, body.cardId);
      } else if (action === "move") {
        changed = moveCard(doc, body.cardId, body.laneId);
        if (changed) {
          const pins = loadPins(resolved);
          if (pins[body.cardId]) {
            delete pins[body.cardId];
            savePins(resolved, pins);
          }
        }
      } else if (action === "edit") {
        changed = updateCardText(doc, body.cardId, String(body.text || ""));
        if (changed) {
          editedOldId = body.cardId;
        }
      } else if (action === "add") {
        const created = addCard(doc, body.laneId, String(body.text || ""));
        if (created) {
          changed = true;
          createdId = created.id;
          if (Number.isFinite(body.x) && Number.isFinite(body.y)) {
            const pins = loadPins(resolved);
            pins[created.id] = { x: Math.round(body.x), y: Math.round(body.y) };
            savePins(resolved, pins);
          }
        }
      } else if (action === "add_lane") {
        const result = addLane(doc, String(body.title || ""));
        if (result.error) {
          sendJson(res, 400, { error: result.error });
          return;
        }
        changed = true;
        createdLaneId = result.lane.id;
      } else if (action === "delete") {
        changed = deleteCard(doc, body.cardId);
        if (changed) {
          const pins = loadPins(resolved);
          delete pins[body.cardId];
          savePins(resolved, pins);
        }
      } else {
        sendJson(res, 400, { error: `Unknown action: ${action}` });
        return;
      }

      if (!changed) {
        sendJson(res, 404, { error: "Target card or lane not found" });
        return;
      }

      const nextMarkdown = serializeTodoMarkdown(doc);
      pushUndo(resolved, raw, contentHash(nextMarkdown));
      if (editedOldId) {
        const laneIdx = doc.lanes.findIndex((lane) => lane.cards.some((card) => card.id === editedOldId));
        const cardIdx = laneIdx >= 0 ? doc.lanes[laneIdx].cards.findIndex((card) => card.id === editedOldId) : -1;
        const reparsed = parseTodoMarkdown(nextMarkdown);
        const newCard = laneIdx >= 0 && cardIdx >= 0 ? reparsed.lanes[laneIdx]?.cards[cardIdx] : null;
        if (newCard && newCard.id !== editedOldId) {
          editedId = newCard.id;
          const pins = loadPins(resolved);
          if (pins[editedOldId]) {
            pins[newCard.id] = pins[editedOldId];
            delete pins[editedOldId];
            savePins(resolved, pins);
          }
        }
      }
      atomicWriteMarkdown(resolved, nextMarkdown);
      const payload = readGraph(resolved);
      payload.createdId = createdId;
      payload.createdLaneId = createdLaneId;
      payload.editedId = editedId;
      broadcastGraph(resolved);
      sendJson(res, 200, payload);
      return;
    }

    sendJson(res, 404, { error: "Not found" });
  } catch (err) {
    sendJson(res, 500, { error: err instanceof Error ? err.message : String(err) });
  }
});

server.listen(0, "127.0.0.1", () => {
  const addr = server.address();
  const port = typeof addr === "object" && addr ? addr.port : 0;
  const info = { pid: process.pid, port, token: SESSION_TOKEN };
  try {
    fs.writeFileSync(INFO_FILE, JSON.stringify(info), "utf8");
  } catch {}
  process.stdout.write(`TODOCANVAS_READY ${JSON.stringify({ port, token: SESSION_TOKEN })}\n`);
});

function shutdown() {
  if (shuttingDown) return;
  shuttingDown = true;
  try {
    const current = JSON.parse(fs.readFileSync(INFO_FILE, "utf8"));
    if (current && current.pid === process.pid) {
      fs.unlinkSync(INFO_FILE);
    }
  } catch {}
  for (const entry of watchRegistry.values()) {
    clearTimeout(entry.debounceTimer);
    if (entry.watcher) {
      try { entry.watcher.close(); } catch {}
    }
    for (const res of entry.clients) {
      try { res.end(); } catch {}
    }
  }
  watchRegistry.clear();
  server.close(() => process.exit(0));
  setTimeout(() => process.exit(0), 250).unref();
}

setInterval(() => {
  let clients = 0;
  for (const entry of watchRegistry.values()) {
    clients += entry.clients.size;
  }
  if (clients === 0 && Date.now() - lastActivity > IDLE_EXIT_MS) {
    shutdown();
  }
}, 60 * 1000).unref();

process.on("SIGTERM", shutdown);
process.on("SIGINT", shutdown);
