#!/usr/bin/env node
// TodoCanvas render-loop benchmark. Drives the real app.html + server in
// headless Chrome over CDP and reports idle/active main-thread cost.
//
// Usage:
//   node bench/perf-harness.mjs --app baseline=path/to/app.html --app fixed=server/app.html --runs 3
//
// Flags:
//   --app <label>=<path>   app.html variant to measure (repeatable, required)
//   --runs <n>             runs per variant (default 3)
//   --settle <ms>          wait after graph load before measuring (default 14000)
//   --measure <ms>         idle measurement window (default 5000)
//   --out <dir>            artifact dir (default bench/out)
//   --assert-idle <label>  fail if the variant is not idle after physics settles
//   --assert-burn <label>  fail if the variant does not burn frames while idle
//   --keep                 keep temp server/profile dirs
//
// The harness starts one private TodoCanvas server per variant from a copy of
// server/, generates a synthetic 102-card TODO file, and creates a fresh page
// target per run. It does not touch the live Tern process or the source tree.

import { spawn, execFileSync } from "node:child_process";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import net from "node:net";
import readline from "node:readline";
import { fileURLToPath } from "node:url";

const HERE = path.dirname(fileURLToPath(import.meta.url));
const PLUGIN_DIR = path.resolve(HERE, "..");
const SERVER_DIR = path.join(PLUGIN_DIR, "server");
const CHROME_CANDIDATES = [
  "C:/Program Files/Google/Chrome/Application/chrome.exe",
  "C:/Program Files (x86)/Google/Chrome/Application/chrome.exe",
];
const WORK = fs.mkdtempSync(path.join(os.tmpdir(), "todocanvas-perf-"));

const INIT_SCRIPT = `(() => {
  const raf = window.requestAnimationFrame.bind(window);
  window.__perf = { frames: 0, cbMs: 0 };
  window.requestAnimationFrame = (cb) => raf((ts) => {
    const t0 = performance.now();
    try { return cb(ts); } finally {
      window.__perf.frames++;
      window.__perf.cbMs += performance.now() - t0;
    }
  });
  let seed = 123456789;
  Math.random = () => { seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0; return seed / 4294967296; };
})();`;

function parseArgs(argv) {
  const opts = { apps: [], runs: 3, settle: 14000, measure: 5000, out: path.join(HERE, "out"), keep: false, assertIdle: [], assertBurn: [] };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === "--app") {
      const spec = argv[++i] || "";
      const eq = spec.indexOf("=");
      if (eq < 1) throw new Error(`--app needs label=path, got ${spec}`);
      opts.apps.push({ label: spec.slice(0, eq), path: path.resolve(spec.slice(eq + 1)) });
    } else if (a === "--runs") opts.runs = Number(argv[++i]);
    else if (a === "--settle") opts.settle = Number(argv[++i]);
    else if (a === "--measure") opts.measure = Number(argv[++i]);
    else if (a === "--out") opts.out = path.resolve(argv[++i]);
    else if (a === "--assert-idle") opts.assertIdle.push(argv[++i]);
    else if (a === "--assert-burn") opts.assertBurn.push(argv[++i]);
    else if (a === "--keep") opts.keep = true;
    else throw new Error(`unknown arg: ${a}`);
  }
  if (opts.apps.length === 0) opts.apps.push({ label: "current", path: path.join(SERVER_DIR, "app.html") });
  for (const app of opts.apps) {
    if (!fs.existsSync(app.path)) throw new Error(`app.html not found: ${app.path}`);
  }
  return opts;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.once("error", reject);
    s.listen(0, "127.0.0.1", () => {
      const port = s.address().port;
      s.close(() => resolve(port));
    });
  });
}

async function waitForHttp(url, timeoutMs = 15000) {
  const end = Date.now() + timeoutMs;
  while (Date.now() < end) {
    try {
      const r = await fetch(url);
      if (r.ok) return r;
    } catch {}
    await sleep(150);
  }
  throw new Error(`timeout waiting for ${url}`);
}

function findChrome() {
  for (const p of CHROME_CANDIDATES) if (fs.existsSync(p)) return p;
  throw new Error("Chrome not found");
}

