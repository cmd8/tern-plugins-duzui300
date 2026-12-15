import crypto from "node:crypto";

const DONE_MARKER = "<!-- todocanvas:done -->";

const STOP_WORDS = new Set([
  "the", "and", "for", "with", "that", "this", "from", "into", "like", "then",
  "more", "when", "what", "which", "your", "have", "about", "need", "also",
  "one", "two", "can", "use", "work", "works", "make", "help", "my", "now",
  "next", "some", "all", "not", "but", "are", "was", "were", "will", "just",
  "how", "out", "new", "better", "100x", "etc", "both", "very", "really",
]);

const CONCEPT_RULES = [
  { id: "mech-interp", label: "MechInterp", color: "#6e5578", patterns: [/interp/i, /arena/i, /activation/i, /vector/i, /induction/i, /alignment/i, /moral/i, /dream/i, /pengpt/i, /cognitive/i, /可解释/i, /向量/i] },
  { id: "model-train", label: "Models & Finetune", color: "#9e4f3c", patterns: [/fine\s*tune/i, /finetune/i, /distill/i, /llm/i, /nlp/i, /chunk/i, /vlm/i, /training/i, /inference/i, /persona/i, /role\s*label/i, /model/i, /微調/i, /微调/i, /蒸馏/i, /生成模型/i] },
  { id: "lang-study", label: "Diglota & Languages", color: "#476e57", patterns: [/diglota/i, /latin/i, /spanish/i, /tablinum/i, /familia/i, /language/i, /西語/i, /西语/i, /查词/i, /翻译/i] },
  { id: "agent-tools", label: "Agents & Tern", color: "#3d5e75", patterns: [/agent/i, /mcp/i, /tern/i, /overseer/i, /session/i, /plugin/i, /exten/i, /workflow/i, /stack/i, /runtime/i, /rag/i, /obsidian/i, /obsiclip/i, /anexo/i, /插件/i] },
  { id: "ui-visual", label: "UI & Visuals", color: "#a6752d", patterns: [/\bui\b/i, /visual/i, /canvas/i, /pixel/i, /sprite/i, /live\s*2d/i, /3d/i, /art\b/i, /美化/i, /可視化/i, /可视化/i, /浮窗/i, /构图/i, /手抄本/i, /html/i, /website/i, /blog/i, /博客/i] },
  { id: "reading-notes", label: "Reading & Knowledge", color: "#4b6b82", patterns: [/paper/i, /reader/i, /book/i, /study/i, /notes/i, /bookmark/i, /阅读/i, /閲讀/i, /書籍/i, /報告/i, /overleaf/i, /pdf/i, /notebook/i] },
  { id: "audio-media", label: "Audio & Media", color: "#7d5468", patterns: [/audio/i, /music/i, /podcast/i, /video/i, /音乐/i, /音频/i, /視頻/i, /摄像头/i] },
  { id: "cs-systems", label: "CS & Systems", color: "#476f6c", patterns: [/network/i, /probability/i, /operating\s*system/i, /lean/i, /cloudflare/i, /windows/i, /内存/i, /colab/i, /github/i, /git\s*hub/i, /repo/i] },
];

export const ROLE_COLORS = {
  focus: "#a6752d",
  active: ["#6e5578", "#3d5e75", "#476e57", "#9e4f3c", "#a6752d", "#476f6c", "#8c4a58", "#65703e"],
  icebox: "#6e6559",
  done: "#466e56",
};

function parseWipLimit(title) {
  const lower = title.toLowerCase();
  const match =
    lower.match(/wip\s*≤\s*(\d+)/) ||
    lower.match(/wip\s*<=\s*(\d+)/) ||
    lower.match(/wip\s*:\s*(\d+)/) ||
    lower.match(/wip\s+(\d+)/);
  if (match) {
    const n = Number.parseInt(match[1], 10);
    if (Number.isFinite(n) && n > 0) return n;
  }
  return null;
}

function classifyRole(title, isDone) {
  const lower = title.trim().toLowerCase();
  if (isDone || /\b(done|completed|archive|archived)\b/.test(lower)) {
    return "done";
  }
  if (
    parseWipLimit(title) !== null ||
    /\b(now|focus|doing)\b/.test(lower) ||
    /\bin\s+progress\b/.test(lower)
  ) {
    return "focus";
  }
  if (/\b(icebox|ideas?|backlog|someday)\b/.test(lower)) {
    return "icebox";
  }
  return "active";
}

