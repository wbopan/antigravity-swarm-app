// The Memory and Plugins pages. The app hosts this page under its native header and talks to it
// through `window.Page` (init, setTheme, setTab, command, reply) and the `page` message handler:
// {op: "api"} proxies one the runner request, {op: "detail"} tells the header a detail was pushed
// (narrow windows), {op: "copy"} copies text.
(() => {
  "use strict";

  // ---- Icons (stroke 1.8, 24 grid) ---------------------------------------------------------------
  const P = {
    brain: '<path d="M9.5 4.5A2.5 2.5 0 0 0 7 7a2.6 2.6 0 0 0-2.3 3.7A2.7 2.7 0 0 0 5.5 15.5 2.6 2.6 0 0 0 9 18.6a2 2 0 0 0 3 .9V6a2 2 0 0 0-2.5-1.5Z"/><path d="M14.5 4.5A2.5 2.5 0 0 1 17 7a2.6 2.6 0 0 1 2.3 3.7 2.7 2.7 0 0 1-.8 4.8A2.6 2.6 0 0 1 15 18.6a2 2 0 0 1-3 .9"/>',
    puzzle: '<path d="M10 4.5a2 2 0 1 1 4 0V6h3.5a1 1 0 0 1 1 1v3.5H17a2 2 0 1 0 0 4h1.5V18a1 1 0 0 1-1 1H14v-1.5a2 2 0 1 0-4 0V19H6.5a1 1 0 0 1-1-1v-3.5H7a2 2 0 1 0 0-4H5.5V7a1 1 0 0 1 1-1H10Z"/>',
    search: '<circle cx="11" cy="11" r="6.5"/><path d="m20 20-4.4-4.4"/>',
    plus: '<path d="M12 5v14M5 12h14"/>',
    chev: '<path d="m9 6 6 6-6 6"/>',
    chevd: '<path d="m6 9 6 6 6-6"/>',
    clock: '<circle cx="12" cy="12" r="8.5"/><path d="M12 7.5V12l3 2"/>',
    pencil: '<path d="M4 20h4L19 9a2.8 2.8 0 0 0-4-4L4 16Z"/><path d="m13.5 6.5 4 4"/>',
    undo: '<path d="M9 14 4 9l5-5"/><path d="M4 9h10.5a5.5 5.5 0 0 1 0 11H11"/>',
    redo: '<path d="M20 12a8 8 0 1 1-2.3-5.6"/><path d="M20 4v4.5h-4.5"/>',
    doc: '<path d="M7 3.5h6.5L18 8v12.5H7Z"/><path d="M13 3.5V8.5h5"/>',
    folder: '<path d="M3.5 7.5a2 2 0 0 1 2-2H10l2 2h6.5a2 2 0 0 1 2 2v8a2 2 0 0 1-2 2h-13a2 2 0 0 1-2-2Z"/>',
    person: '<circle cx="12" cy="8.5" r="3.5"/><path d="M5 20a7 7 0 0 1 14 0"/>',
    spark: '<path d="M12 3.5 13.8 10 20.5 12l-6.7 2L12 20.5 10.2 14 3.5 12l6.7-2Z"/>',
    check: '<path d="m5 12.5 4.5 4.5L19 7.5"/>',
    warn: '<path d="M12 4 21 19.5H3Z"/><path d="M12 10v4.5M12 17.2v.3"/>',
    more: '<circle cx="6" cy="12" r="1.3"/><circle cx="12" cy="12" r="1.3"/><circle cx="18" cy="12" r="1.3"/>',
    terminal: '<rect x="3.5" y="4.5" width="17" height="15" rx="2.5"/><path d="m7.5 9.5 3 2.5-3 2.5M12.5 15h4"/>',
    book: '<path d="M5 4.5h9.5a2 2 0 0 1 2 2v13H7a2 2 0 0 1-2-2Z"/><path d="M5 17.5a2 2 0 0 1 2-2h9.5"/>',
    chat: '<path d="M5 5.5h14a1.5 1.5 0 0 1 1.5 1.5v8.5A1.5 1.5 0 0 1 19 17h-7l-4.5 3.5V17H5a1.5 1.5 0 0 1-1.5-1.5V7A1.5 1.5 0 0 1 5 5.5Z"/>',
    minus: '<path d="M5 12h14"/>',
    trash: '<path d="M5 7h14M10 7V5h4v2M7 7l1 12.5h8L17 7"/>',
    copy: '<rect x="8" y="8" width="11.5" height="11.5" rx="2"/><path d="M5 15.5V6a1.5 1.5 0 0 1 1.5-1.5H16"/>',
    x: '<path d="m7 7 10 10M17 7 7 17"/>',
    bolt: '<path d="M13 3.5 5.5 13.5H12l-1 7 7.5-10H12Z"/>',
  };
  const ic = (name, size = 16, color = "currentColor", sw = 1.8) =>
    `<svg aria-hidden="true" width="${size}" height="${size}" viewBox="0 0 24 24" fill="none" stroke="${color}" stroke-width="${sw}" stroke-linecap="round" stroke-linejoin="round">${P[name]}</svg>`;

  const esc = (s) => String(s ?? "").replace(/[&<>"']/g, (c) => ({ "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;" }[c]));
  const $ = (sel, root = document) => root.querySelector(sel);
  const listEl = $("#list");
  const detailEl = $("#detail");

  // ---- State ------------------------------------------------------------------------------------
  const S = {
    page: "memory",
    tab: "activity",
    platform: "ios",
    narrow: false,
    pushed: false,
    launch: {},
    // memory
    changes: null, stamps: null, files: null, memError: null,
    filter: "all", query: "", searching: false,
    change: null, file: null, openFolders: new Set(), editing: null, mdEdit: false, showHistory: false,
    fileHistory: {}, newFile: null,
    // instructions
    global: null, rules: null, ruleMax: 0, rule: null, ruleBodies: {}, insError: null, newRule: null, saveState: "",
    // plugins
    plugins: null, plugError: null, plugin: null, details: {}, calls: {}, callTool: null, openCall: null, checking: new Set(),
  };

  // ---- Bridge -----------------------------------------------------------------------------------
  const pending = new Map();
  let seq = 0;
  const post = (msg) => {
    try { window.webkit.messageHandlers.page.postMessage(msg); } catch (_) { /* opened outside the app */ }
  };
  function api(method, path, body) {
    const id = ++seq;
    return new Promise((resolve, reject) => {
      pending.set(id, { resolve, reject });
      post({ op: "api", id, method, path, body: body === undefined ? null : body });
    });
  }
  const get = (path) => api("GET", path);

  function reply(id, status, text) {
    const p = pending.get(id);
    if (!p) return;
    pending.delete(id);
    let data = null;
    try { data = text ? JSON.parse(text) : null; } catch (_) { data = text; }
    if (status >= 200 && status < 300) p.resolve(data);
    else {
      const e = new Error((data && data.error) || (typeof data === "string" && data) || `HTTP ${status}`);
      e.status = status;
      p.reject(e);
    }
  }

  // ---- Time and numbers -------------------------------------------------------------------------
  const MON = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"];
  const DAY = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"];
  const pad = (n) => String(n).padStart(2, "0");
  const startOfDay = (d) => new Date(d.getFullYear(), d.getMonth(), d.getDate());
  const daysAgo = (d) => Math.round((startOfDay(new Date()) - startOfDay(d)) / 86400000);
  const hm = (d) => `${pad(d.getHours())}:${pad(d.getMinutes())}`;
  const md = (d) => `${MON[d.getMonth()]} ${d.getDate()}`;
  const toDate = (v) => (typeof v === "number" ? new Date(v * 1000) : new Date(v));
  function short(v) {   // "14:02", "Yesterday", "Nov 26"
    if (v == null) return "";
    const d = toDate(v), n = daysAgo(d);
    return n === 0 ? hm(d) : n === 1 ? "Yesterday" : md(d);
  }
  function long(v) {    // "Today at 14:02", "Yesterday at 9:15", "Nov 26 at 9:15"
    const d = toDate(v), n = daysAgo(d);
    return `${n === 0 ? "Today" : n === 1 ? "Yesterday" : md(d)} at ${hm(d)}`;
  }
  function dayLabel(d) {
    const n = daysAgo(d);
    return n === 0 ? "Today" : n === 1 ? "Yesterday" : `${DAY[d.getDay()]}, ${md(d)}`;
  }
  const kfmt = (n) => (n == null ? "" : n >= 1000 ? `${(n / 1000).toFixed(n >= 10000 ? 0 : 1)}K` : String(n));
  const secs = (s) => (s == null ? "" : s < 10 ? `${s.toFixed(1)} s` : `${Math.round(s)} s`);
  const tokensOf = (bytes) => Math.round(bytes / 4);
  const utf8 = (s) => new TextEncoder().encode(s || "").length;

  // ---- Writers ----------------------------------------------------------------------------------
  const WRITERS = {
    sidecar: { key: "agent", name: "Memory agent", color: "#af52de", icon: "spark" },
    agentix: { key: "you", name: "You", color: "#007aff", icon: "person" },
    claude: { key: "claude", name: "claude.ai", color: "#d97757", icon: "chat" },
    "claude-ai": { key: "claude", name: "claude.ai", color: "#d97757", icon: "chat" },
    mcp: { key: "chat", name: "Agent", color: "#34c759", icon: "chat" },
    "claude-code": { key: "claude", name: "Claude Code", color: "#d97757", icon: "terminal" },
  };
  // Commits made straight in the repo ("SPEC: …", syncs) have no known surface: they read as Other.
  const writer = (surface) => WRITERS[surface] || { key: "other", name: "Other", color: "#8e8e93", icon: "doc" };
  const avatar = (w, size) =>
    `<span class="av" style="width:${size}px;height:${size}px;background:${w.color}">${ic(w.icon, Math.round(size * 0.55), "#fff", 2)}</span>`;

  // ---- Memory model -----------------------------------------------------------------------------
  function parseChange(c) {
    const m = /^([\w-]+):\s*(\S*)/.exec(c.message || "");
    const surface = m && WRITERS[m[1]] ? m[1] : "";
    const f = (c.files || [])[0] || { path: "", status: "", patch: "" };
    const ops = ["write", "edit", "delete", "append", "revert", "create"];
    const op = surface && ops.includes(m[2]) ? m[2] : f.status === "added" ? "write" : f.status === "removed" ? "delete" : "edit";
    return { ...c, surface, w: writer(surface), op, path: f.path, at: new Date(c.date) };
  }
  function prettyName(path) {
    const base = (path.split("/").pop() || path).replace(/\.md$/, "");
    const words = base.replace(/[-_]+/g, " ").trim();
    return words ? words[0].toUpperCase() + words.slice(1) : base;
  }
  function frontmatter(text) {
    const lines = (text || "").split("\n");
    const out = { front: [], body: lines, fields: {} };
    if (lines[0] === "---") {
      const end = lines.indexOf("---", 1);
      if (end > 0) {
        out.front = lines.slice(1, end);
        out.body = lines.slice(end + 1);
        for (const l of out.front) {
          const k = /^([\w-]+):\s*(.*)$/.exec(l);
          if (k) out.fields[k[1]] = k[2].replace(/^"|"$/g, "");
        }
      }
    }
    return out;
  }
  const joinDoc = (d) => (d.front.length ? ["---", ...d.front, "---", ...d.body] : d.body).join("\n");
  function fact(line) {   // "- [stated] text" → {tag, text}
    let s = line.replace(/^- /, "");
    let tag = "";
    const m = /^\[([^\]]+)\]\s*/.exec(s);
    if (m) { tag = m[1]; s = s.slice(m[0].length); }
    return { tag, text: s };
  }
  const plain = (line) => (line.startsWith("- ") ? fact(line).text : line.replace(/^#+\s*/, ""));
  function patchLines(patch) {
    return (patch || "").split("\n").filter((l) => l && !l.startsWith("\\ No newline") && !l.startsWith("+++") && !l.startsWith("---"));
  }
  function gist(c) {
    const f = (c.files || [])[0];
    if (!f) return "";
    if (f.status === "added") {
      const file = fileAt(f.path);
      const desc = file ? frontmatter(file.content).fields.description : "";
      return `New file${desc ? ": " + desc : ""}`;
    }
    if (f.status === "removed") return "Deleted the file";
    const lines = patchLines(f.patch);
    const pick = (mark) => {
      const ch = lines.filter((l) => l[0] === mark && l.length > 3);
      return ch.find((l) => l.slice(1).startsWith("- ")) || ch.find((l) => !l.slice(1).startsWith("#") && !/^[\w-]+:/.test(l.slice(1))) || ch[0];
    };
    const add = pick("+"), del = pick("-");
    const verb = c.op === "revert" ? "Reverted" : add && del ? "Edited" : add ? "Added" : del ? "Removed" : "Edited";
    const line = add || del;
    return line ? `${verb}: ${plain(line.slice(1))}` : verb;
  }
  const fileAt = (path) => (S.files || []).find((f) => f.path === path);
  const lastChange = (path) => (S.changes || []).find((c) => c.path === path);
  function addedToday(path) {   // fact lines a change added today
    const out = new Set();
    for (const c of S.changes || []) {
      if (daysAgo(c.at) !== 0) continue;
      for (const f of c.files || []) if (f.path === path) for (const l of patchLines(f.patch)) if (l[0] === "+") out.add(l.slice(1));
    }
    return out;
  }

  async function loadMemory() {
    try {
      const [h, f, a] = await Promise.all([
        get("/v1/memory/history?limit=100"),
        get("/v1/memory/files"),
        get("/v1/memory/activity").catch(() => null),
      ]);
      S.files = (f.files || []).filter((x) => x.path.endsWith(".md") && x.path !== "SPEC.md" && x.path !== "README.md");
      S.changes = (h.changes || []).map(parseChange);
      S.stamps = a ? (a.commits || []).map((s) => ({ at: new Date(s.date), w: writer(s.surface) })) : S.changes.map((c) => ({ at: c.at, w: c.w }));
      S.memError = null;
      if (S.change) S.change = S.changes.find((c) => c.sha === S.change.sha) || S.change;
    } catch (e) {
      S.memError = e.message;
    }
    render();
  }

  async function reloadHistory() {
    try {
      const h = await get("/v1/memory/history?limit=100");
      S.changes = (h.changes || []).map(parseChange);
      S.fileHistory = {};
    } catch (_) { /* keep the old list */ }
  }

  function applyFile(path, file) {
    S.files = (S.files || []).filter((f) => f.path !== path);
    if (file) S.files.push(file);
    S.files.sort((a, b) => a.path.localeCompare(b.path));
  }

  async function writeFile(path, content, version) {
    try {
      const r = await api("POST", "/v1/memory/write", { path, content, if_version: version });
      applyFile(path, r && r.file);
      await reloadHistory();
      render();
      return true;
    } catch (e) {
      if (e.status === 409) {
        try { S.files = ((await get("/v1/memory/files")).files || []).filter((x) => x.path.endsWith(".md")); } catch (_) { /* ignore */ }
        toast("This file changed since it was opened. It has been reloaded.");
      } else toast(e.message);
      render();
      return false;
    }
  }

  async function revert(c) {
    try {
      const r = await api("POST", "/v1/memory/revert", { path: c.path, parent: c.parent });
      applyFile(c.path, r && r.file);
      await reloadHistory();
      S.change = S.changes[0] && S.changes[0].path === c.path ? S.changes[0] : S.change;
      toast(`Reverted ${prettyName(c.path)}`);
    } catch (e) { toast(e.message); }
    render();
  }

  async function fileHistory(path) {
    if (S.fileHistory[path]) return;
    S.fileHistory[path] = (S.changes || []).filter((c) => c.path === path);
    try {
      const h = await get(`/v1/memory/history?limit=30&path=${encodeURIComponent(path)}`);
      S.fileHistory[path] = (h.changes || []).map(parseChange);
      render();
    } catch (_) { /* the loaded changes stay */ }
  }

  // ---- Instructions model -----------------------------------------------------------------------
  const RULE_COLORS = ["#007aff", "#5ac8fa", "#34c759", "#ff9500", "#af52de", "#ff2d55", "#5856d6", "#a2845e"];
  const BUDGET = 20000;
  const rulePath = (name) => "/v1/rules/" + encodeURIComponent(name);
  const ruleTitle = (name) => name.replace(/\.md$/i, "");

  async function loadInstructions() {
    try {
      const [g, r] = await Promise.all([get("/v1/instructions").catch(() => ({ text: "" })), get("/v1/rules")]);
      S.global = g.text || "";
      S.rules = r.rules || [];
      S.ruleMax = r.max || 0;
      S.insError = null;
    } catch (e) { S.insError = e.message; }
    render();
  }

  async function openRule(name) {
    S.rule = name;
    S.saveState = "";
    if (name !== "AGENTS.md" && S.ruleBodies[name] == null) {
      render();
      try { S.ruleBodies[name] = (await get(rulePath(name))).body || ""; } catch (e) { toast(e.message); }
    }
    render();
    pushDetail(name === "AGENTS.md" ? "AGENTS.md" : ruleTitle(name));
  }

  let saveTimer = null;
  function scheduleSave(name, text) {
    S.saveState = "editing";
    updateFoot();
    clearTimeout(saveTimer);
    saveTimer = setTimeout(() => saveRule(name, text), 700);
  }
  async function saveRule(name, text) {
    S.saveState = "saving";
    updateFoot();
    try {
      if (name === "AGENTS.md") {
        const r = await api("POST", "/v1/instructions", { text });
        S.global = r.text ?? text;
      } else {
        const r = await api("POST", rulePath(name), { body: text });
        S.ruleBodies[name] = text;
        S.rules = S.rules.map((x) => (x.name === name ? { ...x, ...r, body: undefined } : x));
      }
      S.saveState = "saved";
    } catch (e) { S.saveState = "error:" + e.message; }
    updateFoot();
    renderList();
  }
  async function toggleRule(name) {
    const r = S.rules.find((x) => x.name === name);
    if (!r) return;
    const trigger = r.trigger === "always_on" ? "" : "always_on";
    r.trigger = trigger;
    render();
    try {
      const f = await api("POST", rulePath(name), { trigger });
      S.rules = S.rules.map((x) => (x.name === name ? { ...x, ...f, body: undefined } : x));
    } catch (e) { toast(e.message); await loadInstructions(); }
    render();
  }
  async function createRule(name) {
    name = name.trim();
    if (!name) return;
    if (!/\.md$/i.test(name)) name += ".md";
    try {
      const f = await api("POST", rulePath(name), { body: "", trigger: "always_on", create: true });
      S.rules = [...S.rules.filter((x) => x.name !== f.name), { ...f, body: undefined }].sort((a, b) => a.name.localeCompare(b.name));
      S.ruleBodies[f.name] = "";
      S.newRule = null;
      openRule(f.name);
    } catch (e) { toast(e.message); }
  }
  async function deleteRule(name) {
    try {
      const r = await api("DELETE", rulePath(name));
      S.rules = r.rules || S.rules.filter((x) => x.name !== name);
      if (S.rule === name) { S.rule = null; popDetail(); }
    } catch (e) { toast(e.message); }
    render();
  }

  // ---- Plugins model ----------------------------------------------------------------------------
  const pluginPath = (name) => "/v1/plugins/" + encodeURIComponent(name);
  const failing = (p) => p.enabled && p.check && !p.check.ok;
  async function loadPlugins() {
    try {
      S.plugins = (await get("/v1/plugins/overview")).plugins || [];
      S.plugError = null;
    } catch (e) { S.plugError = e.message; }
    render();
    if (S.plugin) loadPlugin(S.plugin, true);
  }
  async function loadPlugin(name, quiet) {
    try {
      const [d, c] = await Promise.all([get(`${pluginPath(name)}?days=7`), loadCalls(name, S.callTool, true)]);
      S.details[name] = d;
      if (c) S.calls[name] = c;
    } catch (e) { if (!quiet) toast(e.message); }
    render();
  }
  async function loadCalls(name, tool, noRender) {
    try {
      const q = `?limit=30${tool ? "&tool=" + encodeURIComponent(tool) : ""}`;
      const calls = (await get(`${pluginPath(name)}/calls${q}`)).calls || [];
      if (noRender) return calls;
      S.calls[name] = calls;
      render();
    } catch (e) { if (!noRender) toast(e.message); }
    return null;
  }
  async function runCheck(name) {
    S.checking.add(name);
    render();
    try {
      const r = await api("POST", `${pluginPath(name)}/check`, {});
      const p = (S.plugins || []).find((x) => x.name === name);
      if (p && r && r.check) p.check = r.check;
      const d = S.details[name];
      if (d && r && r.check) { d.check = r.check; d.checks = [...(d.checks || []), r.check]; }
    } catch (e) { toast(e.message); }
    S.checking.delete(name);
    render();
  }
  async function setEnabled(name, on) {
    const p = (S.plugins || []).find((x) => x.name === name);
    if (p) p.enabled = on;
    if (S.details[name]) S.details[name].enabled = on;
    render();
    try { await api("POST", pluginPath(name), { enabled: on }); } catch (e) { toast(e.message); }
    loadPlugins();
  }

  // ---- Small UI helpers -------------------------------------------------------------------------
  let toastTimer = null;
  function toast(text) {
    let t = $(".toast");
    if (!t) { t = document.createElement("div"); t.className = "toast"; document.body.appendChild(t); }
    t.textContent = text;
    t.hidden = false;
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { t.hidden = true; }, 3200);
  }
  function confirmDlg(title, message, action, danger, go) {
    const el = document.createElement("div");
    el.className = "confirm";
    el.innerHTML = `<div class="dlg" role="alertdialog"><b>${esc(title)}</b>${message ? `<p>${esc(message)}</p>` : ""}<div class="row"><button data-x>Cancel</button><button class="go${danger ? " danger" : ""}" data-go>${esc(action)}</button></div></div>`;
    el.addEventListener("click", (e) => {
      if (e.target.closest("[data-go]")) { el.remove(); go(); } else if (e.target === el || e.target.closest("[data-x]")) el.remove();
    });
    document.body.appendChild(el);
    $("[data-go]", el).focus();
  }
  function menu(anchor, items) {
    closeMenu();
    const el = document.createElement("div");
    el.className = "menu";
    el.innerHTML = items.map((it, i) => (it === "-" ? "<hr>" : `<button data-i="${i}" class="${it.danger ? "danger" : ""}">${it.icon ? ic(it.icon, 14) : ""}${esc(it.label)}</button>`)).join("");
    document.body.appendChild(el);
    const r = anchor.getBoundingClientRect();
    const w = el.offsetWidth;
    el.style.top = `${r.bottom + 6}px`;
    el.style.left = `${Math.max(8, Math.min(window.innerWidth - w - 8, r.right - w))}px`;
    el.addEventListener("click", (e) => {
      const b = e.target.closest("[data-i]");
      if (!b) return;
      closeMenu();
      items[+b.dataset.i].run();
    });
    setTimeout(() => document.addEventListener("click", closeMenu, { once: true }), 0);
  }
  const closeMenu = () => { const m = $(".menu"); if (m) m.remove(); };
  const rbtn = (icon, label, act, on) => `<button class="rbtn${on ? " on" : ""}" aria-label="${esc(label)}" title="${esc(label)}" data-act="${act}">${ic(icon, 16)}</button>`;
  const empty = (title, sub) => `<div class="empty"><span class="big">${esc(title)}</span>${sub ? `<span>${esc(sub)}</span>` : ""}</div>`;
  // Page transitions (DESIGN.md): the spinner shows only after --t-wait, and what replaces it fades in.
  const LOADING = `<div class="empty waits">`;
  const loading = () => `${LOADING}<div class="spinner"></div></div>`;
  function put(el, html) {
    const was = !!el.firstElementChild && el.firstElementChild.classList.contains("waits");
    const is = html.startsWith(LOADING);
    if (was && is) return; // still loading: the spinner's wait is not started again
    keepFocus(() => { el.innerHTML = html; });
    if (was) {
      el.classList.remove("arrive");
      void el.offsetWidth;
      el.classList.add("arrive");
    }
  }

  function pushDetail(title) {
    if (!S.narrow) return;
    S.pushed = true;
    document.body.classList.add("pushed");
    detailEl.querySelector(".scroll")?.scrollTo(0, 0);
    post({ op: "detail", title });
  }
  function popDetail() {
    S.pushed = false;
    document.body.classList.remove("pushed");
    post({ op: "detail", title: null });
    S.editing = null;
    S.mdEdit = false;
  }

  // ---- Render: Memory activity ------------------------------------------------------------------
  function visibleChanges() {
    const q = S.query.trim().toLowerCase();
    return (S.changes || []).filter((c) => {
      if (S.filter !== "all" && c.w.name !== S.filter) return false;
      if (!q) return true;
      return c.path.toLowerCase().includes(q) || (c.files || []).some((f) => (f.patch || "").toLowerCase().includes(q));
    });
  }
  function summaryCard() {
    const stamps = S.stamps || [];
    const today = stamps.filter((s) => daysAgo(s.at) === 0);
    const by = new Map();
    for (const s of today) by.set(s.w.name, { w: s.w, n: (by.get(s.w.name)?.n || 0) + 1 });
    const chips = [...by.values()].sort((a, b) => b.n - a.n).map((x) => `<span class="chip ${x.w.key}">${esc(x.w.name)} ${x.n}</span>`).join("");
    const counts = Array.from({ length: 14 }, (_, i) => stamps.filter((s) => daysAgo(s.at) === 13 - i).length);
    const max = Math.max(1, ...counts);
    const h = S.narrow ? 52 : 64, w = S.narrow ? 140 : 168;
    const bars = counts.map((n, i) => `<span class="${i === 13 ? "today" : ""}" style="height:${Math.max(2, Math.round((h * n) / max))}px"></span>`).join("");
    const first = new Date(Date.now() - 13 * 86400000);
    const barsHtml = `<div style="flex:none;width:${w}px"><div class="bars" style="height:${h}px" role="img" aria-label="Changes in the last 14 days">${bars}</div>${S.narrow ? "" : `<div class="bars-axis"><span>${md(first)}</span><span>Today</span></div>`}</div>`;
    const big = `<div class="sum-big"><b>${today.length}</b><span>${today.length === 1 ? "change" : "changes"}</span></div>`;
    if (S.narrow) {
      return `<div class="sum-card"><div style="display:flex;justify-content:space-between;align-items:flex-end;gap:12px"><div class="left" style="gap:6px"><span class="sum-label">Today</span>${big}</div>${barsHtml}</div>${chips ? `<div class="chips">${chips}</div>` : ""}</div>`;
    }
    return `<div class="sum-card"><div class="left"><span class="sum-label">Today</span>${big}${chips ? `<div class="chips">${chips}</div>` : ""}</div>${barsHtml}</div>`;
  }
  function renderActivity() {
    if (!S.changes) return S.memError ? empty("Memory Unavailable", S.memError) : loading();
    const writers = new Map();
    for (const c of S.changes) writers.set(c.w.name, (writers.get(c.w.name) || 0) + 1);
    const pills = ["all", ...[...writers.entries()].sort((a, b) => b[1] - a[1]).map((x) => x[0])]
      .map((k) => `<button class="pill${S.filter === k ? " on" : ""}" data-act="filter" data-v="${esc(k)}">${k === "all" ? "All" : esc(k)}</button>`).join("");
    const rows = visibleChanges();
    let groups = "", cur = null, buf = [];
    const flush = () => { if (cur) groups += `<div class="group-h">${esc(cur)}</div><div class="mrows grp">${buf.join("")}</div>`; buf = []; };
    for (const c of rows) {
      const label = dayLabel(c.at);
      if (label !== cur) { flush(); cur = label; }
      const on = S.change && S.change.sha === c.sha && !S.narrow;
      buf.push(`<div class="mrow${on ? " on" : ""}" data-act="change" data-v="${c.sha}">${avatar(c.w, S.narrow ? 32 : 26)}<div class="body"><div class="top"><span class="t">${esc(prettyName(c.path))}</span><span class="time">${hm(c.at)}</span></div><div class="pre">${esc(gist(c))}</div></div></div>`);
    }
    flush();
    const search = S.searching ? `<label class="search">${ic("search", 14)}<input id="q" type="search" placeholder="Search changes" value="${esc(S.query)}" autocomplete="off" autocapitalize="off" spellcheck="false"></label>` : "";
    return `<div class="list-inner">${search}${summaryCard()}<div class="pills">${pills}</div><div>${groups || `<div class="empty" style="padding:40px 0">No Changes</div>`}</div></div>`;
  }

  function diffHtml(f) {
    const lines = patchLines(f.patch);
    let body = "";
    if (!lines.length) body = `<div class="dnote">${f.status === "removed" ? "File deleted" : "No text changes"}</div>`;
    else {
      let first = true;
      for (const l of lines) {
        if (l.startsWith("@@")) { if (!first) body += `<div class="dgap"></div>`; continue; }
        first = false;
        const mark = l[0], raw = l.slice(1);
        const kind = mark === "+" ? "add" : mark === "-" ? "del" : "ctx";
        const head = raw.trim().startsWith("#");
        if (kind === "ctx" && !raw.trim()) continue;
        body += `<div class="dl ${kind}${head ? " h" : ""}"><span class="s">${mark === "+" ? "+" : mark === "-" ? "−" : ""}</span><span class="x sel-text">${esc(plain(raw))}</span></div>`;
      }
    }
    return `<div class="box diff"><div class="ph">${esc(f.path)}</div>${body}</div>`;
  }
  function histRows(list, currentSha, act) {
    return list.map((c) => `<div class="hrow${c.sha === currentSha ? " on" : ""}" data-act="${act}" data-v="${c.sha}" data-path="${esc(c.path)}">${avatar(c.w, S.narrow ? 28 : 20)}<span class="t">${esc(gist(c))}</span><span class="d">${esc(short(c.at))}</span></div>`).join("");
  }
  function renderChange() {
    const c = S.change;
    if (!c) return empty("No Change Selected");
    fileHistory(c.path);
    const earlier = (S.fileHistory[c.path] || []).filter((x) => x.sha !== c.sha);
    const exists = !!fileAt(c.path);
    return `<div class="pane-head">${ic("doc", 16, "var(--ink3)")}<span class="title">${esc(prettyName(c.path))}</span>${rbtn("clock", "File history", "scroll-history")}${rbtn("more", "More", "change-more")}</div>
<div class="scroll"><div class="pane-body">
<div class="who">${avatar(c.w, S.narrow ? 40 : 30)}<div style="display:flex;flex-direction:column;gap:1px"><span class="n">${esc(c.w.name)}</span><span class="d">${esc(long(c.at))}</span></div></div>
${(c.files || []).map(diffHtml).join("")}
<div class="actions"><button class="pbtn red" data-act="revert" ${c.parent ? "" : "disabled"}>${ic("undo", 13, "currentColor", 2)}Revert</button>${exists ? `<button class="pbtn" data-act="edit-file" data-v="${esc(c.path)}">${ic("pencil", 13, "currentColor", 2)}Edit</button><button class="pbtn" data-act="open-file" data-v="${esc(c.path)}">${ic("doc", 13, "currentColor", 2)}Open File</button>` : ""}</div>
${earlier.length ? `<div id="history"><div class="hist-h">Earlier in this file</div><div class="grp">${histRows(earlier.slice(0, 12), "", "change")}</div></div>` : ""}
</div></div>`;
  }

  // ---- Render: Memory wiki ----------------------------------------------------------------------
  function fileRow(f, indent) {
    const fm = frontmatter(f.content);
    const last = lastChange(f.path);
    const isNew = last && daysAgo(last.at) === 0;
    const on = S.file === f.path && !S.narrow;
    return `<div class="frow${on ? " on" : ""}" data-act="file" data-v="${esc(f.path)}" style="${indent && !S.narrow ? "padding-left:30px" : ""}"><span class="dot${isNew ? " new" : ""}"${isNew ? ' aria-label="Changed today"' : ""}></span>${ic("doc", 15, "var(--ink3)")}<div class="body"><span class="n">${esc(prettyName(f.path))}</span>${fm.fields.description ? `<span class="s">${esc(fm.fields.description)}</span>` : ""}</div><span class="time">${last ? esc(short(last.at)) : ""}</span>${ic("chev", 13, "var(--chev)", 2.2).replace("<svg", '<svg class="chev"')}</div>`;
  }
  function renderWiki() {
    if (!S.files) return S.memError ? empty("Memory Unavailable", S.memError) : loading();
    const q = S.query.trim().toLowerCase();
    const shown = S.files.filter((f) => !q || f.path.toLowerCase().includes(q) || f.content.toLowerCase().includes(q));
    const top = shown.filter((f) => !f.path.includes("/"));
    const folders = new Map();
    for (const f of shown) if (f.path.includes("/")) {
      const k = f.path.slice(0, f.path.indexOf("/"));
      if (!folders.has(k)) folders.set(k, []);
      folders.get(k).push(f);
    }
    let html = top.map((f) => fileRow(f, false)).join("");
    for (const [k, list] of [...folders.entries()].sort()) {
      const open = q || S.openFolders.has(k);
      html += `<div class="folder" data-act="folder" data-v="${esc(k)}">${ic(open ? "chevd" : "chev", 12, "var(--ink3)", 2.2)}${ic("folder", 16, "var(--blue)")}<span class="n">${esc(prettyName(k))}</span><span class="c">${list.length}</span></div>`;
      if (open) html += list.map((f) => fileRow(f, true)).join("");
    }
    const newRow = S.newFile != null ? `<div class="newrow"><input id="newfile" placeholder="topics/name.md" value="${esc(S.newFile)}" autocapitalize="off" autocomplete="off" spellcheck="false"><button class="pbtn small primary" data-act="create-file">Create</button><button class="pbtn small" data-act="cancel-new">Cancel</button></div>` : "";
    return `<div class="list-inner" style="gap:2px">
<label class="search" style="margin-bottom:8px">${ic("search", 14)}<input id="q" type="search" placeholder="Search ${S.files.length} files" value="${esc(S.query)}" autocomplete="off" autocapitalize="off" spellcheck="false"></label>
${newRow}<div class="wiki-list grp">${html || `<div class="empty" style="padding:40px 0">No Files</div>`}</div></div>`;
  }

  function blocks(body) {
    const out = [{ title: "", lines: [] }];
    body.forEach((l, i) => {
      const t = l.trim();
      if (t.startsWith("#")) out.push({ title: t.replace(/^#+\s*/, ""), lines: [] });
      else if (t) out[out.length - 1].lines.push(i);
    });
    return out.filter((b) => b.lines.length);
  }
  const TAGS = ["stated", "inferred", "observed"];
  function factRow(f, doc, i, fresh) {
    const line = doc.body[i];
    if (S.editing && S.editing.path === f.path && S.editing.line === i) return editRow(S.editing);
    if (!line.startsWith("- ")) return `<div class="fact"><div class="body"><span class="t plain sel-text">${esc(line)}</span></div></div>`;
    const x = fact(line);
    const chips = (x.tag ? `<span class="chip grey">${esc(x.tag)}</span>` : "") + (fresh.has(line) ? `<span class="chip agent">New today</span>` : "");
    return `<div class="fact" data-act="edit-fact" data-v="${i}"><div class="body"><span class="t sel-text">${esc(x.text)}</span>${chips ? `<div class="chips">${chips}</div>` : ""}</div><div class="acts"><button aria-label="Edit" data-act="edit-fact" data-v="${i}">${ic("pencil", 14)}</button><button aria-label="Delete" data-act="del-fact" data-v="${i}">${ic("minus", 14)}</button></div></div>`;
  }
  function editRow(e) {
    const tags = [...new Set([...TAGS, e.tag].filter(Boolean))];
    return `<div class="fact editing"><div class="editbox"><textarea id="factedit" rows="2" placeholder="Fact">${esc(e.text)}</textarea></div>
<div class="edit-row"><div class="tags">${tags.map((t) => `<button class="${t === e.tag ? "on" : ""}" data-act="fact-tag" data-v="${esc(t)}">${esc(t)}</button>`).join("")}</div><button class="pbtn small" data-act="fact-cancel">Cancel</button><button class="pbtn small primary" data-act="fact-save">Save</button></div></div>`;
  }
  function renderFile() {
    const f = S.file && fileAt(S.file);
    if (!f) return empty(S.file ? "File Deleted" : "No File Selected");
    const doc = frontmatter(f.content);
    const last = lastChange(f.path);
    const head = `<div class="pane-head"><span class="path">${esc(f.path)}</span>${rbtn("clock", "File history", "toggle-history", S.showHistory)}${rbtn("terminal", "Edit as Markdown", "md-edit", S.mdEdit)}${rbtn("more", "More", "file-more")}</div>`;
    if (S.mdEdit) {
      return `${head}<div class="mdedit"><textarea id="mdtext" spellcheck="false" autocapitalize="off">${esc(f.content)}</textarea></div>
<div class="pane-foot"><span>${esc(f.path)}</span><span style="gap:8px"><button class="pbtn small" data-act="md-cancel">Cancel</button><button class="pbtn small primary" data-act="md-save">Save</button></span></div>`;
    }
    const facts = doc.body.filter((l) => l.startsWith("- ")).length;
    const fresh = addedToday(f.path);
    const bl = blocks(doc.body);
    let sections = bl.map((b) => `${b.title ? `<div class="sec-h">${esc(b.title)}</div>` : ""}<div class="box">${b.lines.map((i) => factRow(f, doc, i, fresh)).join("")}</div>`).join("");
    if (S.editing && S.editing.path === f.path && S.editing.line == null) sections += `<div class="box">${editRow(S.editing)}</div>`;
    const hist = S.showHistory ? (fileHistory(f.path), S.fileHistory[f.path] || []) : [];
    return `${head}<div class="scroll"><div class="pane-body" style="padding:18px 16px;gap:12px">
<div class="doc-title"><span class="t">${esc(prettyName(f.path))}</span>${doc.fields.description ? `<span class="s sel-text">${esc(doc.fields.description)}</span>` : ""}</div>
<div class="doc-meta"><span class="num">${facts} ${facts === 1 ? "fact" : "facts"}</span>${last ? `<span>${avatar(last.w, 16)}Updated ${esc(short(last.at))}</span>` : ""}</div>
${sections}
<button class="link" data-act="add-fact" style="align-self:flex-start">${ic("plus", 15, "var(--blue)", 2.2)}Add Fact</button>
${S.showHistory && hist.length ? `<div id="history"><div class="hist-h">History</div><div class="grp">${histRows(hist.slice(0, 20), "", "goto-change")}</div></div>` : ""}
</div></div>`;
  }

  function saveFact() {
    const e = S.editing;
    const f = e && fileAt(e.path);
    if (!f) return;
    const text = ($("#factedit")?.value || "").replace(/\s*\n\s*/g, " ").trim();
    if (!text) return;
    const line = `- ${e.tag ? `[${e.tag}] ` : ""}${text}`;
    const doc = frontmatter(f.content);
    if (e.line != null) doc.body[e.line] = line;
    else {
      const idx = doc.body.map((l, i) => (l.startsWith("- ") ? i : -1)).filter((i) => i >= 0);
      if (idx.length) doc.body.splice(idx[idx.length - 1] + 1, 0, line);
      else { while (doc.body.length && doc.body[doc.body.length - 1] === "") doc.body.pop(); doc.body.push("", line, ""); }
    }
    S.editing = null;
    writeFile(f.path, joinDoc(doc), f.sha);
  }

  // ---- Render: Instructions ---------------------------------------------------------------------
  function renderInstructions() {
    if (S.rules == null) return S.insError ? empty("Instructions Unavailable", S.insError) : loading();
    const on = S.rules.filter((r) => r.trigger === "always_on");
    const parts = [{ name: "AGENTS.md", t: tokensOf(utf8(S.global)) }, ...on.map((r) => ({ name: ruleTitle(r.name), t: tokensOf(r.size) }))].filter((p) => p.t > 0);
    const used = parts.reduce((a, p) => a + p.t, 0);
    const meter = parts.map((p, i) => `<span style="width:${Math.min(100, (p.t / BUDGET) * 100).toFixed(2)}%;background:${RULE_COLORS[i % RULE_COLORS.length]}"></span>`).join("");
    const legend = parts.map((p, i) => `<span><i style="background:${RULE_COLORS[i % RULE_COLORS.length]}"></i>${esc(p.name)}</span>`).join("");
    const budget = `<div class="sum-card" style="flex-direction:column;align-items:stretch;gap:10px"><span class="sum-label">Loaded in every conversation</span><div class="sum-big"><b>${kfmt(used)}</b><span>of ${kfmt(BUDGET)} tokens</span></div><div class="meter">${meter}</div>${legend ? `<div class="legend">${legend}</div>` : ""}</div>`;
    const g = tokensOf(utf8(S.global));
    const chev = ic("chev", 12, "var(--ink4)", 2);
    const sel = (n) => (S.rule === n && !S.narrow ? " on" : "");
    const rows = S.rules.map((r) => {
      const isOn = r.trigger === "always_on";
      return `<div class="irow${sel(r.name)}" data-act="rule" data-v="${esc(r.name)}">${ic("doc", 16, "var(--ink3)")}<div class="body"><span class="n">${esc(r.name)}</span><span class="s num">${isOn ? "Always on" : "Off"}, ${kfmt(tokensOf(r.size))} tokens</span></div><span class="sw${isOn ? " on" : ""}" role="switch" aria-checked="${isOn}" aria-label="Always on" data-act="toggle-rule" data-v="${esc(r.name)}"></span></div>`;
    }).join("");
    const newRow = S.newRule != null ? `<div class="newrow" style="padding:4px 0"><input id="newrule" placeholder="name.md" value="${esc(S.newRule)}" autocapitalize="off" autocomplete="off" spellcheck="false"><button class="pbtn small primary" data-act="create-rule">Create</button><button class="pbtn small" data-act="cancel-rule">Cancel</button></div>` : "";
    return `<div class="list-inner" style="gap:4px">${budget}
<div class="group-h" style="padding-top:12px">Global</div>
<div class="grp"><div class="irow${sel("AGENTS.md")}" data-act="rule" data-v="AGENTS.md">${ic("book", 16, "var(--blue)")}<div class="body"><span class="n">AGENTS.md</span><span class="s num">${g ? `Every conversation and worker, ${kfmt(g)} tokens` : "Empty"}</span></div>${chev}</div></div>
<div class="group-h" style="padding-top:12px">Rules</div>${newRow}
<div class="grp">${rows || `<div class="irow"><span class="s">No rules</span></div>`}</div></div>`;
  }
  function footState() {
    const st = S.saveState;
    if (st === "editing") return "Edited";
    if (st === "saving") return "Saving…";
    if (st.startsWith("error:")) return `<span class="err">${esc(st.slice(6))}</span>`;
    const text = S.rule === "AGENTS.md" ? S.global : S.ruleBodies[S.rule];
    return `${ic("check", 12, "var(--green)", 2.4)}${st === "saved" ? "Saved" : "Loaded"} ${kfmt(tokensOf(utf8(text)))} tokens`;
  }
  function updateFoot() { const el = $("#savestate"); if (el) el.innerHTML = footState(); }
  function renderRule() {
    const name = S.rule;
    if (!name) return empty("No File Selected");
    const isGlobal = name === "AGENTS.md";
    const text = isGlobal ? S.global : S.ruleBodies[name];
    if (text == null) return loading();
    const path = isGlobal ? "~/.gemini/AGENTS.md" : `~/.gemini/config/rules/${name}`;
    return `<div class="pane-head">${ic(isGlobal ? "book" : "doc", 16, isGlobal ? "var(--blue)" : "var(--ink3)")}<span class="title">${esc(name)}</span>${isGlobal ? "" : rbtn("more", "More", "rule-more")}</div>
<div class="mdedit"><textarea id="ruletext" spellcheck="false" autocapitalize="off" placeholder="${isGlobal ? "Instructions for every conversation" : "Rule text"}">${esc(text)}</textarea></div>
<div class="pane-foot"><span>${esc(path)}</span><span id="savestate">${footState()}</span></div>`;
  }

  // ---- Render: Plugins --------------------------------------------------------------------------
  const iconSrc = {};
  function appIcon(p, size) {
    const key = p.name;
    const r = Math.round(size * 0.225);
    if (iconSrc[p.name] === "") return `<span class="appicon blank" style="width:${size}px;height:${size}px;border-radius:${r}px">${ic("puzzle", Math.round(size * 0.55), "#fff", 2)}</span>`;
    const src = iconSrc[p.name] || `plugins/${key}.png`;
    return `<img class="appicon" alt="" src="${esc(src)}" data-plugin="${esc(p.name)}" style="width:${size}px;height:${size}px;border-radius:${Math.round(size * 0.225)}px">`;
  }
  async function iconFallback(img) {
    const name = img.dataset.plugin;
    if (!name || img.dataset.tried) return;
    img.dataset.tried = "1";
    const p = (S.plugins || []).find((x) => x.name === name);
    const blank = () => { iconSrc[name] = ""; render(); };
    if (!p || !p.icon) { blank(); return; }
    try {
      const url = await api("GET", `${pluginPath(name)}/icon`, { as: "dataURL" });
      iconSrc[name] = url;
      document.querySelectorAll(`img[data-plugin="${CSS.escape(name)}"]`).forEach((el) => { el.src = url; });
    } catch (_) { blank(); }
  }
  function caps(p) {
    const out = [];
    if (p.server) out.push(`MCP${p.tools_count ? " " + p.tools_count : ""}`);
    if (p.skills && p.skills.length) out.push(`Skills ${p.skills.length}`);
    if (p.clis && p.clis.length) out.push(p.clis.length === 1 ? "CLI" : `CLI ${p.clis.length}`);
    if (p.hooks && p.hooks.length) out.push(`Hooks ${p.hooks.length}`);
    return out;
  }
  function errorShort(e) {
    if (!e) return "Failed";
    const m = /HTTP (\d{3})/.exec(e) || /\b(\d{3})\b/.exec(e);
    if (m) return `HTTP ${m[1]}`;
    if (/timed? ?out/i.test(e)) return "Timed out";
    return e.length > 24 ? e.slice(0, 22) + "…" : e;
  }
  function stateHtml(p) {
    if (!p.enabled) return `<span class="state quiet">Off</span>`;
    if (S.checking.has(p.name)) return `<span class="state quiet"><span class="spinner" style="width:12px;height:12px"></span></span>`;
    if (!p.checkable) return `<span class="state quiet">Local</span>`;
    if (!p.check) return `<span class="state quiet">Not checked</span>`;
    if (p.check.ok) return `<span class="state">${ic("check", 13, "var(--green)", 2.6)}${esc(secs(p.check.secs))}</span>`;
    return `<span class="state bad">${ic("warn", 13, "var(--red-icon)", 2.2)}${esc(errorShort(p.check.error))}</span>`;
  }
  function renderPlugins() {
    if (!S.plugins) return S.plugError ? empty("Plugins Unavailable", S.plugError) : loading();
    const q = S.query.trim().toLowerCase();
    const list = S.plugins.filter((p) => !q || `${p.display} ${p.name} ${(p.skills || []).map((s) => s.name).join(" ")}`.toLowerCase().includes(q));
    const order = [...list.filter(failing), ...list.filter((p) => !failing(p) && p.enabled), ...list.filter((p) => !p.enabled)];
    const rows = order.map((p) => {
      const on = S.plugin === p.name && !S.narrow;
      const sub = S.narrow
        ? `<span class="s" style="font-size:13px;color:var(--ink3)">${esc(caps(p).join(", "))}</span>`
        : `<div class="caps">${caps(p).map((c) => `<span class="chip grey">${esc(c)}</span>`).join("")}</div>`;
      return `<div class="prow${on ? " on" : ""}${p.enabled ? "" : " off"}" data-act="plugin" data-v="${esc(p.name)}">${appIcon(p, S.narrow ? 34 : 30)}<div class="body"><span class="n">${esc(p.display)}${S.narrow ? "" : ` <small>${esc(p.version)}</small>`}</span>${sub}</div>${stateHtml(p)}${ic("chev", 14, "var(--chev)", 2.2).replace("<svg", '<svg class="chev"')}</div>`;
    }).join("");
    const search = S.searching ? `<label class="search" style="margin-bottom:6px">${ic("search", 14)}<input id="q" type="search" placeholder="Search plugins" value="${esc(S.query)}" autocomplete="off" autocapitalize="off" spellcheck="false"></label>` : "";
    return `<div class="list-inner" style="padding-top:8px;gap:1px">${search}<div class="grp">${rows}</div></div>`;
  }
  function argsText(a) {
    if (!a) return "";
    try {
      const o = JSON.parse(a);
      if (o && typeof o === "object") return Object.entries(o).map(([k, v]) => `${k}: ${JSON.stringify(v)}`).join(", ");
    } catch (_) { /* not JSON */ }
    return a;
  }
  function toolsTable(d) {
    const tools = d.tools || [];
    if (!tools.length) return `<div class="dnote" style="padding:4px 0">No tools listed yet</div>`;
    const prefix = commonPrefix(tools.map((t) => t.name));
    if (S.narrow) {
      return tools.map((t) => {
        const nm = t.name.slice(prefix.length);
        const ok = t.calls ? Math.round(((t.calls - t.fails) / t.calls) * 100) : null;
        const stats = t.calls
          ? `${t.calls} calls, ${hot(`${ok}%`, ok < 95 && t.calls >= 3)} OK, p95 ${hot(secs(t.p95), t.p95 >= 8)}, ${hot(kfmt(t.tokens), t.tokens >= 8000)} tokens`
          : `<span style="color:var(--ink4)">${t.last ? "Not called in 7 days" : "Never called"}</span>`;
        return `<div class="hrow" style="display:block" data-act="tool" data-v="${esc(t.name)}"><div style="display:flex;justify-content:space-between;gap:8px"><span class="mono" style="font-size:14.5px;font-weight:500;${t.calls ? "" : "color:var(--ink4)"}">${esc(nm)}</span><span class="d">${t.last ? esc(short(t.last)) : "Never"}</span></div><div class="num" style="font-size:14px;color:var(--ink2);margin-top:2px">${stats}</div></div>`;
      }).join("");
    }
    const rows = tools.map((t) => {
      const nm = esc(t.name.slice(prefix.length));
      const on = S.callTool === t.name ? " on" : "";
      if (!t.calls) return `<tr class="unused${on}" data-act="tool" data-v="${esc(t.name)}"><td>${nm}</td><td colspan="5" style="font-size:11.5px">${t.last ? "Not called in 7 days" : "Never called"}</td><td class="last">${t.last ? esc(short(t.last)) : "Never"}</td></tr>`;
      const ok = Math.round(((t.calls - t.fails) / t.calls) * 100);
      return `<tr class="${on.trim()}" data-act="tool" data-v="${esc(t.name)}"><td>${nm}</td><td>${t.calls}</td><td>${hot(ok + "%", ok < 95 && t.calls >= 3)}</td><td>${esc(secs(t.p50))}</td><td>${hot(secs(t.p95), t.p95 >= 8)}</td><td>${hot(kfmt(t.tokens), t.tokens >= 8000)}</td><td class="last">${esc(short(t.last))}</td></tr>`;
    }).join("");
    return `<table class="tools"><thead><tr><th>Tool</th><th>Calls</th><th>OK</th><th>p50</th><th>p95</th><th>Tokens</th><th>Last</th></tr></thead><tbody>${rows}</tbody></table>`;
  }
  const hot = (v, is) => (is ? `<span class="hot">${esc(v)}</span>` : esc(v));
  function commonPrefix(names) {
    if (names.length < 2) return "";
    let p = names[0];
    for (const n of names) while (!n.startsWith(p)) p = p.slice(0, -1);
    const cut = p.lastIndexOf("_");
    return cut > 0 ? p.slice(0, cut + 1) : "";
  }
  function callsBox(name) {
    const calls = S.calls[name];
    if (!calls) return `<div class="dnote" style="padding:4px 0">Loading…</div>`;
    if (!calls.length) return `<div class="dnote" style="padding:4px 0">No calls${S.callTool ? " of this tool" : ""} yet</div>`;
    return calls.map((c, i) => {
      const id = `${c.conv}/${c.ts}/${c.tool}`;
      const open = S.openCall === id;
      const st = c.ok ? ic("check", 12, "var(--green)", 2.6) : ic("warn", 12, "var(--red-icon)", 2.2);
      const out = open ? (c.ok
        ? `<div class="out">${esc(c.text || "")}${c.tokens ? `\n<span class="more">${kfmt(c.tokens)} tokens returned</span>` : ""}</div>`
        : `<div class="out err">${esc(c.error || "Failed")}</div>`) : "";
      return `<div class="call"><div class="head" data-act="call" data-v="${esc(id)}">${st}<span class="tm">${esc(short(c.ts))}</span><span class="fn">${esc(c.tool)}<i>(${esc(argsText(c.args))})</i></span><span class="v">${esc(secs(c.secs))}</span><span class="v">${c.ok && c.tokens ? kfmt(c.tokens) : ""}</span>${ic(open ? "chevd" : "chev", 11, "var(--ink4)", 2.2)}</div>${out}</div>`;
    }).join("");
  }
  function renderPlugin() {
    const p = S.plugin && ((S.plugins || []).find((x) => x.name === S.plugin));
    if (!p) return empty("No Plugin Selected");
    const d = S.details[p.name] || p;
    const ck = d.check;
    const running = S.checking.has(p.name);
    let check;
    if (!p.checkable) {
      check = `<div class="check"><div class="l1">${ic("bolt", 14, "var(--ink3)", 2)}<b>Local server</b></div><div class="l2">Runs on the Mac as a command; checks call remote servers only.</div></div>`;
    } else {
      const strip = (d.checks || []).slice(-48).map((c) => `<span class="${c.ok ? "" : "bad"}"></span>`).join("");
      const l1 = ck ? (ck.ok ? `${ic("check", 14, "var(--green)", 2.6)}<b>Check passed</b>` : `${ic("warn", 14, "var(--red-icon)", 2.2)}<b>Check failed</b>`) : `${ic("clock", 14, "var(--ink3)", 2)}<b>Not checked yet</b>`;
      const detail = ck ? `${hm(toDate(ck.ts))}${ck.secs != null ? ", " + secs(ck.secs) : ""}. ${ck.ok ? (ck.text || "") : (ck.error || "")}` : "";
      check = `<div class="check"><div class="l1">${l1}<span class="tool">${esc(ck ? ck.tool : "")}</span><button class="pbtn small" data-act="run-check" ${running ? "disabled" : ""}>${running ? `<span class="spinner" style="width:11px;height:11px"></span>` : ic("redo", 11, "currentColor", 2.2)}Run</button></div>${detail ? `<div class="l2 sel-text">${esc(detail)}</div>` : ""}${strip ? `<div class="strip" aria-label="Checks in the last 24 hours">${strip}</div>` : ""}</div>`;
    }
    const contents = [];
    if (p.server) contents.push(`<div class="crow"><span class="k">MCP</span><div class="v"><span class="nm">${esc(p.server)}</span></div></div>`);
    if (p.skills && p.skills.length) contents.push(`<div class="crow"><span class="k">Skills</span><div class="v">${p.skills.map((s) => `<div><div class="nm">${esc(s.name)}</div>${s.description ? `<div class="ds">${esc(s.description)}</div>` : ""}</div>`).join("")}</div></div>`);
    if (p.clis && p.clis.length) contents.push(`<div class="crow"><span class="k">CLI</span><div class="v"><span class="nm">${esc(p.clis.join(", "))}</span></div></div>`);
    if (p.hooks && p.hooks.length) contents.push(`<div class="crow"><span class="k">Hooks</span><div class="v"><span class="nm">${esc(p.hooks.join(", "))}</span></div></div>`);
    const tool = S.callTool ? S.callTool.slice(commonPrefix((d.tools || []).map((t) => t.name)).length) : "";
    return `<div class="pane-head pl-head">${appIcon(p, 26)}<span class="title">${esc(p.display)}</span><span class="sub">${esc(p.name)} ${esc(p.version)}</span><span class="sw${p.enabled ? " on" : ""}" role="switch" aria-checked="${p.enabled}" aria-label="Enabled" data-act="toggle-plugin"></span></div>
<div class="scroll"><div class="pane-body" style="padding:12px 14px;gap:10px">
${S.narrow ? `<div style="display:flex;align-items:center;gap:12px;padding:0 4px">${appIcon(p, 40)}<div style="flex:1;min-width:0"><div style="font-size:17px;font-weight:600">${esc(p.display)}</div><div style="font-size:14px;color:var(--ink3)">${esc(p.name)} ${esc(p.version)}</div></div><span class="sw${p.enabled ? " on" : ""}" role="switch" aria-checked="${p.enabled}" aria-label="Enabled" data-act="toggle-plugin"></span></div>` : ""}
<div class="box pbox">${check}</div>
${p.server ? `<div class="box pbox"><div class="pbox-h"><b>Tools</b><span>Last 7 days</span></div>${S.details[p.name] ? toolsTable(d) : `<div class="dnote" style="padding:4px 0">Loading…</div>`}</div>
<div class="box pbox" style="padding-bottom:4px"><div class="pbox-h"><b>${S.callTool ? `Calls of ${esc(tool)}` : "Recent Calls"}</b>${S.callTool ? `<button class="link" style="font-size:11px" data-act="tool" data-v="${esc(S.callTool)}">All tools</button>` : ""}</div>${callsBox(p.name)}</div>` : ""}
${contents.length ? `<div class="box pbox contents"><div class="pbox-h"><b>Contents</b></div>${contents.join("")}</div>` : ""}
</div></div>`;
  }

  // ---- Render orchestration ---------------------------------------------------------------------
  function listHtml() {
    if (S.page === "plugins") return renderPlugins();
    if (S.tab === "wiki") return renderWiki();
    if (S.tab === "instructions") return renderInstructions();
    return renderActivity();
  }
  function detailHtml() {
    if (S.page === "plugins") return renderPlugin();
    if (S.tab === "wiki") return renderFile();
    if (S.tab === "instructions") return renderRule();
    return renderChange();
  }
  // Re-rendering keeps focus and caret in the field being typed into.
  function keepFocus(fn) {
    const a = document.activeElement;
    const id = a && a.id;
    const start = a && a.selectionStart, end = a && a.selectionEnd;
    fn();
    if (id) {
      const el = document.getElementById(id);
      if (el && el !== document.activeElement) {
        el.focus({ preventScroll: true });
        try { el.setSelectionRange(start, end); } catch (_) { /* not a text field */ }
      }
    }
  }
  function renderList() {
    const top = listEl.scrollTop;
    put(listEl, listHtml());
    listEl.scrollTop = top;
  }
  function renderDetail() {
    const sc = detailEl.querySelector(".scroll");
    const top = sc ? sc.scrollTop : 0;
    const key = detailKey();
    put(detailEl, detailHtml());
    const sc2 = detailEl.querySelector(".scroll");
    if (sc2 && key === lastDetailKey) sc2.scrollTop = top;
    lastDetailKey = key;
  }
  let lastDetailKey = "";
  const detailKey = () => `${S.page}/${S.tab}/${S.change && S.change.sha}/${S.file}/${S.rule}/${S.plugin}`;
  function render() {
    document.body.classList.toggle("narrow", S.narrow);
    listEl.style.width = S.narrow ? "" : S.page === "plugins" ? "clamp(340px, 46%, 460px)" : "clamp(340px, 54%, 540px)";
    renderList();
    renderDetail();
    for (const img of document.querySelectorAll("img[data-plugin]")) img.onerror = () => iconFallback(img);
    const ta = $("#factedit");
    if (ta) autosize(ta);
  }
  function autosize(ta) { ta.style.height = "auto"; ta.style.height = `${ta.scrollHeight}px`; }

  // ---- Events -----------------------------------------------------------------------------------
  function selectChange(sha) {
    const c = (S.changes || []).find((x) => x.sha === sha) || Object.values(S.fileHistory).flat().find((x) => x.sha === sha);
    if (!c) return;
    S.change = c;
    render();
    pushDetail(prettyName(c.path));
  }
  function openFile(path, mdEdit) {
    S.tab = "wiki";
    S.file = path;
    S.mdEdit = !!mdEdit;
    S.editing = null;
    S.showHistory = false;
    S.query = "";
    const k = path.includes("/") ? path.slice(0, path.indexOf("/")) : "";
    if (k) S.openFolders.add(k);
    post({ op: "tab", tab: "wiki" });
    render();
    pushDetail(prettyName(path));
  }

  document.addEventListener("click", (e) => {
    const t = e.target.closest("[data-act]");
    if (!t) return;
    const act = t.dataset.act, v = t.dataset.v;
    switch (act) {
      case "filter": S.filter = v; render(); break;
      case "change": selectChange(v); break;
      case "goto-change": S.tab = "activity"; post({ op: "tab", tab: "activity" }); selectChange(v); break;
      case "revert": {
        const c = S.change;
        confirmDlg(`Revert this change to ${prettyName(c.path)}?`, "The file goes back to how it was before this change. The revert is itself a change and can be undone.", "Revert", true, () => revert(c));
        break;
      }
      case "edit-file": openFile(v, true); break;
      case "open-file": openFile(v, false); break;
      case "scroll-history": $("#history")?.scrollIntoView({ behavior: "smooth", block: "start" }); break;
      case "change-more": {
        const c = S.change;
        const items = [{ label: "Copy Path", icon: "copy", run: () => post({ op: "copy", text: c.path }) }];
        if (fileAt(c.path)) items.unshift({ label: "Open in Wiki", icon: "doc", run: () => openFile(c.path, false) });
        menu(t, items);
        break;
      }
      case "folder": S.openFolders.has(v) ? S.openFolders.delete(v) : S.openFolders.add(v); render(); break;
      case "file":
        S.file = v; S.mdEdit = false; S.editing = null; S.showHistory = false;
        render(); pushDetail(prettyName(v)); break;
      case "toggle-history": S.showHistory = !S.showHistory; render(); if (S.showHistory) setTimeout(() => $("#history")?.scrollIntoView({ behavior: "smooth" }), 50); break;
      case "md-edit": S.mdEdit = !S.mdEdit; S.editing = null; render(); if (S.mdEdit) $("#mdtext")?.focus(); break;
      case "md-cancel": S.mdEdit = false; render(); break;
      case "md-save": {
        const f = fileAt(S.file);
        const text = $("#mdtext").value;
        if (f && text !== f.content) writeFile(f.path, text, f.sha).then((ok) => { if (ok) { S.mdEdit = false; render(); } });
        else { S.mdEdit = false; render(); }
        break;
      }
      case "file-more": {
        const f = fileAt(S.file);
        menu(t, [
          { label: "Copy Path", icon: "copy", run: () => post({ op: "copy", text: f.path }) },
          "-",
          { label: "Delete File…", icon: "trash", danger: true, run: () => confirmDlg(`Delete ${f.path}?`, "", "Delete File", true, () => { writeFile(f.path, null, f.sha); S.file = null; popDetail(); }) },
        ]);
        break;
      }
      case "edit-fact": {
        if (e.target.closest(".sel-text") && window.getSelection().toString()) break;
        const f = fileAt(S.file);
        const i = +v;
        const x = fact(frontmatter(f.content).body[i]);
        S.editing = { path: f.path, line: i, tag: x.tag, text: x.text };
        render();
        const ta = $("#factedit");
        if (ta) { ta.focus(); ta.setSelectionRange(ta.value.length, ta.value.length); }
        e.stopPropagation();
        break;
      }
      case "del-fact": {
        e.stopPropagation();
        const f = fileAt(S.file);
        const i = +v;
        confirmDlg("Delete this fact?", fact(frontmatter(f.content).body[i]).text, "Delete", true, () => {
          const doc = frontmatter(f.content);
          doc.body.splice(i, 1);
          writeFile(f.path, joinDoc(doc), f.sha);
        });
        break;
      }
      case "fact-tag": if (S.editing) { S.editing.text = $("#factedit").value; S.editing.tag = S.editing.tag === v ? "" : v; render(); $("#factedit")?.focus(); } break;
      case "fact-cancel": S.editing = null; render(); break;
      case "fact-save": saveFact(); break;
      case "add-fact": S.editing = { path: S.file, line: null, tag: "stated", text: "" }; render(); $("#factedit")?.focus(); break;
      case "create-file": createFile(); break;
      case "cancel-new": S.newFile = null; render(); break;
      case "rule": if (!e.target.closest(".sw")) openRule(v); break;
      case "toggle-rule": e.stopPropagation(); toggleRule(v); break;
      case "rule-more": {
        const name = S.rule;
        menu(t, [{ label: "Delete Rule…", icon: "trash", danger: true, run: () => confirmDlg(`Delete ${name}?`, "", "Delete", true, () => deleteRule(name)) }]);
        break;
      }
      case "create-rule": createRule($("#newrule").value); break;
      case "cancel-rule": S.newRule = null; render(); break;
      case "plugin":
        S.plugin = v; S.callTool = null; S.openCall = null;
        render(); pushDetail((S.plugins.find((p) => p.name === v) || {}).display || v);
        loadPlugin(v);
        break;
      case "run-check": runCheck(S.plugin); break;
      case "toggle-plugin": { const p = S.plugins.find((x) => x.name === S.plugin); if (p) setEnabled(p.name, !p.enabled); break; }
      case "tool":
        S.callTool = S.callTool === v ? null : v; S.openCall = null; S.calls[S.plugin] = null;
        render(); loadCalls(S.plugin, S.callTool);
        break;
      case "call": S.openCall = S.openCall === v ? null : v; render(); break;
    }
  });

  let searchTimer = 0;
  document.addEventListener("input", (e) => {
    const t = e.target;
    if (t.id === "q") {
      S.query = t.value;
      clearTimeout(searchTimer);
      searchTimer = setTimeout(() => { searchTimer = 0; renderList(); }, 100);
    }
    else if (t.id === "newfile") S.newFile = t.value;
    else if (t.id === "newrule") S.newRule = t.value;
    else if (t.id === "factedit") { S.editing.text = t.value; autosize(t); }
    else if (t.id === "ruletext") scheduleSave(S.rule, t.value);
  });
  document.addEventListener("keydown", (e) => {
    const t = e.target;
    if (e.key === "Escape") {
      if (S.editing) { S.editing = null; render(); }
      else if (S.newFile != null) { S.newFile = null; render(); }
      else if (S.newRule != null) { S.newRule = null; render(); }
      else if (S.searching && t.id === "q") { clearTimeout(searchTimer); searchTimer = 0; S.searching = false; S.query = ""; render(); }
      return;
    }
    if (e.key === "Enter" && !e.shiftKey) {
      if (t.id === "factedit") { e.preventDefault(); saveFact(); }
      else if (t.id === "newfile") createFile();
      else if (t.id === "newrule") createRule(t.value);
    }
    if ((e.metaKey || e.ctrlKey) && e.key === "s" && t.id === "mdtext") { e.preventDefault(); $('[data-act="md-save"]')?.click(); }
  });

  function createFile() {
    let path = ($("#newfile")?.value || "").trim().replace(/^\/+|\/+$/g, "");
    if (!path) return;
    if (!path.endsWith(".md")) path += ".md";
    const name = path.split("/").pop().replace(/\.md$/, "");
    const text = `---\nname: ${name}\ndescription: \nsources: [agentix]\naliases: []\n---\n\n`;
    S.newFile = null;
    writeFile(path, text, "new").then((ok) => { if (ok) openFile(path, true); });
  }

  // ---- Native entry points ----------------------------------------------------------------------
  function applyTheme(theme) { document.documentElement.dataset.theme = theme === "dark" ? "dark" : "light"; }
  function measure() {
    const narrow = window.innerWidth < 640;
    if (narrow !== S.narrow) {
      S.narrow = narrow;
      if (!narrow && S.pushed) { S.pushed = false; document.body.classList.remove("pushed"); post({ op: "detail", title: null }); }
      render();
    }
  }
  window.addEventListener("resize", measure);

  window.Page = {
    reply,
    init(o) {
      S.page = o.page || "memory";
      S.tab = o.tab || "activity";
      S.platform = o.platform || "ios";
      S.launch = o.launch || {};
      document.documentElement.dataset.platform = S.platform;
      applyTheme(o.theme);
      S.narrow = window.innerWidth < 640;
      render();
      const l = S.launch;
      if (S.page === "plugins") {
        loadPlugins().then(() => {
          if (l.plugin) { const p = S.plugins && S.plugins.find((x) => x.name === l.plugin); if (p) $(`[data-act="plugin"][data-v="${CSS.escape(p.name)}"]`)?.click(); }
        });
      } else {
        loadMemory().then(() => {
          if (l.open === "first") {
            S.change = S.changes && S.changes[0];
            const f = (S.files || []).find((x) => x.path.startsWith("people/")) || (S.files || [])[0];
            if (f) { S.file = f.path; S.openFolders.add(f.path.split("/")[0]); }
            S.rule = "AGENTS.md";
            render();
          }
        });
        loadInstructions();
      }
    },
    setTheme: applyTheme,
    setTab(tab) {
      if (tab === S.tab) return;
      if (S.pushed) popDetail();
      S.tab = tab;
      S.query = "";
      S.searching = false;
      S.editing = null;
      S.mdEdit = false;
      listEl.scrollTop = 0;
      render();
    },
    command(name) {
      switch (name) {
        case "back": popDetail(); render(); break;
        case "search":
          if (S.page === "memory" && S.tab === "wiki") { $("#q")?.focus(); break; }
          S.searching = !S.searching;
          if (!S.searching) S.query = "";
          render();
          if (S.searching) $("#q")?.focus();
          break;
        case "new":
          if (S.page === "memory" && S.tab === "instructions") { S.newRule = ""; render(); $("#newrule")?.focus(); }
          else if (S.page === "memory") {
            if (S.tab !== "wiki") { S.tab = "wiki"; post({ op: "tab", tab: "wiki" }); }
            S.newFile = "topics/"; render();
            const el = $("#newfile"); if (el) { el.focus(); el.setSelectionRange(el.value.length, el.value.length); }
          }
          break;
        case "checkAll":
          for (const p of S.plugins || []) if (p.enabled && p.checkable) runCheck(p.name);
          break;
      }
    },
  };
  post({ op: "ready" });
})();
