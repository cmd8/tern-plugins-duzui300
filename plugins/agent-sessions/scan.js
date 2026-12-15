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
const CACHE_VERSION = 2;
const HEAD_BYTES = 262144;
const TAIL_BYTES = 131072;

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
    const buf = Buffer.alloc(max || 65536);
    const n = fs.readSync(fd, buf, 0, buf.length, 0);
    return buf.toString('utf8', 0, n);
  } catch { return null; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch {} }
}

function tailText(p, max, fileSize) {
  let size = fileSize;
  if (size === undefined) {
    const st = stat(p);
    if (!st) return null;
    size = st.size;
  }
  if (size <= 0) return '';
  let fd;
  try {
    fd = fs.openSync(p, 'r');
    const len = Math.min(max, size);
    const start = Math.max(0, size - len);
    const buf = Buffer.alloc(len);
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

function readFullText(p) {
  try { return fs.readFileSync(p, 'utf8'); } catch { return null; }
}

function loadCache() {
  if (!cachePath) return {};
  try {
    const raw = fs.readFileSync(cachePath, 'utf8');
    const parsed = JSON.parse(raw);
    if (parsed && parsed.version === CACHE_VERSION && parsed.files && typeof parsed.files === 'object') {
      return parsed.files;
    }
  } catch {}
  return {};
}

function saveCache(files) {
  if (!cachePath) return;
  const tmp = cachePath + '.tmp.' + process.pid + '.' + Date.now();
  try {
    fs.mkdirSync(path.dirname(cachePath), { recursive: true });
    fs.writeFileSync(tmp, JSON.stringify({ version: CACHE_VERSION, files }));
    try {
      fs.renameSync(tmp, cachePath);
    } catch {
      try { fs.unlinkSync(tmp); } catch {}
    }
  } catch {
    try { fs.unlinkSync(tmp); } catch {}
  }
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
  const acc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  ompReadLines(head, acc);
  if (size > HEAD_BYTES) {
    const tail = tailText(p, TAIL_BYTES, size);
    if (tail === null) return null;
    ompReadLines(tail, acc);
  }
  if (size > HEAD_BYTES && size <= 2 * 1024 * 1024 && (!acc.id || !acc.cwd || !acc.explicitTitle)) {
    const full = readFullText(p);
    if (full === null) return null;
    if (!acc.id || !acc.cwd || !acc.firstUser) {
      const fullAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
      ompReadLines(full, fullAcc);
      acc.id = fullAcc.id || acc.id;
      acc.cwd = fullAcc.cwd || acc.cwd;
      acc.explicitTitle = fullAcc.explicitTitle || acc.explicitTitle;
      acc.firstUser = fullAcc.firstUser || acc.firstUser;
    } else if (full.includes('"title"')) {
      const titleAcc = { id: acc.id, cwd: acc.cwd, explicitTitle: '', firstUser: acc.firstUser };
      for (const line of full.split('\n')) {
        if (line && line.includes('"title"')) ompReadLines(line, titleAcc);
      }
      acc.explicitTitle = titleAcc.explicitTitle || acc.explicitTitle;
    }
  }
  return {
    id: acc.id,
    cwd: normalizeCwd(acc.cwd),
    title: acc.explicitTitle || acc.firstUser || '',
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
  const acc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  carlyReadLines(head, acc);
  if (size > HEAD_BYTES) {
    const tail = tailText(p, TAIL_BYTES, size);
    if (tail === null) return null;
    carlyReadLines(tail, acc);
  }
  if (size > HEAD_BYTES && size <= 2 * 1024 * 1024 && (!acc.id || !acc.cwd || !acc.explicitTitle)) {
    const full = readFullText(p);
    if (full === null) return null;
    if (!acc.id || !acc.cwd || !acc.firstUser) {
      const fullAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
      carlyReadLines(full, fullAcc);
      acc.id = fullAcc.id || acc.id;
      acc.cwd = fullAcc.cwd || acc.cwd;
      acc.explicitTitle = fullAcc.explicitTitle || acc.explicitTitle;
      acc.firstUser = fullAcc.firstUser || acc.firstUser;
    } else if (full.includes('"title"')) {
      const titleAcc = { id: acc.id, cwd: acc.cwd, explicitTitle: '', firstUser: acc.firstUser };
      for (const line of full.split('\n')) {
        if (line && line.includes('"title"')) carlyReadLines(line, titleAcc);
      }
      acc.explicitTitle = titleAcc.explicitTitle || acc.explicitTitle;
    }
  }
  return {
    id: acc.id,
    cwd: normalizeCwd(acc.cwd),
    title: acc.explicitTitle || acc.firstUser || '',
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
  const acc = { cwd: '', customTitle: '', aiTitle: '', summary: '', firstUser: '' };
  claudeReadLines(head, acc);
  if (size > HEAD_BYTES) {
    const tail = tailText(p, TAIL_BYTES, size);
    if (tail === null) return null;
    claudeReadLines(tail, acc);
  }
  if (size > HEAD_BYTES && size <= 2 * 1024 * 1024 && (!acc.cwd || (!acc.customTitle && !acc.aiTitle))) {
    const full = readFullText(p);
    if (full === null) return null;
    if (!acc.cwd || !acc.firstUser) {
      const fullAcc = { cwd: '', customTitle: '', aiTitle: '', summary: '', firstUser: '' };
      claudeReadLines(full, fullAcc);
      acc.cwd = fullAcc.cwd || acc.cwd;
      acc.customTitle = fullAcc.customTitle || acc.customTitle;
      acc.aiTitle = fullAcc.aiTitle || acc.aiTitle;
      acc.summary = fullAcc.summary || acc.summary;
      acc.firstUser = fullAcc.firstUser || acc.firstUser;
    } else if (full.includes('"custom-title"') || full.includes('"ai-title"') || full.includes('"summary"') || full.includes('"title"')) {
      const titleAcc = { cwd: acc.cwd, customTitle: '', aiTitle: '', summary: '', firstUser: acc.firstUser };
      for (const line of full.split('\n')) {
        if (!line) continue;
        if (!line.includes('"custom-title"') && !line.includes('"ai-title"') && !line.includes('"summary"') && !line.includes('"title"')) continue;
        claudeReadLines(line, titleAcc);
      }
      acc.customTitle = titleAcc.customTitle || acc.customTitle;
      acc.aiTitle = titleAcc.aiTitle || acc.aiTitle;
      acc.summary = titleAcc.summary || acc.summary;
    }
  }
  return {
    cwd: normalizeCwd(acc.cwd),
    title: acc.customTitle || acc.aiTitle || acc.summary || acc.firstUser || '',
  };
}

function piReadLines(text, acc) {
  for (const line of text.split('\n')) {
    if (!line) continue;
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
  const acc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
  piReadLines(head, acc);
  if (size > HEAD_BYTES) {
    const tail = tailText(p, TAIL_BYTES, size);
    if (tail === null) return null;
    piReadLines(tail, acc);
  }
  if (size > HEAD_BYTES && size <= 2 * 1024 * 1024 && (!acc.id || !acc.cwd || !acc.explicitTitle)) {
    const full = readFullText(p);
    if (full === null) return null;
    if (!acc.id || !acc.cwd || !acc.firstUser) {
      const fullAcc = { id: '', cwd: '', explicitTitle: '', firstUser: '' };
      piReadLines(full, fullAcc);
      acc.id = fullAcc.id || acc.id;
      acc.cwd = fullAcc.cwd || acc.cwd;
      acc.explicitTitle = fullAcc.explicitTitle || acc.explicitTitle;
      acc.firstUser = fullAcc.firstUser || acc.firstUser;
    } else if (full.includes('"title"') || full.includes('"session_info"')) {
      const titleAcc = { id: acc.id, cwd: acc.cwd, explicitTitle: '', firstUser: acc.firstUser };
      for (const line of full.split('\n')) {
        if (line && (line.includes('"title"') || line.includes('"session_info"'))) piReadLines(line, titleAcc);
      }
      acc.explicitTitle = titleAcc.explicitTitle || acc.explicitTitle;
    }
  }
  return {
    id: acc.id,
    cwd: normalizeCwd(acc.cwd),
    title: acc.explicitTitle || acc.firstUser || '',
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
      if (!line) continue;
      let o; try { o = JSON.parse(line); } catch { continue; }
      if (o.conversationId && o.workspace) {
        map.set(o.conversationId, normalizeCwd(o.workspace));
      }
    }
  }
  return map;
}

function emit(row) {
  if (NDJSON) {
    process.stdout.write(JSON.stringify(row) + '\n');
  } else {
    out.push(row);
  }
}

const prevCache = loadCache();
const nextCache = {};
let cacheDirty = false;

function cachedMeta(filePath, st, parseFn) {
  const prev = prevCache[filePath];
  if (prev && prev.mtimeMs === st.mtimeMs && prev.size === st.size && prev.meta) {
    nextCache[filePath] = prev;
    return prev.meta;
  }
  const meta = parseFn(filePath, st.size);
  if (!meta) return null;
  nextCache[filePath] = { mtimeMs: st.mtimeMs, size: st.size, meta };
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
    const title = m.title || '';
    emit({
      agent: 'claude',
      id: f.name.slice(0, -6),
      title,
      cwd: normalizeCwd(m.cwd),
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
    emit({
      agent: 'pi',
      id: m.id || f.name.replace(/^.*_/, '').replace(/\.jsonl$/, ''),
      title: m.title || '',
      cwd: normalizeCwd(m.cwd),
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
    emit({
      agent: 'omp',
      id: m.id,
      title: m.title || '',
      cwd: normalizeCwd(m.cwd),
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
    const id = m.id || f.name.replace(/\.jsonl$/, '').split('_').pop();
    emit({
      agent: 'carly',
      id,
      title: m.title || '',
      cwd: normalizeCwd(m.cwd),
      path: p,
      time: st.mtimeMs,
      preview: m.title || '',
    });
  }
}

const agyWorkspaceByConversationId = loadAgyHistoryWorkspaces();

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
      if (!id || !/^[A-Za-z0-9._-]+$/.test(id)) continue;
      const brain = path.join(root, 'brain', id);
      const hasTranscript = fs.existsSync(path.join(brain, '.system_generated'));
      const time = parseTime(r.last_modified_time);
      const prev = seen.get(id);
      if (prev) {
        if (prev.hasTranscript && !hasTranscript) continue;
        if (prev.hasTranscript === hasTranscript && prev.time >= time) continue;
      }
      let title = clean(r.title) || clean(r.preview);
      if (!title && hasTranscript) title = agyFirstUser(brain);
      let cwd = firstWorkspace(r.workspace_uris);
      if (!cwd) cwd = agyWorkspaceByConversationId.get(id) || '';
      seen.set(id, {
        agent: 'antigravity',
        id,
        title: title || (hasTranscript ? '(untitled)' : '(no transcript)'),
        preview: clean(r.preview),
        cwd: normalizeCwd(cwd),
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

if (cachePath && (cacheDirty || Object.keys(prevCache).length !== Object.keys(nextCache).length)) {
  saveCache(nextCache);
}

if (!NDJSON) {
  out.sort((a, b) => (b.time || 0) - (a.time || 0));
  process.stdout.write(JSON.stringify(out));
}