function slugify(text, seen) {
  const base = text
    .trim()
    .toLowerCase()
    .replace(/[^\p{L}\p{N}]+/gu, "-")
    .replace(/^-+|-+$/g, "") || "lane";
  let candidate = base;
  let n = 2;
  while (seen.has(candidate)) {
    candidate = `${base}-${n++}`;
  }
  seen.add(candidate);
  return candidate;
}

function stableCardId(text, dupIndex) {
  const h = crypto
    .createHash("sha1")
    .update(`${text.trim().toLowerCase()}\0${dupIndex}`)
    .digest("hex")
    .slice(0, 10);
  return `c_${h}`;
}

function fenceMark(line) {
  const ticks = line.match(/^\s*(```+)(.*)$/);
  if (ticks && !ticks[2].includes("`")) {
    return { ch: "`", len: ticks[1].length };
  }
  const tildes = line.match(/^\s*(~~~+)/);
  if (tildes) {
    return { ch: "~", len: tildes[1].length };
  }
  return null;
}

function closesFence(line, fence) {
  const m = line.match(/^\s*([`~]+)\s*$/);
  if (!m) return false;
  const run = m[1];
  return run.length >= fence.len && [...run].every((c) => c === fence.ch);
}

export function parseTodoMarkdown(rawText) {
  const hasBom = rawText.startsWith("\uFEFF");
  const bodyText = hasBom ? rawText.slice(1) : rawText;
  const newline = bodyText.includes("\r\n") ? "\r\n" : "\n";
  const finalNewline = bodyText.endsWith("\n");

  const normalized = bodyText.replace(/\r\n/g, "\n");
  const lines = normalized.split("\n");
  if (finalNewline && lines.length > 0 && lines[lines.length - 1] === "") {
    lines.pop();
  }

  const preamble = [];
  const lanes = [];
  const seenSlugs = new Set();
  let currentLane = null;
  let currentCard = null;
  let fence = null;

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (fence) {
      if (closesFence(line, fence)) fence = null;
      if (currentCard) {
        currentCard.body.push(line);
      } else if (currentLane) {
        const idx = currentLane.cards.length;
        (currentLane.gaps[idx] ??= []).push(line);
      } else {
        preamble.push(line);
      }
      continue;
    }

    const fm = fenceMark(line);
    if (fm) {
      fence = fm;
      if (currentCard) {
        currentCard.body.push(line);
      } else if (currentLane) {
        const idx = currentLane.cards.length;
        (currentLane.gaps[idx] ??= []).push(line);
      } else {
        preamble.push(line);
      }
      continue;
    }

    const headingMatch = line.match(/^##\s+(.*?)\s*$/);
    if (headingMatch) {
      const title = headingMatch[1];
      currentCard = null;
      const slug = slugify(title, seenSlugs);
      currentLane = {
        id: slug,
        title,
        headingRaw: line,
        role: classifyRole(title, false),
        wipLimit: parseWipLimit(title),
        doneMarker: false,
        cards: [],
        gaps: {},
      };
      lanes.push(currentLane);
      continue;
    }

    if (!currentLane) {
      preamble.push(line);
      continue;
    }

    if (line.trim() === DONE_MARKER) {
      currentLane.doneMarker = true;
      currentLane.role = "done";
      currentCard = null;
      const idx = currentLane.cards.length;
      (currentLane.gaps[idx] ??= []).push(line);
      continue;
    }

    const taskMatch = line.match(/^([-*+])\s+\[([ xX])\](.*)$/);
    if (taskMatch && (taskMatch[3] === "" || /^\s/.test(taskMatch[3]))) {
      const bullet = taskMatch[1];
      const done = taskMatch[2] !== " ";
      const text = taskMatch[3].trim();
      currentCard = {
        id: "",
        text,
        done,
        bullet,
        raw: line,
        body: [],
        lineIndex: i,
      };
      currentLane.cards.push(currentCard);
      continue;
    }

    // Indented continuation belongs to current card if present, else gap
    if (currentCard && /^\s+\S/.test(line)) {
      currentCard.body.push(line);
    } else {
      currentCard = null;
      const idx = currentLane.cards.length;
      (currentLane.gaps[idx] ??= []).push(line);
    }
  }

  // Assign deterministic card IDs (lane-independent so IDs survive cross-lane moves)
  let activeColorIdx = 0;
  const dupCounts = new Map();
  for (const lane of lanes) {
    if (lane.role === "focus") {
      lane.color = ROLE_COLORS.focus;
    } else if (lane.role === "icebox") {
      lane.color = ROLE_COLORS.icebox;
    } else if (lane.role === "done") {
      lane.color = ROLE_COLORS.done;
    } else {
      lane.color = ROLE_COLORS.active[activeColorIdx % ROLE_COLORS.active.length];
      activeColorIdx++;
    }

    for (const card of lane.cards) {
      const key = card.text.trim().toLowerCase();
      const ord = dupCounts.get(key) ?? 0;
      dupCounts.set(key, ord + 1);
      card.id = stableCardId(card.text, ord);
    }
  }

  return { hasBom, newline, finalNewline, preamble, lanes };
}

export function serializeTodoMarkdown(doc) {
  const out = [...doc.preamble];
  for (const lane of doc.lanes) {
    out.push(lane.headingRaw || `## ${lane.title}`);
    if (lane.gaps[0]) {
      out.push(...lane.gaps[0]);
    }
    for (let i = 0; i < lane.cards.length; i++) {
      const card = lane.cards[i];
      if (card.raw !== null && card.raw !== undefined) {
        out.push(card.raw);
      } else {
        const mark = card.done ? "x" : " ";
        out.push(`${card.bullet || "-"} [${mark}] ${card.text}`);
      }
      if (card.body && card.body.length > 0) {
        out.push(...card.body);
      }
      if (lane.gaps[i + 1]) {
        out.push(...lane.gaps[i + 1]);
      }
    }
  }
  const joined = out.join(doc.newline) + (doc.finalNewline ? doc.newline : "");
  return (doc.hasBom ? "\uFEFF" : "") + joined;
}

function findCard(doc, cardId) {
  for (const lane of doc.lanes) {
    const idx = lane.cards.findIndex((c) => c.id === cardId);
    if (idx !== -1) return { lane, idx, card: lane.cards[idx] };
  }
  return null;
}

export function toggleCard(doc, cardId) {
  const found = findCard(doc, cardId);
  if (!found) return false;
  found.card.done = !found.card.done;
  found.card.raw = null;
  return true;
}

function singleLine(value) {
  return String(value == null ? "" : value).replace(/[\r\n]+/g, " ").trim();
}

export function updateCardText(doc, cardId, newText) {
  const clean = singleLine(newText);
  if (!clean) return false;
  const found = findCard(doc, cardId);
  if (!found) return false;
  found.card.text = clean;
  found.card.raw = null;
  return true;
}

function spliceCardFromLane(lane, idx) {
  const [card] = lane.cards.splice(idx, 1);
  // Rebuild gap map cleanly so gaps after removed index shift down by 1
  const nextGaps = {};
  for (const [kStr, lines] of Object.entries(lane.gaps)) {
    const k = Number(kStr);
    if (k <= idx) {
      nextGaps[k] = (nextGaps[k] || []).concat(lines);
    } else {
      const nk = k - 1;
      nextGaps[nk] = (nextGaps[nk] || []).concat(lines);
    }
  }
  lane.gaps = nextGaps;
  return card;
}

export function moveCard(doc, cardId, targetLaneId) {
  const found = findCard(doc, cardId);
  if (!found) return false;
  const target = doc.lanes.find((l) => l.id === targetLaneId);
  if (!target) return false;
  if (found.lane.id === target.id) return true;

  const card = spliceCardFromLane(found.lane, found.idx);
  if (target.role === "done") {
    card.done = true;
    card.raw = null;
  } else if (found.lane.role === "done") {
    card.done = false;
    card.raw = null;
  }

  // Insert before any trailing blank gap at the end of target lane
  const oldEndIdx = target.cards.length;
  const trailingGap = target.gaps[oldEndIdx];
  if (trailingGap) {
    delete target.gaps[oldEndIdx];
    target.cards.push(card);
    target.gaps[target.cards.length] = trailingGap;
  } else {
    target.cards.push(card);
  }
  return true;
}

export function addCard(doc, targetLaneId, text) {
  const clean = singleLine(text);
  if (!clean) return null;
  const target = doc.lanes.find((l) => l.id === targetLaneId);
  if (!target) return null;

  const key = clean.toLowerCase();
  let dupOrd = 0;
  for (const lane of doc.lanes) {
    for (const existing of lane.cards) {
      if (existing.text.trim().toLowerCase() === key) dupOrd++;
    }
  }

  const card = {
    id: stableCardId(clean, dupOrd),
    text: clean,
    done: target.role === "done",
    bullet: "-",
    raw: null,
    body: [],
    lineIndex: -1,
  };

  const oldEndIdx = target.cards.length;
  const trailingGap = target.gaps[oldEndIdx];
  if (trailingGap) {
    delete target.gaps[oldEndIdx];
    target.cards.push(card);
    target.gaps[target.cards.length] = trailingGap;
  } else {
    target.cards.push(card);
  }
  return card;
}

export function deleteCard(doc, cardId) {
  const found = findCard(doc, cardId);
  if (!found) return false;
  spliceCardFromLane(found.lane, found.idx);
  return true;
}

export function addLane(doc, rawTitle) {
  const title = String(rawTitle || "")
    .replace(/[\r\n]+/g, " ")
    .replace(/^#+\s*/, "")
    .trim();
  if (!title) {
    return { lane: null, error: "Group name cannot be empty" };
  }
  const lower = title.toLowerCase();
  if (doc.lanes.some((l) => l.title.trim().toLowerCase() === lower)) {
    return { lane: null, error: `Group "${title}" already exists` };
  }

  const seenSlugs = new Set(doc.lanes.map((l) => l.id));
  const id = slugify(title, seenSlugs);
  const role = classifyRole(title, false);
  const wipLimit = parseWipLimit(title);

  let color;
  if (role === "focus") color = ROLE_COLORS.focus;
  else if (role === "icebox") color = ROLE_COLORS.icebox;
  else if (role === "done") color = ROLE_COLORS.done;
  else {
    const activeCount = doc.lanes.filter((l) => l.role === "active").length;
    color = ROLE_COLORS.active[activeCount % ROLE_COLORS.active.length];
  }

  let insertIdx = doc.lanes.length;
  if (role === "focus") {
    insertIdx = 0;
  } else if (role === "active") {
    const tailIdx = doc.lanes.findIndex((l) => l.role === "icebox" || l.role === "done");
    if (tailIdx !== -1) insertIdx = tailIdx;
  } else if (role === "icebox") {
    const doneIdx = doc.lanes.findIndex((l) => l.role === "done");
    if (doneIdx !== -1) insertIdx = doneIdx;
  }

  const lane = {
    id,
    title,
    headingRaw: `## ${title}`,
    role,
    wipLimit,
    doneMarker: false,
    color,
    cards: [],
    gaps: insertIdx < doc.lanes.length ? { 0: [""] } : {},
  };

  if (insertIdx > 0) {
    const prevLane = doc.lanes[insertIdx - 1];
    const endIdx = prevLane.cards.length;
    const prevTail = prevLane.gaps[endIdx] || [];
    if (prevTail.length === 0 || prevTail[prevTail.length - 1] !== "") {
      prevLane.gaps[endIdx] = [...prevTail, ""];
    }
  }

  doc.lanes.splice(insertIdx, 0, lane);
  return { lane, error: null };
}

function extractFeatures(text) {
  const concepts = [];
  for (const rule of CONCEPT_RULES) {
    if (rule.patterns.some((rx) => rx.test(text))) {
      concepts.push(rule.id);
    }
  }

  const tokens = new Set();
  const latinWords = text.toLowerCase().match(/[a-z][a-z0-9_-]{2,}/g) || [];
  for (const w of latinWords) {
    if (STOP_WORDS.has(w)) continue;
    const stem = w.replace(/(ing|tion|s)$/i, "");
    tokens.add(stem.length >= 3 ? stem : w);
  }

  // Extract CJK bigrams for Chinese/Japanese keyword overlap
  const cjkRuns = text.match(/[\u4e00-\u9fff]{2,}/g) || [];
  for (const run of cjkRuns) {
    for (let i = 0; i < run.length - 1; i++) {
      tokens.add(run.slice(i, i + 2));
    }
  }

  return { concepts, tokens };
}

export function buildGraphPayload(doc, filePath, layoutPins = {}) {
  const nodes = [];
  const laneSummaries = [];
  let openTotal = 0;
  let doneTotal = 0;
  let focusOpen = 0;
  let focusWipLimit = null;

  for (const lane of doc.lanes) {
    let laneOpen = 0;
    let laneDone = 0;
    for (const card of lane.cards) {
      if (card.done) {
        doneTotal++;
        laneDone++;
      } else {
        openTotal++;
        laneOpen++;
        if (lane.role === "focus") focusOpen++;
      }
      const { concepts, tokens } = extractFeatures(card.text);
      const primaryConcept = concepts[0] || null;
      const pin = layoutPins[card.id] || null;
      nodes.push({
        id: card.id,
        text: card.text,
        done: card.done,
        laneId: lane.id,
        laneTitle: lane.title,
        role: lane.role,
        color: lane.color,
        concepts,
        primaryConcept,
        _tokens: tokens,
        pinned: pin ? { x: pin.x, y: pin.y } : null,
        degree: 0,
      });
    }
    if (lane.role === "focus" && lane.wipLimit && focusWipLimit === null) {
      focusWipLimit = lane.wipLimit;
    }
    laneSummaries.push({
      id: lane.id,
      title: lane.title,
      role: lane.role,
      color: lane.color,
      wipLimit: lane.wipLimit,
      count: lane.cards.length,
      open: laneOpen,
      done: laneDone,
    });
  }

  // Compute semantic edges (capped per node so constellation stays legible)
  const candidateEdges = [];
  for (let i = 0; i < nodes.length; i++) {
    const a = nodes[i];
    for (let j = i + 1; j < nodes.length; j++) {
      const b = nodes[j];
      let score = 0;
      const shared = [];

      // Direct lexical/CJK overlap is highest signal
      for (const tok of a._tokens) {
        if (b._tokens.has(tok)) {
          score += 2.2;
          if (shared.length < 4) shared.push(tok);
        }
      }

      // Shared semantic concept
      for (const c of a.concepts) {
        if (b.concepts.includes(c)) {
          score += a.laneId !== b.laneId ? 1.35 : 0.75;
          if (!shared.includes(c) && shared.length < 4) shared.push(c);
        }
      }

      // Require strong semantic bond: either lexical overlap or cross-lane concept match
      if (score >= 2.2 || (a.laneId !== b.laneId && score >= 1.35 && a.role !== "done" && b.role !== "done")) {
        candidateEdges.push({
          source: a.id,
          target: b.id,
          weight: Number(score.toFixed(2)),
          crossLane: a.laneId !== b.laneId,
          shared,
        });
      }
    }
  }

  candidateEdges.sort((a, b) => b.weight - a.weight);
  const degreeCount = new Map();
  const edges = [];
  const MAX_DEGREE = 4;

  for (const edge of candidateEdges) {
    const da = degreeCount.get(edge.source) || 0;
    const db = degreeCount.get(edge.target) || 0;
    if (da >= MAX_DEGREE || db >= MAX_DEGREE) continue;
    edges.push(edge);
    degreeCount.set(edge.source, da + 1);
    degreeCount.set(edge.target, db + 1);
  }

  const cleanNodes = nodes.map(({ _tokens, ...rest }) => ({
    ...rest,
    degree: degreeCount.get(rest.id) || 0,
  }));

  const conceptsMeta = CONCEPT_RULES.map((r) => ({
    id: r.id,
    label: r.label,
    color: r.color,
    count: cleanNodes.filter((n) => n.concepts.includes(r.id)).length,
  })).filter((c) => c.count > 0);

  return {
    filePath,
    fileName: filePath.split(/[\\/]/).pop() || filePath,
    stats: {
      total: openTotal + doneTotal,
      open: openTotal,
      done: doneTotal,
      focusOpen,
      focusWipLimit,
      overWip: focusWipLimit !== null && focusOpen > focusWipLimit,
      edgeCount: edges.length,
    },
    lanes: laneSummaries,
    concepts: conceptsMeta,
    nodes: cleanNodes,
    edges,
  };
}
