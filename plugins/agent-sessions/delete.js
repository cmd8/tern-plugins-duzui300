#!/usr/bin/env node
'use strict';
const fs = require('fs');
const path = require('path');
const os = require('os');

const args = process.argv.slice(2);
const home = process.env.USERPROFILE || process.env.HOME || os.homedir();
const SAFE_ID = /^[A-Za-z0-9_][A-Za-z0-9._-]*$/;

function nameEq(a, b) {
  return process.platform === 'win32' ? a.toLowerCase() === b.toLowerCase() : a === b;
}

function nameEndsWith(a, suffix) {
  return process.platform === 'win32' ? a.toLowerCase().endsWith(suffix.toLowerCase()) : a.endsWith(suffix);
}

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

function isAntigravityBrainEntry(root, p, id) {
  let realRoot;
  try {
    realRoot = fs.realpathSync(path.resolve(root));
  } catch {
    return false;
  }
  const brainBase = path.join(root, 'brain');
  const realBrain = resolveNearestReal(brainBase);
  if (!realBrain || !isRelativeInside(realRoot, realBrain)) return false;
  const realP = resolveNearestReal(p);
  if (!realP || !isRelativeInside(realBrain, realP)) return false;
  const rel = path.relative(realBrain, realP);
  return rel === id;
}

function existsOrSymlink(x) {
  try {
    fs.lstatSync(x);
    return true;
  } catch {
    return false;
  }
}

function rm(x, errors) {
  if (!x || !existsOrSymlink(x)) return true;
  try {
    fs.rmSync(x, { recursive: true, force: true });
  } catch (e) {
    errors.push(x + ': ' + e.message);
    return false;
  }
  if (existsOrSymlink(x)) {
    errors.push(x + ': path still exists after removal');
    return false;
  }
  return true;
}

function safeRm(base, x, errors) {
  if (!x || !existsOrSymlink(x)) return true;
  if (!within(base, x)) {
    errors.push(x + ': path escapes store');
    return false;
  }
  return rm(x, errors);
}

function pruneCleanRootSummaries(roots, rootFailed, id, warnings) {
  let sqlite = null;
  try { sqlite = require('node:sqlite'); } catch {}
  for (const root of roots) {
    if (rootFailed.has(root)) continue;
    const dbp = path.join(root, 'conversation_summaries.db');
    if (!fs.existsSync(dbp)) continue;
    if (!within(root, dbp)) {
      warnings.push(dbp + ': path escapes store');
      continue;
    }
    if (!sqlite) {
      warnings.push(dbp + ': node:sqlite unavailable');
      continue;
    }
    let db;
    try {
      db = new sqlite.DatabaseSync(dbp);
      db.exec('pragma busy_timeout = 3000');
      db.prepare('delete from conversation_summaries where conversation_id = ?').run(id);
    } catch (e) {
      warnings.push(dbp + ': ' + e.message);
    } finally {
      try { if (db) db.close(); } catch {}
    }
  }
}

