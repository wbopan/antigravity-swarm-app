// Swarm Board and swarm map. Loaded by index.html after app.js; the native host sends `setBoard`
// and app.js hands it here. `view: "board"` (the Board pane, `BoardWebHost`) lists every board
// message by day, newest first. `view: "map"` (the Overview's map, `MapWebHost`) draws the members
// as soft blobs joined by bridges: who talks to whom, lit while a pair is still talking. A tap on a
// member selects it (the Overview shows its details under the map); a tap on it again or on empty
// space clears the selection.
"use strict";

(function () {
  const root = document.getElementById("root");

  const state = {
    swarm: null,
    coordinator: null,
    key: "",
    boardMetaKey: "",
    selected: null,       // member name the messages are filtered to
    open: new Set(),      // seqs of messages shown in full
    highlight: null,
    channel: null,
    view: "board",
  };

  const kit = () => window.SwarmChat.kit;

  // the runner writes post times as local "yyyy-MM-dd HH:mm:ss".
  function postDate(p) {
    const m = String(p.time || "").match(/^(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d)(?::(\d\d))?/);
    if (!m) return null;
    return new Date(+m[1], +m[2] - 1, +m[3], +m[4], +m[5], +(m[6] || 0));
  }

  function dayKey(d) {
    return d ? `${d.getFullYear()}-${d.getMonth()}-${d.getDate()}` : "";
  }

  function dayLabel(d) {
    if (!d) return "";
    const now = new Date();
    const day = (x) => new Date(x.getFullYear(), x.getMonth(), x.getDate()).getTime();
    const days = Math.round((day(now) - day(d)) / 86400000);
    if (days === 0) return "Today";
    if (days === 1) return "Yesterday";
    if (days > 1 && days < 7) return d.toLocaleDateString("en-US", { weekday: "long" });
    return d.toLocaleDateString("en-US", { month: "short", day: "numeric", year: d.getFullYear() === now.getFullYear() ? undefined : "numeric" });
  }

  function clock(d) {
    return d ? `${String(d.getHours()).padStart(2, "0")}:${String(d.getMinutes()).padStart(2, "0")}` : "";
  }

  // Who a post is for: the names it opens with, else the whole board.
  function recipients(p) {
    const k = kit();
    return k.leadingMentions(p.text).map(k.boardWho).filter(Boolean);
  }

  function body(p) {
    return String(p.text || "")
      .replace(/^\s*(?:@[\w.#-]+[ \t,，]*)+/, "")
      .replace(/^\[done\][ \t]*/i, "")
      .replace(/^\s+/, "");
  }

  function isDone(p) {
    return /^\s*(?:@[\w.#-]+[ \t,，]*)*\[done\]/i.test(String(p.text || ""));
  }

  // ---- Data ------------------------------------------------------------------

  function model() {
    const sw = state.swarm || {};
    const coordName = "coordinator";
    let posts = (sw.board || []).filter((p) => p && typeof p.seq === "number");
    const channels = (sw.channels || []).filter((c) => !c.archived);
    if (channels.length > 1 && state.channel) posts = posts.filter((p) => (p.channel || "main") === state.channel);
    const rows = posts.map((p) => {
      const from = kit().boardWho(p.agent || "") || coordName;
      return { p, from, to: recipients(p), date: postDate(p), done: isDone(p), brief: p.kind === "brief" };
    });

    // Per member: messages in each direction, last activity, the coordinator<->member and
    // member<->member links.
    const stats = new Map();
    const stat = (name) => {
      if (!stats.has(name)) stats.set(name, { sent: 0, got: 0, last: null, lastRow: null });
      return stats.get(name);
    };
    const pairs = new Map();
    for (const r of rows) {
      const s = stat(r.from);
      s.sent += 1;
      if (!s.last || (r.date && r.date >= s.last)) { s.last = r.date; s.lastRow = r; }
      for (const t of r.to) {
        const g = stat(t);
        g.got += 1;
        if (!g.last || (r.date && r.date >= g.last)) { g.last = r.date; g.lastRow = r; }
        if (r.from !== coordName && t !== coordName && t !== r.from) {
          const key = [r.from, t].sort().join("\u0000");
          pairs.set(key, (pairs.get(key) || 0) + 1);
        }
      }
    }

    // A subagent belongs to its parent's tool call, not to the board: no row of its own.
    const members = (sw.members || []).filter((m) => m.name && m.name !== coordName && m.kind !== "subagent");
    const live = (m) => !["stopped", "killed"].includes(m.state);
    const rank = { asking: 0, working: 1, waiting: 2 };
    const byLast = (a, b) => ((stat(b.name).last || 0) - (stat(a.name).last || 0));
    const liveMembers = members.filter(live).sort((a, b) => (rank[a.state] ?? 3) - (rank[b.state] ?? 3) || byLast(a, b));
    const stopped = members.filter((m) => !live(m)).sort(byLast);
    return { rows, stats, pairs, liveMembers, stopped, channels, stat };
  }

  // ---- Map ---------------------------------------------------------------------
  // The whole page in map view: the swarm's live members in one row, the coordinator in the
  // middle and each worker on its own side of it, so each keeps its place
  // (the user, 2026-11-30: a row, with room above and below for the lines; before that a force
  // layout). Members are soft blobs joined by gooey bridges: neighbours by a straight one, the
  // rest by arcs above and below the row, thicker the more a pair talked; a pair still talking
  // keeps its bridge lit in the two members' colors. No packets fly: the light lasts while they
  // talk.

  function graphHtml() {
    return `<section class="bg" aria-label="Map"><svg class="bg-edges" aria-hidden="true"></svg><div class="bg-nodes"></div></section>`;
  }

  const ICON = 30; // a member's mark
  const PITCH = 48; // from one member to the next
  const RAIL = 14; // from a member's mark out to the first rail
  const STEP = 9; // from one rail to the next one out
  const BEND = 7; // the radius of a line's turn onto its rail
  const GAP = 3; // between a member's mark and the end of a line
  const EDGE = 8; // kept clear at the strip's top and bottom
  const CLONE = 16; // a subagent's mark on its parent's corner
  const CLONES = 3; // drawn at most per parent
  const CLONE_X = 28; // the first clone's left, from the node box's left (the mark's middle is at 22)
  const CLONE_Y = 26; // and its top
  const CLONE_STEP = 7; // each further clone, out to the right

  function drawGraph(data) {
    const box = root.querySelector(".bg");
    if (!box) return;
    const k = kit();
    const H = box.clientHeight;
    const c = state.coordinator || {};
    const look = (m) => ({ color: m.color, shape: m.shape, face: m.face, state: m.state, conv: m.conversation, label: m.label });
    const byName = new Map();
    for (const m of state.swarm.members || []) {
      if (m.name && m.name !== "coordinator" && m.kind !== "subagent" && !["stopped", "killed"].includes(m.state) && !byName.has(m.name)) byName.set(m.name, m);
    }
    // Subagents running under each member, drawn as its hollow clones (the user picked "clones on the
    // parent's corner", 2026-11-30): no place in the row, no lines.
    const clones = new Map();
    for (const m of state.swarm.members || []) {
      if (m.kind !== "subagent" || !m.parent) continue;
      if (!clones.has(m.parent)) clones.set(m.parent, []);
      clones.get(m.parent).push(m);
    }

    // The row: each worker has its own side of the coordinator, from its name, and the swarm's
    // order within it, so nobody changes sides or passes another when members come and go.
    const right = (nm) => { let h = 0; for (const ch of nm) h = (h * 31 + ch.codePointAt(0)) % 9973; return h % 2 === 0; };
    const names = [...[...byName.keys()].filter((nm) => !right(nm)).reverse(), "coordinator", ...[...byName.keys()].filter(right)];
    const at = new Map(names.map((nm, i) => [nm, i]));

    // Who talked to whom lately: the posts of the last 6 hours before the newest one (at least the
    // newest 30), between members in the row.
    const rows = data.rows;
    const newestDate = rows.length ? rows[rows.length - 1].date : null;
    let win = newestDate ? rows.filter((r) => r.date && newestDate - r.date <= 6 * 3600 * 1000) : rows;
    if (win.length < 30) win = rows.slice(-30);
    const counts = new Map();
    for (const r of win) {
      for (const t of r.to) {
        if (t === r.from || !at.has(t) || !at.has(r.from)) continue;
        const key = [r.from, t].sort().join("\u0000");
        counts.set(key, (counts.get(key) || 0) + 1);
      }
    }
    // The tree of strongest pairs: the strongest pair joining two groups, again and again. Every
    // pair that ever talked made loops and lines across the whole map (the user, builds 223 and 225).
    const tree = new Set();
    {
      const grp = new Map(names.map((nm) => [nm, nm]));
      const top = (nm) => { while (grp.get(nm) !== nm) nm = grp.get(nm); return nm; };
      for (const key of [...counts.keys()].sort((x, y) => counts.get(y) - counts.get(x) || (x < y ? -1 : 1))) {
        const [a, b] = key.split("\u0000");
        if (top(a) === top(b)) continue;
        grp.set(top(a), top(b));
        tree.add(key);
      }
    }

    // As wide as the page, or wider when the row needs it (the map then scrolls sideways).
    const vw = document.documentElement.clientWidth;
    const W = Math.max(vw, names.length * PITCH + 20);
    box.style.width = `${W}px`;
    const x0 = (W - names.length * PITCH) / 2 + PITCH / 2;
    const nodes = new Map();
    names.forEach((name, i) => {
      const x = x0 + i * PITCH;
      if (name === "coordinator") {
        nodes.set(name, { name, x, y: 0, color: c.color, shape: c.shape, face: c.face, state: c.state, conv: c.conversation, label: "Coordinator" });
      } else {
        nodes.set(name, Object.assign({ name, x, y: 0 }, look(byName.get(name))));
      }
    });

    // Messages on their way: for each member at work, the posts to it since its own last post (else
    // its newest incoming one), from members on the map.
    const flows = new Map();
    for (const nm of names) {
      const st = nm === "coordinator" ? c.state : (byName.get(nm) || {}).state;
      if (st !== "working") continue;
      let lastOut = -1;
      for (const r of rows) if (r.from === nm) lastOut = r.p.seq;
      const inc = rows.filter((r) => r.to.includes(nm) && r.from !== nm && nodes.has(r.from));
      const fresh = inc.filter((r) => r.p.seq > lastOut);
      for (const r of fresh.length ? fresh : inc.slice(-1)) flows.set(`${r.from}\u0000${nm}`, r);
    }

    let html = "";
    for (const nd of nodes.values()) {
      // Its running subagents peek out from the mark's lower right, the first on top, at most three.
      const kids = (clones.get(nd.name) || []).slice(0, CLONES);
      let cl = "";
      for (let i = kids.length - 1; i >= 0; i--) {
        cl += `<span class="bg-clone" style="left:${CLONE_X + i * CLONE_STEP}px;top:${CLONE_Y + i}px">` +
          `${window.Bloub.svg({ shape: nd.shape, face: nd.face, color: nd.color, hollow: true }, CLONE)}</span>`;
      }
      html += `<div class="bg-node" style="left:${nd.x.toFixed(1)}px" role="button" aria-label="${k.esc(nd.label || nd.name)}" data-board-member="${k.esc(nd.name)}">` +
        `${window.Bloub.svg(nd, ICON)}${cl}</div>`;
    }
    box.querySelector(".bg-nodes").innerHTML = html;
    // Where each mark's body ends above and below its middle, so every line stops the same short
    // gap from the shape it meets (a capsule is much shorter than a drop).
    for (const el of box.querySelectorAll(".bg-node")) {
      const nd = nodes.get(el.dataset.boardMember);
      const mark = el.querySelector("svg.bloub");
      const body = mark && mark.querySelector("path");
      nd.top = nd.bottom = ICON / 2;
      if (!body || !body.isPointInFill) continue;
      const vb = mark.viewBox.baseVal;
      const pt = mark.createSVGPoint();
      const edge = (dir) => {
        for (let v = vb.height / 2; v > 0; v -= 2) {
          pt.x = 0; pt.y = dir * v;
          if (body.isPointInFill(pt)) return v * ICON / vb.height;
        }
        return ICON / 2;
      };
      nd.top = edge(-1);
      nd.bottom = edge(1);
    }

    // Lines: the tree, plus any pair talking now. Every line leaves its member upright, turns onto
    // a rail and comes down into the other member, like a line map. The coordinator's lines share
    // one rail above the row; the lines between workers run below it, a pair inside another's reach
    // one rail further out. A pair still talking (a post to a member that is working on it) stays
    // lit for as long as that lasts.
    const shown = new Set(tree);
    for (const fk of flows.keys()) {
      const key = fk.split("\u0000").sort().join("\u0000");
      if (counts.has(key)) shown.add(key);
    }
    const lines = [...shown].map((key) => {
      const [i, j] = key.split("\u0000").map((nm) => at.get(nm)).sort((p, q) => p - q);
      return { key, i, j, side: key.split("\u0000").includes("coordinator") ? -1 : 1, level: 1 };
    }).sort((p, q) => (p.j - p.i) - (q.j - q.i) || p.i - q.i);
    let levels = 0;
    lines.forEach((ln, n) => {
      if (ln.side < 0) return;
      for (const o of lines.slice(0, n)) if (o.side > 0 && o.i < ln.j && ln.i < o.j) ln.level = Math.max(ln.level, o.level + 1);
      levels = Math.max(levels, ln.level);
    });
    // The row stays at mid-height whatever lines come and go; rails below close up when there are
    // more of them than the strip has room for.
    const reach = ICON / 2 + RAIL;
    const y0 = Math.round(H / 2);
    const step = levels > 1 ? Math.min(STEP, (H - y0 - EDGE - reach) / (levels - 1)) : 0;
    for (const nd of nodes.values()) nd.y = y0;
    for (const el of box.querySelectorAll(".bg-node")) el.style.top = `${y0}px`;
    const f1 = (v) => v.toFixed(1);
    const lineOf = new Map(lines.map((ln) => [ln.key, ln]));
    const pathOf = (key) => {
      const ln = lineOf.get(key);
      const [a, b] = [names[ln.i], names[ln.j]].map((nm) => nodes.get(nm));
      const from = (nd) => f1(y0 + ln.side * ((ln.side < 0 ? nd.top : nd.bottom) + GAP));
      const yr = y0 + ln.side * (reach + (ln.level - 1) * step);
      const turn = yr - ln.side * BEND;
      return `M ${f1(a.x)} ${from(a)} V ${f1(turn)} Q ${f1(a.x)} ${f1(yr)} ${f1(a.x + BEND)} ${f1(yr)} H ${f1(b.x - BEND)} Q ${f1(b.x)} ${f1(yr)} ${f1(b.x)} ${f1(turn)} V ${from(b)}`;
    };
    const dataKey = (key) => k.esc(key.replace("\u0000", " "));
    let rails = "";
    let flowing = "";
    let litDefs = "";
    for (const ln of lines) rails += `<path class="bg-edge" data-k="${dataKey(ln.key)}" d="${pathOf(ln.key)}"/>`;
    const lit = new Set();
    for (const fk of flows.keys()) {
      const key = fk.split("\u0000").sort().join("\u0000");
      if (!shown.has(key) || lit.has(key)) continue;
      lit.add(key);
      // Each end in its member's color.
      const [pa, pb] = key.split("\u0000").map((nm) => nodes.get(nm)).sort((p, q) => p.x - q.x);
      const gid = `bg-lg${lit.size}`;
      litDefs += `<linearGradient id="${gid}" gradientUnits="userSpaceOnUse" x1="${f1(pa.x)}" y1="0" x2="${f1(pb.x)}" y2="0">` +
        `<stop offset="0" stop-color="${k.esc(pa.color)}"/><stop offset="1" stop-color="${k.esc(pb.color)}"/></linearGradient>`;
      flowing += `<path class="bg-flow" data-k="${dataKey(key)}" stroke="url(#${gid})" d="${pathOf(key)}"/>`;
    }
    const svg = box.querySelector(".bg-edges");
    svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
    svg.setAttribute("width", W);
    svg.setAttribute("height", H);
    svg.innerHTML = `<defs>${litDefs}</defs>${rails}${flowing}`;

    state.geo = { nodes, counts, flows };
    // A map wider than the page opens with the coordinator in the middle.
    if (W > vw && state.centered !== `${state.swarm.id}:${W}`) {
      state.centered = `${state.swarm.id}:${W}`;
      window.scrollTo(Math.max(0, Math.min(W - vw, nodes.get("coordinator").x - vw / 2)), 0);
    }
    applyFocus();
  }

  // ---- Focus ---------------------------------------------------------------------
  // The selected member and its lines stay lit and the rest dims. The app owns what a selection
  // shows (the member's details under the map), so every change here is told to it.

  function applyFocus() {
    const box = root.querySelector(".bg");
    const g = state.geo;
    if (!box || !g) return;
    const sel = state.selected && g.nodes.has(state.selected) ? state.selected : null;
    box.classList.toggle("focus", !!sel);
    for (const el of box.querySelectorAll(".bg-edge, .bg-flow")) {
      const [a, b] = el.dataset.k.split(" ");
      el.classList.toggle("on", !!sel && (a === sel || b === sel));
    }
    for (const el of box.querySelectorAll(".bg-node")) {
      const n = el.dataset.boardMember;
      el.classList.toggle("on", !!sel && (n === sel || g.counts.has([n, sel].sort().join("\u0000"))));
    }
  }

  function select(name) {
    if (state.selected === name) return;
    state.selected = name;
    applyFocus();
    kit().postToSwift({ action: "mapSelect", name: name || "" });
  }

  // ---- Messages --------------------------------------------------------------

  function framesBySeq() {
    const out = new Map();
    for (const f of (state.swarm && state.swarm.frames) || []) {
      if (typeof f.seq === "number") {
        if (!out.has(f.seq)) out.set(f.seq, []);
        out.get(f.seq).push(f);
      }
    }
    return out;
  }

  // `#123` naming a post on this board becomes a link to it, outside code.
  function linkSeqs(text, seqs) {
    return text.split(/(```[\s\S]*?(?:```|$)|`[^`\n]*`)/).map((part, i) => (i % 2 ? part
      : part.replace(/(^|[^\w/[#])#(\d{1,5})\b/g, (m, pre, n) => (seqs.has(+n) ? `${pre}[#${n}](#seq-${n})` : m)))).join("");
  }

  function whoHtml(name) {
    if (name === "all") return `<span class="board-who plain">All</span>`;
    if (name.startsWith("#")) return `<span class="board-who plain">${kit().esc(name)}</span>`;
    return kit().memberChipHtml(name, "", false);
  }

  function messageHtml(r, seqs, frames) {
    const k = kit();
    const p = r.p;
    const open = state.open.has(p.seq);
    const text = body(p);
    const head = `<div class="bm-head">` +
      `<span class="bm-who">${whoHtml(r.from)}` +
      (r.done ? `<span class="msg-done" aria-label="Done">${k.sym("check", 14)}</span>` : "") +
      `<span class="bm-arrow${r.brief ? " spawn" : ""}">${k.sym(r.brief ? "person_add" : "arrow_forward", 14)}</span>` +
      (r.to.length ? r.to.map((t, i) => `<span class="bm-to">${whoHtml(t)}${i < r.to.length - 1 ? `<span class="bm-and">,</span>` : ""}</span>`).join("") : `<span class="board-who plain">Board</span>`) +
      `</span>` +
      `<span class="bm-time">${k.esc(clock(r.date))}</span>` +
      `</div>`;
    const title = String(p.title || "").trim();
    const titleHtml = title ? `<div class="bm-title">${k.agentTextHtml(title)}</div>` : "";
    let bodyHtml;
    if (open) {
      const own = frames.get(p.seq) || [];
      const src = own.length ? text.split("\n").filter((l) => !/^\s*Screenshot:/.test(l)).join("\n") : text;
      bodyHtml = titleHtml + `<div class="bm-body md">${window.SwarmMarkdown.render(linkSeqs(src, seqs))}</div>` +
        (own.length ? `<div class="bm-frames">${own.map((f) => `<button type="button" class="bm-frame" data-open-frame="${k.esc(f.id)}">` +
          `<img src="${k.esc(k.mediaUrl(f.thumbUrl || f.url))}" alt="${k.esc(f.caption || "")}">` +
          (f.caption ? `<span>${k.esc(f.caption)}</span>` : "") + `</button>`).join("")}</div>` : "");
    } else if (title) {
      bodyHtml = titleHtml;
    } else {
      bodyHtml = text ? `<div class="bm-body clamp">${k.agentTextHtml(k.plainMarkdown(text).replace(/\n{3,}/g, "\n\n").trim())}</div>` : "";
    }
    return `<div class="bm${open ? " open" : ""}${state.highlight === p.seq ? " hl" : ""}" id="seq-${p.seq}" data-board-seq="${p.seq}">${head}${bodyHtml}</div>`;
  }

  function messagesHtml(data) {
    let rows = data.rows;
    if (state.selected) rows = rows.filter((r) => r.from === state.selected || r.to.includes(state.selected));
    if (!rows.length) return `<div class="bm-empty">No messages</div>`;
    const seqs = new Set(data.rows.map((r) => r.p.seq));
    const frames = framesBySeq();
    let html = "";
    let curDay = null;
    let open = false;
    for (let i = rows.length - 1; i >= 0; i -= 1) {
      const r = rows[i];
      const d = dayKey(r.date);
      if (d !== curDay) {
        if (open) html += `</div>`;
        html += `<div class="time-sep">${kit().esc(dayLabel(r.date))}</div><div class="bpanel bm-day" data-day="${kit().esc(d)}">`;
        curDay = d;
        open = true;
      }
      html += messageHtml(r, seqs, frames);
    }
    if (open) html += `</div>`;
    return html;
  }

  function channelsHtml(data) {
    if (data.channels.length < 2) return "";
    const k = kit();
    const chip = (name, label) => `<button type="button" class="bc-chip${(state.channel || null) === name ? " on" : ""}" data-board-channel="${k.esc(name || "")}">${k.esc(label)}</button>`;
    return `<div class="bc">${chip(null, "All")}${data.channels.map((c) => chip(c.name, `#${c.name}`)).join("")}</div>`;
  }

  // ---- Render ----------------------------------------------------------------

  // Keep what is on screen in place when posts arrive above it.
  function anchor() {
    const els = root.querySelectorAll(".bm");
    for (const el of els) {
      const r = el.getBoundingClientRect();
      if (r.bottom > 0) return { id: el.id, top: r.top };
    }
    return null;
  }

  function restore(a) {
    if (!a || !a.id || window.scrollY < 4) return;
    const el = document.getElementById(a.id);
    if (el) window.scrollBy(0, el.getBoundingClientRect().top - a.top);
  }

  function render() {
    if (!state.swarm) return;
    const data = model();
    state.data = data;
    if (state.view === "map") {
      if (!root.querySelector(".bg")) root.innerHTML = graphHtml();
      drawGraph(data);
      if (window.Bloub && window.Bloub.wake) window.Bloub.wake();
      return;
    }
    const a = anchor();
    root.innerHTML = `<div class="board"><div class="board-msgs">${channelsHtml(data)}${messagesHtml(data)}</div></div>`;
    restore(a);
    if (window.Bloub && window.Bloub.wake) window.Bloub.wake();
  }

  // Prepends newly appended posts into the existing board DOM (newest first) without rebuilding
  // hundreds of existing posts. Returns true when handled incrementally.
  function appendPostsIncremental(newPosts) {
    const msgsEl = root.querySelector(".board-msgs");
    if (!msgsEl || msgsEl.querySelector(".bm-empty")) return false;
    const data = model();
    state.data = data;
    const newSeqs = new Set(newPosts.map((p) => p.seq));
    let newRows = data.rows.filter((r) => newSeqs.has(r.p.seq));
    if (state.selected) newRows = newRows.filter((r) => r.from === state.selected || r.to.includes(state.selected));
    if (!newRows.length) return true;
    const a = anchor();
    const seqs = new Set(data.rows.map((r) => r.p.seq));
    const frames = framesBySeq();
    const bc = msgsEl.querySelector(".bc");
    // Insert oldest-of-new first at top so the newest post ends up first.
    for (let i = 0; i < newRows.length; i += 1) {
      const r = newRows[i];
      const d = dayKey(r.date);
      let topDay = msgsEl.querySelector(".bm-day");
      if (!topDay || topDay.dataset.day !== d) {
        const sep = document.createElement("div");
        sep.className = "time-sep";
        sep.textContent = dayLabel(r.date);
        const dayEl = document.createElement("div");
        dayEl.className = "bpanel bm-day";
        dayEl.dataset.day = d;
        const before = bc ? bc.nextSibling : msgsEl.firstChild;
        msgsEl.insertBefore(sep, before);
        msgsEl.insertBefore(dayEl, before);
        topDay = dayEl;
      }
      const tpl = document.createElement("template");
      tpl.innerHTML = messageHtml(r, seqs, frames);
      const node = tpl.content.firstElementChild;
      if (node) topDay.insertBefore(node, topDay.firstChild);
    }
    restore(a);
    if (window.Bloub && window.Bloub.wake) window.Bloub.wake();
    return true;
  }

  function set(msg) {
    let sw = msg.swarm || {};
    const sameSwarm = Boolean(state.swarm && state.swarm.id === sw.id);
    const postsUnchanged = Boolean(msg.postsUnchanged && sameSwarm);
    let appendedPosts = null;
    if (postsUnchanged) {
      sw = Object.assign({}, sw, {
        board: state.swarm.board || [],
        frames: sw.frames !== undefined ? sw.frames : state.swarm.frames,
        channels: sw.channels !== undefined ? sw.channels : state.swarm.channels,
      });
    } else if (msg.append && sameSwarm) {
      // A new post comes alone, after the board this page already has.
      const have = new Set((state.swarm.board || []).map((p) => p.seq));
      appendedPosts = (sw.board || []).filter((p) => p && typeof p.seq === "number" && !have.has(p.seq));
      sw = Object.assign({}, sw, { board: (state.swarm.board || []).concat(appendedPosts) });
    }
    const board = sw.board || [];
    const last = board[board.length - 1];
    const view = msg.view === "map" ? "map" : "board";
    const map = view === "map";
    const memberLooks = (sw.members || []).map((m) => `${m.name}:${m.label || ""}:${m.conversation || m.id || ""}:${m.shape || ""}:${m.face || ""}:${m.color || ""}`);
    const memberStates = map ? (sw.members || []).map((m) => m.state || "") : null;
    const coord = msg.coordinator || null;
    const coordKey = map ? coord : (coord ? `${coord.name || ""}:${coord.label || ""}:${coord.shape || ""}:${coord.face || ""}:${coord.color || ""}` : "");
    const boardMetaKey = JSON.stringify([view, sw.id, memberLooks, coordKey, map ? 0 : (sw.frames || []).length,
      map ? 0 : (sw.channels || []).map((c) => `${c.name}:${c.archived ? 1 : 0}`)]);
    const key = map
      ? JSON.stringify([boardMetaKey, board.length, last && last.seq, last && last.text && last.text.length, memberStates])
      : JSON.stringify([boardMetaKey, board.length, last && last.seq, last && last.text && last.text.length]);
    if (state.swarm && state.swarm.id !== sw.id) {
      state.selected = null;
      state.open.clear();
      state.channel = null;
      state.boardMetaKey = "";
      if (window.Bloub && window.Bloub.reset) window.Bloub.reset();
      window.scrollTo(0, 0);
    }
    state.swarm = sw;
    window.Bloub.setMembers((sw.members || []).concat(msg.coordinator ? [msg.coordinator] : []));
    state.view = view;
    document.documentElement.dataset.view = view;
    state.coordinator = msg.coordinator || null;
    kit().setMembers((sw.members || []).concat(msg.coordinator && msg.coordinator.name
      ? [Object.assign({ name: msg.coordinator.name }, msg.coordinator)] : []));
    if (key === state.key) {
      return;
    }
    const canIncremental = !map && appendedPosts && appendedPosts.length > 0 && boardMetaKey === state.boardMetaKey;
    state.key = key;
    state.boardMetaKey = boardMetaKey;
    if (canIncremental && appendPostsIncremental(appendedPosts)) return;
    render();
  }

  // Chips of agents outside this swarm take their names and marks once the app's list arrives.
  window.addEventListener("agentlooks", () => { if (state.swarm && state.view === "board") render(); });

  function jump(seq) {
    if (state.selected) {
      const r = (state.data && state.data.rows || []).find((x) => x.p.seq === seq);
      if (r && r.from !== state.selected && !r.to.includes(state.selected)) state.selected = null;
    }
    state.open.add(seq);
    state.highlight = seq;
    render();
    const el = document.getElementById(`seq-${seq}`);
    if (el) el.scrollIntoView({ block: "center", behavior: "smooth" });
    setTimeout(() => {
      if (state.highlight === seq) {
        state.highlight = null;
        const e2 = document.getElementById(`seq-${seq}`);
        if (e2) e2.classList.remove("hl");
      }
    }, 2000);
  }

  // Runs before app.js's own click handler (capture), so a tap here is not also taken as a
  // transcript gesture; member chips and links fall through to app.js.
  document.addEventListener("click", (e) => {
    if (document.documentElement.dataset.mode !== "board") return;
    if (state.view === "map") {
      e.stopPropagation();
      const node = e.target.closest && e.target.closest(".bg-node");
      const name = node ? node.dataset.boardMember : null;
      select(name && name !== state.selected ? name : null);
      return;
    }
    const seqLink = e.target.closest('a[href^="#seq-"]');
    if (seqLink) {
      e.preventDefault();
      e.stopPropagation();
      jump(Number(seqLink.getAttribute("href").slice(5)));
      return;
    }
    if (e.target.closest("[data-open-member], a[href], button.bm-frame, [data-open-frame]")) {
      const frame = e.target.closest("[data-open-frame]");
      if (frame) {
        e.stopPropagation();
        kit().postToSwift({ action: "openReel", frameId: frame.dataset.openFrame });
      }
      return;
    }
    const ch = e.target.closest("[data-board-channel]");
    if (ch) {
      e.stopPropagation();
      state.channel = ch.dataset.boardChannel || null;
      render();
      return;
    }
    const msgEl = e.target.closest("[data-board-seq]");
    if (msgEl) {
      const sel = window.getSelection && window.getSelection();
      if (sel && !sel.isCollapsed && msgEl.contains(sel.anchorNode)) return;
      // An open message closes from its header; its body is for reading and selecting.
      const seq = Number(msgEl.dataset.boardSeq);
      if (state.open.has(seq) && !e.target.closest(".bm-head")) return;
      e.stopPropagation();
      if (state.open.has(seq)) state.open.delete(seq);
      else state.open.add(seq);
      if (state.data) {
        const r = state.data.rows.find((x) => x.p.seq === seq);
        if (r) {
          const seqs = new Set(state.data.rows.map((x) => x.p.seq));
          const tpl = document.createElement("template");
          tpl.innerHTML = messageHtml(r, seqs, framesBySeq());
          const next = tpl.content.firstElementChild;
          if (next) {
            msgEl.replaceWith(next);
            if (window.Bloub && window.Bloub.wake) window.Bloub.wake();
            return;
          }
        }
      }
      render();
    }
  }, true);

  let resizeTimer = 0;
  window.addEventListener("resize", () => {
    if (document.documentElement.dataset.mode !== "board" || state.view !== "map" || !state.data) return;
    clearTimeout(resizeTimer);
    resizeTimer = setTimeout(() => drawGraph(state.data), 60);
  });

  function command(msg) {
    if (msg.type === "boardJump" && typeof msg.seq === "number") jump(msg.seq);
    else if (msg.type === "boardTop") window.scrollTo({ top: 0, behavior: "smooth" });
    else if (msg.type === "boardChannel") { state.channel = msg.channel || null; render(); }
    else if (msg.type === "mapSelect") { state.selected = msg.name || null; applyFocus(); }
  }

  window.SwarmBoard = { set, jump, command, getState: () => ({ selected: state.selected, open: [...state.open] }) };
})();
