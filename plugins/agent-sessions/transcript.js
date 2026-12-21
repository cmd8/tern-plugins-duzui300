#!/usr/bin/env node
'use strict';
const fs = require('fs');
const path = require('path');
const os = require('os');

const args = process.argv.slice(2);
const home = process.env.USERPROFILE || process.env.HOME || os.homedir();
const SAFE_ID = /^[A-Za-z0-9_][A-Za-z0-9._-]*$/;
const CLAUDE_WRAPPER_TAG = /^<(local-command|command-|system-reminder|task-notification|user-prompt-submit-hook|teammate-message)/i;
function arg(name, def) {
  const i = args.indexOf('--' + name);
  return i >= 0 ? args[i + 1] : def;
}

function resolveNearestReal(p) {
  const abs = path.resolve(p);
  try {
    return fs.realpathSync(abs);
  } catch (e) {
    if (!e || e.code !== 'ENOENT') return null;
  }
  try {
    if (fs.lstatSync(abs).isSymbolicLink()) return null;
  } catch {}
  const tail = [];
  let cur = abs;
  while (true) {
    const parent = path.dirname(cur);
    if (parent === cur) return null;
    tail.push(path.basename(cur));
    cur = parent;
    try {
      const realAncestor = fs.realpathSync(cur);
      return path.join(realAncestor, ...tail.reverse());
    } catch (e) {
      if (!e || e.code !== 'ENOENT') return null;
      try {
        if (fs.lstatSync(cur).isSymbolicLink()) return null;
      } catch {}
    }
  }
}

function isRelativeInside(baseReal, targetReal) {
  const rel = path.relative(baseReal, targetReal);
  return rel !== '' && rel !== '..' && !rel.startsWith('..' + path.sep) && !path.isAbsolute(rel);
}