function syntheticTodo() {
  const laneSpecs = [
    { title: "Now (WIP ≤ 2)", count: 3 },
    { title: "MechInterp Lab", count: 6 },
    { title: "Active Projects (Next)", count: 10 },
    { title: "Study & Blog", count: 9 },
    { title: "Research & Finetune", count: 13 },
    { title: "Icebox / Ideas", count: 46 },
    { title: "Done", count: 15, done: true },
  ];
  const phrases = [
    "mechanistic interpretability reading group",
    "plugin performance on a hidden browser pane",
    "semantic chunking for a small language model",
    "diglota latin workstation workflow",
    "browser extension to log papers",
    "personal agent runtime",
    "audio understanding in multimodal models",
    "finetune a decision model",
    "write a blog post about induction heads",
    "vector database cleanup",
  ];
  const lines = [];
  let counter = 0;
  for (const spec of laneSpecs) {
    lines.push(`## ${spec.title}`);
    for (let i = 0; i < spec.count; i++) {
      const phrase = phrases[counter % phrases.length];
      const pad = "project detail".repeat((counter * 3) % 3);
      lines.push(`- [${spec.done ? "x" : " "}] ${phrase} ${i + 1} ${pad}`.trimEnd());
      counter++;
    }
    lines.push("");
  }
  return lines.join("\n");
}

async function startServer(app, index) {
  const dir = path.join(WORK, `server-${index}-${app.label}`);
  fs.mkdirSync(dir, { recursive: true });
  fs.cpSync(SERVER_DIR, dir, { recursive: true });
  fs.copyFileSync(app.path, path.join(dir, "app.html"));
  const dataDir = path.join(dir, "data");
  fs.mkdirSync(dataDir, { recursive: true });
  const fixture = path.join(dataDir, "fixture.md");
  fs.writeFileSync(fixture, syntheticTodo(), "utf8");

  return await new Promise((resolve, reject) => {
    const proc = spawn(process.execPath, ["server.mjs", "--data-dir", dataDir], {
      cwd: dir,
      stdio: ["pipe", "pipe", "pipe"],
    });
    let stderr = "";
    const timer = setTimeout(() => reject(new Error(`server timeout\n${stderr}`)), 15000);
    const rl = readline.createInterface({ input: proc.stdout });
    rl.on("line", (line) => {
      const m = line.match(/^TODOCANVAS_READY\s+(.+)$/);
      if (!m) return;
      clearTimeout(timer);
      const info = JSON.parse(m[1]);
      resolve({
        ...app,
        dir,
        dataDir,
        fixture,
        proc,
        port: info.port,
        token: info.token,
        url: `http://127.0.0.1:${info.port}/?token=${encodeURIComponent(info.token)}&file=${encodeURIComponent(fixture)}`,
      });
    });
    proc.stderr.on("data", (d) => { stderr = (stderr + d).slice(-4000); });
    proc.on("exit", (code) => {
      clearTimeout(timer);
      reject(new Error(`server exited ${code}\n${stderr}`));
    });
  });
}

class Cdp {
  constructor(ws) {
    this.ws = ws;
    this.nextId = 0;
    this.pending = new Map();
    this.handlers = new Map();
    ws.addEventListener("message", (ev) => {
      let msg;
      try { msg = JSON.parse(ev.data); } catch { return; }
      if (msg.id) {
        const p = this.pending.get(msg.id);
        if (!p) return;
        this.pending.delete(msg.id);
        clearTimeout(p.timer);
        msg.error ? p.reject(new Error(`${p.method}: ${JSON.stringify(msg.error)}`)) : p.resolve(msg.result);
        return;
      }
      for (const fn of this.handlers.get(msg.method) || []) fn(msg.params);
    });
    ws.addEventListener("close", () => {
      for (const p of this.pending.values()) {
        clearTimeout(p.timer);
        p.reject(new Error(`${p.method}: websocket closed`));
      }
      this.pending.clear();
    });
  }

  static async connect(url) {
    const ws = new WebSocket(url);
    await new Promise((resolve, reject) => {
      ws.addEventListener("open", resolve, { once: true });
      ws.addEventListener("error", reject, { once: true });
    });
    return new Cdp(ws);
  }

