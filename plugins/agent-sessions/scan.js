#!/usr/bin/env node
'use strict';
const fs = require('fs');
const path = require('path');
const os = require('os');
const { fileURLToPath } = require('url');

const args = process.argv.slice(2);
const NDJSON = args.includes('--ndjson');
const home = process.env.USERPROFILE || process.env.HOME || os.homedir();
const pluginDataDir = process.env.TERN_PLUGIN_DATA || '';
const cachePath = pluginDataDir ? path.join(pluginDataDir, 'scan-cache.json') : '';
const CACHE_VERSION = 3;
const HEAD_BYTES = 262144;
const TAIL_BYTES = 131072;
const SAFE_ID = /^[A-Za-z0-9_][A-Za-z0-9._-]*$/;
const READ_BUF = Buffer.allocUnsafe(HEAD_BYTES);
const SLEEP_BUF = new Int32Array(new SharedArrayBuffer(4));

const out = [];

function readdir(d) {
  try { return fs.readdirSync(d, { withFileTypes: true }); } catch { return []; }
}

function stat(p) {
  try { return fs.statSync(p); } catch { return null; }
}

function normalizeCwd(p) {
  if (!p) return '';
  let s = String(p).trim();
  if (!s) return '';
  if (/^[a-zA-Z]:[\\/]/.test(s)) {
    s = s[0].toUpperCase() + ':' + s.slice(2).replace(/\//g, '\\');
    while (s.length > 3 && s.endsWith('\\')) s = s.slice(0, -1);
    return s;
  }
  if (process.platform === 'win32') {
    s = s.replace(/\//g, '\\');
    if (s.length > 1 && !s.endsWith(':\\')) s = s.replace(/\\+$/, '');
  } else if (s.length > 1) {
    s = s.replace(/\/+$/, '');
  }
  return s;
}

function headText(p, max) {
  let fd;
  try {
    fd = fs.openSync(p, 'r');
    const len = max || 65536;
    const buf = len <= READ_BUF.length ? READ_BUF : Buffer.allocUnsafe(len);
    const n = fs.readSync(fd, buf, 0, len, 0);
    return buf.toString('utf8', 0, n);
  } catch { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch {} }
}

function tailText(p, max, fileSize, minOffset = 0) {
  let size = fileSize;
  if (size === undefined) {
    const st = stat(p);
    if (!st) return null;
    size = st.size;
  }
  if (size <= 0) return '';
  const start = Math.max(minOffset, size - max);
  const len = size - start;
  if (len <= 0) return '';
  let fd;
  try {
    fd = fs.openSync(p, 'r');
    const buf = len <= READ_BUF.length ? READ_BUF : Buffer.allocUnsafe(len);
    const n = fs.readSync(fd, buf, 0, len, start);
    const raw = buf.toString('utf8', 0, n);
    if (start > 0) {
      const nl = raw.indexOf('\n');
      return nl >= 0 ? raw.slice(nl + 1) : '';
    }
    return raw;
  } catch { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch {} }
}

function readSliceText(p, start, end) {
  const len = end - start;
  if (len <= 0) return '';
  let fd;
  try {
    fd = fs.openSync(p, 'r');
    const buf = len <= READ_BUF.length ? READ_BUF : Buffer.allocUnsafe(len);
    const n = fs.readSync(fd, buf, 0, len, start);
    let raw = buf.toString('utf8', 0, n);
    if (start > 0) {
      const nl = raw.indexOf('\n');
      raw = nl >= 0 ? raw.slice(nl + 1) : '';
    }
    if (raw) {
      const lastNl = raw.lastIndexOf('\n');
      raw = lastNl >= 0 ? raw.slice(0, lastNl) : '';
    }
    return raw;
  } catch { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch {} }
}

function syncSleep(ms) {
  try { Atomics.wait(SLEEP_BUF, 0, 0, ms); } catch {}
}

function sweepStaleCacheTemps(dir) {
  const cutoff = Date.now() - 60000;
  for (const entry of readdir(dir)) {
    if (!entry.isFile() || !entry.name.startsWith('scan-cache.json.tmp.')) continue;
    const p = path.join(dir, entry.name);
    const st = stat(p);
    if (st && st.mtimeMs < cutoff) {
      try { fs.unlinkSync(p); } catch {}
    }
  }
}

function loadCache() {
  if (!cachePath) return { files: {}, agy: {} };
  try {
    const raw = fs.readFileSync(cachePath, 'utf8');
    const parsed = JSON.parse(raw);
    if (
      parsed &&
      parsed.version === CACHE_VERSION &&
      parsed.files && typeof parsed.files === 'object' &&
      parsed.agy && typeof parsed.agy === 'object'
    ) {
      return { files: parsed.files, agy: parsed.agy };
    }
  } catch {}
  return { files: {}, agy: {} };
}

function saveCache(files, agy) {
  if (!cachePath) return;
  const dir = path.dirname(cachePath);
  const tmp = cachePath + '.tmp.' + process.pid + '.' + Date.now();
  let renamed = false;
  try {
    fs.mkdirSync(dir, { recursive: true });
    fs.writeFileSync(tmp, JSON.stringify({ version: CACHE_VERSION, files, agy }));
    for (let attempt = 1; attempt <= 4; attempt++) {
      try {
        fs.renameSync(tmp, cachePath);
        renamed = true;
        break;
      } catch (err) {
        const code = err && err.code;
        if ((code === 'EPERM' || code === 'EBUSY' || code === 'EACCES') && attempt < 4) {
          syncSleep(15 * attempt);
          continue;
        }
        break;
      }
    }
  } catch {}
  if (!renamed) {
    try { fs.unlinkSync(tmp); } catch {}
  }
  sweepStaleCacheTemps(dir);
}

function contentText(c, sep) {
  if (typeof c === 'string') return c;
  if (Array.isArray(c)) {
    return c.filter(x => x && x.type === 'text' && typeof x.text === 'string').map(x => x.text).join(sep || ' ');
  }
  if (c && typeof c === 'object' && typeof c.text === 'string') return c.text;
  return '';
}

function clean(s) {
  return String(s || '').replace(/<[^>]*>/g, ' ').replace(/\s+/g, ' ').trim().slice(0, 160);
}

function isMetaPrompt(t) {
  return /^(\/|Set effort level to|Caveat: The messages below were generated|Name this chat from the user's first request|This session is being continued|<command-|<local-command|\[Request interrupted)/i.test(t);
}

function titleFrom(text) {
  const t = clean(text);
  if (!t || t.startsWith('<') || isMetaPrompt(t)) return '';
  return t;
}

function ompReadLines(text, acc) {
  for (const line of text.split('\n')) {
    if (!line) continue;
    if (!line.includes('"title"') && !line.includes('"session"') && (acc.firstUser || !line.includes('"user"'))) continue;
    let o; try { o = JSON.parse(line); } catch { continue; }
    if (o.type === 'title' && o.title) {
      const t = clean(o.title);
      if (t) acc.explicitTitle = t;
    } else if (o.type === 'title_change' && o.title) {
      const t = clean(o.title);
      if (t) acc.explicitTitle = t;
    } else if (o.type === 'session') {
      if (o.id) acc.id = o.id;
      if (o.cwd) acc.cwd = o.cwd;
      if (!acc.explicitTitle && o.title) {
        const t = clean(o.title);
        if (t) acc.explicitTitle = t;
      }
    } else if (!acc.firstUser && o.type === 'message' && o.message && o.message.role === 'user') {
      const t = clean(contentText(o.message.content, ' '));
      if (t) acc.firstUser = t;
    }
  }
}

function ompMeta(p, size) {
  const head = headText(p, HEAD_BYTES);
  if (head === null) return null;
  const headAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  ompReadLines(head, headAcc);
  const tailAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  if (size > HEAD_BYTES) {
    const tail = tailText(p, TAIL_BYTES, size, HEAD_BYTES);
    if (tail === null) return null;
    ompReadLines(tail, tailAcc);
  }
  const midAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  const hasId = !!(tailAcc.id || headAcc.id);
  const hasCwd = !!(tailAcc.cwd || headAcc.cwd);
  const hasTitle = !!(tailAcc.explicitTitle || headAcc.explicitTitle);
  const hasFirstUser = !!(headAcc.firstUser || tailAcc.firstUser);
  if (size > HEAD_BYTES + TAIL_BYTES && size <= 2 * 1024 * 1024 && (!hasId || !hasCwd || !hasTitle)) {
    const mid = readSliceText(p, HEAD_BYTES, size - TAIL_BYTES);
    if (mid === null) return null;
    if (!hasId || !hasCwd || !hasFirstUser) {
      ompReadLines(mid, midAcc);
    } else if (mid.includes('"title"')) {
      midAcc.firstUser = headAcc.firstUser || tailAcc.firstUser;
      ompReadLines(mid, midAcc);
    }
  }
  const id = tailAcc.id || midAcc.id || headAcc.id;
  const cwd = tailAcc.cwd || midAcc.cwd || headAcc.cwd;
  const explicitTitle = tailAcc.explicitTitle || midAcc.explicitTitle || headAcc.explicitTitle;
  const firstUser = headAcc.firstUser || midAcc.firstUser || tailAcc.firstUser;
  return {
    id,
    cwd: normalizeCwd(cwd),
    title: explicitTitle || firstUser || '',
  };
}

function carlyUserText(t) {
  return clean(String(t || '')
    .replace(/<context>[\s\S]*?<\/context>/g, ' ')
    .replace(/<attachment\b[^>]*>[\s\S]*?<\/attachment>/g, ' '));
}

function carlyReadLines(text, acc) {
  for (const line of text.split('\n')) {
    if (!line) continue;
    if (!line.includes('"title"') && !line.includes('"session"') && (acc.firstUser || !line.includes('"user"'))) continue;
    let o; try { o = JSON.parse(line); } catch { continue; }
    if (o.type === 'title' && o.title) {
      const t = clean(o.title);
      if (t) acc.explicitTitle = t;
    } else if (o.type === 'session') {
      if (o.id) acc.id = o.id;
      if (o.cwd) acc.cwd = o.cwd;
      if (!acc.explicitTitle && o.title) {
        const t = clean(o.title);
        if (t) acc.explicitTitle = t;
      }
    } else if (!acc.firstUser && o.type === 'message' && o.message && o.message.role === 'user') {
      const t = carlyUserText(contentText(o.message.content, ' '));
      if (t) acc.firstUser = t;
    }
  }
}

function carlyMeta(p, size) {
  const head = headText(p, HEAD_BYTES);
  if (head === null) return null;
  const headAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  carlyReadLines(head, headAcc);
  const tailAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  if (size > HEAD_BYTES) {
    const tail = tailText(p, TAIL_BYTES, size, HEAD_BYTES);
    if (tail === null) return null;
    carlyReadLines(tail, tailAcc);
  }
  const midAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  const hasId = !!(tailAcc.id || headAcc.id);
  const hasCwd = !!(tailAcc.cwd || headAcc.cwd);
  const hasTitle = !!(tailAcc.explicitTitle || headAcc.explicitTitle);
  const hasFirstUser = !!(headAcc.firstUser || tailAcc.firstUser);
  if (size > HEAD_BYTES + TAIL_BYTES && size <= 2 * 1024 * 1024 && (!hasId || !hasCwd || !hasTitle)) {
    const mid = readSliceText(p, HEAD_BYTES, size - TAIL_BYTES);
    if (mid === null) return null;
    if (!hasId || !hasCwd || !hasFirstUser) {
      carlyReadLines(mid, midAcc);
    } else if (mid.includes('"title"')) {
      midAcc.firstUser = headAcc.firstUser || tailAcc.firstUser;
      carlyReadLines(mid, midAcc);
    }
  }
  const id = tailAcc.id || midAcc.id || headAcc.id;
  const cwd = tailAcc.cwd || midAcc.cwd || headAcc.cwd;
  const explicitTitle = tailAcc.explicitTitle || midAcc.explicitTitle || headAcc.explicitTitle;
  const firstUser = headAcc.firstUser || midAcc.firstUser || tailAcc.firstUser;
  return {
    id,
    cwd: normalizeCwd(cwd),
    title: explicitTitle || firstUser || '',
  };
}

function carlySessionsDir() {
  const candidates = [];
  if (process.env.TERN_BLOB_DIR) candidates.push(path.join(path.dirname(process.env.TERN_BLOB_DIR), 'carly', 'main', 'sessions'));
  if (process.env.LOCALAPPDATA) candidates.push(path.join(process.env.LOCALAPPDATA, 'Tern', 'carly', 'main', 'sessions'));
  if (process.platform === 'darwin') candidates.push(path.join(home, 'Library', 'Application Support', 'Tern', 'carly', 'main', 'sessions'));
  candidates.push(path.join(process.env.XDG_DATA_HOME || path.join(home, '.local', 'share'), 'Tern', 'carly', 'main', 'sessions'));
  for (const d of candidates) { try { if (fs.statSync(d).isDirectory()) return d; } catch {} }
  return '';
}

function claudeReadLines(text, acc) {
  for (const line of text.split('\n')) {
    if (!line) continue;
    if (
      !line.includes('"custom-title"') &&
      !line.includes('"ai-title"') &&
      !line.includes('"summary"') &&
      !line.includes('"title"') &&
      (acc.cwd || !line.includes('"cwd"')) &&
      (acc.firstUser || !line.includes('"user"'))
    ) continue;
    let o; try { o = JSON.parse(line); } catch { continue; }
    if (!acc.cwd && typeof o.cwd === 'string' && o.cwd) acc.cwd = o.cwd;
    if ((o.type === 'custom-title' || o.type === 'title') && typeof (o.customTitle || o.title) === 'string') {
      const ct = clean(o.customTitle || o.title);
      if (ct) acc.customTitle = ct;
    } else if (o.type === 'ai-title' && typeof o.aiTitle === 'string') {
      const at = clean(o.aiTitle);
      if (at) acc.aiTitle = at;
    } else if (o.type === 'summary' && typeof o.summary === 'string') {
      const s = clean(o.summary);
      if (s) acc.summary = s;
    } else if (!acc.firstUser && o.type === 'user' && !o.isSidechain && !o.isMeta && o.message) {
      const t = titleFrom(contentText(o.message.content, ' '));
      if (t) acc.firstUser = t;
    }
  }
}

function claudeMeta(p, size) {
  const head = headText(p, HEAD_BYTES);
  if (head === null) return null;
  const headAcc = { cwd: '', customTitle: '', aiTitle: '', summary: '', firstUser: '' };
  claudeReadLines(head, headAcc);
  const tailAcc = { cwd: '', customTitle: '', aiTitle: '', summary: '', firstUser: '' };
  if (size > HEAD_BYTES) {
    const tail = tailText(p, TAIL_BYTES, size, HEAD_BYTES);
    if (tail === null) return null;
    claudeReadLines(tail, tailAcc);
  }
  const midAcc = { cwd: '', customTitle: '', aiTitle: '', summary: '', firstUser: '' };
  const hasCwd = !!(headAcc.cwd || tailAcc.cwd);
  const hasExplicit = !!(tailAcc.customTitle || headAcc.customTitle || tailAcc.aiTitle || headAcc.aiTitle);
  const hasFirstUser = !!(headAcc.firstUser || tailAcc.firstUser);
  if (size > HEAD_BYTES + TAIL_BYTES && size <= 2 * 1024 * 1024 && (!hasCwd || !hasExplicit)) {
    const mid = readSliceText(p, HEAD_BYTES, size - TAIL_BYTES);
    if (mid === null) return null;
    if (!hasCwd || !hasFirstUser) {
      claudeReadLines(mid, midAcc);
    } else if (mid.includes('"custom-title"') || mid.includes('"ai-title"') || mid.includes('"summary"') || mid.includes('"title"')) {
      midAcc.cwd = headAcc.cwd || tailAcc.cwd;
      midAcc.firstUser = headAcc.firstUser || tailAcc.firstUser;
      claudeReadLines(mid, midAcc);
    }
  }
  const cwd = headAcc.cwd || midAcc.cwd || tailAcc.cwd;
  const customTitle = tailAcc.customTitle || midAcc.customTitle || headAcc.customTitle;
  const aiTitle = tailAcc.aiTitle || midAcc.aiTitle || headAcc.aiTitle;
  const summary = tailAcc.summary || midAcc.summary || headAcc.summary;
  const firstUser = headAcc.firstUser || midAcc.firstUser || tailAcc.firstUser;
  return {
    cwd: normalizeCwd(cwd),
    title: customTitle || aiTitle || summary || firstUser || '',
  };
}

function piReadLines(text, acc) {
  for (const line of text.split('\n')) {
    if (!line) continue;
    if (
      !line.includes('"title"') &&
      !line.includes('"session_info"') &&
      !line.includes('"session"') &&
      (acc.firstUser || !line.includes('"user"'))
    ) continue;
    let o; try { o = JSON.parse(line); } catch { continue; }
    if (o.type === 'title' && o.title) {
      const t = clean(o.title);
      if (t) acc.explicitTitle = t;
    } else if (o.type === 'session_info' && o.name) {
      const t = clean(o.name);
      if (t) acc.explicitTitle = t;
    } else if (o.type === 'session') {
      if (o.id) acc.id = o.id;
      if (o.cwd) acc.cwd = o.cwd;
    } else if (!acc.firstUser && o.type === 'message' && o.message && o.message.role === 'user') {
      const t = clean(contentText(o.message.content, ' '));
      if (t) acc.firstUser = t;
    }
  }
}

function piMeta(p, size) {
  const head = headText(p, HEAD_BYTES);
  if (head === null) return null;
  const headAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  piReadLines(head, headAcc);
  const tailAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  if (size > HEAD_BYTES) {
    const tail = tailText(p, TAIL_BYTES, size, HEAD_BYTES);
    if (tail === null) return null;
    piReadLines(tail, tailAcc);
  }
  const midAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  const hasId = !!(tailAcc.id || headAcc.id);
  const hasCwd = !!(tailAcc.cwd || headAcc.cwd);
  const hasTitle = !!(tailAcc.explicitTitle || headAcc.explicitTitle);
  const hasFirstUser = !!(headAcc.firstUser || tailAcc.firstUser);
  if (size > HEAD_BYTES + TAIL_BYTES && size <= 2 * 1024 * 1024 && (!hasId || !hasCwd || !hasTitle)) {
    const mid = readSliceText(p, HEAD_BYTES, size - TAIL_BYTES);
    if (mid === null) return null;
    if (!hasId || !hasCwd || !hasFirstUser) {
      piReadLines(mid, midAcc);
    } else if (mid.includes('"title"') || mid.includes('"session_info"')) {
      midAcc.firstUser = headAcc.firstUser || tailAcc.firstUser;
      piReadLines(mid, midAcc);
    }
  }
  const id = tailAcc.id || midAcc.id || headAcc.id;
  const cwd = tailAcc.cwd || midAcc.cwd || headAcc.cwd;
  const explicitTitle = tailAcc.explicitTitle || midAcc.explicitTitle || headAcc.explicitTitle;
  const firstUser = headAcc.firstUser || midAcc.firstUser || tailAcc.firstUser;
  return {
    id,
    cwd: normalizeCwd(cwd),
    title: explicitTitle || firstUser || '',
  };
}

function parseTime(s) {
  if (!s) return 0;
  const t = String(s).replace(' ', 'T').replace(/(\.\d{3})\d+/, '$1');
  const ms = Date.parse(t);
  return Number.isFinite(ms) ? ms : 0;
}

function firstWorkspace(s) {
  try {
    const arr = JSON.parse(s || '[]');
    if (!Array.isArray(arr) || !arr.length) return '';
    let u = String(arr[0]);
    if (/^file:/i.test(u)) {
      try { u = fileURLToPath(u); } catch { u = decodeURIComponent(u.replace(/^file:\/\//i, '')); }
    } else {
      try { u = decodeURIComponent(u); } catch {}
    }
    return normalizeCwd(u);
  } catch { return ''; }
}

function stripMeta(t) {
  return String(t || '')
    .replace(/<ADDITIONAL_METADATA>[\s\S]*?<\/ADDITIONAL_METADATA>/g, '')
    .replace(/<USER_SETTINGS_CHANGE>[\s\S]*?<\/USER_SETTINGS_CHANGE>/g, '')
    .replace(/<\/?USER_REQUEST>/g, '')
    .trim();
}

function numericChunkCompare(a, b) {
  const na = a.match(/\d+/g);
  const nb = b.match(/\d+/g);
  if (na && nb) {
    const len = Math.min(na.length, nb.length);
    for (let i = 0; i < len; i++) {
      const diff = Number(na[i]) - Number(nb[i]);
      if (diff !== 0) return diff;
    }
    if (na.length !== nb.length) return na.length - nb.length;
  }
  return a.localeCompare(b);
}

function agyTranscriptFiles(brain) {
  const single = path.join(brain, '.system_generated', 'logs', 'transcript_full.jsonl');
  if (fs.existsSync(single)) return [single];
  const dir = path.join(brain, '.system_generated', 'logs', 'chunks', 'transcript_full');
  try {
    return fs.readdirSync(dir)
      .filter(f => f.endsWith('.jsonl'))
      .sort(numericChunkCompare)
      .map(f => path.join(dir, f));
  } catch { return []; }
}

function agyFirstUser(brain) {
  for (const f of agyTranscriptFiles(brain)) {
    const head = headText(f, HEAD_BYTES);
    if (!head) continue;
    for (const line of head.split('\n')) {
      if (!line || !line.includes('USER_INPUT')) continue;
      let o; try { o = JSON.parse(line); } catch { continue; }
      if (o.type === 'USER_INPUT') {
        const t = clean(stripMeta(o.content));
        if (t) return t;
      }
    }
  }
  return '';
}

function loadAgyHistoryWorkspaces() {
  const map = new Map();
  for (const h of [
    path.join(home, '.gemini', 'antigravity', 'history.jsonl'),
    path.join(home, '.gemini', 'antigravity-cli', 'history.jsonl'),
  ]) {
    const tail = tailText(h, 1024 * 1024);
    if (!tail) continue;
    for (const line of tail.split('\n')) {
      if (!line || !line.includes('conversationId') || !line.includes('workspace')) continue;
      let o; try { o = JSON.parse(line); } catch { continue; }
      if (o.conversationId && o.workspace) {
        map.set(o.conversationId, normalizeCwd(o.workspace));
      }
    }
  }
  return map;
}

let agyWorkspaceByConversationId = null;
function getAgyHistoryWorkspaces() {
  if (!agyWorkspaceByConversationId) agyWorkspaceByConversationId = loadAgyHistoryWorkspaces();
  return agyWorkspaceByConversationId;
}

function emit(row) {
  if (NDJSON) {
    process.stdout.write(JSON.stringify(row) + '\n');
  } else {
    out.push(row);
  }
}

const prevCache = loadCache();
const prevFiles = prevCache.files;
const prevAgy = prevCache.agy;
const prevFileCount = Object.keys(prevFiles).length;
const prevAgyCount = Object.keys(prevAgy).length;
const nextFiles = {};
const nextAgy = {};
let nextFileCount = 0;
let nextAgyCount = 0;
let cacheDirty = false;

function cachedMeta(filePath, st, parseFn) {
  const prev = prevFiles[filePath];
  if (prev && prev.mtimeMs === st.mtimeMs && prev.size === st.size && prev.meta) {
    if (!Object.prototype.hasOwnProperty.call(nextFiles, filePath)) nextFileCount++;
    nextFiles[filePath] = prev;
    return prev.meta;
  }
  const meta = parseFn(filePath, st.size);
  if (!meta) return null;
  if (!Object.prototype.hasOwnProperty.call(nextFiles, filePath)) nextFileCount++;
  nextFiles[filePath] = { mtimeMs: st.mtimeMs, size: st.size, meta };
  cacheDirty = true;
  return meta;
}

const claudeBase = path.join(home, '.claude', 'projects');
for (const proj of readdir(claudeBase)) {
  if (!proj.isDirectory()) continue;
  const dir = path.join(claudeBase, proj.name);
  for (const f of readdir(dir)) {
    if (!f.isFile() || !f.name.endsWith('.jsonl')) continue;
    const p = path.join(dir, f.name);
    const st = stat(p);
    if (!st) continue;
    const m = cachedMeta(p, st, claudeMeta);
    if (!m) continue;
    const id = f.name.slice(0, -6);
    if (!SAFE_ID.test(id)) continue;
    const title = m.title || '';
    emit({
      agent: 'claude',
      id,
      title,
      cwd: m.cwd,
      path: p,
      time: st.mtimeMs,
      preview: title,
    });
  }
}

const piBase = path.join(home, '.pi', 'agent', 'sessions');
for (const proj of readdir(piBase)) {
  if (!proj.isDirectory()) continue;
  const dir = path.join(piBase, proj.name);
  for (const f of readdir(dir)) {
    if (!f.isFile() || !f.name.endsWith('.jsonl')) continue;
    const p = path.join(dir, f.name);
    const st = stat(p);
    if (!st) continue;
    const m = cachedMeta(p, st, piMeta);
    if (!m) continue;
    const id = String(m.id || f.name.replace(/^.*_/, '').replace(/\.jsonl$/, ''));
    if (!SAFE_ID.test(id)) continue;
    emit({
      agent: 'pi',
      id,
      title: m.title || '',
      cwd: m.cwd,
      path: p,
      time: st.mtimeMs,
      preview: m.title || '',
    });
  }
}

const ompBase = path.join(home, '.omp', 'agent', 'sessions');
for (const proj of readdir(ompBase)) {
  if (!proj.isDirectory()) continue;
  const dir = path.join(ompBase, proj.name);
  for (const f of readdir(dir)) {
    if (!f.isFile() || !f.name.endsWith('.jsonl')) continue;
    const p = path.join(dir, f.name);
    const st = stat(p);
    if (!st) continue;
    const m = cachedMeta(p, st, ompMeta);
    if (!m || !m.id) continue;
    const id = String(m.id);
    if (!SAFE_ID.test(id)) continue;
    emit({
      agent: 'omp',
      id,
      title: m.title || '',
      cwd: m.cwd,
      path: p,
      time: st.mtimeMs,
      preview: m.title || '',
    });
  }
}

const carlyBase = carlySessionsDir();
if (carlyBase) {
  for (const f of readdir(carlyBase)) {
    if (!f.isFile() || !f.name.endsWith('.jsonl')) continue;
    const p = path.join(carlyBase, f.name);
    const st = stat(p);
    if (!st) continue;
    const m = cachedMeta(p, st, carlyMeta);
    if (!m) continue;
    const id = String(m.id || f.name.replace(/\.jsonl$/, '').split('_').pop());
    if (!SAFE_ID.test(id)) continue;
    emit({
      agent: 'carly',
      id,
      title: m.title || '',
      cwd: m.cwd,
      path: p,
      time: st.mtimeMs,
      preview: m.title || '',
    });
  }
}

let sqlite = null;
try { sqlite = require('node:sqlite'); }
catch {
  process.stderr.write('warning: node:sqlite is unavailable; Antigravity sessions are skipped. Node.js 22.13 or newer is required.\n');
}
if (sqlite) {
  const seen = new Map();
  const roots = [
    path.join(home, '.gemini', 'antigravity'),
    path.join(home, '.gemini', 'antigravity-cli'),
  ];
  for (const root of roots) {
    const dbp = path.join(root, 'conversation_summaries.db');
    if (!fs.existsSync(dbp)) continue;
    let db, rows = [];
    try {
      db = new sqlite.DatabaseSync(dbp, { readOnly: true });
      rows = db.prepare('select conversation_id, title, preview, last_modified_time, workspace_uris, project_id from conversation_summaries').all();
    } catch { rows = []; }
    try { if (db) db.close(); } catch {}
    for (const r of rows) {
      const id = r.conversation_id;
      if (!id || typeof id !== 'string' || !SAFE_ID.test(id)) continue;
      const brain = path.join(root, 'brain', id);
      const akey = root + '|' + id;
      const lastMod = r.last_modified_time ?? '';
      const rawTitle = r.title || '';
      const rawPreview = r.preview || '';
      const rawWorkspace = r.workspace_uris || '';
      const cached = prevAgy[akey];
      let hasTranscript, firstUser, cwd;
      if (
        cached &&
        cached.lastModified === lastMod &&
        cached.rawTitle === rawTitle &&
        cached.rawPreview === rawPreview &&
        cached.rawWorkspace === rawWorkspace
      ) {
        hasTranscript = cached.hasTranscript;
        firstUser = cached.firstUser;
        cwd = cached.cwd;
        if (!Object.prototype.hasOwnProperty.call(nextAgy, akey)) nextAgyCount++;
        nextAgy[akey] = cached;
      } else {
        hasTranscript = fs.existsSync(path.join(brain, '.system_generated'));
        const cleanTitle = clean(rawTitle) || clean(rawPreview);
        firstUser = (!cleanTitle && hasTranscript) ? agyFirstUser(brain) : '';
        let rawCwd = firstWorkspace(rawWorkspace);
        if (!rawCwd) rawCwd = getAgyHistoryWorkspaces().get(id) || '';
        cwd = normalizeCwd(rawCwd);
        if (!Object.prototype.hasOwnProperty.call(nextAgy, akey)) nextAgyCount++;
        nextAgy[akey] = {
          lastModified: lastMod,
          rawTitle,
          rawPreview,
          rawWorkspace,
          hasTranscript,
          firstUser,
          cwd,
        };
        cacheDirty = true;
      }
      const time = parseTime(lastMod);
      const prev = seen.get(id);
      if (prev) {
        if (prev.hasTranscript && !hasTranscript) continue;
        if (prev.hasTranscript === hasTranscript && prev.time >= time) continue;
      }
      const cleanPreview = clean(rawPreview);
      const title = clean(rawTitle) || cleanPreview || firstUser;
      seen.set(id, {
        agent: 'antigravity',
        id,
        title: title || (hasTranscript ? '(untitled)' : '(no transcript)'),
        preview: cleanPreview,
        cwd,
        path: brain,
        time,
        project: r.project_id || '',
        hasTranscript,
      });
    }
  }
  for (const r of seen.values()) {
    delete r.hasTranscript;
    emit(r);
  }
}

if (
  cachePath &&
  (cacheDirty || prevFileCount !== nextFileCount || (sqlite && prevAgyCount !== nextAgyCount))
) {
  saveCache(nextFiles, sqlite ? nextAgy : prevAgy);
}

if (!NDJSON) {
  out.sort((a, b) => (b.time || 0) - (a.time || 0));
  process.stdout.write(JSON.stringify(out));
}
