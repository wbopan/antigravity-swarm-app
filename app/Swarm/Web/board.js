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

    const members = (sw.members || []).filter((m) => m.name && m.name !== coordName);
    const live = (m) => !["stopped", "killed"].includes(m.state);
    const rank = { asking: 0, working: 1, waiting: 2 };
    const byLast = (a, b) => ((stat(b.name).last || 0) - (stat(a.name).last || 0));
    const liveMembers = members.filter(live).sort((a, b) => (rank[a.state] ?? 3) - (rank[b.state] ?? 3) || byLast(a, b));
    const stopped = members.filter((m) => !live(m)).sort(byLast);
    return { rows, stats, pairs, liveMembers, stopped, channels, stat };
  }

  // ---- Graph ------------------------------------------------------------------
  // The whole page in map view: the members who talked lately (and every live one), laid out by
  // force so that those who talk a lot sit close together and the shape follows who works with
  // whom. Members are soft blobs joined by gooey bridges, thicker the more a pair talked (this replaced
  // a metro map once avatars became bloubs); a pair still talking
  // keeps its bridge lit in the sender's color. No packets fly: the light lasts while they talk.

  // Positions in the box (px) from messages per pair. A spring per pair that talked: the more
  // messages, the shorter and stiffer, so close collaborators sit together and rare contacts drift
  // out. Recipients of one post are tied loosely too. Nodes push each other away and never
  // overlap (icon plus name as a box). Starts from the last positions, so a new post nudges the
  // picture rather than reshuffling it.
  // Positions stay put so the map can be learned by heart: a member's first spot is kept per swarm
  // across reloads, box sizes and aspect ratios (as a fraction of the box) and never rewritten;
  // only members new to the picture get placed, around the ones already there. The same graph in
  // the same box reuses the last layout as it is.
  const lastPos = new Map();
  let lastLayout = null;
  let posSwarm = null;

  function loadPositions(id) {
    if (posSwarm === id) return;
    posSwarm = id;
    lastPos.clear();
    lastLayout = null;
    try {
      const saved = JSON.parse(localStorage.getItem(`board-pos6:${id}`) || "{}");
      for (const [nm, p] of Object.entries(saved)) lastPos.set(nm, p);
    } catch (e) { /* none saved */ }
  }

  function savePositions() {
    try { localStorage.setItem(`board-pos6:${posSwarm}`, JSON.stringify(Object.fromEntries(lastPos))); } catch (e) { /* full */ }
  }
  let measure = null;

  function textWidth(t) {
    if (!measure) {
      measure = document.createElement("canvas").getContext("2d");
      measure.font = `500 11px ${getComputedStyle(document.body).fontFamily}`;
    }
    return measure.measureText(t).width;
  }

  // A lit bridge: the two members' colors at its ends, blended through a lighter mix in the middle
  // (OKLab average, lifted), and a body that is thin along the way and swells into a droplet neck
  // where it meets each member, the way the grey goo does. Drawn as one filled outline, its ends
  // under the avatars.
  const litColor = (() => {
    const lin = (v) => (v <= 0.04045 ? v / 12.92 : ((v + 0.055) / 1.055) ** 2.4);
    const gam = (v) => (v <= 0.0031308 ? 12.92 * v : 1.055 * v ** (1 / 2.4) - 0.055);
    const toLab = (hex) => {
      const m = /^#?([0-9a-f]{6})$/i.exec(String(hex).trim());
      if (!m) return null;
      const n = parseInt(m[1], 16);
      const [r, g, b] = [(n >> 16) & 255, (n >> 8) & 255, n & 255].map((v) => lin(v / 255));
      const l = Math.cbrt(0.4122214708 * r + 0.5363325363 * g + 0.0514459929 * b);
      const mm = Math.cbrt(0.2119034982 * r + 0.6806995451 * g + 0.1073969566 * b);
      const s = Math.cbrt(0.0883024619 * r + 0.2817188376 * g + 0.6299787005 * b);
      return [0.2104542553 * l + 0.793617785 * mm - 0.0040720468 * s, 1.9779984951 * l - 2.428592205 * mm + 0.4505937099 * s, 0.0259040371 * l + 0.7827717662 * mm - 0.808675766 * s];
    };
    const toHex = ([L, A, B]) => {
      const l = (L + 0.3963377774 * A + 0.2158037573 * B) ** 3;
      const m = (L - 0.1055613458 * A - 0.0638541728 * B) ** 3;
      const s = (L - 0.0894841775 * A - 1.291485548 * B) ** 3;
      const rgb = [4.0767416621 * l - 3.3077115913 * m + 0.2309699292 * s, -1.2684380046 * l + 2.6097574011 * m - 0.3413193965 * s, -0.0041960863 * l - 0.7034186147 * m + 1.707614701 * s];
      return "#" + rgb.map((v) => Math.round(Math.min(1, Math.max(0, gam(v))) * 255).toString(16).padStart(2, "0")).join("");
    };
    return (a, b) => {
      const A = toLab(a);
      const B = toLab(b);
      if (!A || !B) return a;
      const mid = [(A[0] + B[0]) / 2, (A[1] + B[1]) / 2, (A[2] + B[2]) / 2];
      mid[0] = Math.min(0.92, Math.max(A[0], B[0]) + 0.1);
      return toHex(mid);
    };
  })();

  /** Outline of a bridge along the quadratic p-c-q: `w` wide in the middle, swelling to a neck of
   *  about the avatar's width (radius `R`) at each end. */
  function litOutline(p, c, q, w, R) {
    const N = 48;
    const pts = [];
    for (let i = 0; i <= N; i += 1) {
      const t = i / N;
      pts.push({
        x: (1 - t) * (1 - t) * p.x + 2 * (1 - t) * t * c.x + t * t * q.x,
        y: (1 - t) * (1 - t) * p.y + 2 * (1 - t) * t * c.y + t * t * q.y,
        tx: 2 * (1 - t) * (c.x - p.x) + 2 * t * (q.x - c.x),
        ty: 2 * (1 - t) * (c.y - p.y) + 2 * t * (q.y - c.y),
      });
    }
    const along = [0];
    for (let i = 1; i <= N; i += 1) along.push(along[i - 1] + Math.hypot(pts[i].x - pts[i - 1].x, pts[i].y - pts[i - 1].y));
    const L = along[N];
    const neck = (d) => {
      // full width under the avatar, then a smooth droplet falloff past its edge
      const x = Math.max(0, d - R * 0.55);
      return w + (R * 1.25 - w) * Math.exp(-((x / (R * 0.55)) ** 1.6));
    };
    const left = [];
    const right = [];
    pts.forEach((s, i) => {
      const half = Math.max(neck(along[i]), neck(L - along[i])) / 2;
      const m = Math.hypot(s.tx, s.ty) || 1;
      const nx = -s.ty / m;
      const ny = s.tx / m;
      left.push(`${(s.x + nx * half).toFixed(1)} ${(s.y + ny * half).toFixed(1)}`);
      right.push(`${(s.x - nx * half).toFixed(1)} ${(s.y - ny * half).toFixed(1)}`);
    });
    return `M ${left.join(" L ")} L ${right.reverse().join(" L ")} Z`;
  }

  // Whether segments pq and rs cross (touching at a shared end does not count).
  function crosses(p, q, r, s) {
    const d = (a, b, c) => (b.x - a.x) * (c.y - a.y) - (b.y - a.y) * (c.x - a.x);
    const d1 = d(r, s, p);
    const d2 = d(r, s, q);
    const d3 = d(p, q, r);
    const d4 = d(p, q, s);
    return ((d1 > 0 && d2 < 0) || (d1 < 0 && d2 > 0)) && ((d3 > 0 && d4 < 0) || (d3 < 0 && d4 > 0));
  }

  // How near segment pq comes to point c.
  function segDist(p, q, c) {
    const dx = q.x - p.x;
    const dy = q.y - p.y;
    const L = dx * dx + dy * dy;
    const t = L ? Math.max(0, Math.min(1, ((c.x - p.x) * dx + (c.y - p.y) * dy) / L)) : 0;
    return Math.hypot(p.x + dx * t - c.x, p.y + dy * t - c.y);
  }

  function forceLayout(names, springsIn, sizes, W, H) {
    const layoutKey = JSON.stringify([Math.round(W), Math.round(H), names,
      springsIn.filter((e) => !e[3]).map((e) => `${e[0]}\u0000${e[1]}`).sort(), names.map((nm) => Math.round(sizes.get(nm).w))]);
    if (lastLayout && lastLayout.key === layoutKey) return lastLayout.result;
    const n = names.length;
    const idx = new Map(names.map((nm, i) => [nm, i]));
    const cx = W / 2;
    const cy = H / 2;
    const known = names.filter((nm) => lastPos.has(nm)).length;
    const pinned = names.map((nm) => lastPos.has(nm));
    const anyPinned = known > 0;
    const P = names.map((nm) => {
      const prev = lastPos.get(nm);
      if (prev) return { x: prev.x * W, y: prev.y * H };
      if (nm === "coordinator") return { x: cx, y: cy };
      let h = 7;
      for (const ch of nm) h = (Math.imul(h, 31) + ch.codePointAt(0)) >>> 0;
      const a = (h % 3600) * Math.PI / 1800;
      return { x: cx + Math.cos(a) * W * 0.3, y: cy + Math.sin(a) * H * 0.3 };
    });
    const springs = [];
    let max = 0;
    for (const [a, b, c, loose] of springsIn) {
      if (!idx.has(a) || !idx.has(b)) continue;
      springs.push([idx.get(a), idx.get(b), c, loose]);
      if (!loose) max = Math.max(max, c);
    }
    max = Math.max(1, max);
    const linked = new Set(springs.flatMap(([a, b]) => [a, b]));
    const weight = names.map((nm) => (nm === "coordinator" ? Infinity : 0));
    for (const [a, b, c, loose] of springs) if (!loose) { weight[a] += c; weight[b] += c; }
    // Room around each node, so blobs that do not talk stay apart instead of melting together.
    const S = names.map((nm) => { const s = sizes.get(nm); return Object.assign({}, s, { w: s.w + 22, h: s.h + 16 }); });
    const steps = 360;
    // One target length for every line: two average boxes side by side with a little air.
    const L = S.reduce((t, b) => t + Math.max(b.w, b.h), 0) / n + 18;
    const separate = () => {
      for (let i = 0; i < n; i += 1) {
        for (let j = i + 1; j < n; j += 1) {
          const A = S[i];
          const B = S[j];
          const ax = P[i].x;
          const ay = P[i].y + A.dy;
          const bx = P[j].x;
          const by = P[j].y + B.dy;
          const ox = (A.w + B.w) / 2 + 3 - Math.abs(ax - bx);
          const oy = (A.h + B.h) / 2 + 1 - Math.abs(ay - by);
          if (ox <= 0 || oy <= 0 || (pinned[i] && pinned[j])) continue;
          const si = pinned[i] ? 0 : pinned[j] ? 2 : 1;
          const sj = 2 - si;
          if (ox < oy) {
            const m = (ax < bx || (ax === bx && i < j) ? -1 : 1) * ox / 2;
            P[i].x += m * si; P[j].x -= m * sj;
          } else {
            const m = (ay < by || (ay === by && i < j) ? -1 : 1) * oy / 2;
            P[i].y += m * si; P[j].y -= m * sj;
          }
        }
      }
      for (let i = 0; i < n; i += 1) {
        if (pinned[i]) continue;
        const A = S[i];
        P[i].x = Math.min(W - A.w / 2 - 6, Math.max(A.w / 2 + 6, P[i].x));
        P[i].y = Math.min(H - A.h / 2 - A.dy - 6, Math.max(A.h / 2 - A.dy + 6, P[i].y));
      }
    };
    // Positions minimize the weighted sum of line lengths, the weights being how often two members
    // talked, with no two nodes overlapping: each pair that talked pulls with a constant force
    // in proportion to its messages (the gradient of weight times distance), co-recipients of a
    // post pull weakly, overlapping nodes are pushed apart, and members with no lines drift to the
    // middle.
    for (let it = 0; it < steps; it += 1) {
      const t = 24 * (1 - it / steps) + 0.5;
      const F = P.map(() => ({ x: 0, y: 0 }));
      for (const [a, b] of springs) {
        // Every line pulls toward the same length, whatever its count (who is joined to whom
        // already says enough; lengths should be about equal and not sensitive to counts).
        const dx = P[b].x - P[a].x;
        const dy = P[b].y - P[a].y;
        const d = Math.hypot(dx, dy);
        if (d < 1) continue;
        const w = Math.max(-1, Math.min(1, (d - L) / L));
        F[a].x += (dx / d) * w; F[a].y += (dy / d) * w;
        F[b].x -= (dx / d) * w; F[b].y -= (dy / d) * w;
      }
      // Members push each other off gently, so the tree spreads out and its branches untangle.
      for (let i = 0; i < n; i += 1) {
        for (let j = i + 1; j < n; j += 1) {
          const dx = P[j].x - P[i].x;
          const dy = P[j].y - P[i].y;
          const d = Math.max(8, Math.hypot(dx, dy));
          const f = Math.min(1, 0.35 * (L * L) / (d * d));
          F[i].x -= (dx / d) * f; F[i].y -= (dy / d) * f;
          F[j].x += (dx / d) * f; F[j].y += (dy / d) * f;
        }
      }
      for (let i = 0; i < n; i += 1) {
        const g = names[i] === "coordinator" ? 0.02 : linked.has(i) ? 0 : 0.01;
        F[i].x += (cx - P[i].x) * g;
        F[i].y += (cy - P[i].y) * g;
        const m = Math.hypot(F[i].x, F[i].y);
        if (m > 0 && !pinned[i]) { const st = Math.min(m * t, t); P[i].x += (F[i].x / m) * st; P[i].y += (F[i].y / m) * st; }
      }
      separate();
    }
    if (!anyPinned) {
      // A fresh picture goes to the middle of the box, at its own size.
      const l = Math.min(...P.map((p, i) => p.x - S[i].w / 2));
      const r = Math.max(...P.map((p, i) => p.x + S[i].w / 2));
      const t = Math.min(...P.map((p, i) => p.y + S[i].dy - S[i].h / 2));
      const b = Math.max(...P.map((p, i) => p.y + S[i].dy + S[i].h / 2));
      const mx = (l + r) / 2;
      const my = (t + b) / 2;
      for (const p of P) { p.x += W / 2 - mx; p.y += H / 2 - my; }
    }
    // Centre the picture (a fresh one), then let each node take the free spot nearest to where
    // the forces put it: those that keep their spot first, then the busiest.
    const order = names.map((_, i) => i).sort((a, b) => (pinned[b] - pinned[a]) || (weight[b] - weight[a]) || (a - b));
    const placed = [];
    // Room is kept from the box's edges by the node itself, and from other nodes with the margin
    // around each. A member already known only needs to not overlap: it keeps its spot unless it
    // truly collides.
    const raw = names.map((nm) => sizes.get(nm));
    const fitsAmong = (i, x, y, others) => {
      const E = raw[i];
      if (x - E.w / 2 < 4 || x + E.w / 2 > W - 4 || y - E.h / 2 + E.dy < 4 || y + E.h / 2 + E.dy > H - 4) return false;
      const Z = pinned[i] ? raw : S;
      const A = Z[i];
      for (const j of others) {
        if (j === i) continue;
        const B = Z[j];
        if (Math.abs(x - P[j].x) < (A.w + B.w) / 2 + 3 && Math.abs(y + A.dy - P[j].y - B.dy) < (A.h + B.h) / 2 + 1) return false;
      }
      return true;
    };
    for (const i of order) {
      const x0 = P[i].x;
      const y0 = P[i].y;
      let spot = null;
      for (let r = 0; r < W && !spot; r += 3) {
        const k = Math.max(1, Math.round((2 * Math.PI * r) / 3));
        for (let q = 0; q < k; q += 1) {
          const a = (q / k) * 2 * Math.PI;
          const x = x0 + Math.cos(a) * r;
          const y = y0 + Math.sin(a) * r * 0.75;
          if (fitsAmong(i, x, y, placed)) { spot = { x, y }; break; }
        }
      }
      if (spot) P[i] = spot;
      placed.push(i);
    }

    // Then each new member moves to the free spot nearby where its bridges are short and do not lie
    // on one another (lines running over each other are penalized): a crossing with another
    // bridge or a bridge passing through another member costs far more than length.
    const all = names.map((_, i) => i);
    const edges = springs.filter((e) => !e[3]).map(([a, b, c]) => ({ a, b, w: 0.35 + 0.65 * c / max }));
    const incident = names.map(() => []);
    edges.forEach((e, k) => { incident[e.a].push(k); incident[e.b].push(k); });
    const nodeCost = (i) => {
      let cost = 0;
      for (const k of incident[i]) {
        const e = edges[k];
        const p = P[e.a];
        const q = P[e.b];
        cost += e.w * Math.hypot(q.x - p.x, q.y - p.y);
        for (const o of edges) {
          if (o === e || o.a === e.a || o.a === e.b || o.b === e.a || o.b === e.b) continue;
          if (crosses(p, q, P[o.a], P[o.b])) cost += 260;
        }
        for (let j = 0; j < n; j += 1) {
          if (j === e.a || j === e.b) continue;
          if (segDist(p, q, P[j]) < S[j].icon / 2 + 10) cost += 200;
        }
      }
      // other bridges passing through this member
      for (const o of edges) {
        if (o.a === i || o.b === i) continue;
        if (segDist(P[o.a], P[o.b], P[i]) < S[i].icon / 2 + 10) cost += 200;
      }
      return cost;
    };
    for (let round = 0; round < 6; round += 1) {
      let moved = false;
      for (const i of order) {
        if (pinned[i] || !incident[i].length) continue;
        const keep = P[i];
        let best = { p: keep, cost: nodeCost(i) };
        const tries = [];
        for (let r = 10; r <= 110; r += 10) {
          const k = Math.round((2 * Math.PI * r) / 14);
          for (let q = 0; q < k; q += 1) {
            const a = (q / k) * 2 * Math.PI;
            tries.push({ x: keep.x + Math.cos(a) * r, y: keep.y + Math.sin(a) * r * 0.75 });
          }
        }
        for (const t of tries) {
          if (!fitsAmong(i, t.x, t.y, all)) continue;
          P[i] = t;
          const cost = nodeCost(i);
          if (cost < best.cost - 1) best = { p: t, cost };
        }
        P[i] = best.p;
        if (best.p !== keep) moved = true;
      }
      if (!moved) break;
    }

    // Only new members get a saved spot. A known one that had to step aside in this box (a squeezed
    // aspect ratio) keeps its saved spot for the next box, and members out of the picture keep
    // theirs for when they come back.
    let added = false;
    names.forEach((nm, i) => { if (!lastPos.has(nm)) { lastPos.set(nm, { x: P[i].x / W, y: P[i].y / H }); added = true; } });
    if (added) savePositions();
    const result = { pos: new Map(names.map((nm, i) => [nm, P[i]])) };
    lastLayout = { key: layoutKey, result };
    return result;
  }

  function graphHtml() {
    return `<section class="bg" aria-label="Map"><svg class="bg-edges" aria-hidden="true"></svg><div class="bg-nodes"></div></section>`;
  }

  // Splits a long name at its hyphens into at most two lines of about `max` characters.
  function labelLines(name, max) {
    if (name.length <= max) return [name];
    const parts = name.split(/(?<=-)/);
    let a = "";
    while (parts.length && (a + parts[0]).length <= max) a += parts.shift();
    if (!a) a = parts.shift();
    return [a, parts.join("")];
  }

  function drawGraph(data) {
    const box = root.querySelector(".bg");
    if (!box) return;
    const k = kit();
    const H = box.clientHeight;
    const c = state.coordinator || {};
    const look = (m) => ({ color: m.color || k.metroColor(m.name), shape: m.shape, face: m.face, state: m.state, conv: m.conversation, label: m.label });
    const byName = new Map((state.swarm.members || []).map((m) => [m.name, m]));

    // Who talked to whom lately: the posts of the last 6 hours before the newest one (at least the
    // newest 30). Anyone who talked in that window, and every member that is working or asking now.
    const rows = data.rows;
    const newestDate = rows.length ? rows[rows.length - 1].date : null;
    let win = newestDate ? rows.filter((r) => r.date && newestDate - r.date <= 6 * 3600 * 1000) : rows;
    if (win.length < 30) win = rows.slice(-30);
    const counts = new Map();
    const activity = new Map();
    for (const r of win) {
      for (const t of r.to) {
        if (t === r.from || (t !== "coordinator" && !byName.has(t)) || (r.from !== "coordinator" && !byName.has(r.from))) continue;
        const key = [r.from, t].sort().join("\u0000");
        counts.set(key, (counts.get(key) || 0) + 1);
        activity.set(r.from, (activity.get(r.from) || 0) + 1);
        activity.set(t, (activity.get(t) || 0) + 1);
      }
    }
    const names = ["coordinator"];
    for (const m of data.liveMembers) if (activity.has(m.name) || m.state === "asking" || m.state === "working") names.push(m.name);
    for (const n of activity.keys()) if (!names.includes(n)) names.push(n);

    // Springs only along the drawn tree (the strongest pair joining two groups, again and again), so
    // every line on the map is short. Pulling on every pair that ever talked, and on co-recipients,
    // left the tree's lines long, with two busy members sitting far apart.
    const springs = [];
    const tree = new Set();
    {
      const grp = new Map(names.map((nm) => [nm, nm]));
      const top = (nm) => { while (grp.get(nm) !== nm) nm = grp.get(nm); return nm; };
      for (const key of [...counts.keys()].sort((x, y) => counts.get(y) - counts.get(x) || (x < y ? -1 : 1))) {
        const [a, b] = key.split("\u0000");
        if (!grp.has(a) || !grp.has(b) || top(a) === top(b)) continue;
        grp.set(top(a), top(b));
        springs.push([a, b, counts.get(key), false]);
        tree.add(key);
      }
    }
    // Each node as a box for overlap: the icon on top, the name (up to two lines) below. Every icon
    // is the same size. The coordinator is the hive icon without a name: lines leave it in every direction, and a
    // name under it would be crossed by every line going down.
    // A short box (the Overview's map is 200 pt high) draws everything smaller.
    const compact = H < 260;
    box.classList.toggle("compact", compact);
    const icon = compact ? 26 : 34;
    const lineH = compact ? 11 : 13;
    const fontScale = compact ? 10 / 11 : 1;
    const sizes = new Map(names.map((nm) => {
      if (nm === "coordinator") return [nm, { w: icon, h: icon, dy: 0, icon, lw: 0, lh: 0 }];
      const lines = labelLines(nm, 13);
      const m = (byName.get(nm) || {}).state;
      const extra = m === "asking" ? 10 : 0;
      const w = Math.max(icon, ...lines.map((l, i) => textWidth(l) * fontScale + (i === lines.length - 1 ? extra : 0)));
      const h = icon + 3 + lines.length * lineH;
      return [nm, { w, h, dy: h / 2 - icon / 2, icon, lw: w, lh: lines.length * lineH }];
    }));
    // The box is as wide as the page, or wider when the members need more room than a short page
    // gives them (the map then scrolls sideways).
    let need = 0;
    for (const sz of sizes.values()) need += (sz.w + 14) * (sz.h + 10);
    const W = Math.round(Math.max(document.documentElement.clientWidth, need * 1.7 / H));
    box.style.width = `${W}px`;
    const { pos } = forceLayout(names, springs, sizes, W, H);
    const nodes = new Map();
    for (const name of names) {
      const p = pos.get(name);
      if (name === "coordinator") {
        nodes.set(name, { name, x: p.x, y: p.y, color: c.color || k.metroColor("coordinator"), shape: c.shape, face: c.face, state: c.state, conv: c.conversation, kind: "root" });
      } else {
        const m = byName.get(name);
        const live = !["stopped", "killed"].includes(m.state);
        nodes.set(name, Object.assign({ name, x: p.x, y: p.y, kind: live ? "live" : "gone" }, look(m)));
      }
    }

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

    // Bridges: a soft curve per pair, bowed a little to one side (fixed per pair), as thick as the
    // pair talked; drawn with the members' blobs through one goo filter, so the lines melt into the
    // bodies like one soft mass. A pair still talking (a post to a member that is working on it)
    // stays lit in the sender's color for as long as that lasts.
    // The bridges are the tree the layout was built on (see springs above), plus any pair talking
    // now. Every pair that ever talked, and then each member's two strongest, made loops and lines
    // across the whole map.
    const shown = new Set(tree);
    for (const fk of flows.keys()) {
      const key = fk.split("\u0000").sort().join("\u0000");
      if (counts.has(key)) shown.add(key);
    }
    let maxCount = 1;
    for (const c of counts.values()) maxCount = Math.max(maxCount, c);
    // A narrow range: thicker for the busiest pairs, but never thread-thin or fat.
    const widthOf = (key) => (compact ? 5 : 6.5) + (compact ? 2 : 2.5) * Math.sqrt((counts.get(key) || 1) / maxCount);
    // Each bridge bows to whichever side keeps it off the other members' blobs (it would melt into
    // any blob it passed through) and off the bridges already drawn (lines must not lie on
    // one another), the straightest of equally clean ones. Heaviest bridges choose first.
    const curve = (p, q, bow) => {
      const dx = q.x - p.x;
      const dy = q.y - p.y;
      return { x: (p.x + q.x) / 2 - dy * bow, y: (p.y + q.y) / 2 + dx * bow };
    };
    const samples = (p, q, c) => {
      const pts = [];
      for (let s = 0; s <= 12; s += 1) {
        const t = s / 12;
        pts.push({ x: (1 - t) * (1 - t) * p.x + 2 * (1 - t) * t * c.x + t * t * q.x, y: (1 - t) * (1 - t) * p.y + 2 * (1 - t) * t * c.y + t * t * q.y });
      }
      return pts;
    };
    const bows = new Map();
    const drawn = [];
    for (const key of [...shown].sort((x, y) => counts.get(y) - counts.get(x) || (x < y ? -1 : 1))) {
      const [a, b] = key.split("\u0000");
      const p = nodes.get(a);
      const q = nodes.get(b);
      let best = 0;
      let bestCost = Infinity;
      let bestPts = null;
      for (const bow of [0, 0.12, -0.12, 0.24, -0.24, 0.36, -0.36]) {
        const pts = samples(p, q, curve(p, q, bow));
        let cost = Math.abs(bow) * 30;
        for (const nd of nodes.values()) {
          if (nd === p || nd === q) continue;
          const near = Math.min(...pts.map((s) => Math.hypot(nd.x - s.x, nd.y - s.y)));
          if (near < icon / 2 + 12) cost += 200 + (icon / 2 + 12 - near) * 4;
        }
        for (const o of drawn) {
          if (o.ends.includes(a) || o.ends.includes(b)) continue;
          let hit = 0;
          for (let i = 1; i < pts.length; i += 1) for (let j = 1; j < o.pts.length; j += 1) if (crosses(pts[i - 1], pts[i], o.pts[j - 1], o.pts[j])) hit += 1;
          cost += hit * 260;
        }
        if (cost < bestCost - 0.5) { bestCost = cost; best = bow; bestPts = pts; }
      }
      bows.set(key, best);
      drawn.push({ ends: [a, b], pts: bestPts });
    }
    const bowOf = (u, v) => bows.get(`${u}\u0000${v}`) || 0;
    const pathOf = (a, b) => {
      const [u, v] = [a, b].sort();
      const p = nodes.get(a);
      const q = nodes.get(b);
      const c = curve(nodes.get(u), nodes.get(v), bowOf(u, v));
      return `M ${p.x.toFixed(1)} ${p.y.toFixed(1)} Q ${c.x.toFixed(1)} ${c.y.toFixed(1)} ${q.x.toFixed(1)} ${q.y.toFixed(1)}`;
    };
    const dataKey = (key) => k.esc(key.replace("\u0000", " "));
    let goo = "";
    let flowing = "";
    for (const key of shown) {
      const [a, b] = key.split("\u0000");
      const d = pathOf(a, b);
      goo += `<path class="bg-edge" data-k="${dataKey(key)}" style="stroke-width:${widthOf(key).toFixed(1)}px" d="${d}"/>`;
    }
    for (const nd of nodes.values()) {
      const r = icon / 2 + (nd.kind === "gone" ? 2 : 6);
      goo += `<circle class="bg-blob" data-n="${k.esc(nd.name)}" cx="${nd.x.toFixed(1)}" cy="${nd.y.toFixed(1)}" r="${r}"/>`;
    }
    let litDefs = "";
    for (const fk of flows.keys()) {
      const [a, b] = fk.split("\u0000");
      const key = [a, b].sort().join("\u0000");
      if (!shown.has(key)) continue;
      const pa = nodes.get(a);
      const pb = nodes.get(b);
      const [u, v] = [a, b].sort();
      const c = curve(nodes.get(u), nodes.get(v), bowOf(u, v));
      const mid = litColor(pa.color, pb.color);
      const gid = `bg-lg${litDefs.length}`;
      const f = (x) => x.toFixed(1);
      litDefs += `<linearGradient id="${gid}" gradientUnits="userSpaceOnUse" x1="${f(pa.x)}" y1="${f(pa.y)}" x2="${f(pb.x)}" y2="${f(pb.y)}">` +
        `<stop offset="0.12" stop-color="${k.esc(pa.color)}"/><stop offset="0.5" stop-color="${k.esc(mid)}"/><stop offset="0.88" stop-color="${k.esc(pb.color)}"/></linearGradient>`;
      flowing += `<path class="bg-flow" data-k="${dataKey(key)}" style="color:${k.esc(mid)}" fill="url(#${gid})" d="${litOutline(pa, c, pb, Math.max(3, widthOf(key) * 0.5), icon / 2)}"/>`;
    }
    const svg = box.querySelector(".bg-edges");
    svg.setAttribute("viewBox", `0 0 ${W} ${H}`);
    svg.setAttribute("width", W);
    svg.setAttribute("height", H);
    const blur = compact ? 4 : 5;
    svg.innerHTML = `<defs><filter id="bg-goo" x="-10%" y="-10%" width="120%" height="120%"><feGaussianBlur stdDeviation="${blur}"/>` +
      `<feColorMatrix values="1 0 0 0 0 0 1 0 0 0 0 0 1 0 0 0 0 0 18 -7"/></filter>` +
      `${litDefs}</defs>` +
      `<g class="bg-goo" filter="url(#bg-goo)">${goo}</g>` + flowing;

    let html = "";
    for (const nd of nodes.values()) {
      const style = `left:${nd.x.toFixed(1)}px;top:${nd.y.toFixed(1)}px;--node:${k.esc(nd.color)}`;
      const isRoot = nd.kind === "root";
      const lines = isRoot ? [] : labelLines(nd.label || nd.name, 13);
      html += `<div class="bg-node ${nd.kind}${nd.state === "working" ? " busy" : ""}" style="${style}" role="button" aria-label="${k.esc(nd.name)}" data-board-member="${k.esc(nd.name)}">` +
        `<span class="bg-icon">${window.Bloub.svg(nd, compact ? 26 : 34)}</span>` +
        (isRoot ? "" : `<span class="bg-label">${lines.map((l, i) => `<span>${k.esc(l)}</span>`).join("")}</span>`) +
        `</div>`;
    }
    box.querySelector(".bg-nodes").innerHTML = html;
    state.geo = { nodes, counts, flows };
    // A map wider than the page opens with the coordinator in the middle.
    const vw = document.documentElement.clientWidth;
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
    for (const el of box.querySelectorAll(".bg-blob")) {
      const n = el.dataset.n;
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
    const titleHtml = title ? `<div class="bm-title">${k.esc(title)}</div>` : "";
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
      bodyHtml = text ? `<div class="bm-body clamp">${k.esc(k.plainMarkdown(text).replace(/\n{3,}/g, "\n\n").trim())}</div>` : "";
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
        html += `<div class="time-sep">${kit().esc(dayLabel(r.date))}</div><div class="bpanel bm-day">`;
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
      return;
    }
    const a = anchor();
    root.innerHTML = `<div class="board"><div class="board-msgs">${channelsHtml(data)}${messagesHtml(data)}</div></div>`;
    restore(a);
  }

  function set(msg) {
    let sw = msg.swarm || {};
    // A new post comes alone, after the board this page already has.
    if (msg.append && state.swarm && state.swarm.id === sw.id) {
      const have = new Set((state.swarm.board || []).map((p) => p.seq));
      sw = Object.assign({}, sw, { board: (state.swarm.board || []).concat((sw.board || []).filter((p) => !have.has(p.seq))) });
    }
    const board = sw.board || [];
    const last = board[board.length - 1];
    const view = msg.view === "map" ? "map" : "board";
    const map = view === "map";
    const key = JSON.stringify([view, sw.id, board.length, last && last.seq, last && last.text && last.text.length,
      (sw.members || []).map((m) => `${m.name}:${m.label || ""}:${m.state}:${m.shape || ""}:${m.face || ""}:${m.color || ""}`),
      msg.coordinator, map ? 0 : (sw.frames || []).length, map ? 0 : (sw.channels || []).length]);
    if (state.swarm && state.swarm.id !== sw.id) {
      state.selected = null;
      state.open.clear();
      state.channel = null;
      window.scrollTo(0, 0);
    }
    state.swarm = sw;
    window.Bloub.setMembers((sw.members || []).concat(msg.coordinator ? [msg.coordinator] : []));
    state.view = view;
    document.documentElement.dataset.view = view;
    loadPositions(sw.id);
    state.coordinator = msg.coordinator || null;
    kit().setMembers((sw.members || []).concat(msg.coordinator && msg.coordinator.name
      ? [Object.assign({ name: msg.coordinator.name }, msg.coordinator)] : []));
    if (key === state.key) {
      return;
    }
    state.key = key;
    render();
  }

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