  send(method, params = {}, timeoutMs = 30000) {
    return new Promise((resolve, reject) => {
      const id = ++this.nextId;
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`${method}: timeout`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer, method });
      this.ws.send(JSON.stringify({ id, method, params }));
    });
  }

  on(method, fn) {
    if (!this.handlers.has(method)) this.handlers.set(method, []);
    this.handlers.get(method).push(fn);
  }

  waitEvent(method, timeoutMs = 30000) {
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => reject(new Error(`event timeout: ${method}`)), timeoutMs);
      const fn = (params) => {
        clearTimeout(timer);
        const list = this.handlers.get(method) || [];
        const idx = list.indexOf(fn);
        if (idx >= 0) list.splice(idx, 1);
        resolve(params);
      };
      this.on(method, fn);
    });
  }

  close() {
    try { this.ws.close(); } catch {}
  }
}

async function evalInPage(cdp, expression, awaitPromise = false) {
  const r = await cdp.send("Runtime.evaluate", { expression, returnByValue: true, awaitPromise });
  if (r.exceptionDetails) {
    const desc = r.exceptionDetails.exception?.description || r.exceptionDetails.text || "evaluation failed";
    throw new Error(desc);
  }
  return r.result.value;
}

async function metrics(cdp) {
  const r = await cdp.send("Performance.getMetrics");
  return Object.fromEntries(r.metrics.map((m) => [m.name, m.value]));
}

async function canvasChecksum(cdp) {
  return await evalInPage(cdp, `(() => {
    const c = document.getElementById("stage");
    if (!c || !c.width || !c.height) return null;
    const o = document.createElement("canvas");
    o.width = 48; o.height = 30;
    const g = o.getContext("2d");
    g.drawImage(c, 0, 0, o.width, o.height);
    const d = g.getImageData(0, 0, o.width, o.height).data;
    let h = 2166136261;
    for (let i = 0; i < d.length; i += 4) {
      h = Math.imul(h ^ d[i], 16777619);
      h = Math.imul(h ^ d[i + 1], 16777619);
      h = Math.imul(h ^ d[i + 2], 16777619);
    }
    return (h >>> 0).toString(16);
  })()`);
}

async function waitForGraph(cdp, timeoutMs = 20000) {
  const end = Date.now() + timeoutMs;
  while (Date.now() < end) {
    const text = await evalInPage(cdp, `(document.getElementById("tel-counts")?.textContent || "").trim()`);
    if (/\d+\s+open/.test(text)) return text;
    await sleep(250);
  }
  const body = await evalInPage(cdp, `document.body.innerText.slice(0, 500)`);
  throw new Error(`graph did not load\n${body}`);
}

