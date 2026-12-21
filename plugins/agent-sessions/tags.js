#!/usr/bin/env node
'use strict';
const fs = require('fs');
const path = require('path');

const cmd = process.argv[2] || 'export';
const data = process.env.TERN_PLUGIN_DATA || process.cwd();
const dbPath = path.join(data, 'tags.db');

function emptyFor(c) {
  if (c === 'get') return {};
  if (c === 'hidden') return [];
  return { aliases_tags: {}, hidden: {} };
}

if (cmd !== 'export' && cmd !== 'get' && cmd !== 'hidden') {
  process.stderr.write('usage: tags.js export | get | hidden\n');
  process.exit(2);
}

if (!fs.existsSync(dbPath)) {
  process.stdout.write(JSON.stringify(emptyFor(cmd)));
  process.exit(0);
}

let DatabaseSync;
try {
  ({ DatabaseSync } = require('node:sqlite'));
} catch {
  process.stderr.write('node:sqlite is unavailable; legacy tags.db export requires Node.js 22.13 or newer.\n');
  process.exit(1);
}

function isNoSuchTable(err) {
  return /no such table/i.test(String((err && err.message) || err || ''));
}

let db;
try {
  db = new DatabaseSync(dbPath, { readOnly: true });
  db.exec('PRAGMA busy_timeout = 3000');
  const aliasesTags = {};
  const hiddenMap = {};
  const hiddenList = [];

  try {
    for (const r of db.prepare('select agent, id, alias, tags from tags').all()) {
      if (r.agent == null || r.id == null) continue;
      const agent = String(r.agent).trim();
      const id = String(r.id).trim();
      if (!agent || !id) continue;
      let parsedTags = [];
      try {
        const arr = JSON.parse(r.tags || '[]');
        if (Array.isArray(arr)) parsedTags = arr.map(String).filter(Boolean);
      } catch {}
      const alias = String(r.alias || '').trim();
      if (alias !== '' || parsedTags.length > 0) {
        aliasesTags[agent + ':' + id] = { alias, tags: parsedTags };
      }
    }
  } catch (e) {
    if (!isNoSuchTable(e)) throw e;
  }

  try {
    for (const r of db.prepare('select agent, id from hidden').all()) {
      if (r.agent == null || r.id == null) continue;
      const agent = String(r.agent).trim();
      const id = String(r.id).trim();
      if (!agent || !id) continue;
      const k = agent + ':' + id;
      hiddenMap[k] = true;
      hiddenList.push(k);
    }
  } catch (e) {
    if (!isNoSuchTable(e)) throw e;
  }

  if (cmd === 'get') {
    process.stdout.write(JSON.stringify(aliasesTags));
  } else if (cmd === 'hidden') {
    process.stdout.write(JSON.stringify(hiddenList));
  } else {
    process.stdout.write(JSON.stringify({ aliases_tags: aliasesTags, hidden: hiddenMap }));
  }
} catch (e) {
  process.stderr.write(String((e && e.message) || e) + '\n');
  process.exit(1);
} finally {
  try { if (db) db.close(); } catch {}
}