function deleteOne(item) {
  const agent = String((item && item.agent) || '');
  const id = String((item && item.id) || '');
  const file = String((item && item.path) || '');
  const errors = [];
  const warnings = [];

  if (!id || !file) {
    errors.push('missing id or path');
    return { agent, id, ok: false, errors, warnings };
  }
  if (!SAFE_ID.test(id) || id === '.' || id === '..') {
    errors.push('invalid session id');
    return { agent, id, ok: false, errors, warnings };
  }
  if (!path.isAbsolute(file)) {
    errors.push('session path is not absolute');
    return { agent, id, ok: false, errors, warnings };
  }

  const normFile = path.resolve(file);
  const baseName = path.basename(normFile);

  if (agent === 'claude') {
    const root = path.join(home, '.claude', 'projects');
    if (!within(root, file) || !/\.jsonl$/i.test(file)) {
      errors.push('session path is outside the Claude store');
    } else if (!nameEq(baseName, id + '.jsonl')) {
      errors.push('session path does not match id');
    } else {
      safeRm(root, file, errors);
      safeRm(root, file.replace(/\.jsonl$/i, ''), errors);
    }
  } else if (agent === 'pi') {
    const root = path.join(home, '.pi', 'agent', 'sessions');
    if (!within(root, file) || !/\.jsonl$/i.test(file)) {
      errors.push('session path is outside the Pi store');
    } else if (!nameEq(baseName, id + '.jsonl') && !nameEndsWith(baseName, '_' + id + '.jsonl')) {
      errors.push('session path does not match id');
    } else {
      safeRm(root, file, errors);
    }
  } else if (agent === 'carly') {
    errors.push('Carly sessions are read-only');
  } else if (agent === 'omp') {
    const root = path.join(home, '.omp', 'agent', 'sessions');
    if (!within(root, file) || !/\.jsonl$/i.test(file)) {
      errors.push('session path is outside the omp store');
    } else if (!nameEq(baseName, id + '.jsonl') && !nameEndsWith(baseName, '_' + id + '.jsonl')) {
      errors.push('session path does not match id');
    } else {
      safeRm(root, file, errors);
      safeRm(root, file.replace(/\.jsonl$/i, ''), errors);
    }
  } else if (agent === 'antigravity') {
    const roots = [
      path.join(home, '.gemini', 'antigravity'),
      path.join(home, '.gemini', 'antigravity-cli'),
    ];
    if (baseName !== id) {
      errors.push('session path does not match id');
    } else if (!roots.some(root => isAntigravityBrainEntry(root, normFile, id))) {
      errors.push('session path is outside the Antigravity store');
    } else {
      const rootFailed = new Set();
      for (const root of roots) {
        const brainDir = path.join(root, 'brain', id);
        const convDb = path.join(root, 'conversations', id + '.db');
        if (!safeRm(root, convDb, errors)) {
          rootFailed.add(root);
          continue;
        }
        safeRm(root, convDb + '-wal', warnings);
        safeRm(root, convDb + '-shm', warnings);
        if (!safeRm(root, brainDir, errors)) {
          rootFailed.add(root);
        }
      }
      pruneCleanRootSummaries(roots, rootFailed, id, warnings);
    }
  } else {
    errors.push('unknown agent ' + agent);
  }

  return { agent, id, ok: errors.length === 0, errors, warnings };
}

function runBatch() {
  let raw = '';
  try {
    raw = fs.readFileSync(0, 'utf8');
  } catch (e) {
    process.stdout.write(JSON.stringify({ ok: false, results: [], deleted: 0, failed: 0, errors: ['failed to read stdin: ' + e.message] }));
    process.exitCode = 1;
    return;
  }
  let parsed;
  try {
    parsed = JSON.parse(raw || '[]');
  } catch (e) {
    process.stdout.write(JSON.stringify({ ok: false, results: [], deleted: 0, failed: 0, errors: ['invalid JSON stdin: ' + e.message] }));
    process.exitCode = 1;
    return;
  }
  const items = Array.isArray(parsed) ? parsed : (parsed && Array.isArray(parsed.items) ? parsed.items : null);
  if (!items) {
    process.stdout.write(JSON.stringify({ ok: false, results: [], deleted: 0, failed: 0, errors: ['invalid batch payload: expected array'] }));
    process.exitCode = 1;
    return;
  }
  const results = items.map(deleteOne);
  const deleted = results.filter(r => r.ok).length;
  const failed = results.length - deleted;
  process.stdout.write(JSON.stringify({ ok: failed === 0, results, deleted, failed }));
  if (failed > 0) process.exitCode = 1;
}

if (args.includes('--batch')) {
  runBatch();
} else {
  let agent = arg('agent', '');
  let id = arg('id', '');
  let file = arg('path', '');
  if (!agent && !id && !file && args.length >= 3 && !args[0].startsWith('--')) {
    agent = args[0];
    id = args[1];
    file = args[2];
  }
  const res = deleteOne({ agent, id, path: file });
  process.stdout.write(JSON.stringify({ ok: res.ok, errors: res.errors, warnings: res.warnings }));
  if (!res.ok) process.exitCode = 1;
}