async function runOne(opts, chrome, server, app, runIndex) {
  const created = await (await fetch(`http://127.0.0.1:${chrome.port}/json/new?about:blank`, { method: "PUT" })).json();
  const cdp = await Cdp.connect(created.webSocketDebuggerUrl);
  const errors = [];
  const httpErrors = [];
  let shotPath = null;
  try {
    await cdp.send("Page.enable");
    await cdp.send("Runtime.enable");
    await cdp.send("Performance.enable");
    await cdp.send("Network.enable");
    await cdp.send("Log.enable");
    cdp.on("Network.responseReceived", (p) => {
      if (p.response?.status >= 400) httpErrors.push({ url: p.response.url, status: p.response.status });
    });
    cdp.on("Runtime.exceptionThrown", (p) => {
      errors.push(p.exceptionDetails?.exception?.description || p.exceptionDetails?.text || "exception");
    });
    cdp.on("Runtime.consoleAPICalled", (p) => {
      if (p.type === "error") errors.push(p.args.map((a) => a.value ?? a.description ?? "").join(" "));
    });
    cdp.on("Log.entryAdded", (p) => {
      if (p.entry?.level === "error") errors.push(p.entry.text);
    });

    await cdp.send("Page.addScriptToEvaluateOnNewDocument", { source: INIT_SCRIPT });
    const loaded = cdp.waitEvent("Page.loadEventFired", 30000);
    await cdp.send("Page.navigate", { url: server.url });
    await loaded;
    const counts = await waitForGraph(cdp);
    const visibility = await evalInPage(cdp, `({ hidden: document.hidden, state: document.visibilityState })`);
    await sleep(opts.settle);

    const screenshot = await cdp.send("Page.captureScreenshot", { format: "png" });
    shotPath = path.join(opts.out, `${app.label}-run${runIndex}-idle.png`);
    fs.writeFileSync(shotPath, Buffer.from(screenshot.data, "base64"));

    const checksumBefore = await canvasChecksum(cdp);
    await evalInPage(cdp, `window.__perf.frames = 0; window.__perf.cbMs = 0; true`);
    const m0 = await metrics(cdp);
    await sleep(opts.measure);
    const m1 = await metrics(cdp);
    const perf = await evalInPage(cdp, `({ frames: window.__perf.frames, cbMs: window.__perf.cbMs })`);
    const checksumIdle = await canvasChecksum(cdp);

    const secs = opts.measure / 1000;
    const delta = (name) => (m1[name] || 0) - (m0[name] || 0);
    const idle = {
      frames: perf.frames,
      fps: perf.frames / secs,
      cbMsPerSec: perf.cbMs / secs,
      taskPct: (delta("TaskDuration") / secs) * 100,
      scriptPct: (delta("ScriptDuration") / secs) * 100,
      layoutPct: (delta("LayoutDuration") / secs) * 100,
      stylePct: (delta("RecalcStyleDuration") / secs) * 100,
      rendererFrames: delta("Frames"),
    };

    await evalInPage(cdp, `document.body.dispatchEvent(new KeyboardEvent("keydown", { key: "c", bubbles: true })); true`);
    await evalInPage(cdp, `window.__perf.frames = 0; window.__perf.cbMs = 0; true`);
    await sleep(1200);
    const interactionFrames = await evalInPage(cdp, `window.__perf.frames`);
    await sleep(6000);
    await evalInPage(cdp, `window.__perf.frames = 0; window.__perf.cbMs = 0; true`);
    await sleep(3000);
    const postIdleFrames = await evalInPage(cdp, `window.__perf.frames`);
    const checksumAfter = await canvasChecksum(cdp);

    await cdp.send("Page.close").catch(() => {});
    const faviconOnly = httpErrors.length > 0 && httpErrors.every((e) => {
      try { return new URL(e.url).pathname === "/favicon.ico"; } catch { return false; }
    });
    const realErrors = faviconOnly ? errors.filter((e) => !/401|favicon/i.test(e)) : errors;
    return {
      label: app.label,
      run: runIndex,
      counts,
      visibility,
      screenshot: shotPath,
      idle,
      interactionFrames,
      interactionFps: interactionFrames / 1.2,
      postIdleFrames,
      postIdleFps: postIdleFrames / 3,
      checksumBefore,
      checksumIdle,
      checksumAfter,
      checksumChanged: checksumBefore !== checksumAfter,
      httpErrors,
      favicon401: faviconOnly,
      errors: realErrors,
    };
  } finally {
    cdp.close();
  }
}

function summarise(rows) {
  const pick = (fn) => rows.map(fn).sort((a, b) => a - b);
  const stat = (values) => {
    const v = values.filter((x) => Number.isFinite(x));
    if (v.length === 0) return null;
    return { median: v[Math.floor(v.length / 2)], min: v[0], max: v[v.length - 1] };
  };
  return {
    runs: rows.length,
    idleFps: stat(pick((r) => r.idle.fps)),
    taskPct: stat(pick((r) => r.idle.taskPct)),
    scriptPct: stat(pick((r) => r.idle.scriptPct)),
    postIdleFps: stat(pick((r) => r.postIdleFps)),
    errors: rows.reduce((n, r) => n + r.errors.length, 0),
    checksumChanged: rows.every((r) => r.checksumChanged),
  };
}