function within(base, p) {
  let realBase;
  try {
    realBase = fs.realpathSync(path.resolve(base));
  } catch {
    return false;
  }
  const realP = resolveNearestReal(p);
  if (!realP) return false;
  return isRelativeInside(realBase, realP);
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

function validateStoreRoot(agentName, targetPath) {
  if (!targetPath || !path.isAbsolute(targetPath)) return null;
  if (agentName === 'claude') {
    const root = path.join(home, '.claude', 'projects');
    return within(root, targetPath) && /\.jsonl$/i.test(targetPath) ? root : null;
  }
  if (agentName === 'pi') {
    const root = path.join(home, '.pi', 'agent', 'sessions');
    return within(root, targetPath) && /\.jsonl$/i.test(targetPath) ? root : null;
  }
  if (agentName === 'omp') {
    const root = path.join(home, '.omp', 'agent', 'sessions');
    return within(root, targetPath) && /\.jsonl$/i.test(targetPath) ? root : null;
  }
  if (agentName === 'carly') {
    const root = carlySessionsDir();
    return root && within(root, targetPath) && /\.jsonl$/i.test(targetPath) ? root : null;
  }
  if (agentName === 'antigravity') {
    const roots = [
      path.join(home, '.gemini', 'antigravity'),
      path.join(home, '.gemini', 'antigravity-cli'),
    ];
    for (const root of roots) {
      let realRoot;
      try { realRoot = fs.realpathSync(path.resolve(root)); } catch { continue; }
      const realBrain = resolveNearestReal(path.join(root, 'brain'));
      const realTarget = resolveNearestReal(targetPath);
      if (realBrain && realTarget && isRelativeInside(realRoot, realBrain) && isRelativeInside(realBrain, realTarget)) {
        return root;
      }
    }
    return null;
  }
  return null;
}

const agent = arg('agent', '');
const file = arg('path', '');
const reqId = arg('id', '');
const MAX_MESSAGE_BYTES = 8000;
const MAX_TOTAL_BYTES = 160000;
const MAX_FILE_READ = 8 * 1024 * 1024;

const out = [];
let role = null;
let buf = [];
let fileWasTrimmed = false;
let hadOversizedTailRecord = false;

function byteLen(text) {
  return Buffer.byteLength(text, 'utf8');
}

function cutUtf8(text, max) {
  if (max <= 0) return '';
  let sample = text;
  if (text.length > max) {
    let sliceEnd = max;
    const last = text.charCodeAt(sliceEnd - 1);
    if (last >= 0xD800 && last <= 0xDBFF) sliceEnd--;
    sample = text.slice(0, sliceEnd);
  }
  const bytes = Buffer.from(sample, 'utf8');
  if (bytes.length <= max) return sample;
  let end = max;
  while (end > 0 && (bytes[end] & 0xC0) === 0x80) end--;
  return bytes.toString('utf8', 0, end);
}

function closeOpenFence(md) {
  let openChar = '';
  let openLen = 0;
  for (const line of md.split('\n')) {
    if (!openChar) {
      const m = line.match(/^[ ]{0,3}(`{3,}|~{3,})(.*)$/);
      if (m) {
        const ch = m[1][0];
        if (ch === '~' || !m[2].includes('`')) {
          openChar = ch;
          openLen = m[1].length;
        }
      }
    } else {
      const m = line.match(/^[ ]{0,3}(`{3,}|~{3,})[ \t]*$/);
      if (m && m[1][0] === openChar && m[1].length >= openLen) {
        openChar = '';
        openLen = 0;
      }
    }
  }
  if (!openChar) return md;
  return md + '\n' + openChar.repeat(openLen);
}

function truncateFenceSafe(text, maxBytes, suffix) {
  if (byteLen(text) <= maxBytes) return closeOpenFence(text);
  const cut = closeOpenFence(cutUtf8(text, maxBytes));
  return cut + suffix;
}

function flush() {
  if (!buf.length) return;
  out.push('### ' + role + '\n\n' + buf.join('\n\n') + '\n');
  buf = [];
}

function add(r, text) {
  let t = String(text || '').replace(/\r/g, '').trim();
  if (!t) return;
  t = truncateFenceSafe(t, MAX_MESSAGE_BYTES, '\n\n… (truncated)');
  if (r !== role) { flush(); role = r; }
  buf.push(t);
}

function parseInputObj(input) {
  if (!input) return null;
  if (typeof input === 'object') return input;
  if (typeof input === 'string') {
    try {
      const parsed = JSON.parse(input);
      return parsed && typeof parsed === 'object' ? parsed : { value: input };
    } catch {
      return { value: input };
    }
  }
  return null;
}

function pickToolTarget(name, rawInput) {
  const obj = parseInputObj(rawInput);
  if (!obj) return '';
  const keys = [
    'file_path', 'path', 'Path', 'TargetFile', 'AbsolutePath', 'filepath', 'file',
    'command', 'CommandLine', 'cmd',
    'pattern', 'Pattern', 'Query', 'query', 'SearchDirectory', 'DirectoryPath',
    'url', 'Url', 'URL', 'target', 'name', 'value',
  ];
  for (const k of keys) {
    if (typeof obj[k] === 'string' && obj[k].trim()) {
      return obj[k].replace(/\s+/g, ' ').trim();
    }
  }
  if (Array.isArray(obj.paths) && typeof obj.paths[0] === 'string') {
    return obj.paths.slice(0, 3).join(', ');
  }
  return '';
}

function formatToolCall(name, input) {
  const toolName = String(name || 'Tool').trim();
  const target = pickToolTarget(toolName, input);
  if (!target) return '> Tool: ' + toolName;
  const compact = (target.length > 96 ? target.slice(0, 95) + '…' : target).replace(/`/g, "'");
  return '> Tool: ' + toolName + ' `' + compact + '`';
}

function renderContentBlocks(c, sep, includeTools) {
  if (typeof c === 'string') return c;
  if (Array.isArray(c)) {
    const parts = [];
    for (const x of c) {
      if (!x || typeof x !== 'object') continue;
      if (x.type === 'text' && typeof x.text === 'string' && x.text.trim()) {
        parts.push(x.text.trim());
      } else if (includeTools && (x.type === 'tool_use' || x.type === 'toolCall')) {
        parts.push(formatToolCall(x.name || x.toolName, x.input !== undefined ? x.input : (x.arguments !== undefined ? x.arguments : x.args)));
      }
    }
    return parts.join(sep || '\n\n');
  }
  if (c && typeof c === 'object' && typeof c.text === 'string') return c.text;
  return '';
}

function readExactSync(fd, buf, len, pos) {
  let total = 0;
  while (total < len) {
    const n = fs.readSync(fd, buf, total, len - total, pos + total);
    if (n === 0) break;
    total += n;
  }
  return total;
}

function readTailIfLarge(p, maxBytes) {
  let st;
  try { st = fs.statSync(p); } catch { return { text: '', trimmed: false, singleOversizedRecord: false }; }
  if (st.size <= maxBytes) {
    try { return { text: fs.readFileSync(p, 'utf8'), trimmed: false, singleOversizedRecord: false }; }
    catch { return { text: '', trimmed: false, singleOversizedRecord: false }; }
  }
  let fd;
  try {
    fd = fs.openSync(p, 'r');
    const start = st.size - maxBytes;
    const b = Buffer.alloc(maxBytes);
    const n = readExactSync(fd, b, maxBytes, start);
    let raw = b.toString('utf8', 0, n);
    const nl = raw.indexOf('\n');
    if (nl < 0) {
      return { text: '', trimmed: true, singleOversizedRecord: true };
    }
    raw = raw.slice(nl + 1);
    if (!raw.trim()) {
      return { text: '', trimmed: true, singleOversizedRecord: true };
    }
    return { text: raw, trimmed: true, singleOversizedRecord: false };
  } catch { return { text: '', trimmed: false, singleOversizedRecord: false }; }
  finally { if (fd !== undefined) try { fs.closeSync(fd); } catch {} }
}

function lines(p) {
  const res = readTailIfLarge(p, MAX_FILE_READ);
  if (res.trimmed) fileWasTrimmed = true;
  if (res.singleOversizedRecord) hadOversizedTailRecord = true;
  return res.text ? res.text.split('\n') : [];
}

function isMetaPrompt(t) {
  return /^(\/|Set effort level to|Caveat: The messages below were generated|Name this chat from the user's first request|This session is being continued|<command-|<local-command|\[Request interrupted)/i.test(t);
}

function claude() {
  for (const line of lines(file)) {
    if (!line) continue;
    let o; try { o = JSON.parse(line); } catch { continue; }
    if (o.isSidechain || o.isMeta) continue;
    if (o.type === 'user' && o.message) {
      const t = renderContentBlocks(o.message.content, '\n\n', false).trim();
      if (t && !CLAUDE_WRAPPER_TAG.test(t) && !isMetaPrompt(t)) add('You', t);
    } else if (o.type === 'assistant' && o.message) {
      add('Assistant', renderContentBlocks(o.message.content, '\n\n', true));
    }
  }
}

function pi() {
  for (const line of lines(file)) {
    if (!line) continue;
    let o; try { o = JSON.parse(line); } catch { continue; }
    if (o.type !== 'message' || !o.message) continue;
    const r = o.message.role;
    if (r !== 'user' && r !== 'assistant') continue;
    add(r === 'user' ? 'You' : 'Assistant', renderContentBlocks(o.message.content, '\n\n', r === 'assistant'));
  }
}

function stripLeadingTag(s, tag) {
  const open = '<' + tag + '>';
  if (!s.startsWith(open)) return s;
  const close = '</' + tag + '>';
  const idx = s.indexOf(close, open.length);
  if (idx < 0) return s;
  return s.slice(idx + close.length).trim();
}

function stripTrailingTag(s, tag) {
  const close = '</' + tag + '>';
  if (!s.endsWith(close)) return s;
  const open = '<' + tag + '>';
  const idx = s.lastIndexOf(open);
  if (idx < 0) return s;
  if (s.indexOf(close, idx) !== s.length - close.length) return s;
  return s.slice(0, idx).trim();
}

function stripMeta(t) {
  let s = String(t || '').trim();
  let prev;
  do {
    prev = s;
    for (const tag of ['ADDITIONAL_METADATA', 'USER_SETTINGS_CHANGE']) {
      s = stripLeadingTag(s, tag);
      s = stripTrailingTag(s, tag);
    }
    if (s.startsWith('<USER_REQUEST>') && s.endsWith('</USER_REQUEST>')) {
      s = s.slice('<USER_REQUEST>'.length, -'</USER_REQUEST>'.length).trim();
    }
  } while (s !== prev);
  return s;
}

function numericChunkCompare(a, b) {
  const ta = String(a).match(/\d+|\D+/g) || [];
  const tb = String(b).match(/\d+|\D+/g) || [];
  const len = Math.min(ta.length, tb.length);
  for (let i = 0; i < len; i++) {
    const pa = ta[i];
    const pb = tb[i];
    const da = /^\d+$/.test(pa);
    const db = /^\d+$/.test(pb);
    if (da && db) {
      const ba = BigInt(pa);
      const bb = BigInt(pb);
      if (ba !== bb) return ba < bb ? -1 : 1;
      if (pa.length !== pb.length) return pa.length - pb.length;
    } else if (da !== db) {
      return da ? -1 : 1;
    } else if (pa !== pb) {
      return pa < pb ? -1 : 1;
    }
  }
  return ta.length - tb.length;
}

const AGY_TOOL_TYPES = new Set([
  'TOOL_CALL', 'TOOL_USE', 'RUN_COMMAND', 'VIEW_FILE', 'READ_FILE',
  'WRITE_TO_FILE', 'WRITE_FILE', 'EDIT_FILE', 'REPLACE_FILE_CONTENT',
  'MULTI_REPLACE_FILE_CONTENT', 'CODE_ACTION', 'GREP_SEARCH', 'FIND_BY_NAME',
  'LIST_DIR', 'BROWSER_ACTION',
]);

function agyToolSummary(o) {
  const name = o.toolName || o.tool_name || o.name || o.type;
  const input = o.input || o.arguments || o.args || o.params || o.metadata || o;
  return formatToolCall(name, input);
}

function agy() {
  let files = [];
  const single = path.join(file, '.system_generated', 'logs', 'transcript_full.jsonl');
  if (fs.existsSync(single)) {
    if (within(file, single)) files = [single];
  } else {
    const dir = path.join(file, '.system_generated', 'logs', 'chunks', 'transcript_full');
    if (within(file, dir)) {
      try {
        files = fs.readdirSync(dir)
          .filter(f => f.endsWith('.jsonl'))
          .sort(numericChunkCompare)
          .map(f => path.join(dir, f))
          .filter(f => within(file, f));
      } catch { files = []; }
    }
  }
  if (!files.length) return;

  let trimmed = false;
  let selected = [];
  if (files.length === 1) {
    const res = readTailIfLarge(files[0], MAX_FILE_READ);
    trimmed = res.trimmed;
    if (res.singleOversizedRecord) hadOversizedTailRecord = true;
    selected = [res.text];
  } else {
    let budget = MAX_FILE_READ;
    const picked = [];
    for (let i = files.length - 1; i >= 0; i--) {
      let st;
      try { st = fs.statSync(files[i]); } catch { continue; }
      if (st.size <= budget) {
        try {
          picked.push(fs.readFileSync(files[i], 'utf8'));
          budget -= st.size;
        } catch {}
      } else {
        if (budget > 65536) {
          const res = readTailIfLarge(files[i], budget);
          if (res.singleOversizedRecord && picked.length === 0) hadOversizedTailRecord = true;
          picked.push(res.text);
        }
        trimmed = true;
        break;
      }
    }
    selected = picked.reverse();
  }

  if (trimmed) {
    fileWasTrimmed = true;
  }

  for (const chunkText of selected) {
    for (const line of chunkText.split('\n')) {
      if (!line) continue;
      let o; try { o = JSON.parse(line); } catch { continue; }
      if (o.type === 'USER_INPUT') {
        add('You', stripMeta(o.content));
      } else if (o.type === 'PLANNER_RESPONSE') {
        const parts = [];
        const body = renderContentBlocks(o.content, '\n\n', true).trim();
        if (body) parts.push(body);
        const calls = Array.isArray(o.toolCalls) ? o.toolCalls : (Array.isArray(o.tool_calls) ? o.tool_calls : []);
        for (const tc of calls) {
          if (tc && typeof tc === 'object') {
            parts.push(formatToolCall(tc.name || tc.toolName, tc.args || tc.arguments || tc.input));
          }
        }
        if (parts.length) add('Assistant', parts.join('\n\n'));
      } else if (AGY_TOOL_TYPES.has(o.type) || o.toolName || o.tool_name) {
        add('Assistant', agyToolSummary(o));
      }
    }
  }
}

function carlyContext(t) {
  let s = String(t || '').trim();
  while (true) {
    const next = stripLeadingTag(s, 'context');
    if (next === s) break;
    s = next;
  }
  return s;
}

function carly() {
  for (const line of lines(file)) {
    if (!line) continue;
    let o; try { o = JSON.parse(line); } catch { continue; }
    if (o.type !== 'message' || !o.message) continue;
    const r = o.message.role;
    if (r !== 'user' && r !== 'assistant') continue;
    let t = renderContentBlocks(o.message.content, '\n\n', r === 'assistant');
    if (r === 'user') t = carlyContext(t);
    add(r === 'user' ? 'You' : 'Assistant', t);
  }
}

try {
  if (reqId && !SAFE_ID.test(reqId)) {
    process.stderr.write('invalid session id\n');
    process.exit(1);
  }
  const storeRoot = validateStoreRoot(agent, file);
  if (!storeRoot) {
    process.stderr.write('session path is outside the ' + (agent || 'agent') + ' store\n');
    process.exit(1);
  }
  if (!fs.existsSync(file)) {
    process.stderr.write('transcript file not found\n');
    process.exit(1);
  }
  if (agent === 'claude') claude();
  else if (agent === 'pi' || agent === 'omp') pi();
  else if (agent === 'antigravity') agy();
  else if (agent === 'carly') carly();
  flush();

  const omitNote = '_… earlier messages omitted to fit the 160 KB preview limit …_\n';
  const tailNote = '> _Earlier turns were trimmed because this transcript exceeds 8 MB; showing the most recent turns._\n';
  let text;
  if (!out.length) {
    text = hadOversizedTailRecord
      ? '_Transcript contains a single record larger than 8 MB and cannot be previewed inline._'
      : '_No messages found._';
  } else {
    let totalBytes = 0;
    for (let i = 0; i < out.length; i++) {
      totalBytes += byteLen(out[i]) + (i > 0 ? 2 : 0);
    }
    if (!fileWasTrimmed && totalBytes <= MAX_TOTAL_BYTES) {
      text = out.join('\n\n');
    } else if (fileWasTrimmed && totalBytes + byteLen(tailNote) + 1 <= MAX_TOTAL_BYTES) {
      text = tailNote + '\n' + out.join('\n\n');
    } else {
      const budget = MAX_TOTAL_BYTES - byteLen(omitNote) - 4;
      const kept = [];
      let used = 0;
      for (let i = out.length - 1; i >= 0; i--) {
        const piece = out[i];
        const len = byteLen(piece) + (kept.length ? 2 : 0);
        if (used + len <= budget) {
          kept.push(piece);
          used += len;
        } else {
          if (!kept.length) {
            kept.push(truncateFenceSafe(piece, Math.max(1024, budget - 64), '\n\n… (truncated)'));
          }
          break;
        }
      }
      kept.reverse();
      text = omitNote + '\n' + kept.join('\n\n');
    }
  }
  process.stdout.write(text);
} catch (e) {
  process.stderr.write(String((e && e.stack) || e));
  process.exit(1);
}
