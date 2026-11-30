// Agents' and conversations' marks: a bloub (github.com/jeremy-prt/bloub) in the member's color,
// its shape and face picked by the app. Same tables (`bloub-data.js`), drawing and motion as
// `Bloub.swift`, on the same clock and seed, so one agent moves in step everywhere it shows, in the
// page and in the native rows around it.
(() => {
  "use strict";
  const data = window.BLOUB_DATA || null;

  const HALF = 112; // half the drawn box, in ball-radius-100 units: room for the triangle's tip
  const r1 = (v) => Math.round(v * 10) / 10;
  const REST = [28.49, 28.62]; // where bloub rests its gaze: yaw right, pitch up, degrees

  // Closed Catmull-Rom through the outline points, tension 1/6 (bloub's `closedPath`).
  function outline(b) {
    const n = b.length / 2;
    const p = (i) => [b[((i + n) % n) * 2], b[((i + n) % n) * 2 + 1]];
    let d = `M${b[0]} ${b[1]}`;
    for (let i = 0; i < n; i++) {
      const [x0, y0] = p(i - 1), [x1, y1] = p(i), [x2, y2] = p(i + 1), [x3, y3] = p(i + 2);
      d += `C${r1(x1 + (x2 - x0) / 6)} ${r1(y1 + (y2 - y0) / 6)} ${r1(x2 - (x3 - x1) / 6)} ${r1(y2 - (y3 - y1) / 6)} ${x2} ${y2}`;
    }
    return d + "Z";
  }

  const frames = new Map();
  function frame(shape, face) {
    const key = `${shape}/${face}`;
    if (!frames.has(key)) {
      const f = data.rest[key] || data.rest["cercle/neutre"];
      const n = f.e.length || 1, m = f.b.length / 2;
      frames.set(key, {
        d: outline(f.b), b: f.b, eyes: f.e, g: f.g || [],
        mid: [f.e.reduce((v, e) => v + e[6], 0) / n, f.e.reduce((v, e) => v + e[7], 0) / n],
        center: [f.b.filter((_, i) => i % 2 === 0).reduce((v, x) => v + x, 0) / m, f.b.filter((_, i) => i % 2).reduce((v, y) => v + y, 0) / m],
        shift: new Map(), safe: new Map(),
      });
    }
    return frames.get(key);
  }

  function inside(b, x, y) {
    let c = false;
    for (let i = 0, n = b.length / 2, j = n - 1; i < n; j = i++) {
      const xi = b[i * 2], yi = b[i * 2 + 1], xj = b[j * 2], yj = b[j * 2 + 1];
      if ((yi > y) !== (yj > y) && x < ((xj - xi) * (y - yi)) / (yj - yi) + xi) c = !c;
    }
    return c;
  }

  // bloub keeps the eyes on a sphere: a turned head moves, narrows and tilts them. The tables hold
  // the eyes at each point of a 15 degree gaze grid; in between, interpolate.
  function cell(arr, v) {
    v = Math.min(arr[arr.length - 1], Math.max(arr[0], v));
    const i = Math.min(arr.length - 2, Math.floor((v - arr[0]) / (arr[1] - arr[0])));
    return [i, (v - arr[i]) / (arr[i + 1] - arr[i])];
  }
  function eyesAt(f, yaw, pitch) {
    const Y = data.gaze.yaw, P = data.gaze.pitch, g = f.g, np = P.length;
    if (f.eyes.length !== 2 || g.length !== Y.length * np * 16) return f.eyes;
    const [yi, yt] = cell(Y, yaw), [pi, pt] = cell(P, pitch);
    const at = (a, b) => (a * np + b) * 16;
    const n00 = at(yi, pi), n01 = at(yi, pi + 1), n10 = at(yi + 1, pi), n11 = at(yi + 1, pi + 1);
    return [0, 1].map((e) => Array.from({ length: 8 }, (_, j) => {
      const o = e * 8 + j;
      return (g[n00 + o] * (1 - pt) + g[n01 + o] * pt) * (1 - yt) + (g[n10 + o] * (1 - pt) + g[n11 + o] * pt) * yt;
    }));
  }

  // Small marks get a bigger face, spacing included, and the face moves in toward the middle by as
  // much: at 12 to 24 points bloub's own eyes would be two specks, grown in place they would run
  // together, and grown where they sit they would leave the body.
  const eyeScale = (size) => (size <= 24 ? 1.35 : size <= 40 ? 1.2 : 1);

  /** Each eye as [a, b, c, d, tx, ty, w, h], before the face is pulled in (`shiftOf`). */
  const EYE = 1.1;
  function rawEyes(f, k, yaw, pitch, open) {
    const [mx, my] = f.mid;
    const base = yaw === REST[0] && pitch === REST[1] ? f.eyes : eyesAt(f, yaw, pitch);
    return base.map(([w, h, a, b, c, d, ex, ey]) => [a * k, b * k * open, c * k, d * k * open, mx / k + (ex - mx) * k, my / k + (ey - my) * k, w * EYE, h * EYE]);
  }
  // bloub's capsules, a size up: big enough for the lids' shapes to read in a sidebar row.
  /** Both eyes inside the outline with a little body around them. */
  function fits(f, eyes, [dx, dy]) {
    const M = 7;
    return eyes.every(([a, b, c, d, tx, ty, w, h]) =>
      [[w / 2 + M, 0], [-w / 2 - M, 0], [0, h / 2 + M], [0, -h / 2 - M]].every(([u, v]) => inside(f.b, a * u + c * v + tx + dx, b * u + d * v + ty + dy)));
  }
  /** Some shapes (the cloud, the drop) can't hold a grown face where it rests: pull the face toward
   *  the body's middle, in tenths, until the resting eyes fit. */
  function shiftOf(f, k) {
    if (!f.shift.has(k)) {
      const eyes = rawEyes(f, k, REST[0], REST[1], 1);
      const [mx, my] = [f.mid[0] / k, f.mid[1] / k], [cx, cy] = f.center;
      let s = [0, 0];
      for (let q = 0; q <= 10; q++) {
        s = [(cx - mx) * q / 10, (cy - my) * q / 10];
        if (fits(f, eyes, s)) break;
      }
      f.shift.set(k, s);
    }
    return f.shift.get(k);
  }
  function placeEyes(f, k, yaw, pitch, open) {
    const [dx, dy] = shiftOf(f, k);
    return rawEyes(f, k, yaw, pitch, open).map((e) => [e[0], e[1], e[2], e[3], e[4] + dx, e[5] + dy, e[6], e[7]]);
  }
  /** A gaze the eyes can reach without leaving the face: pulled back toward rest as little as needed. */
  function safeGaze(f, k, yaw, pitch) {
    const key = `${k}:${yaw.toFixed(2)}:${pitch.toFixed(2)}`;
    if (f.safe.has(key)) return f.safe.get(key);
    const s = shiftOf(f, k);
    const at = (q) => [REST[0] + q * (yaw - REST[0]), REST[1] + q * (pitch - REST[1])];
    let out = [yaw, pitch];
    if (!fits(f, rawEyes(f, k, yaw, pitch, 1), s)) {
      let lo = 0, hi = 1;
      for (let j = 0; j < 10; j++) { const q = (lo + hi) / 2, g = at(q); if (fits(f, rawEyes(f, k, g[0], g[1], 1), s)) lo = q; else hi = q; }
      out = at(lo);
    }
    f.safe.set(key, out);
    return out;
  }

  // --- motion (Bloub.swift has the same, step for step) --------------------------------------
  // At rest the eyes look up and to the right and stay still. Working, the head turns unhurriedly to
  // look about, overshoots a touch and settles, drifts while it holds, leans toward where it looks
  // and bobs at each turn, often blinking as it turns. Watching a background task, it looks down at
  // it, follows it slowly and blinks now and then. Speaking, it becomes three hopping dots.
  const hash = (s) => { let h = 2166136261; for (const c of s) { h ^= c.codePointAt(0); h = Math.imul(h, 16777619); } return h >>> 0; };
  function rnd(seed, i, j) {
    let x = (seed ^ Math.imul(i + 1013, 0x9e3779b1) ^ Math.imul(j + 7, 0x85ebca77)) >>> 0;
    x ^= x >>> 16; x = Math.imul(x, 0x7feb352d) >>> 0; x ^= x >>> 15; x = Math.imul(x, 0x846ca68b) >>> 0; x ^= x >>> 16;
    return (x >>> 0) / 4294967296;
  }
  const WORKING = { hold: 0.9, spread: 1.4, turn: 0.65, back: 0.6, drift: 1 };
  const WATCHING = { hold: 2.2, spread: 1.4, turn: 0.8, back: 0, drift: 0.5 };
  function slot(s, seed, t) {
    const mean = s.hold + s.spread / 2;
    const start = (j) => j * mean + rnd(seed, j, 2) * (mean - s.turn) * 0.8;
    let i = Math.floor(t / mean);
    if (t < start(i)) i -= 1;
    return [i, t - start(i), start(i)];
  }
  // Blinks: 0.17 s, closing faster than opening. Each agent blinks only in its own lane of a 3 s
  // cycle (12 lanes of 0.25 s), so two agents never blink together unless they share a lane.
  const BLINK = 0.17, LANE = 0.25, LANES = 12;
  const lid = (q) => (q < 0 || q > 1 ? 1 : q < 0.45 ? 1 - q / 0.45 : (q - 0.45) / 0.55);
  const inLane = (seed, at) => {
    const lane = seed % LANES, cycle = LANE * LANES;
    return Math.ceil((at - lane * LANE) / cycle) * cycle + lane * LANE;
  };
  function blink(m, seed, t) {
    if (m === "working") {
      // most turns blink, in the first lane after the turn starts (which can fall in the next hold)
      const [i, , s0] = slot(WORKING, seed, t);
      let out = rnd(seed, i, 11) < 0.6 ? lid((t - inLane(seed, s0)) / BLINK) : 1;
      const [, , p0] = slot(WORKING, seed, s0 - 0.01);
      if (rnd(seed, i - 1, 11) < 0.6) out = Math.min(out, lid((t - inLane(seed, p0)) / BLINK));
      return out;
    }
    const len = 4.6, i = Math.floor(t / len);
    if (rnd(seed, i, 12) > 0.85) return 1;
    return lid((t - inLane(seed, i * len + 0.2 + rnd(seed, i, 13) * (len - 3.8))) / BLINK);
  }
  // Eye shapes (plain capsule eyes that keep changing shape, like the lenses
  // of a Spider-Man or Deadpool mask). Each eye is its capsule with two lids cut into it: `top` and
  // `bot` lower the top lid and raise the bottom one (fractions of its height), `tilt` slants the top
  // lid down toward the nose (focused) or away from it (pleading), `arc` bows the bottom lid up into
  // a happy arch, and `wx`, `hy` stretch the capsule. Each eye gets its own: [left eye, right eye].
  const E = (top = 0, tilt = 0, bot = 0, arc = 0, wx = 1, hy = 1) => ({ top, tilt, bot, arc, wx, hy });
  const PLAIN = E(), BOTH = (e) => [e, e];
  const FACES = {
    plain: BOTH(PLAIN),
    focus: BOTH(E(0.28, 0.34, 0, 0, 1.3)),      // working: narrowed, brows down toward the nose
    think: BOTH(E(0, 0, 0, 0, 1.35, 0.42)),       // working: a squint
    curious: [E(0, 0, 0, 0, 1.15, 1.12), E(0.4, -0.22, 0, 0, 1.3)], // working: one eye wide, the other half shut
    peer: BOTH(E(0, 0, 0.34, 0, 1.35, 0.8)),          // watching: lower lids up, peering down at it
    happy: BOTH(E(0, 0, 0, 0.55, 1.6, 0.7)),       // just finished: ^ ^
    ask: BOTH(E(0.04, -0.24, 0, 0, 1.2, 1.12)),    // waiting on you: wide, brows up at the nose
    stopped: BOTH(E(0, 0, 0, 0, 1.45, 0.2)),       // stopped: two lines
  };
  const mixFace = (a, b, q) => a.map((x, i) => {
    const y = b[i], m = (u, v) => u + (v - u) * q;
    return E(m(x.top, y.top), m(x.tilt, y.tilt), m(x.bot, y.bot), m(x.arc, y.arc), m(x.wx, y.wx), m(x.hy, y.hy));
  });
  /** Working changes face at most turns, easing over 0.3 s as the head turns. */
  function workingFace(seed, i) {
    const r = rnd(seed, i, 20);
    if (r < 0.75) return FACES.plain;
    if (r < 0.79) return FACES.focus;
    if (r < 0.915) return FACES.think;
    return rnd(seed, i, 21) < 0.5 ? FACES.curious : [FACES.curious[1], FACES.curious[0]];
  }
  /** Watching (eyes down on a background task) mostly keeps plain eyes, now and then another face. */
  function watchingFace(seed, i) {
    const r = rnd(seed, i, 22);
    if (r < 0.8) return FACES.plain;
    if (r < 0.875) return FACES.peer;
    if (r < 0.935) return FACES.think;
    if (r < 0.99) return rnd(seed, i, 21) < 0.5 ? FACES.curious : [FACES.curious[1], FACES.curious[0]];
    return FACES.focus;
  }
  const CHEER = 1.6; // seconds of ^ ^ after finishing a turn

  /** {gaze: [yaw, pitch], lid, lean: [x, y], bob, face} at time t (seconds since 2001, like Swift's dates). */
  function pose(m, seed, t, f, k) {
    if (m !== "working" && m !== "watching") {
      return { gaze: REST, lid: 1, lean: [0, 0], bob: 0, face: m === "asking" ? FACES.ask : m === "stopped" ? FACES.stopped : FACES.plain };
    }
    const s = m === "working" ? WORKING : WATCHING;
    const target = (i) => {
      if (m === "watching") return i % 2 ? [-14, -28] : [14, -26];
      let yaw = -38 + rnd(seed, i, 6) * 76, pitch = -30 + rnd(seed, i, 7) * 68;
      const r = Math.hypot(yaw, pitch);
      if (r > 40) { yaw *= 40 / r; pitch *= 40 / r; }
      return [yaw, pitch];
    };
    const [i, fr] = slot(s, seed, t);
    const a = safeGaze(f, k, ...target(i - 1)), b = safeGaze(f, k, ...target(i));
    const p = Math.min(1, Math.max(0, fr / s.turn)) - 1;
    const q = 1 + p * p * ((s.back + 1) * p + s.back);
    const ph = rnd(seed, 0, 9) * 6.28;
    const gaze = [
      a[0] + (b[0] - a[0]) * q + (3.5 * Math.sin(t * 1.64 + ph) + 1.5 * Math.sin(t * 3.9 + ph * 2)) * s.drift,
      a[1] + (b[1] - a[1]) * q + (2.5 * Math.sin(t * 1.3 + ph * 3) + 1.2 * Math.sin(t * 3.2 + ph)) * s.drift,
    ];
    const pick = m === "watching" ? watchingFace : workingFace;
    const face = mixFace(pick(seed, i - 1), pick(seed, i), 1 - Math.pow(1 - Math.min(1, fr / (m === "watching" ? 0.5 : 0.3)), 3));
    return {
      face, gaze, lid: blink(m, seed, t), lean: [(gaze[0] - REST[0]) * 0.12, -(gaze[1] - REST[1]) * 0.1],
      bob: m === "working" ? 0.035 * Math.sin(Math.min(1, fr / 0.65) * Math.PI) : 0,
    };
  }
  // The three dots of bloub's `thinking` state, hopping in turn like a typing indicator.
  const DOT_X = [-55.7, -1.3, 53.2], DOT_R = 16.5, ZOOM = 1.35;
  const hop = (t, i) => { const p = ((((t / 0.9) - i * 0.17) % 1) + 1) % 1; return p < 0.42 ? Math.sin((p / 0.42) * Math.PI) : 0; };

  // --- what each agent is doing ----------------------------------------------------------------
  // Keyed by look (shape/face/color), the same key Swift seeds with: within a swarm no two members
  // share one, and the same agent has the same one in every place it shows.
  const keyOf = (look) => `${look.shape}/${look.face}/${look.color}`;
  const live = new Map(); // key -> {m: motion, squint, from, at}
  const now = () => Date.now() / 1000 - 978307200;
  const SETTLE = 0.45;

  /** speaking, working, watching (a background task, or parked in a wait or an alarm), still or stopped, from a member's state and pose (AgentState). */
  function motionOf(member) {
    switch (member.state) {
      case "working": return member.pose === "speaking" ? "speaking" : "working";
      case "asking": return "asking";
      case "waiting": return member.pose === "watching" || member.pose === "parked" ? "watching" : "still";
      default: return member.state ? "stopped" : "still";
    }
  }

  function currentPose(key, entry, f, k, t) {
    const seed = hash(key);
    let p = pose(entry.m === "speaking" ? "still" : entry.m, seed, t, f, k);
    if (entry.fixed) p.face = FACES[entry.fixed];
    if (entry.cheer) {
      // just finished a turn: ^ ^ for a moment, then plain again
      const c = t - entry.at;
      if (c < CHEER + 0.4) p.face = mixFace(FACES.happy, p.face, Math.max(0, (c - CHEER) / 0.4));
    }
    const q = (t - entry.at) / SETTLE;
    if (entry.from && q < 1) {
      const e = 1 - Math.pow(1 - Math.max(0, q), 3), mix = (x, y) => x + (y - x) * e;
      p = { gaze: [mix(entry.from.gaze[0], p.gaze[0]), mix(entry.from.gaze[1], p.gaze[1])], lid: p.lid,
            lean: [mix(entry.from.lean[0], p.lean[0]), mix(entry.from.lean[1], p.lean[1])], bob: p.bob * e,
            face: mixFace(entry.from.face, p.face, e) };
    }
    return p;
  }

  // A stopped agent keeps its color and shape, faded 55% toward the system's gray (not plain gray).
  const gray = () => (matchMedia("(prefers-color-scheme: dark)").matches ? "#48484a" : "#c7c7cc");
  function faded(color) {
    const hex = (c) => { const m = /^#?([0-9a-f]{6})$/i.exec(c); return m ? [0, 2, 4].map((i) => parseInt(m[1].slice(i, i + 2), 16)) : null; };
    const a = hex(color), b = hex(gray());
    if (!a) return gray();
    return "#" + a.map((v, i) => Math.round(v + (b[i] - v) * 0.55).toString(16).padStart(2, "0")).join("");
  }

  function inner(look, size, t) {
    const key = keyOf(look), entry = live.get(key) || { m: "still", at: -10 };
    if (entry.m === "speaking") {
      return DOT_X.map((x, i) => {
        const h = hop(t, i);
        return `<circle cx="${r1(x * ZOOM)}" cy="${r1(10 - 30 * h)}" r="${r1(DOT_R * ZOOM * (1 + 0.08 * h))}" fill="${look.color}"/>`;
      }).join("");
    }
    const f = frame(look.shape, look.face), k = eyeScale(size);
    const p = currentPose(key, entry, f, k, t);
    let tr = "";
    if (p.lean[0] || p.lean[1]) tr += `translate(${r1(p.lean[0])} ${r1(p.lean[1])})`;
    if (p.bob) tr += `translate(0 100) scale(${(1 + p.bob * 0.5).toFixed(4)} ${(1 - p.bob).toFixed(4)}) translate(0 -100)`;
    const placed = placeEyes(f, k, p.gaze[0], p.gaze[1], 0.06 + 0.94 * p.lid);
    const eyes = placed.map((e, i) => `<path d="${eyePath(e, placed[1 - i] || e, p.face[i] || PLAIN)}" fill="#fff"/>`).join("");
    return `<g${tr ? ` transform="${tr}"` : ""}><path d="${f.d}" fill="${entry.m === "stopped" ? faded(look.color) : look.color}"/>${eyes}</g>`;
  }

  /** One eye's outline: its capsule, stretched by `x.wx` and `x.hy`, with the lids of `x` cut in (eye-local y runs
   *  along its height), then placed by its matrix. `other` tells which side the nose is on. */
  function eyePath([a, b, c, d, tx, ty, w0, h0], other, x) {
    const w = w0 * x.wx, h = h0 * x.hy, r = Math.min(w, h) / 2;
    const nose = Math.sign(a || 1) * (other[4] > tx ? 1 : -1); // local +x toward the other eye: 1
    const pts = [];
    const corners = [[w / 2 - r, h / 2 - r, 0], [-(w / 2 - r), h / 2 - r, 90], [-(w / 2 - r), -(h / 2 - r), 180], [w / 2 - r, -(h / 2 - r), 270]];
    for (const [cx, cy, a0] of corners) {
      for (let j = 0; j <= 8; j++) { const t = ((a0 + j * 90 / 8) * Math.PI) / 180; pts.push([cx + r * Math.cos(t), cy + r * Math.sin(t)]); }
    }
    const min = h * 0.07;
    let dpath = "";
    pts.forEach(([px, py], i) => {
      const u = Math.max(-1, Math.min(1, px / (w / 2)));
      let top = -h / 2 + h * (x.top + x.tilt * nose * u);
      let bot = h / 2 - h * (x.bot + x.arc * (1 - u * u));
      if (bot - top < min) { const m = (top + bot) / 2; top = m - min / 2; bot = m + min / 2; }
      const y = Math.max(top, Math.min(bot, py));
      dpath += `${i ? "L" : "M"}${r1(a * px + c * y + tx)} ${r1(b * px + d * y + ty)}`;
    });
    return dpath + "Z";
  }

  /** `look`: {shape, face, color}. Without a shape (or the tables), a plain disc in the color. */
  function svg(look, size) {
    const color = look.color || "#8E8E93";
    const box = `width="${size}" height="${size}" viewBox="${-HALF} ${-HALF} ${HALF * 2} ${HALF * 2}" overflow="visible" aria-hidden="true"`;
    if (!data || !look.shape) return `<svg class="bloub" ${box}><circle r="100" fill="${color}"/></svg>`;
    const l = { shape: look.shape, face: look.face, color }, key = keyOf(l);
    return `<span class="bloub-mark" style="width:${size}px;height:${size}px">` +
      `<svg class="bloub" ${box} data-bk="${key}" data-size="${size}">${inner(l, size, now())}</svg>` +
      `<span class="bloub-badge" data-bb="${key}" data-size="${size}">${badge(key, size)}</span></span>`;
  }

  // The corner badge is part of the mark, as in the native rows: an orange dot while it waits on
  // you, a small spinner while it works or speaks.
  function badge(key, size) {
    const m = (live.get(key) || {}).m;
    if (m === "asking") {
      const d = Math.max(8, size * 0.32), o = r1(-size * 0.06);
      return `<i class="bloub-ask" style="width:${r1(d)}px;height:${r1(d)}px;right:${o}px;top:${o}px"></i>`;
    }
    if (m === "working" || m === "speaking") {
      const d = Math.max(11, size * 0.5), o = r1(-size * 0.14);
      return `<i class="bloub-spin" style="width:${r1(d)}px;height:${r1(d)}px;right:${o}px;top:${o}px">` +
        `<span class="spinner" style="width:${r1(d - 2)}px;height:${r1(d - 2)}px"></span></i>`;
    }
    return "";
  }

  // One loop at 30 fps redraws the marks of agents that move or are settling; still marks are left
  // alone. It stops when nothing moves.
  let timer = 0;
  function moving(entry, t) {
    return entry.m === "working" || entry.m === "watching" || entry.m === "speaking" || t - entry.at < (entry.cheer ? CHEER + 0.4 : SETTLE);
  }
  function tick() {
    timer = 0;
    const t = now();
    const keys = new Set([...live].filter(([, e]) => moving(e, t)).map(([key]) => key));
    if (!keys.size) return;
    for (const el of document.querySelectorAll("svg.bloub[data-bk]")) {
      const key = el.dataset.bk;
      if (!keys.has(key)) continue;
      const [shape, face, ...rest] = key.split("/");
      el.innerHTML = inner({ shape, face, color: rest.join("/") }, +el.dataset.size, t);
    }
    timer = setTimeout(() => requestAnimationFrame(tick), 1000 / 30 - 4);
  }
  function wake() { if (!timer) timer = setTimeout(() => requestAnimationFrame(tick), 0); }

  /** Members as the app sends them ({shape, face, color, state, pose}): what each one's mark shows. */
  function setMembers(members) {
    const t = now();
    for (const m of members || []) {
      if (!m || !m.shape) continue;
      const key = keyOf({ shape: m.shape, face: m.face, color: m.color });
      const mo = motionOf(m), old = live.get(key);
      if (old && old.m === mo) continue;
      let from = null;
      if (old && old.m !== "speaking") {
        const f = frame(m.shape, m.face);
        from = currentPose(key, old, f, 1, t);
      }
      const cheer = !!old && (old.m === "working" || old.m === "speaking") && (mo === "still" || mo === "asking");
      live.set(key, { m: mo, from, at: old ? t : -10, cheer });
      for (const el of document.querySelectorAll(".bloub-badge[data-bb]")) {
        if (el.dataset.bb === key) el.innerHTML = badge(key, +el.dataset.size);
      }
      if (mo === "stopped" || (old && old.m === "stopped")) {
        // a still mark changes look: redraw it once
        for (const el of document.querySelectorAll("svg.bloub[data-bk]")) {
          if (el.dataset.bk === key) el.innerHTML = inner({ shape: m.shape, face: m.face, color: m.color }, +el.dataset.size, t);
        }
      }
    }
    wake();
  }

  /** For the design page: hold a mark on one eye shape. */
  function _hold(look, name) { live.set(keyOf(look), { m: "still", at: -10, fixed: name }); }
  window.Bloub = { svg, setMembers, _hold, _faces: Object.keys(FACES), _placeEyes: placeEyes, _frame: frame, _fits: fits, _shiftOf: shiftOf, _safeGaze: safeGaze, _rawEyes: rawEyes };
})();