async function main() {
  const opts = parseArgs(process.argv.slice(2));
  fs.mkdirSync(opts.out, { recursive: true });
  const chromePath = findChrome();
  const chromePort = await freePort();
  const profile = path.join(WORK, "chrome-profile");
  const chromeProc = spawn(chromePath, [
    "--headless=new",
    `--remote-debugging-port=${chromePort}`,
    `--user-data-dir=${profile}`,
    "--no-first-run",
    "--no-default-browser-check",
    "--disable-extensions",
    "--disable-sync",
    "--disable-background-networking",
    "--disable-background-timer-throttling",
    "--disable-renderer-backgrounding",
    "--disable-backgrounding-occluded-windows",
    "--disable-features=Translate,OptimizationHints,MediaRouter",
    "--no-proxy-server",
    "--force-device-scale-factor=1",
    "--force-color-profile=srgb",
    "--window-size=1600,1000",
    "--hide-scrollbars",
    "--mute-audio",
    "about:blank",
  ], { stdio: "ignore" });

  const chrome = { proc: chromeProc, port: chromePort, profile };
  const servers = [];

  try {
    await waitForHttp(`http://127.0.0.1:${chromePort}/json/version`);
    for (let i = 0; i < opts.apps.length; i++) servers.push(await startServer(opts.apps[i], i));

    const results = [];
    for (let run = 0; run < opts.runs; run++) {
      const order = run % 2 === 0 ? servers : [...servers].reverse();
      for (const server of order) {
        process.stdout.write(`run ${run + 1}/${opts.runs} ${server.label} ... `);
        const row = await runOne(opts, chrome, server, server, run);
        results.push(row);
        console.log(`idle ${row.idle.fps.toFixed(1)} fps, task ${row.idle.taskPct.toFixed(1)}%, post-idle ${row.postIdleFps.toFixed(1)} fps`);
      }
    }

    const summary = {};
    for (const app of opts.apps) summary[app.label] = summarise(results.filter((r) => r.label === app.label));

    const meta = {
      chrome: chromePath,
      userAgent: (await (await fetch(`http://127.0.0.1:${chromePort}/json/version`)).json())["User-Agent"],
      settleMs: opts.settle,
      measureMs: opts.measure,
      runs: opts.runs,
    };
    const artifact = path.join(opts.out, `perf-${new Date().toISOString().replace(/[:.]/g, "-")}.json`);
    fs.writeFileSync(artifact, JSON.stringify({ meta, results, summary }, null, 2));

    console.log("\nSummary (median [min..max])");
    for (const [label, s] of Object.entries(summary)) {
      console.log(`${label.padEnd(12)} idleFps ${s.idleFps?.median.toFixed(1)} [${s.idleFps?.min.toFixed(1)}..${s.idleFps?.max.toFixed(1)}]  task ${s.taskPct?.median.toFixed(1)}%  script ${s.scriptPct?.median.toFixed(1)}%  postIdle ${s.postIdleFps?.median.toFixed(1)} fps  errors ${s.errors}  visualChange ${s.checksumChanged}`);
    }
    console.log(`artifact: ${artifact}`);

    let failed = false;
    for (const label of opts.assertIdle) {
      const s = summary[label];
      if (!s) throw new Error(`--assert-idle unknown label ${label}`);
      if ((s.idleFps?.median ?? Infinity) > 1 || (s.postIdleFps?.median ?? Infinity) > 2) {
        console.error(`FAIL ${label}: still rendering while idle (${s.idleFps?.median} fps, post ${s.postIdleFps?.median} fps)`);
        failed = true;
      }
    }
    for (const label of opts.assertBurn) {
      const s = summary[label];
      if (!s) throw new Error(`--assert-burn unknown label ${label}`);
      if ((s.idleFps?.median ?? 0) < 10) {
        console.error(`FAIL ${label}: expected the original burn, measured ${s.idleFps?.median} fps`);
        failed = true;
      }
    }
    if (failed) process.exitCode = 1;
  } finally {
    try { execFileSync("taskkill", ["/PID", String(chromeProc.pid), "/T", "/F"], { stdio: "ignore" }); } catch {}
    for (const s of servers) {
      try { execFileSync("taskkill", ["/PID", String(s.proc.pid), "/T", "/F"], { stdio: "ignore" }); } catch {}
    }
    if (!opts.keep) {
      try { fs.rmSync(WORK, { recursive: true, force: true }); } catch {}
    } else {
      console.log(`kept temp dir: ${WORK}`);
    }
  }
}

main().catch((err) => {
  console.error(err.stack || err.message);
  process.exitCode = 1;
});
