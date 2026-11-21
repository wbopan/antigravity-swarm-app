// Floating Liquid Glass composer: contenteditable="plaintext-only" for iOS
// image-only paste menu support, drag-and-drop, canvas compression (1600px JPEG),
// IME-safe Enter/Shift+Enter/Cmd+Enter, and HomeView mode/folder controls.
"use strict";

(function () {
  const MAX_ATTACHMENTS = 8;
  const MAX_FILE_BYTES = 8 * 1024 * 1024;
  const MAX_IMAGE_EDGE = 1600;
  const JPEG_QUALITY = 0.8;
  const PNG_TRANSPARENT_LIMIT = 1_200_000;

  const esc = (s) => window.SwarmMarkdown.escapeHtml(s);
  const sym = (name, size = 18) =>
    `<span class="sym" style="--sym-url:url('symbols/${esc(name)}.svg');--sym-size:${size}px"></span>`;

  function folderBasename(path) {
    if (!path) return "Home";
    const clean = String(path).replace(/\/+$/, "");
    const idx = clean.lastIndexOf("/");
    return idx >= 0 ? clean.slice(idx + 1) || "Home" : clean;
  }

  function prettyModel(id) {
    if (!id) return "Model";
    const parts = String(id).split("-").map((p) => p ? p[0].toUpperCase() + p.slice(1) : "");
    const last = parts[parts.length - 1];
    if (parts.length > 1 && ["Low", "Medium", "High", "Xhigh", "Minimal"].includes(last)) {
      parts.pop();
      return parts.join(" ") + ` (${last === "Xhigh" ? "XHigh" : last})`;
    }
    return parts.join(" ");
  }

  // agy names one model per effort ("Gemini 4 Neon (High)", id gemini-4-neon-high).
  // The composer shows a model and its effort as two choices.
  const EFFORTS = [
    { key: "minimal", label: "Minimal" },
    { key: "low", label: "Low" },
    { key: "medium", label: "Medium" },
    { key: "high", label: "High" },
    { key: "xhigh", label: "Extra" },
  ];
  const EFFORT_RANK = Object.fromEntries(EFFORTS.map((e, i) => [e.key, i]));
  const effortLabel = (key) => (EFFORTS[EFFORT_RANK[key]] || {}).label || "";

  function splitModel(m) {
    const name = m.name || m.label || prettyModel(m.id);
    const named = /^(.*\S)\s*\((minimal|low|medium|high|xhigh)\)$/i.exec(name);
    if (named) return { family: named[1], effort: named[2].toLowerCase() };
    const suffix = /-(minimal|low|medium|high|xhigh)$/i.exec(m.id || "");
    if (suffix) return { family: name.replace(new RegExp(`\\s*${suffix[1]}$`, "i"), ""), effort: suffix[1].toLowerCase() };
    return { family: name, effort: null };
  }

  /** [{name, variants: [{effort, id}]}] in agy's order; variants low to high, effort null for a model without one. */
  function groupModels(models) {
    const families = [];
    const byName = new Map();
    for (const m of models || []) {
      if (!m || !m.id) continue;
      const { family, effort } = splitModel(m);
      let f = byName.get(family);
      if (!f) {
        f = { name: family, variants: [] };
        byName.set(family, f);
        families.push(f);
      }
      f.variants.push({ effort, id: m.id });
    }
    for (const f of families) {
      f.variants.sort((a, b) => (EFFORT_RANK[a.effort] ?? -1) - (EFFORT_RANK[b.effort] ?? -1));
    }
    return families;
  }

  /** The variant of a family closest to the effort in use (ties go to the higher effort). */
  function closestVariant(family, effort) {
    if (effort == null) return family.variants[family.variants.length - 1];
    const want = EFFORT_RANK[effort] ?? EFFORT_RANK.medium;
    let best = family.variants[0];
    for (const v of family.variants) {
      const d = Math.abs((EFFORT_RANK[v.effort] ?? want) - want);
      const bd = Math.abs((EFFORT_RANK[best.effort] ?? want) - want);
      if (d < bd || (d === bd && (EFFORT_RANK[v.effort] ?? 0) > (EFFORT_RANK[best.effort] ?? 0))) best = v;
    }
    return best;
  }

  function readAsDataURL(blob) {
    return new Promise((resolve, reject) => {
      const reader = new FileReader();
      reader.onload = () => resolve(String(reader.result || ""));
      reader.onerror = () => reject(reader.error || new Error("Read failed"));
      reader.readAsDataURL(blob);
    });
  }

  function loadImage(url) {
    return new Promise((resolve, reject) => {
      const img = new Image();
      img.onload = () => resolve(img);
      img.onerror = () => reject(new Error("Image decode failed"));
      img.src = url;
    });
  }

  function hasAlphaChannel(ctx, w, h) {
    try {
      const data = ctx.getImageData(0, 0, w, h).data;
      const step = Math.max(4, Math.floor(data.length / 4096) * 4);
      for (let i = 3; i < data.length; i += step) {
        if (data[i] < 250) return true;
      }
    } catch (_) {
      return false;
    }
    return false;
  }

  async function compressImageFile(file, fallbackIndex) {
    const objectUrl = URL.createObjectURL(file);
    try {
      const img = await loadImage(objectUrl);
      const w = img.naturalWidth || img.width;
      const h = img.naturalHeight || img.height;
      const scale = Math.min(1, MAX_IMAGE_EDGE / Math.max(w, h, 1));
      const tw = Math.max(1, Math.round(w * scale));
      const th = Math.max(1, Math.round(h * scale));

      const canvas = document.createElement("canvas");
      canvas.width = tw;
      canvas.height = th;
      const ctx = canvas.getContext("2d");
      ctx.drawImage(img, 0, 0, tw, th);

      const isPng = (file.type || "").toLowerCase() === "image/png";
      let outMime = "image/jpeg";
      let dataUrl = "";

      if (isPng && hasAlphaChannel(ctx, tw, th)) {
        const pngUrl = canvas.toDataURL("image/png");
        const approxBytes = Math.floor((pngUrl.length - pngUrl.indexOf(",") - 1) * 0.75);
        if (approxBytes <= PNG_TRANSPARENT_LIMIT) {
          outMime = "image/png";
          dataUrl = pngUrl;
        }
      }

      if (!dataUrl) {
        // Fill white behind transparent regions before JPEG encoding
        if (isPng) {
          ctx.globalCompositeOperation = "destination-over";
          ctx.fillStyle = "#ffffff";
          ctx.fillRect(0, 0, tw, th);
          ctx.globalCompositeOperation = "source-over";
        }
        dataUrl = canvas.toDataURL("image/jpeg", JPEG_QUALITY);
      }

      const comma = dataUrl.indexOf(",");
      const dataBase64 = comma >= 0 ? dataUrl.slice(comma + 1) : "";
      const ext = outMime === "image/png" ? "png" : "jpg";
      const baseName = (file.name || `image-${fallbackIndex}`).replace(/\.[^.]+$/, "");
      return {
        localId: `att-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
        name: `${baseName}.${ext}`,
        mime: outMime,
        dataBase64,
        previewUrl: dataUrl,
        isImage: true,
        size: Math.floor(dataBase64.length * 0.75),
      };
    } finally {
      URL.revokeObjectURL(objectUrl);
    }
  }

  async function processFile(file, idx) {
    const mime = (file.type || "").toLowerCase();
    if (mime.startsWith("image/")) {
      return compressImageFile(file, idx);
    }
    if (file.size > MAX_FILE_BYTES) {
      throw new Error(`"${file.name || "File"}" exceeds 8 MB`);
    }
    const dataUrl = await readAsDataURL(file);
    const comma = dataUrl.indexOf(",");
    const dataBase64 = comma >= 0 ? dataUrl.slice(comma + 1) : "";
    return {
      localId: `att-${Date.now()}-${Math.random().toString(36).slice(2, 7)}`,
      name: file.name || `file-${idx}`,
      mime: file.type || "application/octet-stream",
      dataBase64,
      previewUrl: null,
      isImage: false,
      size: file.size,
    };
  }

  function normalizeQuoteText(raw) {
    const lines = String(raw || "").replace(/\r\n?/g, "\n").split("\n");
    while (lines.length && lines[0].trim() === "") lines.shift();
    while (lines.length && lines[lines.length - 1].trim() === "") lines.pop();
    const joined = lines.join("\n").trim();
    return joined.length > 4000 ? joined.slice(0, 4000) : joined;
  }

  function formatQuotedMessage(quoteText, bodyText) {
    const cleanQuote = normalizeQuoteText(quoteText);
    if (!cleanQuote) return bodyText;
    const quoted = cleanQuote.split("\n").map((line) => (line.length ? `> ${line}` : ">")).join("\n");
    return bodyText ? `${quoted}\n\n${bodyText}` : quoted;
  }

  function createComposer(opts) {
    const dock = opts.dock;
    const dropRing = opts.dropRing;
    const post = opts.post;
    const getPlatform = opts.getPlatform;
    const getLastUserText = opts.getLastUserText;
    const onHeightChange = opts.onHeightChange;

    let state = {
      screen: "none", // "chat" | "home" | "none"
      sessionId: null,
      placeholder: "Reply",
      working: false,
      sending: false,
      readOnly: false,
      model: null,
      models: [],
      target: null,
      // Home-only
      homeMode: "chat",
      folders: [],
      selectedFolder: null,
      error: null,
    };

    let attachments = [];
    let quote = null;
    let openMenu = null; // "plus" | "model" | "folder" | null
    let errorText = null;
    let draftTimer = null;
    let dragDepth = 0;

    // Persistent input node so typing / IME composition is never interrupted
    let inputEl = null;
    let composing = false;
    let compositionEndedAt = 0;
    let killBuffer = "";
    // Last markup written to each chrome element, so unchanged state is never rewritten
    const written = new WeakMap();

    function setHTML(el, html) {
      if (written.get(el) === html) return;
      written.set(el, html);
      el.innerHTML = html;
    }

    // macOS Cocoa text bindings (Emacs-style Control keys), which WebKit in
    // Mac Catalyst does not apply to contenteditable on its own.
    function emacsBinding(e) {
      if (!e.ctrlKey || e.metaKey || e.altKey || getPlatform() !== "mac") return false;
      const k = (e.code && /^Key[A-Z]$/.test(e.code)) ? e.code.slice(3).toLowerCase() : String(e.key || "").toLowerCase();
      const sel = window.getSelection();
      if (!sel || !sel.rangeCount) return false;
      const alter = e.shiftKey ? "extend" : "move";
      const moves = {
        a: ["backward", "paragraphboundary"],
        e: ["forward", "paragraphboundary"],
        b: ["backward", "character"],
        f: ["forward", "character"],
        p: ["backward", "line"],
        n: ["forward", "line"],
      };
      if (moves[k]) {
        sel.modify(alter, moves[k][0], moves[k][1]);
        return true;
      }
      if (e.shiftKey) return false;
      switch (k) {
        case "d":
          document.execCommand("forwardDelete");
          return true;
        case "h":
          document.execCommand("delete");
          return true;
        case "k": {
          if (sel.isCollapsed) sel.modify("extend", "forward", "paragraphboundary");
          if (sel.isCollapsed) sel.modify("extend", "forward", "character");
          const text = sel.toString();
          if (!text) return true;
          killBuffer = text;
          document.execCommand("delete");
          return true;
        }
        case "y":
          if (killBuffer) document.execCommand("insertText", false, killBuffer);
          return true;
        case "o":
          document.execCommand("insertText", false, "\n");
          sel.modify("move", "backward", "character");
          return true;
        case "t": {
          if (!sel.isCollapsed) return true;
          sel.modify("extend", "backward", "character");
          const before = sel.toString();
          sel.collapseToEnd();
          sel.modify("extend", "forward", "character");
          let after = sel.toString();
          if (!after || after === "\n") {
            // At the end of a line: swap the two characters before the caret
            sel.collapseToStart();
            sel.modify("extend", "backward", "character");
            sel.modify("extend", "backward", "character");
            const two = sel.toString();
            if (two.length === 2 && !two.includes("\n")) document.execCommand("insertText", false, two[1] + two[0]);
            return true;
          }
          if (!before || before === "\n") { sel.collapseToEnd(); return true; }
          sel.collapseToEnd();
          sel.modify("extend", "backward", "character");
          sel.modify("extend", "backward", "character");
          document.execCommand("insertText", false, after + before);
          return true;
        }
        default:
          return false;
      }
    }

    function getText() {
      if (!inputEl) return "";
      let t = inputEl.innerText || inputEl.textContent || "";
      // WebKit leaves a single trailing newline in empty contenteditable
      if (t === "\n") t = "";
      return t.replace(/\r\n?/g, "\n");
    }

    function setText(value) {
      if (!inputEl) return;
      inputEl.textContent = value || "";
      syncActionButton();
    }

    function focus() {
      if (!inputEl) return;
      inputEl.focus();
      const sel = window.getSelection();
      if (sel) {
        const range = document.createRange();
        range.selectNodeContents(inputEl);
        range.collapse(false);
        sel.removeAllRanges();
        sel.addRange(range);
      }
    }

    function canSendNow() {
      return getText().trim().length > 0 || attachments.length > 0;
    }

    function showError(msg) {
      errorText = msg || null;
      renderError();
    }

    function renderError() {
      const el = dock.querySelector(".composer-error");
      const text = errorText || (state.screen === "home" ? state.error : null);
      if (!el) return;
      if (text) {
        el.textContent = text;
        el.hidden = false;
      } else {
        el.textContent = "";
        el.hidden = true;
      }
    }

    function scheduleDraftSync() {
      if (state.screen !== "chat" || !state.sessionId) return;
      clearTimeout(draftTimer);
      const sid = state.sessionId;
      draftTimer = setTimeout(() => {
        draftTimer = null;
        if (state.screen === "chat" && state.sessionId === sid) {
          post({ action: "draftChanged", sessionId: sid, text: getText() });
        }
      }, 150);
    }

    function clearDraft() {
      clearTimeout(draftTimer);
      draftTimer = null;
      state.sending = false;
      quote = null;
      setText("");
      attachments = [];
      errorText = null;
      renderQuote();
      renderAttachments();
      renderError();
      syncActionButton();
    }

    function renderQuote() {
      const slot = dock.querySelector(".composer-quote");
      if (!slot) return;
      if (!quote || state.screen !== "chat") {
        slot.innerHTML = "";
        slot.hidden = true;
        return;
      }
      slot.hidden = false;
      slot.innerHTML = `<span class="composer-quote-bar"></span>` +
        `<span class="composer-quote-icon">${sym("reply", 15)}</span>` +
        `<span class="composer-quote-text">${esc(quote)}</span>` +
        `<button class="composer-quote-clear" type="button" data-clear-quote="1" aria-label="Remove quote">${sym("close", 15)}</button>`;
    }

    function submit(mode) {
      if (state.readOnly || state.sending) return;
      const rawText = getText().trim();
      if (!rawText && attachments.length === 0) return;
      const text = state.screen === "chat" ? formatQuotedMessage(quote, rawText) : rawText;
      const payloadAtts = attachments.map((a) => {
        const out = { name: a.name, mime: a.mime };
        if (a.id) out.id = a.id;
        if (a.dataBase64) out.dataBase64 = a.dataBase64;
        return out;
      });
      const sendMode = mode === "queue" ? "queue" : "steer";

      if (state.screen === "home") {
        state.sending = true;
        errorText = null;
        renderError();
        syncActionButton();
        post({
          action: "createSession",
          mode: state.homeMode,
          folder: state.selectedFolder || "",
          model: state.model || undefined,
          text,
          attachments: payloadAtts,
        });
        return;
      }

      if (state.screen === "chat") {
        const sid = state.sessionId;
        const msg = {
          action: "send",
          sessionId: sid,
          text,
          mode: sendMode,
          attachments: payloadAtts,
        };
        if (state.target && state.target.id) msg.targetId = state.target.id;
        post(msg);
        clearDraft();
        if (sid) post({ action: "draftChanged", sessionId: sid, text: "" });
      }
    }

    async function addFiles(fileList) {
      const files = Array.from(fileList || []);
      if (!files.length) return;
      showError(null);

      for (let i = 0; i < files.length; i += 1) {
        if (attachments.length >= MAX_ATTACHMENTS) {
          showError(`Up to ${MAX_ATTACHMENTS} attachments per message`);
          break;
        }
        try {
          const item = await processFile(files[i], attachments.length + 1);
          attachments.push(item);
        } catch (err) {
          showError(err && err.message ? err.message : "Could not attach file");
        }
      }
      renderAttachments();
      syncActionButton();
    }

    function appendNativeAttachments(list) {
      if (!Array.isArray(list) || !list.length) return;
      showError(null);
      for (const a of list) {
        if (attachments.length >= MAX_ATTACHMENTS) {
          showError(`Up to ${MAX_ATTACHMENTS} attachments per message`);
          break;
        }
        attachments.push({
          localId: a.id || `native-${Date.now()}-${Math.random().toString(36).slice(2, 6)}`,
          id: a.id,
          name: a.name || "attachment",
          mime: a.mime || "application/octet-stream",
          previewUrl: a.previewUrl || null,
          isImage: Boolean(a.isImage || (a.mime && a.mime.startsWith("image/"))),
          size: a.size || 0,
        });
      }
      renderAttachments();
      syncActionButton();
    }

    function renderAttachments() {
      const strip = dock.querySelector(".att-strip");
      if (!strip) return;
      if (!attachments.length) {
        strip.innerHTML = "";
        strip.hidden = true;
        return;
      }
      strip.hidden = false;
      strip.innerHTML = attachments.map((a, idx) => {
        if (a.isImage && a.previewUrl) {
          return `<div class="att-thumb" data-att-idx="${idx}">` +
            `<button class="att-thumb-btn" type="button" data-att-preview="${idx}" aria-label="${esc(a.name)}">` +
            `<img src="${esc(a.previewUrl)}" alt="${esc(a.name)}"></button>` +
            `<button class="att-remove" type="button" data-att-remove="${idx}" aria-label="Remove ${esc(a.name)}">${sym("close", 13)}</button>` +
            `</div>`;
        }
        return `<div class="att-file" data-att-idx="${idx}">` +
          `${sym("attach_file", 16)}` +
          `<span class="att-file-name">${esc(a.name)}</span>` +
          `<button class="att-remove" type="button" data-att-remove="${idx}" aria-label="Remove ${esc(a.name)}">${sym("close", 14)}</button>` +
          `</div>`;
      }).join("");
    }

    function syncActionButton() {
      const btn = dock.querySelector(".send-btn");
      if (!btn) return;
      if (state.sending) {
        btn.className = "send-btn ready";
        btn.disabled = true;
        btn.dataset.kind = "sending";
        btn.setAttribute("aria-label", "Sending");
        btn.innerHTML = `<span class="spinner sm" style="--spin-color:#ffffff;border-color:rgba(255,255,255,.35);border-top-color:#ffffff"></span>`;
        return;
      }
      const ready = canSendNow();
      if (state.screen === "chat" && state.working && !ready) {
        btn.className = "send-btn stop";
        btn.disabled = false;
        btn.dataset.kind = "stop";
        btn.setAttribute("aria-label", "Stop");
        btn.innerHTML = sym("stop", 18);
      } else {
        btn.className = `send-btn${ready ? " ready" : ""}`;
        btn.disabled = !ready;
        btn.dataset.kind = "send";
        btn.setAttribute("aria-label", "Send");
        btn.innerHTML = sym("arrow_upward", 20);
      }
    }

    function setOpenMenu(name) {
      openMenu = openMenu === name ? null : name;
      if (effortOpen && openMenu !== "model") setEffortOpen(false);
      dock.querySelectorAll(".pop-menu").forEach((m) => {
        m.hidden = m.dataset.menu !== openMenu;
      });
    }

    // Mac and iPad open effort as a submenu beside the model list; iPhone shows it inline.
    const wideMenus = () => window.innerWidth >= 560;
    let effortOpen = false;

    function currentChoice() {
      const families = groupModels(state.models);
      for (const f of families) {
        const v = f.variants.find((x) => x.id === state.model);
        if (v) return { families, family: f, variant: v };
      }
      const { family, effort } = splitModel({ id: state.model || "" });
      return { families, family: { name: state.model ? family : "Model", variants: [] }, variant: { effort, id: state.model } };
    }

    function pickModel(id) {
      if (!id || id === state.model) {
        setOpenMenu(null);
        return;
      }
      state.model = id;
      setOpenMenu(null);
      renderMenusAndChrome();
      post({ action: "setModel", sessionId: state.sessionId || undefined, model: id });
    }

    function modelMenuHTML(choice) {
      const { families, family, variant } = choice;
      const list = families.map((f, i) => {
        const sel = f === family;
        return `<button class="pop-item${sel ? " selected" : ""}" type="button" data-pick-family="${i}">` +
          `<span class="pop-item-label">${esc(f.name)}</span>` +
          `<span class="pop-check">${sym("check", 16)}</span></button>`;
      }).join("");
      let effort = "";
      const efforts = family.variants.filter((v) => v.effort);
      if (efforts.length > 0) {
        if (wideMenus()) {
          const many = efforts.length > 1;
          effort = `<div class="pop-sep"></div>` +
            `<button class="pop-item effort-row${effortOpen ? " open" : ""}" type="button" ${many ? 'data-effort-toggle="1"' : "disabled"}>` +
            `<span class="pop-item-label">Effort</span>` +
            `<span class="pop-value">${esc(effortLabel(variant.effort))}</span>` +
            (many ? sym("chevron_right", 16) : "") + `</button>` +
            `<div class="effort-menu" ${effortOpen && many ? "" : "hidden"}>` +
            `<div class="effort-hint">Higher effort thinks longer and uses quota faster.</div>` +
            efforts.map((v) => `<button class="pop-item${v.id === variant.id ? " selected" : ""}" type="button" data-pick-effort="${esc(v.id)}">` +
              `<span class="pop-item-label">${esc(effortLabel(v.effort))}</span>` +
              `<span class="pop-check">${sym("check", 16)}</span></button>`).join("") +
            `</div>`;
        } else {
          effort = `<div class="pop-sep"></div>` +
            `<div class="effort-inline"><span class="effort-title">Effort</span>` +
            `<div class="effort-seg" role="radiogroup" aria-label="Effort">` +
            efforts.map((v) => `<button type="button" role="radio" aria-checked="${v.id === variant.id}" class="${v.id === variant.id ? "on" : ""}" data-pick-effort="${esc(v.id)}">${esc(effortLabel(v.effort))}</button>`).join("") +
            `</div></div>`;
        }
      }
      return `<div class="model-list">${list}</div>${effort}`;
    }

    // Opening the submenu only flips visibility, so the model list under the pointer is never rebuilt.
    function setEffortOpen(open) {
      effortOpen = open;
      const menu = dock.querySelector(".effort-menu");
      const row = dock.querySelector(".effort-row");
      if (menu) menu.hidden = !open;
      if (row) row.classList.toggle("open", open);
      placeEffortMenu();
    }

    function placeEffortMenu() {
      const menu = dock.querySelector(".effort-menu");
      if (!menu || menu.hidden) return;
      menu.classList.remove("flip");
      const r = menu.getBoundingClientRect();
      if (r.right > window.innerWidth - 8) menu.classList.add("flip");
    }

    function renderMenusAndChrome() {
      // Model pill: model name, then its effort in grey (same on Chat and Home, iOS and Mac)
      const modelSlot = dock.querySelector("[data-slot='model']");
      if (modelSlot) {
        if (state.models && state.models.length > 0) {
          modelSlot.hidden = false;
          const choice = currentChoice();
          const pill = modelSlot.querySelector(".model-pill");
          if (pill) {
            setHTML(pill, `<span class="model-name">${esc(choice.family.name)}</span>` +
              (choice.variant.effort ? `<span class="model-effort">${esc(effortLabel(choice.variant.effort))}</span>` : "") +
              sym("keyboard_arrow_down", 15));
          }
          const menuEl = modelSlot.querySelector(".pop-menu");
          if (menuEl) {
            setHTML(menuEl, modelMenuHTML(choice));
            placeEffortMenu();
          }
        } else {
          modelSlot.hidden = true;
        }
      }

      // Target chip
      const targetSlot = dock.querySelector("[data-slot='target']");
      if (targetSlot) {
        if (state.target && state.target.name) {
          const dotColor = state.target.color || window.SwarmTheme.metro(state.target.name);
          targetSlot.hidden = false;
          setHTML(targetSlot, `<span class="target-chip">` +
            `<span class="target-dot" style="background:${esc(dotColor)}"></span>` +
            `<span class="target-name">To ${esc(state.target.name)}</span>` +
            `<button class="target-clear" type="button" data-clear-target="1" aria-label="Clear target">${sym("close", 14)}</button>` +
            `</span>`);
        } else {
          targetSlot.hidden = true;
          setHTML(targetSlot, "");
        }
      }

      // Home controls
      const homeSlot = dock.querySelector("[data-slot='home-controls']");
      if (homeSlot) {
        if (state.screen === "home") {
          homeSlot.hidden = false;
          const folders = (state.folders || []).map((f) =>
            typeof f === "string" ? { path: f, name: folderBasename(f) } : { path: f.path || "", name: f.name || folderBasename(f.path) }
          );
          const curFolderName = state.selectedFolder ? folderBasename(state.selectedFolder) : "Home";
          homeSlot.innerHTML = `
            <div class="mode-switch glass" role="tablist" aria-label="Conversation mode">
              <button class="mode-btn${state.homeMode === "chat" ? " active" : ""}" type="button" data-home-mode="chat" aria-selected="${state.homeMode === "chat"}">Chat</button>
              <button class="mode-btn${state.homeMode === "swarm" ? " active" : ""}" type="button" data-home-mode="swarm" aria-selected="${state.homeMode === "swarm"}">Swarm</button>
            </div>
            <div class="menu-anchor">
              <button class="folder-pill glass" type="button" data-menu-toggle="folder">
                ${sym("folder", 17)}<span>${esc(curFolderName)}</span>
              </button>
              <div class="pop-menu" data-menu="folder" ${openMenu === "folder" ? "" : "hidden"}>
                <button class="pop-item${!state.selectedFolder ? " selected" : ""}" type="button" data-pick-folder="">
                  <span class="pop-item-label">Home</span><span class="pop-check">${sym("check", 16)}</span>
                </button>
                ${folders.map((f) => `
                  <button class="pop-item${state.selectedFolder === f.path ? " selected" : ""}" type="button" data-pick-folder="${esc(f.path)}">
                    <span class="pop-item-label">${esc(f.name)}</span><span class="pop-check">${sym("check", 16)}</span>
                  </button>`).join("")}
              </div>
            </div>`;
        } else {
          homeSlot.hidden = true;
          homeSlot.innerHTML = "";
        }
      }

      if (inputEl) {
        const ph = state.target && state.target.name
          ? `Message ${state.target.name}`
          : (state.screen === "home" ? (state.homeMode === "swarm" ? "Ask the swarm" : "Ask anything") : (state.placeholder || "Reply"));
        if (inputEl.getAttribute("data-placeholder") !== ph) inputEl.setAttribute("data-placeholder", ph);
      }

      syncActionButton();
      renderError();
    }

    function ensureScaffold() {
      if (state.screen === "none") {
        dock.hidden = true;
        return;
      }
      dock.hidden = false;

      if (state.readOnly) {
        inputEl = null;
        dock.innerHTML = `<div class="composer-inner"><div class="readonly-pill glass">Read only: from the Antigravity app</div></div>`;
        return;
      }

      if (inputEl && dock.contains(inputEl)) {
        renderMenusAndChrome();
        return;
      }

      dock.innerHTML = `
        <div class="composer-inner">
          <div class="home-controls" data-slot="home-controls" hidden></div>
          <div class="composer-error" hidden></div>
          <div class="composer-box glass">
            <div class="composer-quote" hidden></div>
            <div class="att-strip" hidden></div>
            <div class="composer-input" contenteditable="plaintext-only" role="textbox" aria-multiline="true" spellcheck="false" autocorrect="off" data-placeholder="Reply"></div>
            <div class="composer-bar">
              <div class="menu-anchor">
                <button class="icon-btn" type="button" data-menu-toggle="plus" aria-label="Add photos or files">${sym("add", 22)}</button>
                <div class="pop-menu" data-menu="plus" hidden>
                  <button class="pop-item" type="button" data-pick="photos">${sym("image", 18)}<span class="pop-item-label">Photos</span></button>
                  <button class="pop-item" type="button" data-pick="files">${sym("attach_file", 18)}<span class="pop-item-label">Files</span></button>
                </div>
              </div>
              <div class="menu-anchor" data-slot="model" hidden>
                <button class="model-pill" type="button" data-menu-toggle="model" aria-label="Model and effort"></button>
                <div class="pop-menu model-menu" data-menu="model" hidden></div>
              </div>
              <div data-slot="target" hidden></div>
              <div class="spacer"></div>
              <button class="send-btn" type="button" data-kind="send" aria-label="Send" disabled>${sym("arrow_upward", 20)}</button>
            </div>
          </div>
        </div>`;

      inputEl = dock.querySelector(".composer-input");
      bindInputEvents();
      renderQuote();
      renderAttachments();
      renderMenusAndChrome();
    }

    function bindInputEvents() {
      if (!inputEl) return;

      inputEl.addEventListener("compositionstart", () => { composing = true; });
      inputEl.addEventListener("compositionend", () => {
        composing = false;
        compositionEndedAt = performance.now();
      });

      inputEl.addEventListener("input", () => {
        if (!composing && inputEl.innerHTML === "<br>") inputEl.innerHTML = "";
        syncActionButton();
        scheduleDraftSync();
      });

      inputEl.addEventListener("keydown", (e) => {
        // Strict Chinese / Japanese / Korean IME composition guard
        // WebKit can deliver the Return that commits a candidate after compositionend.
        if (e.isComposing || composing || e.keyCode === 229) return;
        if (e.key === "Enter" && performance.now() - compositionEndedAt < 80) return;

        if (emacsBinding(e)) {
          e.preventDefault();
          return;
        }

        if (e.key === "Enter") {
          if (e.shiftKey || e.altKey) {
            // Shift+Enter / Option+Enter always inserts a newline, never submits
            return;
          }
          if (e.metaKey) {
            e.preventDefault();
            submit("queue");
            return;
          }
          // Plain Enter: steer on Mac / desktop; newline on iOS soft keyboard
          if (getPlatform() === "mac") {
            e.preventDefault();
            submit("steer");
            return;
          }
          return;
        }

        if (e.key === "ArrowUp" && !getText() && attachments.length === 0) {
          const prev = getLastUserText && getLastUserText();
          if (prev) {
            e.preventDefault();
            setText(prev);
            focus();
          }
          return;
        }

        if (e.key === "Escape") {
          if (effortOpen) {
            e.preventDefault();
            setEffortOpen(false);
            return;
          }
          if (openMenu) {
            e.preventDefault();
            setOpenMenu(null);
            return;
          }
          if (state.target) {
            e.preventDefault();
            state.target = null;
            renderMenusAndChrome();
            post({ action: "clearTarget" });
            return;
          }
          if (quote) {
            e.preventDefault();
            quote = null;
            renderQuote();
            return;
          }
          if (state.screen === "chat" && state.working) {
            e.preventDefault();
            post({ action: "stop", sessionId: state.sessionId });
          }
        }
      });

      inputEl.addEventListener("paste", (e) => {
        const dt = e.clipboardData;
        if (!dt) return;
        const files = [];
        if (dt.items && dt.items.length) {
          for (const item of dt.items) {
            if (item.kind === "file") {
              const f = item.getAsFile();
              if (f) files.push(f);
            }
          }
        } else if (dt.files && dt.files.length) {
          for (const f of dt.files) files.push(f);
        }
        if (files.length > 0) {
          e.preventDefault();
          addFiles(files);
        }
      });
    }

    // With a pointer, the effort submenu follows hover like a Mac menu.
    dock.addEventListener("mouseover", (e) => {
      if (openMenu !== "model" || !wideMenus() || !window.matchMedia("(hover: hover)").matches) return;
      const want = e.target.closest("[data-effort-toggle]") ? true
        : e.target.closest(".model-list") ? false : effortOpen;
      if (want !== effortOpen) setEffortOpen(want);
    });

    // Delegated clicks inside composer dock
    dock.addEventListener("click", (e) => {
      const toggle = e.target.closest("[data-menu-toggle]");
      if (toggle) {
        e.stopPropagation();
        setOpenMenu(toggle.dataset.menuToggle);
        return;
      }

      const pick = e.target.closest("[data-pick]");
      if (pick) {
        setOpenMenu(null);
        post({ action: pick.dataset.pick === "photos" ? "pickPhotos" : "pickFiles" });
        return;
      }

      const familyBtn = e.target.closest("[data-pick-family]");
      if (familyBtn) {
        const choice = currentChoice();
        const family = choice.families[Number(familyBtn.dataset.pickFamily)];
        if (family) pickModel(closestVariant(family, choice.variant.effort).id);
        return;
      }

      const effortToggle = e.target.closest("[data-effort-toggle]");
      if (effortToggle) {
        e.stopPropagation();
        // With a pointer, hover has already opened it; a click must not close it again.
        setEffortOpen(window.matchMedia("(hover: hover)").matches || !effortOpen);
        return;
      }

      const effortBtn = e.target.closest("[data-pick-effort]");
      if (effortBtn) {
        pickModel(effortBtn.dataset.pickEffort);
        return;
      }

      const modeBtn = e.target.closest("[data-home-mode]");
      if (modeBtn) {
        state.homeMode = modeBtn.dataset.homeMode;
        renderMenusAndChrome();
        post({ action: "setMode", mode: state.homeMode });
        return;
      }

      const folderBtn = e.target.closest("[data-pick-folder]");
      if (folderBtn) {
        state.selectedFolder = folderBtn.dataset.pickFolder || null;
        setOpenMenu(null);
        renderMenusAndChrome();
        post({ action: "setFolder", folder: state.selectedFolder || "" });
        return;
      }

      const clearQuoteBtn = e.target.closest("[data-clear-quote]");
      if (clearQuoteBtn) {
        quote = null;
        renderQuote();
        focus();
        return;
      }

      const clearTarget = e.target.closest("[data-clear-target]");
      if (clearTarget) {
        state.target = null;
        renderMenusAndChrome();
        post({ action: "clearTarget" });
        return;
      }

      const removeAtt = e.target.closest("[data-att-remove]");
      if (removeAtt) {
        const idx = Number(removeAtt.dataset.attRemove);
        if (idx >= 0 && idx < attachments.length) {
          attachments.splice(idx, 1);
          renderAttachments();
          syncActionButton();
        }
        return;
      }

      const previewAtt = e.target.closest("[data-att-preview]");
      if (previewAtt) {
        const idx = Number(previewAtt.dataset.attPreview);
        const imgs = attachments.filter((a) => a.isImage && a.previewUrl);
        const clicked = attachments[idx];
        const imgIdx = Math.max(0, imgs.indexOf(clicked));
        if (imgs.length) {
          post({ action: "previewImage", urls: imgs.map((a) => a.previewUrl), index: imgIdx });
        }
        return;
      }

      const sendBtn = e.target.closest(".send-btn");
      if (sendBtn && !sendBtn.disabled) {
        if (sendBtn.dataset.kind === "stop") {
          post({ action: "stop", sessionId: state.sessionId });
        } else {
          submit("steer");
        }
      }
    });

    // Close popovers on outside click
    document.addEventListener("click", (e) => {
      if (openMenu && !e.target.closest(".menu-anchor")) setOpenMenu(null);
    });

    // Global paste when window is focused but cursor is not inside input
    document.addEventListener("paste", (e) => {
      if (state.screen === "none" || state.readOnly) return;
      if (inputEl && (e.target === inputEl || inputEl.contains(e.target))) return;
      const dt = e.clipboardData;
      if (!dt) return;
      const files = [];
      if (dt.items) {
        for (const item of dt.items) {
          if (item.kind === "file") {
            const f = item.getAsFile();
            if (f) files.push(f);
          }
        }
      }
      if (files.length > 0) {
        e.preventDefault();
        addFiles(files);
      }
    });

    // Window-wide drag-and-drop
    function hasFiles(e) {
      return e.dataTransfer && Array.from(e.dataTransfer.types || []).includes("Files");
    }
    window.addEventListener("dragenter", (e) => {
      if (state.screen === "none" || state.readOnly || !hasFiles(e)) return;
      e.preventDefault();
      dragDepth += 1;
      dropRing.hidden = false;
    });
    window.addEventListener("dragover", (e) => {
      if (state.screen === "none" || state.readOnly || !hasFiles(e)) return;
      e.preventDefault();
      e.dataTransfer.dropEffect = "copy";
    });
    window.addEventListener("dragleave", () => {
      if (dragDepth <= 0) return;
      dragDepth -= 1;
      if (dragDepth === 0) dropRing.hidden = true;
    });
    window.addEventListener("drop", (e) => {
      dragDepth = 0;
      dropRing.hidden = true;
      if (state.screen === "none" || state.readOnly) return;
      if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files.length) {
        e.preventDefault();
        addFiles(e.dataTransfer.files);
      }
    });

    // Dynamically track floating dock height so transcript bottom padding stays exact
    if (typeof ResizeObserver !== "undefined") {
      const ro = new ResizeObserver(() => {
        const h = dock.hidden ? 0 : Math.ceil(dock.getBoundingClientRect().height);
        document.documentElement.style.setProperty("--dock-height", `${h}px`);
        if (onHeightChange) onHeightChange(h);
      });
      ro.observe(dock);
    }

    return {
      configure(next, optsCfg) {
        const sessionChanged = next.screen !== state.screen || next.sessionId !== state.sessionId;
        if (sessionChanged && draftTimer) {
          clearTimeout(draftTimer);
          draftTimer = null;
          if (state.screen === "chat" && state.sessionId) {
            post({ action: "draftChanged", sessionId: state.sessionId, text: getText() });
          }
        }
        state = Object.assign({}, state, next);
        ensureScaffold();
        if (sessionChanged) {
          attachments = [];
          quote = null;
          errorText = null;
          openMenu = null;
          renderQuote();
          renderAttachments();
          renderError();
          if (!(optsCfg && typeof optsCfg.draft === "string")) {
            setText("");
          }
        }
        if (optsCfg && typeof optsCfg.draft === "string") {
          setText(optsCfg.draft);
        }
      },
      setQuote(rawText) {
        if (state.screen !== "chat" || state.readOnly) return;
        const clean = normalizeQuoteText(rawText);
        if (!clean) return;
        quote = clean;
        renderQuote();
        syncActionButton();
      },
      clearQuote() {
        quote = null;
        renderQuote();
      },
      getQuote: () => quote,
      appendAttachments: appendNativeAttachments,
      addFiles,
      focus,
      submit,
      clearDraft,
      /** "model" opens the model menu, "effort" also its effort submenu (self-check launch argument -menu). */
      openMenu(name) {
        if (openMenu !== "model") setOpenMenu("model");
        if (name === "effort" && wideMenus()) setEffortOpen(true);
      },
      setTarget(target) {
        state.target = target || null;
        renderMenusAndChrome();
      },
      getAttachments: () => attachments.slice(),
      getText,
    };
  }

  window.SwarmComposer = { create: createComposer, prettyModel, groupModels, closestVariant };
})();
