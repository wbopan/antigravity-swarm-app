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
  // Material Symbols by name, drawn with the bundled font's ligatures; unknown names draw `build`.
  const sym = (name, size = 18) => {
    const known = !window.SWARM_ICONS || window.SWARM_ICONS.has(name);
    return `<span class="sym" style="--sym-size:${size}px" aria-hidden="true">${esc(name && known ? name : "build")}</span>`;
  };
  // System SF Symbols delivered as @3x alpha-mask PNGs from UIImage(systemName:) in native builds,
  // with Apple-proportioned SVG mask fallbacks in standalone Playwright previews.
  const sfIcon = (name, size = 17) => {
    const key = String(name || "").replace(/[^a-z0-9]+/gi, "-");
    return `<span class="sf-icon" data-sf="${esc(name)}" style="--sf-size:${size}px;--sf-mask:var(--sf-mask-${key})" aria-hidden="true"></span>`;
  };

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

  // Reply puts "> " lines in the draft with the caret on the line under them, as in mail. The message
  // is sent exactly as typed: no blank line is added after the quote.
  function quoteLines(raw) {
    const clean = normalizeQuoteText(raw);
    return clean ? clean.split("\n").map((line) => (line.length ? `> ${line}` : ">")).join("\n") : "";
  }

  // "Send Audio as Attachment": the agent gets the original recordings with the message, after the
  // transcript, in a block the transcript view strips (app.js stripVoiceRecording).
  function appendVoiceRecordings(text, paths) {
    if (!paths.length) return text;
    const block = "<voice-recording>\n" +
      "The message above is a voice transcript and may contain recognition errors. Original recording:\n" +
      paths.join("\n") + "\n" +
      "If any part of the transcript is unclear or doesn't make sense, read the audio to check. Don't mention the audio or the transcript in your reply.\n" +
      "</voice-recording>";
    return text ? `${text}\n\n${block}` : block;
  }

  function joinDraftAndVoice(pre, voice) {
    const p = String(pre || "");
    const v = String(voice || "").trim();
    if (!v) return p;
    if (!p) return v;
    if (/\s$/.test(p)) return p + v;
    const cjkTail = /[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef]$/.test(p);
    const cjkHead = /^[\u4e00-\u9fff\u3000-\u303f\uff00-\uffef]/.test(v);
    return (cjkTail || cjkHead) ? (p + v) : `${p} ${v}`;
  }

  function splitVoicePreview(text, utterances) {
    const raw = String(text || "");
    if (!raw) return { confirmed: "", pending: "" };
    if (Array.isArray(utterances) && utterances.length) {
      let confirmed = "";
      let pending = "";
      for (const u of utterances) {
        if (!u || typeof u.text !== "string") continue;
        if (u.definite) confirmed += u.text;
        else pending += u.text;
      }
      if (confirmed || pending) return { confirmed, pending };
    }
    const match = raw.match(/^([\s\S]*[。！？.!?\n])\s*([^\n]*)$/);
    if (match) return { confirmed: match[1] + (match[2] ? " " : ""), pending: match[2] };
    return { confirmed: "", pending: raw };
  }

  const VOICE_WAVE_BARS = 24;
  const VOICE_WAVE_WEIGHTS = Array.from({ length: VOICE_WAVE_BARS }, (_, i) => {
    const norm = (i - (VOICE_WAVE_BARS - 1) / 2) / ((VOICE_WAVE_BARS - 1) / 2);
    return 0.42 + 0.58 * Math.cos(norm * Math.PI * 0.48);
  });

  function createComposer(opts) {
    const dock = opts.dock;
    const slot = opts.slot || dock;
    const mask = opts.mask || null;
    const dropRing = opts.dropRing;
    const post = opts.post;
    // Stop goes through the page, which shows it on the button and the reasoning card at once.
    const stop = opts.onStop || (() => post({ action: "stop", sessionId: state.sessionId }));
    const isNative = Boolean(opts.isNative);
    const getPlatform = opts.getPlatform;
    const hasHardwareKeyboard = opts.hasHardwareKeyboard || (() => getPlatform() === "mac");
    const getLastUserText = opts.getLastUserText;
    const getSafeTop = opts.getSafeTop || (() => 0);
    const onHeightChange = opts.onHeightChange;
    const fetchJSON = opts.fetchJSON || ((path) => fetch(path).then((r) => (r.ok ? r.json() : null)));

    let state = {
      screen: "none", // "chat" | "home" | "none"
      sessionId: null,
      placeholder: "Reply",
      working: false,
      sending: false,
      readOnly: false,
      readOnlyText: "",
      model: null,
      models: [],
      target: null,
      // Home-only
      homeMode: "chat",
      folders: [],
      selectedFolder: null,
      // The new chat's engines ([{mode, name, models, model}]) and the main machine's name.
      engines: [],
      machine: "",
      // A chat's engine and folder, shown in the toolbar.
      engine: "",
      folderLabel: "",
      members: [],
      error: null,
    };

    // The browser's floating picker: null, or { kind: "model" | "location", page: "root" | <mode> | <device> }.
    let picker = null;
    let pickerDir = 0; // 1 pushing a page, -1 going back: the page slides in from that side
    let inputFocused = false;
    let blurTimer = null;
    let lastTargetKey = "";

    let attachments = [];
    let openMenu = null; // "plus" | "model" | "folder" | null
    let errorText = null;
    let errorClearTimer = null;
    let draftTimer = null;
    let dragDepth = 0;

    // The / and @ menus. Commands and skills come from agy itself (the runner relays its
    // available_commands_update); agents are every agent on the board, ranked by the app (`Mentions.swift`).
    let complete = null; // { kind: "slash" | "mention", node, start, query, items, index }
    let completeSeq = 0;
    let completeDismissed = null; // "kind:start:node" of a menu closed with Escape
    let commandCache = { key: null, at: 0, list: [] };
    let voiceRecordings = []; // WAV paths of the voice inputs in this draft (Send Audio as Attachment)
    let voiceDrafts = []; // recordings kept on the device without text yet: [{id, seconds, state}]
    let mentions = []; // [{ tag: "@滑动引用", id: "swipe-quote" }] agents picked into the draft

    // Voice input: tap the mic to record, then tap send (stop and send) or cancel.
    const voice = {
      phase: "idle", // "idle" | "recording" | "finalizing"
      finishMode: "send", // "send" | "stop"
      preDraft: "",
      text: "",
      utterances: [],
      levels: new Array(VOICE_WAVE_BARS).fill(0.08),
    };

    // Persistent input node so typing / IME composition is never interrupted
    let inputEl = null;
    let composing = false;
    let compositionEndedAt = 0;
    let killBuffer = "";
    let lastWasKill = false;
    // Last markup written to each chrome element, so unchanged state is never rewritten
    const written = new WeakMap();

    function setHTML(el, html) {
      if (written.get(el) === html) return;
      written.set(el, html);
      el.innerHTML = html;
    }

    // macOS / iPadOS hardware keyboard Cocoa text bindings (Emacs-style Control keys),
    // which WebKit does not apply to contenteditable on its own.
    function emacsBinding(e) {
      if (!e.ctrlKey || e.metaKey || e.altKey || !hasHardwareKeyboard()) return false;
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
          killBuffer = lastWasKill ? (killBuffer + text) : text;
          lastWasKill = true;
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

    // Fast, zero-layout DOM text walker for contenteditable="plaintext-only": avoids reading
    // innerText, which forces a synchronous style+layout flush on every keystroke.
    function readInputText(el) {
      if (!el) return "";
      const kids = el.childNodes;
      const len = kids.length;
      if (len === 0) return "";
      if (len === 1) {
        const first = kids[0];
        if (first.nodeType === 3) return first.data;
        if (first.nodeName === "BR") return "";
      }
      let out = "";
      let lineStart = true;
      function walk(node, isRoot) {
        const children = node.childNodes;
        for (let i = 0; i < children.length; i += 1) {
          const child = children[i];
          if (child.nodeType === 3) {
            if (child.data) {
              out += child.data;
              lineStart = child.data.endsWith("\n");
            }
          } else if (child.nodeType === 1) {
            const tag = child.nodeName;
            if (tag === "BR") {
              if (!isRoot && children.length === 1) continue;
              if (isRoot && i === children.length - 1 && (lineStart || i === 0)) continue;
              out += "\n";
              lineStart = true;
            } else if (tag === "DIV" || tag === "P" || tag === "LI") {
              if (!lineStart) {
                out += "\n";
                lineStart = true;
              }
              const beforeLen = out.length;
              walk(child, false);
              if (i < children.length - 1 && (out.length === beforeLen || !lineStart)) {
                out += "\n";
                lineStart = true;
              }
            } else {
              walk(child, false);
            }
          }
        }
      }
      walk(el, true);
      return out;
    }

    function getText() {
      if (!inputEl) return "";
      let t = readInputText(inputEl);
      // WebKit leaves a single trailing newline in empty contenteditable
      if (t === "\n") t = "";
      // The zero-width space after a quote holds the empty line the caret sits on (insertQuote).
      return t.replace(/\r\n?/g, "\n").replace(/\u200b/g, "");
    }

    // The dock's height follows the text in the same task: a transcript that fills the field right
    // after the voice bar went away would otherwise leave --dock-height at the shorter panel until the
    // next frame (it hung below the window's foot in between).
    function setText(value) {
      if (!inputEl) return;
      inputEl.textContent = value || "";
      syncActionButton();
      syncHeight(true);
    }

    function focus() {
      if (!inputEl) return;
      // The composer is fixed and always in view: nothing to scroll to. (WebKit's own reveal scroll
      // ignores this; viewport.js keeps the composer in place through it with --vv-top.)
      inputEl.focus({ preventScroll: true });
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
      if (attachments.length > 0) return true;
      return getText().trim().length > 0;
    }

    function showError(msg, autoClearMs = 0) {
      clearTimeout(errorClearTimer);
      errorClearTimer = null;
      errorText = msg || null;
      renderError();
      if (errorText && autoClearMs > 0) {
        errorClearTimer = setTimeout(() => {
          errorClearTimer = null;
          if (errorText === msg) {
            errorText = null;
            renderError();
          }
        }, autoClearMs);
      }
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
      if (state.screen !== "chat" && state.screen !== "home") return;
      if (state.screen === "chat" && !state.sessionId) return;
      clearTimeout(draftTimer);
      const screen = state.screen;
      const sid = screen === "home" ? "" : state.sessionId;
      draftTimer = setTimeout(() => {
        draftTimer = null;
        if (state.screen === screen && (screen === "home" || state.sessionId === sid)) {
          post({ action: "draftChanged", sessionId: sid, text: getText() });
        }
      }, 150);
    }

    function clearDraft() {
      clearTimeout(draftTimer);
      draftTimer = null;
      lastWasKill = false;
      state.sending = false;
      voiceRecordings = [];
      setText("");
      attachments = [];
      errorText = null;
      renderAttachments();
      renderError();
      syncActionButton();
    }

    function submit(mode) {
      if (state.readOnly || state.sending) return;
      const rawText = expandMentions(getText().trim());
      if (!rawText && attachments.length === 0) return;
      closeComplete();
      mentions = [];
      const text = appendVoiceRecordings(
        rawText, voiceRecordings);
      voiceRecordings = [];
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
        const lead = leadingMember(text);
        const msg = {
          action: "send",
          sessionId: sid,
          text: lead ? lead.rest : text,
          mode: sendMode,
          attachments: payloadAtts,
        };
        if (lead) msg.targetId = lead.member.conversation;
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

    let lastActionBtn = null;
    let lastActionKey = "";
    function syncActionButton() {
      const voiceBtn = dock.querySelector(".voice-btn");
      const voiceDisabled = Boolean(state.sending);
      if (voiceBtn && voiceBtn.disabled !== voiceDisabled) voiceBtn.disabled = voiceDisabled;
      const btn = dock.querySelector(".send-btn");
      if (!btn) return;
      let kind, cls, disabled, label, html;
      if (state.sending) {
        kind = "sending";
        cls = "send-btn ready";
        disabled = true;
        label = "Sending";
        html = `<span class="spinner sm"></span>`;
      } else {
        const ready = canSendNow();
        if (state.screen === "chat" && state.working && !ready) {
          kind = "stop";
          cls = "send-btn stop";
          disabled = Boolean(state.stopping);
          label = state.stopping ? "Stopping" : "Stop";
          html = state.stopping ? `<span class="spinner sm"></span>` : sfIcon("stop.fill", 13);
        } else {
          kind = "send";
          cls = `send-btn${ready ? " ready" : ""}`;
          disabled = !ready;
          label = "Send";
          html = sfIcon("paperplane.fill", 22);
        }
      }
      const key = `${kind}|${cls}|${disabled ? 1 : 0}|${label}`;
      if (btn === lastActionBtn && key === lastActionKey) return;
      lastActionBtn = btn;
      lastActionKey = key;
      btn.className = cls;
      btn.disabled = disabled;
      btn.dataset.kind = kind;
      btn.setAttribute("aria-label", label);
      btn.innerHTML = html;
    }

    function positionMenu(menu) {
      if (!menu || menu.hidden) return;
      const vv = window.visualViewport;
      const vw = vv ? vv.width : window.innerWidth;
      const vh = vv ? vv.height : window.innerHeight;
      const pad = 8;

      menu.style.transform = "";
      const anchor = menu.parentElement;
      const anchorTop = anchor ? anchor.getBoundingClientRect().top : vh;
      const availH = Math.max(120, Math.floor(anchorTop - getSafeTop() - 16));
      menu.style.maxHeight = `${Math.min(260, availH)}px`;

      const r = menu.getBoundingClientRect();
      let dx = 0;
      if (r.right > vw - pad) dx = (vw - pad) - r.right;
      if (r.left + dx < pad) dx = pad - r.left;
      if (dx) menu.style.transform = `translateX(${Math.round(dx)}px)`;
    }

    // In the app the + and folder menus are the system's own (UIMenu, an NSMenu on the Mac): the page
    // hands native the rows of its hidden pop-menu and where the button is, and native answers with
    // menuPick and the row's index, which clicks that row here. A plain browser keeps the web menu.
    const nativeMenus = Boolean(window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.swarm);

    function menuRows(name) {
      const menu = dock.querySelector(`.pop-menu[data-menu="${name}"]`);
      return menu ? Array.from(menu.querySelectorAll(".pop-item")) : [];
    }

    function openNativeMenu(name) {
      const btn = dock.querySelector(`[data-menu-toggle="${name}"]`);
      if (!btn) return;
      const r = btn.getBoundingClientRect();
      const items = menuRows(name).map((b, index) => ({
        index,
        title: (b.querySelector(".pop-item-label")?.textContent || "").trim(),
        subtitle: (b.querySelector(".pop-item-value")?.textContent || "").trim() || undefined,
        icon: b.dataset.sf || undefined,
        checked: b.classList.contains("selected") || undefined,
        hidden: b.hidden,
      })).filter((i) => !i.hidden && i.title);
      if (!items.length) return;
      post({
        action: "menu",
        menu: name,
        rect: { x: Math.round(r.left), y: Math.round(r.top), w: Math.round(r.width), h: Math.round(r.height) },
        items,
      });
    }

    function pickMenu(name, index, id) {
      if (name === "picker") return pickNativePicker(id);
      const row = menuRows(name)[index];
      if (row) row.click();
    }

    // In the app the model and location pickers are the system's menu, like +: engine, then effort
    // and model; device, then folder.
    function nativePickerItems(kind) {
      const modelRows = (models, selected, mode) => {
        const families = groupModels(models);
        let family = null;
        let variant = null;
        for (const f of families) {
          const v = f.variants.find((x) => x.id === selected);
          if (v) { family = f; variant = v; }
        }
        const rows = [];
        if (variant && family.variants.length > 1) {
          rows.push({ inline: true, title: "", children: family.variants.map((v) => ({
            id: JSON.stringify(["model", mode, v.id]), title: effortLabel(v.effort) || "Default", checked: v.id === selected,
          })) });
        }
        rows.push({ inline: true, title: "", children: families.map((f) => ({
          id: JSON.stringify(["family", mode, f.name]), title: f.name, checked: f === family,
        })) });
        return rows;
      };
      if (kind === "model") {
        if (state.screen !== "home") return modelRows(state.models, state.model, currentEngineMode());
        const engines = enginesList();
        if (engines.length === 1) return modelRows(state.models, state.model, state.homeMode);
        return engines.map((e) => {
          const current = e.mode === state.homeMode;
          const selected = current ? state.model : e.model;
          return {
            title: e.name,
            subtitle: modelLabel(current ? state.models : e.models, selected) || undefined,
            icon: e.mode === "claude" ? "asterisk" : "sparkle",
            children: modelRows(current ? state.models : e.models, selected, e.mode),
          };
        });
      }
      const here = selectedLocation();
      const folderRow = (f) => ({
        id: JSON.stringify(["folder", f.path]),
        title: f.name,
        icon: f.home ? "house" : "folder",
        checked: (state.selectedFolder || "") === f.path,
      });
      const devs = devices();
      if (devs.length === 1) return devs[0].folders.map(folderRow);
      return devs.map((d) => ({
        title: d.name,
        subtitle: d.name === here.device.name ? here.folder.name : undefined,
        icon: d.main ? "laptopcomputer" : "cloud",
        children: d.folders.map(folderRow),
      }));
    }

    function openNativePicker(kind) {
      const chip = dock.querySelector(`[data-picker='${kind}']`);
      if (!chip) return;
      const r = chip.getBoundingClientRect();
      post({
        action: "menu",
        menu: "picker",
        rect: { x: Math.round(r.left), y: Math.round(r.top), w: Math.round(r.width), h: Math.round(r.height) },
        items: nativePickerItems(kind),
      });
    }

    function pickNativePicker(id) {
      let pick;
      try { pick = JSON.parse(id); } catch { return; }
      if (!Array.isArray(pick)) return;
      if (pick[0] === "folder") {
        state.selectedFolder = pick[1] || null;
        post({ action: "setFolder", folder: state.selectedFolder || "" });
        renderChips();
        return;
      }
      const [what, mode, value] = pick;
      if (what === "model") return pickModelFrom(mode, value);
      if (what === "family") {
        const e = state.screen === "home" ? enginesList().find((x) => x.mode === mode) : null;
        const models = e && mode !== state.homeMode ? e.models : state.models;
        const current = state.screen !== "home" || mode === state.homeMode ? state.model : (e && e.model);
        pickModelFrom(mode, familyVariant(models, value, current));
      }
    }

    function setOpenMenu(name) {
      openMenu = openMenu === name ? null : name;
      dock.querySelectorAll(".pop-menu").forEach((m) => {
        const show = m.dataset.menu === openMenu;
        m.hidden = !show;
        if (show) positionMenu(m);
        else m.style.transform = "";
      });
    }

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
      if (!id || id === state.model) return;
      state.model = id;
      renderMenusAndChrome();
      post({ action: "setModel", sessionId: state.sessionId || undefined, model: id });
    }

    function repositionMenus() {
      if (openMenu) {
        const active = dock.querySelector(`.pop-menu[data-menu="${openMenu}"]`);
        if (active && !active.hidden) positionMenu(active);
      }
    }

    // ---- Toolbar chips and their pickers ----

    const isPhone = () => document.documentElement.dataset.phone === "1";

    // Folders as devices: the main machine's folders have plain paths, another machine's are
    // "<machine>:<path>" (its home "<machine>:~"), named "<name> (<machine>)" by swarmd.
    function devices() {
      const main = state.machine || "This Mac";
      const list = [{ name: main, main: true, folders: [{ path: "", name: "Home", home: true }] }];
      const byName = new Map([[main, list[0]]]);
      for (const raw of state.folders || []) {
        const f = typeof raw === "string" ? { path: raw, name: folderBasename(raw) } : raw;
        const path = f.path || "";
        const m = /^([^/~:][^:]*):(.*)$/.exec(path);
        const machine = m ? m[1] : main;
        let d = byName.get(machine);
        if (!d) {
          d = { name: machine, main: false, folders: [] };
          byName.set(machine, d);
          list.push(d);
        }
        if (m && m[2] === "~") d.folders.unshift({ path, name: "Home", home: true });
        else d.folders.push({ path, name: String(f.name || folderBasename(path)).replace(` (${machine})`, "") });
      }
      return list;
    }

    function selectedLocation() {
      const sel = state.selectedFolder || "";
      for (const d of devices()) {
        const f = d.folders.find((x) => x.path === sel);
        if (f) return { device: d, folder: f };
      }
      const d = devices()[0];
      return { device: d, folder: d.folders[0] };
    }

    // The toolbar names a model without its maker and generation: "Gemini 4 Neon" is "Neon",
    // "Sonnet 5.5" is "Sonnet".
    function shortFamily(name) {
      const short = String(name || "").replace(/^(Gemini|Claude)\s+(\d+(\.\d+)?\s+)?/i, "").replace(/\s+\d+(\.\d+)?$/, "");
      return short || name;
    }

    function engineIcon(mode) {
      return sfIcon(mode === "claude" ? "asterisk" : "sparkle", 15);
    }

    function currentEngineMode() {
      if (state.screen === "home") return state.homeMode;
      return /claude/i.test(state.engine || "") ? "claude" : "chat";
    }

    const chipMain = (icon, label) => `${icon}<span class="chip-label">${esc(label)}</span>`;

    function renderChips() {
      const modelChip = dock.querySelector("[data-slot='model-chip']");
      const locChip = dock.querySelector("[data-slot='location-chip']");
      if (!modelChip || !locChip) return;
      const hasModels = state.models && state.models.length > 0;
      modelChip.hidden = !hasModels;
      if (hasModels) {
        // The model's name only: its effort is in the menu (the user, 2026-11-30).
        modelChip.classList.toggle("on", Boolean(picker && picker.kind === "model"));
        setHTML(modelChip, chipMain(engineIcon(currentEngineMode()), shortFamily(currentChoice().family.name)));
      }
      if (state.screen === "home") {
        const loc = selectedLocation();
        locChip.hidden = false;
        locChip.disabled = false;
        locChip.classList.toggle("on", Boolean(picker && picker.kind === "location"));
        setHTML(locChip, chipMain(sfIcon(loc.device.main ? "laptopcomputer" : "cloud", 16),
          loc.folder.home && !loc.device.main ? loc.device.name : loc.folder.name));
      } else {
        locChip.hidden = !state.folderLabel;
        locChip.disabled = true;
        locChip.classList.remove("on");
        if (state.folderLabel) setHTML(locChip, chipMain(sfIcon("folder", 16), state.folderLabel));
      }
    }

    function pickerRow({ attrs = "", icon = "", title, value = "", checked = false, nav = false }) {
      return `<button class="picker-row" type="button" ${attrs}>` +
        (icon ? `<span class="picker-icon">${icon}</span>` : "") +
        `<span class="picker-title">${esc(title)}</span>` +
        (value ? `<span class="picker-value">${esc(value)}</span>` : "") +
        (checked ? `<span class="picker-check">${sfIcon("checkmark", 16)}</span>` : "") +
        (nav ? `<span class="picker-chev">${sfIcon("chevron.right", 12)}</span>` : "") +
        `</button>`;
    }

    function enginesList() {
      if (state.engines && state.engines.length) return state.engines;
      return [{ mode: state.homeMode, name: state.homeMode === "claude" ? "Claude Code" : "Antigravity", models: state.models, model: state.model }];
    }

    function modelLabel(models, id) {
      for (const f of groupModels(models)) {
        const v = f.variants.find((x) => x.id === id);
        if (v) return f.name + (v.effort ? ` ${effortLabel(v.effort)}` : "");
      }
      return "";
    }

    // The page for one engine's models: families with a check, then the effort as a segmented control.
    function modelPage(models, selected, mode) {
      const families = groupModels(models);
      let family = families[0];
      let variant = null;
      for (const f of families) {
        const v = f.variants.find((x) => x.id === selected);
        if (v) { family = f; variant = v; }
      }
      const rows = families.map((f) => pickerRow({
        attrs: `data-pick-family="${esc(f.name)}" data-engine="${esc(mode)}"`,
        title: f.name,
        checked: Boolean(variant) && f === family,
      })).join("");
      let effort = "";
      if (variant && family.variants.length > 1) {
        effort = `<div class="picker-seg" role="radiogroup" aria-label="Effort">` +
          family.variants.map((v) => `<button type="button" role="radio" class="${v.id === selected ? "on" : ""}" aria-checked="${v.id === selected}" data-pick-model="${esc(v.id)}" data-engine="${esc(mode)}">${esc(effortLabel(v.effort) || "Default")}</button>`).join("") +
          `</div>`;
      }
      // The effort first: the families end the page, inside the panel's bottom corners.
      return `${effort}<div class="picker-group">${rows}</div>`;
    }

    function pickerPage() {
      if (!picker) return null;
      if (picker.kind === "model") {
        if (state.screen !== "home") {
          return { title: state.engine || "Model", back: false, body: modelPage(state.models, state.model, currentEngineMode()) };
        }
        if (picker.page === "root") {
          const rows = enginesList().map((e) => pickerRow({
            attrs: `data-picker-page="${esc(e.mode)}"`,
            icon: engineIcon(e.mode),
            title: e.name,
            value: e.mode === state.homeMode ? modelLabel(state.models, state.model) : modelLabel(e.models, e.model),
            checked: false,
            nav: true,
          })).join("");
          return { title: "Model", back: false, body: `<div class="picker-group">${rows}</div>` };
        }
        const e = enginesList().find((x) => x.mode === picker.page) || enginesList()[0];
        const selected = e.mode === state.homeMode ? state.model : null;
        return { title: e.name, back: true, body: modelPage(e.models, selected, e.mode) };
      }
      const devs = devices();
      const here = selectedLocation();
      if (picker.page === "root") {
        const rows = devs.map((d) => pickerRow({
          attrs: `data-picker-page="${esc(d.name)}"`,
          icon: sfIcon(d.main ? "laptopcomputer" : "cloud", 17),
          title: d.name,
          value: d.name === here.device.name ? here.folder.name : "",
          nav: true,
        })).join("");
        return { title: "Location", back: false, body: `<div class="picker-group">${rows}</div>` };
      }
      const d = devs.find((x) => x.name === picker.page) || devs[0];
      const rows = d.folders.map((f) => pickerRow({
        attrs: `data-pick-folder="${esc(f.path)}"`,
        icon: sfIcon(f.home ? "house" : "folder", 16),
        title: f.name,
        checked: (state.selectedFolder || "") === f.path,
      })).join("");
      return { title: d.name, back: true, body: `<div class="picker-group">${rows}</div>` };
    }

    // A plain browser has no system menu: the same two levels float above the chip as a glass menu,
    // closed by a tap outside. In the app every platform opens the system's menu (openNativePicker).
    function renderPicker() {
      const pop = dock.querySelector("[data-slot='picker-pop']");
      if (!pop) return;
      const page = pickerPage();
      if (!page) {
        if (!pop.hidden) { pop.hidden = true; setHTML(pop, ""); }
        return;
      }
      pop.hidden = false;
      const body = `<div class="picker-body${pickerDir ? (pickerDir > 0 ? " push" : " pop") : ""}">${page.body}</div>`;
      const nav = page.back
        ? `<div class="picker-nav"><button class="picker-btn" type="button" data-picker-back="1" aria-label="Back">${sfIcon("chevron.left", 15)}</button>` +
          `<div class="picker-name">${esc(page.title)}</div><span class="picker-btn-space"></span></div>`
        : "";
      const chip = dock.querySelector(`[data-picker='${picker.kind}']`);
      const row = dock.querySelector(".composer-row");
      if (chip && row) pop.style.left = `${Math.max(0, chip.getBoundingClientRect().left - row.getBoundingClientRect().left - 6)}px`;
      setHTML(pop, nav + body);
      pickerDir = 0;
    }

    function openPicker(kind) {
      if (kind === "location" && state.screen !== "home") return;
      if (nativeMenus) return openNativePicker(kind);
      if (picker && picker.kind === kind) return closePicker();
      picker = { kind, page: "root" };
      if (kind === "location") {
        // Straight to the folders when there is only one device.
        const devs = devices();
        if (devs.length === 1) picker.page = devs[0].name;
      }
      if (kind === "model" && state.screen === "home" && enginesList().length === 1) picker.page = enginesList()[0].mode;
      renderChips();
      renderPicker();
    }

    function closePicker() {
      if (!picker) return;
      picker = null;
      renderChips();
      renderPicker();
    }

    function pickModelFrom(mode, id) {
      if (!id) return;
      if (state.screen === "home" && mode && mode !== state.homeMode) {
        const e = enginesList().find((x) => x.mode === mode);
        state.homeMode = mode;
        if (e) state.models = e.models;
        post({ action: "setMode", mode });
        state.model = null;
      }
      pickModel(id);
      renderPicker();
    }

    // Keeps the effort when switching family: the nearest one, ties going up.
    function familyVariant(models, name, currentId) {
      const f = groupModels(models).find((x) => x.name === name);
      if (!f || !f.variants.length) return null;
      let cur = null;
      for (const g of groupModels(models)) {
        const v = g.variants.find((x) => x.id === currentId);
        if (v) cur = v.effort;
      }
      if (!cur) return (f.variants.find((v) => v.effort === "high") || f.variants[f.variants.length - 1]).id;
      const rank = EFFORT_RANK[cur] ?? 0;
      let best = f.variants[0];
      let bestD = Infinity;
      for (const v of f.variants) {
        const d = (EFFORT_RANK[v.effort] ?? 0) - rank;
        const ad = Math.abs(d) + (d < 0 ? 0.1 : 0);
        if (ad < bestD) { bestD = ad; best = v; }
      }
      return best.id;
    }

    // A tap on + or a chip opens a menu and must not take focus from the field: losing it would put
    // the keyboard down and fold the panel under the menu.
    dock.addEventListener("mousedown", (e) => { if (e.target.closest(".tool-chip, .plus-btn")) e.preventDefault(); });

    // The other members of this swarm as the draft names them: "@<name the app shows>", which goes
    // out as "@<id>" (the user knows the names, not the ids). Longest first, so one name that starts
    // another never takes its place.
    function memberTags() {
      return (state.members || [])
        .filter((m) => m.name && m.conversation && m.conversation !== state.sessionId)
        .map((m) => ({ tag: `@${m.label || m.name}`, id: m.name }))
        .sort((a, b) => b.tag.length - a.tag.length);
    }
    const tagEnds = (text, at) => at === text.length || /[\s,，.。:：;；!?！？)）]/.test(text[at]);
    function memberTagAt(text, i, tags) {
      if (text[i] !== "@" || (i > 0 && !/\s/.test(text[i - 1]))) return null;
      return (tags || memberTags()).find((t) => text.startsWith(t.tag, i) && tagEnds(text, i + t.tag.length)) || null;
    }
    // The draft without its leading "@name " (a member's name, or any @word).
    function withoutLeadingTag(text) {
      const t = memberTagAt(text, 0);
      if (t && /\s/.test(text[t.tag.length] || "")) return text.slice(t.tag.length + 1);
      return text.replace(/^@\S+\s/, "");
    }

    // A member to send to is written into the draft as "@name ", not shown as a chip.
    function applyTarget(t) {
      const key = t && t.name ? `${t.id || ""}:${t.name}` : "";
      if (key === lastTargetKey) return;
      lastTargetKey = key;
      if (!key || !inputEl) return;
      const tag = `@${t.label || t.name} `;
      const text = getText().replace(/\u200b/g, "");
      if (!text.startsWith(tag)) {
        setText(tag + withoutLeadingTag(text));
        scheduleDraftSync();
      }
    }

    // The member a draft starting with "@name " goes to, and the text without the tag.
    function leadingMember(text) {
      const m = /^@(\S+)\s+/.exec(text);
      if (!m) return null;
      const member = (state.members || []).find((x) => x.name === m[1] && x.conversation && x.conversation !== state.sessionId);
      return member ? { member, rest: text.slice(m[0].length) } : null;
    }

    function renderMenusAndChrome() {
      renderChips();
      applyTarget(state.target);
      renderPicker();

      if (inputEl) {
        const ph = "Ask anything";
        if (inputEl.getAttribute("data-placeholder") !== ph) {
          inputEl.setAttribute("data-placeholder", ph);
          // WebKit can keep drawing the old attr() text in ::before after the attribute changes
          // (a worker's "Message <name>" stayed after switching chats): flipping a class that a
          // rule names makes it restyle the pseudo-element.
          inputEl.classList.toggle("ph-flip");
        }
      }

      syncActionButton();
      renderError();
    }

    // ---- / and @ menus ----

    function caretContext() {
      // The text node holding the caret and the caret's offset in it, plus all text before the caret.
      const sel = window.getSelection();
      if (!inputEl || !sel || !sel.rangeCount || !sel.isCollapsed) return null;
      const node = sel.anchorNode;
      if (!node || node.nodeType !== 3 || !inputEl.contains(node)) return null;
      const range = document.createRange();
      range.selectNodeContents(inputEl);
      range.setEnd(node, sel.anchorOffset);
      return { node, offset: sel.anchorOffset, before: range.toString() };
    }

    function findToken() {
      const ctx = caretContext();
      if (!ctx) return null;
      const local = ctx.node.data.slice(0, ctx.offset);
      // A slash command only as the message's first word, as in agy (after an "@member " tag).
      const slash = /^\/([^\s/]*)$/.exec(withoutLeadingTag(ctx.before).replace(/^\s+/, ""));
      if (slash) {
        return { kind: "slash", node: ctx.node, start: ctx.offset - slash[1].length - 1, end: ctx.offset, query: slash[1] };
      }
      const at = /(^|\s)@([^\s@]*)$/.exec(local);
      if (at) {
        return { kind: "mention", node: ctx.node, start: ctx.offset - at[2].length - 1, end: ctx.offset, query: at[2] };
      }
      return null;
    }

    function completeScope() {
      if (state.screen === "chat" && state.sessionId) return `session=${encodeURIComponent(state.sessionId)}`;
      return state.selectedFolder ? `folder=${encodeURIComponent(state.selectedFolder)}` : "";
    }

    function updateComplete() {
      if (!inputEl || state.readOnly || state.screen === "none" || voice.phase !== "idle") return closeComplete();
      const tok = findToken();
      if (!tok) {
        completeDismissed = null;
        return closeComplete();
      }
      const id = `${tok.kind}:${tok.start}`;
      if (completeDismissed && completeDismissed.id === id && completeDismissed.node === tok.node) return closeComplete();
      completeDismissed = null;
      const prevIndex = complete && complete.kind === tok.kind && complete.query === tok.query ? complete.index : 0;
      complete = Object.assign({}, complete && complete.kind === tok.kind ? { items: complete.items } : { items: [] }, tok, { index: prevIndex });
      const seq = ++completeSeq;
      if (tok.kind === "slash") {
        loadCommands().then((list) => {
          if (seq !== completeSeq || !complete) return;
          complete.items = rankCommands(list, tok.query);
          complete.index = Math.min(complete.index, Math.max(0, complete.items.length - 1));
          renderComplete();
        });
        return;
      }
      // Every agent on the board, ranked by the app.
      const session = state.screen === "chat" && state.sessionId ? state.sessionId : "";
      fetchJSON(`/v1/complete/agents?session=${encodeURIComponent(session)}&q=${encodeURIComponent(tok.query)}`)
        .then((res) => {
          if (seq !== completeSeq || !complete) return;
          complete.items = ((res && res.items) || []).map((it) => Object.assign({ kind: "agent" }, it));
          complete.index = Math.min(complete.index, Math.max(0, complete.items.length - 1));
          renderComplete();
        })
        .catch(() => {});
    }

    function loadCommands() {
      const key = completeScope();
      if (commandCache.key === key && performance.now() - commandCache.at < 60000) {
        return Promise.resolve(commandCache.list);
      }
      return fetchJSON(`/v1/complete/commands${key ? "?" + key : ""}`)
        .then((res) => {
          const list = (res && res.commands) || [];
          commandCache = { key, at: performance.now(), list };
          return list;
        })
        .catch(() => commandCache.list || []);
    }

    function rankCommands(list, query) {
      const q = (query || "").toLowerCase();
      if (!q) return list.map((c) => Object.assign({ kind: "command" }, c));
      const scored = [];
      for (const c of list) {
        const n = c.name.toLowerCase();
        let score = null;
        if (n === q) score = 0;
        else if (n.startsWith(q)) score = 1;
        else if (n.split(/[-_:]/).some((w) => w.startsWith(q))) score = 2;
        else if (q.length >= 2 && n.includes(q)) score = 3;
        else if (q.length >= 3 && (c.description || "").toLowerCase().includes(q)) score = 4;
        if (score !== null) scored.push([score, c]);
      }
      scored.sort((a, b) => a[0] - b[0]);
      return scored.map(([, c]) => Object.assign({ kind: "command" }, c));
    }

    function renderComplete() {
      const menu = dock.querySelector("[data-slot='complete']");
      if (!menu) return;
      const items = complete ? complete.items : [];
      if (!complete || !items.length) {
        if (!menu.hidden) {
          menu.hidden = true;
          setHTML(menu, "");
        }
        return;
      }
      const html = items.map((it, i) => {
        let title;
        let detail;
        if (it.kind === "command") {
          title = `/${it.name}`;
          detail = it.description || "";
        } else {
          title = it.label || it.name;
          detail = it.detail || "";
        }
        return `<div class="complete-item${i === complete.index ? " active" : ""}" role="option" data-complete-idx="${i}"` +
          ` aria-selected="${i === complete.index ? "true" : "false"}">` +
          `<span class="complete-icon">${it.kind === "agent" && window.Bloub ? window.Bloub.svg({ shape: it.shape, face: it.face, color: it.color }, 20) : sym("bolt", 17)}</span>` +
          `<span class="complete-title">${esc(title)}</span>` +
          (detail ? `<span class="complete-detail">${esc(detail)}</span>` : "") +
          `</div>`;
      }).join("");
      menu.hidden = false;
      setHTML(menu, html);
      const active = menu.querySelector(".complete-item.active");
      if (active && typeof active.scrollIntoView === "function") active.scrollIntoView({ block: "nearest" });
    }

    function closeComplete() {
      completeSeq += 1;
      if (!complete) return;
      complete = null;
      renderComplete();
    }

    function dismissComplete() {
      if (complete) completeDismissed = { id: `${complete.kind}:${complete.start}`, node: complete.node };
      closeComplete();
    }

    function completeKey(e) {
      const items = complete.items || [];
      const ctrl = e.ctrlKey && !e.metaKey && !e.altKey;
      const k = String(e.key || "");
      if (k === "Escape") {
        dismissComplete();
        return true;
      }
      if (!items.length) return false;
      if (k === "ArrowDown" || (ctrl && k.toLowerCase() === "n")) {
        complete.index = (complete.index + 1) % items.length;
        renderComplete();
        return true;
      }
      if (k === "ArrowUp" || (ctrl && k.toLowerCase() === "p")) {
        complete.index = (complete.index - 1 + items.length) % items.length;
        renderComplete();
        return true;
      }
      if ((k === "Enter" && !e.shiftKey && !e.altKey && !e.metaKey) || (k === "Tab" && !e.shiftKey)) {
        pickComplete(complete.index);
        return true;
      }
      return false;
    }

    function pickComplete(index) {
      if (!complete || !inputEl) return;
      const it = complete.items[index];
      const tok = complete;
      if (!it || !tok.node || !inputEl.contains(tok.node)) return closeComplete();
      let insert;
      if (it.kind === "command") insert = `/${it.name} `;
      else {
        const tag = `@${it.label || it.name}`;
        mentions = mentions.filter((m) => m.tag !== tag).concat([{ tag, id: it.name }]);
        post({ action: "mentioned", name: it.name, session: it.session || "" });
        insert = `${tag} `;
      }
      const node = tok.node;
      const end = Math.min(node.data.length, Math.max(tok.end, tok.start));
      node.data = node.data.slice(0, tok.start) + insert + node.data.slice(end);
      const sel = window.getSelection();
      if (sel) {
        const range = document.createRange();
        range.setStart(node, tok.start + insert.length);
        range.collapse(true);
        sel.removeAllRanges();
        sel.addRange(range);
      }
      completeDismissed = null;
      closeComplete();
      inputEl.focus();
      syncActionButton();
      scheduleDraftSync();
      syncHeight(true);
    }

    function expandMentions(text) {
      // "@<name the app shows>" of a member or of an agent picked from the menu goes out as "@<its id>",
      // which the runner links to that agent. A hand-typed "@id" stays as it is.
      if (!text) return text;
      const seen = new Set();
      const tags = memberTags().concat(mentions).filter((t) => !seen.has(t.tag) && seen.add(t.tag))
        .sort((a, b) => b.tag.length - a.tag.length);
      if (!tags.length) return text;
      let out = "";
      let i = 0;
      while (i < text.length) {
        const hit = memberTagAt(text, i, tags);
        if (hit) {
          out += `@${hit.id}`;
          i += hit.tag.length;
        } else {
          out += text[i];
          i += 1;
        }
      }
      return out;
    }

    function ensureScaffold() {
      if (state.screen === "none") {
        dock.hidden = true;
        observeComposerBody();
        return;
      }
      dock.hidden = false;

      if (state.readOnly) {
        inputEl = null;
        lastActionBtn = null;
        lastActionKey = "";
        slot.innerHTML = `<div class="composer-inner"><div class="readonly-pill glass">${esc(state.readOnlyText || "Read only: from the Antigravity app")}</div></div>`;
        observeComposerBody();
        return;
      }

      if (inputEl && slot.contains(inputEl)) {
        renderMenusAndChrome();
        observeComposerBody();
        return;
      }

      const waveBarsHtml = Array.from({ length: VOICE_WAVE_BARS }, () => `<span class="voice-wave-bar"></span>`).join("");
      slot.innerHTML = `
        <div class="composer-inner">
          <div class="composer-error" hidden></div>
          <div class="composer-voice-drafts" hidden></div>
          <div class="composer-row">
            <div class="composer-box glass">
              <div class="att-strip" hidden></div>
              <div class="composer-voice-preview" hidden></div>
              <div class="menu-anchor plus-anchor">
                <button class="plus-btn" type="button" data-menu-toggle="plus" aria-label="Add photos or files">${sfIcon("plus", 20)}</button>
                <div class="pop-menu" data-menu="plus" hidden>
                  <button class="pop-item" type="button" data-pick="photos" data-sf="photo">${sym("image", 18)}<span class="pop-item-label">Photos</span></button>
                  <button class="pop-item" type="button" data-pick="files" data-sf="paperclip">${sym("attach_file", 18)}<span class="pop-item-label">Files</span></button>
                </div>
              </div>
              <div class="composer-bar">
                <div class="composer-input" contenteditable="plaintext-only" role="textbox" aria-multiline="true" spellcheck="false" autocorrect="off" data-placeholder="Ask anything"></div>
                <button class="voice-btn" type="button" aria-label="Voice input">${sfIcon("mic", 17)}</button>
                <button class="send-btn" type="button" data-kind="send" aria-label="Send" disabled>${sfIcon("paperplane.fill", 22)}</button>
              </div>
              <button class="tool-chip" type="button" data-picker="model" data-slot="model-chip" hidden></button>
              <button class="tool-chip" type="button" data-picker="location" data-slot="location-chip" hidden></button>
              <div class="composer-voice-bar" hidden>
                <button class="voice-slot voice-cancel" type="button" data-voice-action="cancel" aria-label="Cancel voice input">${sfIcon("xmark", 15)}</button>
                <div class="voice-center">
                  <div class="voice-wave" aria-hidden="true">${waveBarsHtml}</div>
                </div>
                <button class="voice-slot voice-stop" type="button" data-voice-action="stop" aria-label="Stop recording">${sfIcon("stop.fill", 13)}</button>
                <button class="voice-slot voice-send" type="button" data-voice-action="send" aria-label="Stop and send">${sfIcon("paperplane.fill", 22)}</button>
              </div>
            </div>
            <div class="complete-menu" data-slot="complete" role="listbox" hidden></div>
            <div class="picker-pop glass" data-slot="picker-pop" hidden></div>
          </div>
        </div>`;

      inputEl = slot.querySelector(".composer-input");
      lastActionBtn = null;
      lastActionKey = "";
      bindInputEvents();
      renderAttachments();
      renderMenusAndChrome();
      renderVoiceUI();
      renderVoiceDrafts();
      observeComposerBody();
    }

    function bindInputEvents() {
      if (!inputEl) return;

      inputEl.addEventListener("compositionstart", () => { composing = true; });
      inputEl.addEventListener("compositionend", () => {
        composing = false;
        compositionEndedAt = performance.now();
      });

      inputEl.addEventListener("input", () => {
        if (!composing && inputEl.childNodes.length === 1 && inputEl.firstChild.nodeName === "BR") inputEl.textContent = "";
        if (!composing && voiceRecordings.length && !inputEl.textContent.trim()) voiceRecordings = [];
        if (errorText) showError(null);
        syncActionButton();
        scheduleDraftSync();
        if (!composing) updateComplete();
        });
      inputEl.addEventListener("compositionend", () => setTimeout(updateComplete, 0));
      inputEl.addEventListener("keyup", (e) => {
        if (e.key === "ArrowLeft" || e.key === "ArrowRight" || e.key === "Home" || e.key === "End") updateComplete();
      });
      inputEl.addEventListener("click", () => updateComplete());
      inputEl.addEventListener("blur", () => setTimeout(() => {
        if (!inputEl || document.activeElement !== inputEl) closeComplete();
      }, 120));
      inputEl.addEventListener("focus", () => {
        clearTimeout(blurTimer);
        inputFocused = true;
        });
      // The panel stays open through a tap on its own buttons (focus comes back or a picker opens).
      inputEl.addEventListener("blur", () => {
        clearTimeout(blurTimer);
        blurTimer = setTimeout(() => {
          inputFocused = Boolean(inputEl) && document.activeElement === inputEl;
            }, 220);
      });

      inputEl.addEventListener("mousedown", () => { lastWasKill = false; });
      inputEl.addEventListener("pointerdown", () => { lastWasKill = false; });

      inputEl.addEventListener("keydown", (e) => {
        // Strict Chinese / Japanese / Korean IME composition guard
        // WebKit can deliver the Return or Escape that commits/cancels a candidate after compositionend.
        if (e.isComposing || composing || e.keyCode === 229 || e.which === 229) return;
        if ((e.key === "Enter" || e.key === "Escape") && performance.now() - compositionEndedAt < 80) return;
        if (voice.phase !== "idle") return;

        const modOnly = e.key === "Control" || e.key === "Shift" || e.key === "Alt" || e.key === "Meta";
        const keyChar = (e.code && /^Key[A-Z]$/.test(e.code)) ? e.code.slice(3).toLowerCase() : String(e.key || "").toLowerCase();
        const isCtrlK = e.ctrlKey && !e.metaKey && !e.altKey && !e.shiftKey && keyChar === "k";
        if (!modOnly && !isCtrlK) lastWasKill = false;

        if (complete && completeKey(e)) {
          e.preventDefault();
          return;
        }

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
          // Plain Enter: steer on Mac or when a hardware keyboard is attached; newline on touch soft keyboard
          if (!e.ctrlKey && hasHardwareKeyboard()) {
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
      });

      inputEl.addEventListener("paste", (e) => {
        lastWasKill = false;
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

    // A pick from the / or @ menu keeps the keyboard up and the caret where it was.
    const completeDown = (e) => {
      const row = e.target.closest && e.target.closest("[data-complete-idx]");
      if (!row) return;
      e.preventDefault();
      if (e.type === "pointerdown" && complete) {
        complete.index = Number(row.dataset.completeIdx) || 0;
        renderComplete();
      }
    };
    dock.addEventListener("mousedown", completeDown);
    dock.addEventListener("pointerdown", completeDown);
    dock.addEventListener("mousemove", (e) => {
      const row = e.target.closest && e.target.closest("[data-complete-idx]");
      if (!row || !complete) return;
      const i = Number(row.dataset.completeIdx) || 0;
      if (i !== complete.index) {
        complete.index = i;
        dock.querySelectorAll(".complete-item").forEach((el, j) => el.classList.toggle("active", j === i));
      }
    });

    // Delegated clicks inside composer dock
    dock.addEventListener("click", (e) => {
      const completeRow = e.target.closest("[data-complete-idx]");
      if (completeRow) {
        pickComplete(Number(completeRow.dataset.completeIdx) || 0);
        return;
      }
      const toggle = e.target.closest("[data-menu-toggle]");
      if (toggle) {
        e.stopPropagation();
        if (nativeMenus) openNativeMenu(toggle.dataset.menuToggle);
        else setOpenMenu(toggle.dataset.menuToggle);
        return;
      }

      const pick = e.target.closest("[data-pick]");
      if (pick) {
        setOpenMenu(null);
        post({ action: pick.dataset.pick === "photos" ? "pickPhotos" : "pickFiles" });
        return;
      }

      const chip = e.target.closest("[data-picker]");
      if (chip) {
        if (!chip.disabled) openPicker(chip.dataset.picker);
        return;
      }
      if (e.target.closest("[data-picker-back]")) {
        if (picker) { picker.page = "root"; pickerDir = -1; renderPicker(); }
        return;
      }
      const pageBtn = e.target.closest("[data-picker-page]");
      if (pageBtn && picker) {
        picker.page = pageBtn.dataset.pickerPage;
        pickerDir = 1;
        renderPicker();
        return;
      }
      const famBtn = e.target.closest("[data-pick-family]");
      if (famBtn) {
        const mode = famBtn.dataset.engine;
        const e2 = state.screen === "home" ? enginesList().find((x) => x.mode === mode) : null;
        const models = e2 ? e2.models : state.models;
        const current = state.screen !== "home" || mode === state.homeMode ? state.model : (e2 && e2.model);
        pickModelFrom(mode, familyVariant(models, famBtn.dataset.pickFamily, current));
        return;
      }
      const effBtn = e.target.closest("[data-pick-model]");
      if (effBtn) {
        pickModelFrom(effBtn.dataset.engine, effBtn.dataset.pickModel);
        return;
      }

      const folderBtn = e.target.closest("[data-pick-folder]");
      if (folderBtn) {
        state.selectedFolder = folderBtn.dataset.pickFolder || null;
        post({ action: "setFolder", folder: state.selectedFolder || "" });
        closePicker();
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

      const voiceBtn = e.target.closest(".voice-btn");
      if (voiceBtn && !voiceBtn.disabled) {
        if (e.button === 0 && !e.ctrlKey) startVoiceClick();
        return;
      }

      const voiceAction = e.target.closest("[data-voice-action]");
      if (voiceAction && !voiceAction.disabled) {
        // Stop raises no on-screen keyboard; with a keyboard attached the cursor goes back to the field.
        voice.editAfter = voiceAction.dataset.voiceAction === "stop" && hasHardwareKeyboard();
        finishVoiceClick(voiceAction.dataset.voiceAction);
        return;
      }
      // A tap on the field while recording stops it and goes on to edit the text.
      if (voice.phase === "recording" && e.target.closest(".composer-voice-preview")) {
        voice.editAfter = true;
        finishVoiceClick("stop");
        return;
      }

      const draftAction = e.target.closest("[data-voice-draft]");
      if (draftAction) {
        const row = draftAction.closest(".voice-draft");
        if (row) post({ action: "voiceDraft", id: row.dataset.id, op: draftAction.dataset.voiceDraft });
        return;
      }

      const sendBtn = e.target.closest(".send-btn");
      if (sendBtn && !sendBtn.disabled) {
        if (sendBtn.dataset.kind === "stop") {
          stop();
        } else {
          submit("steer");
        }
      }
    });

    // Close popovers on outside click
    document.addEventListener("click", (e) => {
      if (openMenu && !e.target.closest(".menu-anchor")) setOpenMenu(null);
    });
    document.addEventListener("pointerdown", (e) => {
      if (picker && !dock.contains(e.target)) closePicker();
    }, true);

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
    function resetDrag() {
      dragDepth = 0;
      dropRing.hidden = true;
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
    window.addEventListener("dragleave", (e) => {
      if (e.relatedTarget == null) {
        resetDrag();
        return;
      }
      if (dragDepth <= 0) return;
      dragDepth -= 1;
      if (dragDepth === 0) dropRing.hidden = true;
    });
    window.addEventListener("dragend", resetDrag);
    window.addEventListener("blur", resetDrag);
    window.addEventListener("drop", (e) => {
      resetDrag();
      if (state.screen === "none" || state.readOnly) return;
      if (e.dataTransfer && e.dataTransfer.files && e.dataTransfer.files.length) {
        e.preventDefault();
        addFiles(e.dataTransfer.files);
      }
    });

    // Dynamically track floating dock height and composer-midline bottom mask
    let lastDockHeight = -1;
    let lastMaskHeight = -1;
    let lastMaskFade = -1;
    let observedBodyEl = null;

    function getComposerBody() {
      return slot.querySelector(".composer-box, .readonly-pill");
    }

    function syncMask() {
      if (!mask) return;
      const bodyEl = getComposerBody();
      if (dock.hidden || !bodyEl) {
        mask.hidden = true;
        if (lastMaskHeight !== 0) {
          lastMaskHeight = 0;
          document.documentElement.style.setProperty("--composer-mask-height", "0px");
        }
        if (lastMaskFade !== 0) {
          lastMaskFade = 0;
          document.documentElement.style.setProperty("--composer-mask-fade", "0px");
        }
        return;
      }
      const dockRect = dock.getBoundingClientRect();
      const bodyRect = bodyEl.getBoundingClientRect();
      if (bodyRect.height <= 0 || dockRect.height <= 0) {
        mask.hidden = true;
        return;
      }
      const half = bodyRect.height / 2;
      const midY = bodyRect.top + half;
      const maskHeight = Math.max(0, Number((dockRect.bottom - midY).toFixed(2)));
      const fadeHeight = Math.max(0, Math.min(maskHeight, Number(half.toFixed(2))));
      mask.hidden = maskHeight <= 0;
      if (maskHeight !== lastMaskHeight) {
        lastMaskHeight = maskHeight;
        document.documentElement.style.setProperty("--composer-mask-height", `${maskHeight}px`);
      }
      if (fadeHeight !== lastMaskFade) {
        lastMaskFade = fadeHeight;
        document.documentElement.style.setProperty("--composer-mask-fade", `${fadeHeight}px`);
      }
    }

    // ---- Voice input: tap mic to record, tap send or cancel ----

    function renderVoiceWave() {
      const waveEl = slot.querySelector(".voice-wave");
      if (!waveEl) return;
      const bars = waveEl.children;
      const isFinalizing = voice.phase === "finalizing";
      for (let i = 0; i < bars.length && i < voice.levels.length; i += 1) {
        const raw = isFinalizing ? 0.14 : voice.levels[i];
        const weighted = Math.max(0.14, Math.min(1, 0.14 + raw * 0.86 * VOICE_WAVE_WEIGHTS[i]));
        bars[i].style.transform = `scaleY(${weighted.toFixed(3)})`;
      }
    }

    function renderVoicePreview() {
      const previewEl = slot.querySelector(".composer-voice-preview");
      if (!previewEl) return;
      if (voice.phase === "idle") {
        previewEl.hidden = true;
        setHTML(previewEl, "");
        return;
      }
      // Shown from the first moment, empty: it is the field while recording, with the field's background.
      previewEl.hidden = false;
      const hasPre = voice.preDraft.trim().length > 0;
      const { confirmed, pending } = splitVoicePreview(voice.text, voice.utterances);
      let confirmedFull = "";
      let pendingFull = "";
      if (voice.phase === "finalizing") {
        confirmedFull = joinDraftAndVoice(voice.preDraft, voice.text);
      } else if (confirmed) {
        const trailingSpace = /\s+$/.exec(confirmed)?.[0] || "";
        confirmedFull = joinDraftAndVoice(voice.preDraft, confirmed) + (pending ? trailingSpace : "");
        pendingFull = pending;
      } else {
        confirmedFull = voice.preDraft;
        if (pending) {
          const joined = joinDraftAndVoice(voice.preDraft, pending);
          pendingFull = voice.preDraft ? joined.slice(voice.preDraft.length) : joined;
        }
      }
      const html = (confirmedFull ? `<span class="voice-confirmed">${esc(confirmedFull)}</span>` : "") +
        (pendingFull ? `<span class="voice-pending">${esc(pendingFull)}</span>` : "");
      setHTML(previewEl, html);
      previewEl.scrollTop = previewEl.scrollHeight;
    }

    function renderVoiceUI() {
      const row = slot.querySelector(".composer-row");
      const box = slot.querySelector(".composer-box");
      const bar = slot.querySelector(".composer-bar");
      const voiceBar = slot.querySelector(".composer-voice-bar");
      if (!row || !box || !bar || !voiceBar) return;

      const active = voice.phase !== "idle";
      const finalizing = voice.phase === "finalizing";
      row.classList.toggle("is-voice", active);
      box.classList.toggle("voice-active", active);
      if (active) box.dataset.voicePhase = voice.phase;
      else delete box.dataset.voicePhase;
      bar.setAttribute("aria-hidden", active ? "true" : "false");
      voiceBar.hidden = !active;

      const cancelBtn = voiceBar.querySelector(".voice-cancel");
      const sendBtn = voiceBar.querySelector(".voice-send");
      const stopBtn = voiceBar.querySelector(".voice-stop");
      const spinning = (mode) => finalizing && voice.finishMode === mode;
      if (cancelBtn) cancelBtn.disabled = finalizing;
      if (stopBtn) {
        stopBtn.disabled = finalizing;
        setHTML(stopBtn, spinning("stop") ? `<span class="spinner sm"></span>` : sfIcon("stop.fill", 13));
      }
      if (sendBtn) {
        sendBtn.disabled = finalizing;
        setHTML(sendBtn, spinning("send") ? `<span class="spinner sm"></span>` : sfIcon("paperplane.fill", 22));
      }

      renderVoicePreview();
      renderVoiceWave();
      syncHeight(true);
    }

    function exitVoiceToIdle(restorePreDraft) {
      const restored = voice.preDraft;
      voice.phase = "idle";
      voice.finishMode = "send";
      voice.text = "";
      voice.utterances = [];
      voice.levels = new Array(VOICE_WAVE_BARS).fill(0.08);
      if (restorePreDraft) {
        setText(restored);
      }
      renderVoiceUI();
    }

    function canVoiceStartClick() {
      if (state.screen !== "chat" && state.screen !== "home") return false;
      if (state.readOnly || state.sending || dock.hidden) return false;
      if (voice.phase !== "idle") return false;
      if (!inputEl || !slot.contains(inputEl)) return false;
      return true;
    }

    function startVoiceClick() {
      if (!canVoiceStartClick()) return;
      setOpenMenu(null);
      showError(null);
      const sel = window.getSelection();
      if (sel && !sel.isCollapsed) sel.removeAllRanges();
      if (document.activeElement && typeof document.activeElement.blur === "function") {
        document.activeElement.blur();
      }
      voice.preDraft = getText();
      voice.text = "";
      voice.utterances = [];
      voice.levels = new Array(VOICE_WAVE_BARS).fill(0.06);
      voice.phase = "recording";
      voice.finishMode = "send";
      renderVoiceUI();
      post({ action: "voiceStart", sessionId: state.sessionId || undefined });
    }

    function finishVoiceClick(action) {
      if (voice.phase !== "recording") return false;
      if (action === "cancel") {
        exitVoiceToIdle(true);
        post({ action: "voiceCancel" });
        return true;
      }
      if (action !== "stop" && action !== "send") return false;
      voice.phase = "finalizing";
      voice.finishMode = action;
      renderVoiceUI();
      post({ action: "voiceEnd", mode: action });
      return true;
    }

    // Enter while no field has the cursor (a keyboard is attached) sends the draft waiting in the composer,
    // e.g. one dictated with the cursor elsewhere. Other keys are left alone: a letter typed with no field
    // focused skips the input method, so it cannot be handed on to the composer as Chinese.
    function handleUnfocusedEnter() {
      if (!inputEl || !slot.contains(inputEl) || dock.hidden || state.readOnly) return false;
      if (voice.phase !== "idle" || openMenu || picker || complete || !hasHardwareKeyboard()) return false;
      const a = document.activeElement;
      if (a && a !== document.body && (a.isContentEditable || /^(INPUT|TEXTAREA|SELECT|BUTTON|A)$/.test(a.tagName))) return false;
      if (!canSendNow()) return false;
      focus();
      submit("steer");
      return true;
    }

    // Enter (and ⌘D) end recording from the keyboard: the text stays in the draft and the box takes the
    // caret, so a second Enter sends it.
    function handleVoiceEnter() {
      if (voice.phase !== "recording") return false;
      voice.editAfter = true;
      return finishVoiceClick("stop");
    }

    // Recordings kept on the device that have no text yet (the stream broke, the chat closed mid-recording,
    // a long one was cancelled): one row each above the composer while they are transcribed, or with a
    // retry when that failed. Their text arrives later as a "final" and goes into the draft.
    function formatVoiceSeconds(total) {
      const s = Math.max(0, Math.round(Number(total) || 0));
      return `${Math.floor(s / 60)}:${String(s % 60).padStart(2, "0")}`;
    }

    function renderVoiceDrafts() {
      const el = slot.querySelector(".composer-voice-drafts");
      if (!el) return;
      if (!voiceDrafts.length) {
        el.hidden = true;
        setHTML(el, "");
        return;
      }
      el.hidden = false;
      setHTML(el, voiceDrafts.map((d) => {
        const busy = d.state === "transcribing";
        const status = busy ? "Transcribing" : (d.state === "failed" ? "Not transcribed" : "");
        return `<div class="voice-draft glass" data-id="${esc(d.id)}">
          ${sym("graphic_eq", 18)}
          <span class="voice-draft-label">Recording ${formatVoiceSeconds(d.seconds)}</span>
          <span class="voice-draft-status">${busy ? `<span class="spinner sm"></span>` : ""}${status}</span>
          ${busy ? "" : `<button class="voice-draft-btn" type="button" data-voice-draft="transcribe" aria-label="Transcribe recording">${sym("refresh", 18)}</button>`}
          <button class="voice-draft-btn" type="button" data-voice-draft="discard" aria-label="Discard recording">${sfIcon("xmark", 13)}</button>
        </div>`;
      }).join(""));
      syncHeight(true);
    }

    function handleVoiceEvent(msg) {
      if (!msg || typeof msg !== "object") return;
      switch (msg.kind) {
        case "drafts": {
          voiceDrafts = Array.isArray(msg.items) ? msg.items : [];
          renderVoiceDrafts();
          break;
        }
        case "level": {
          if (voice.phase !== "recording") return;
          const lvl = Math.max(0, Math.min(1, Number(msg.level) || 0));
          // Symmetric center-out wave: push new sample into the center and ripple outward
          const next = voice.levels.slice();
          const mid = Math.floor(VOICE_WAVE_BARS / 2);
          for (let i = 0; i < mid - 1; i += 1) next[i] = next[i + 1];
          for (let i = VOICE_WAVE_BARS - 1; i > mid; i -= 1) next[i] = next[i - 1];
          const live = Math.max(0.06, lvl);
          next[mid - 1] = live;
          next[mid] = live;
          voice.levels = next;
          renderVoiceWave();
          break;
        }
        case "partial": {
          if (voice.phase === "idle") return;
          voice.text = String(msg.text || "");
          voice.utterances = Array.isArray(msg.utterances) ? msg.utterances : [];
          renderVoicePreview();
          syncHeight(true);
          break;
        }
        case "finalizing": {
          if (voice.phase === "idle") return;
          voice.phase = "finalizing";
          if (msg.mode === "send" || msg.mode === "stop") voice.finishMode = msg.mode;
          renderVoiceUI();
          break;
        }
        case "final": {
          // The device keeps the recording until the text is in the draft; tell it once it is.
          const ack = () => { if (msg.draftId) post({ action: "voiceDelivered", draftId: String(msg.draftId) }); };
          if (voice.phase === "idle") {
            // A recording that outlived its composer, transcribed from the device's copy: add it to the draft.
            const recovered = String(msg.text || "").trim();
            if (recovered && !inputEl) return;
            if (recovered) {
              if (msg.audioPath) voiceRecordings.push(String(msg.audioPath));
              setText(joinDraftAndVoice(getText(), recovered));
              scheduleDraftSync();
            }
            ack();
            return;
          }
          ack();
          const mode = (msg.mode === "send" || msg.mode === "stop") ? msg.mode : voice.finishMode;
          const pre = voice.preDraft;
          const finalVoice = String(msg.text || "").trim();
          exitVoiceToIdle(false);
          if (finalVoice && msg.audioPath) voiceRecordings.push(String(msg.audioPath));
          if (mode === "send") {
            if (!finalVoice) {
              setText(pre);
              return;
            }
            const combined = joinDraftAndVoice(pre, finalVoice);
            setText(combined);
            submit("steer");
            return;
          }
          const combined = joinDraftAndVoice(pre, finalVoice);
          setText(combined);
          // The stop button leaves the keyboard down; a tap on the field ended it to edit.
          if (voice.editAfter) focus();
          voice.editAfter = false;
          scheduleDraftSync();
          break;
        }
        case "cancelled": {
          if (voice.phase === "idle") return;
          exitVoiceToIdle(true);
          break;
        }
        case "error": {
          const wasActive = voice.phase !== "idle";
          if (wasActive) exitVoiceToIdle(true);
          showError(msg.message || "Voice input failed", 4000);
          break;
        }
        default:
          break;
      }
    }

    // A call in the middle of a change can measure a passing height: ending voice input drops the
    // voice bar (shorter) and then fills in the text (as tall as before), in one task. The
    // ResizeObserver sees no change across that task and never corrects it, so the box stayed placed
    // for the shorter height and hung below the window (the user, Mac, build 314). Each call therefore
    // measures once more in the next frame, before it is painted.
    let remeasure = 0;
    function syncHeight(notify) {
      const h = dock.hidden ? 0 : Math.ceil(dock.getBoundingClientRect().height);
      if (h !== lastDockHeight) {
        lastDockHeight = h;
        document.documentElement.style.setProperty("--dock-height", `${h}px`);
        if (notify && onHeightChange) onHeightChange(h);
      }
      syncMask();
      if (!remeasure) {
        remeasure = requestAnimationFrame(() => {
          syncHeight(true);
          remeasure = 0;
        });
      }
      return h;
    }

    let ro = null;
    function observeComposerBody() {
      if (!ro) return;
      const next = getComposerBody();
      if (next === observedBodyEl) return;
      if (observedBodyEl) ro.unobserve(observedBodyEl);
      observedBodyEl = next;
      if (observedBodyEl) ro.observe(observedBodyEl, { box: "border-box" });
    }

    if (typeof ResizeObserver !== "undefined") {
      ro = new ResizeObserver(() => {
        syncHeight(true);
      });
      // Border box: the safe area and keyboard inset are the dock's padding, and a padding change alone
      // must update the height too (with the content box the variable kept the old height, so the last
      // line ran under the composer and the jump-to-bottom button sat on it).
      ro.observe(dock, { box: "border-box" });
    }

    function handleEscape() {
      if (complete) {
        dismissComplete();
        return true;
      }
      if (voice.phase !== "idle") {
        exitVoiceToIdle(true);
        post({ action: "voiceCancel" });
        return true;
      }
      if (openMenu) {
        setOpenMenu(null);
        return true;
      }
      if (picker) {
        closePicker();
        return true;
      }
      if (!state.readOnly && state.screen === "chat" && state.working) {
        stop();
        return true;
      }
      return false;
    }

    function configureLayoutSig(s) {
      const mSig = (s.models || []).map((m) => (m && m.id ? `${m.id}:${m.name || m.label || ""}` : "")).join(",");
      const fSig = (s.folders || []).map((f) => (typeof f === "string" ? f : `${f && f.path || ""}:${f && f.name || ""}`)).join(",");
      const eSig = (s.engines || []).map((e) => (e ? `${e.mode}:${e.name}:${e.model || ""}:${(e.models || []).length}` : "")).join(",");
      return `${s.screen}|${s.sessionId || ""}|${s.readOnly ? 1 : 0}|${s.readOnlyText || ""}|${s.placeholder || ""}|` +
        `${s.model || ""}|${mSig}|${s.homeMode || ""}|${s.selectedFolder || ""}|${fSig}|${eSig}|` +
        `${s.machine || ""}|${s.engine || ""}|${s.folderLabel || ""}|${s.error || ""}`;
    }
    function configureBtnSig(s) {
      return `${s.screen}|${s.working ? 1 : 0}|${s.sending ? 1 : 0}|${s.stopping ? 1 : 0}|${s.readOnly ? 1 : 0}`;
    }
    function configureTargetSig(t) {
      return t && t.name ? `${t.id || ""}:${t.name}:${t.label || ""}` : "";
    }
    let lastLayoutSig = "";
    let lastBtnSig = "";
    let lastTgtSig = "";

    return {
      configure(next, optsCfg) {
        const sessionChanged = next.screen !== state.screen || next.sessionId !== state.sessionId;
        const hasDraft = Boolean(optsCfg && typeof optsCfg.draft === "string");
        if (sessionChanged && draftTimer) {
          clearTimeout(draftTimer);
          draftTimer = null;
          if ((state.screen === "chat" && state.sessionId) || state.screen === "home") {
            post({ action: "draftChanged", sessionId: state.screen === "home" ? "" : state.sessionId, text: getText() });
          }
        }
        state = Object.assign({}, state, next);
        if (sessionChanged || state.readOnly) {
          resetDrag();
          if (voice.phase !== "idle") exitVoiceToIdle(true);
        }
        const layoutSig = configureLayoutSig(state);
        const btnSig = configureBtnSig(state);
        const tgtSig = configureTargetSig(state.target);
        const dockOk = state.screen === "none" ? dock.hidden : !dock.hidden;
        const scaffoldOk = state.screen === "none" || state.readOnly ? dockOk : (dockOk && Boolean(inputEl && slot.contains(inputEl)));
        if (!sessionChanged && !hasDraft && scaffoldOk && layoutSig === lastLayoutSig) {
          if (btnSig !== lastBtnSig) {
            lastBtnSig = btnSig;
            syncActionButton();
          }
          if (tgtSig !== lastTgtSig) {
            lastTgtSig = tgtSig;
            if (inputEl) applyTarget(state.target);
          }
          return;
        }
        lastLayoutSig = layoutSig;
        lastBtnSig = btnSig;
        lastTgtSig = tgtSig;
        ensureScaffold();
        if (sessionChanged) {
          attachments = [];
          errorText = null;
          openMenu = null;
          picker = null;
          lastTargetKey = "";
          lastWasKill = false;
          mentions = [];
          closeComplete();
          renderAttachments();
          renderError();
          if (!hasDraft) {
            setText("");
          }
        }
        if (hasDraft) {
          setText(optsCfg.draft);
        }
        if (inputEl) applyTarget(state.target);
        syncHeight(false);
      },
      // Adds the quote at the end of the draft and leaves the caret on a new line under it.
      // `unique`: a quote the draft already holds is not added again. `focus: false` (a swipe on
      // touch) leaves the keyboard down. Returns whether the draft changed.
      insertQuote(rawText, opts = {}) {
        if (state.screen !== "chat" || state.readOnly) return false;
        const quoted = quoteLines(rawText);
        if (!quoted) return false;
        const draft = getText().replace(/\s+$/, "");
        if (opts.unique && `\n${draft}\n`.includes(`\n${quoted}\n`)) return false;
        setText(`${draft ? draft + "\n\n" : ""}${quoted}\n\u200b`);
        if (opts.focus !== false) focus();
        syncHeight(false);
        scheduleDraftSync();
        return true;
      },
      appendAttachments: appendNativeAttachments,
      addFiles,
      focus,
      submit,
      clearDraft,
      handleEscape,
      handleVoiceEnter,
      handleUnfocusedEnter,
      isComposingRecently: () => composing || (performance.now() - compositionEndedAt < 80),
      isInputFocused: () => Boolean(inputEl && document.activeElement === inputEl),
      repositionMenus,
      /** Opens + (native menu) or the model and location pickers (self-check launch argument -menu). */
      openMenu: (which) => (which === "plus" ? openNativeMenu(which) : openPicker(which === "folder" ? "location" : "model")),
      pickMenu,
      pickModel,
      setStopping(on) {
        if (Boolean(state.stopping) === Boolean(on)) return;
        state.stopping = Boolean(on);
        syncActionButton();
      },
      setTarget(target) {
        state.target = target || null;
        lastTargetKey = "";
        renderMenusAndChrome();
      },
      // The Voice Input command (⌘D): starts recording, or stops it like Enter.
      toggleVoice() {
        if (voice.phase === "idle") startVoiceClick();
        else handleVoiceEnter();
      },
      getAttachments: () => attachments.slice(),
      getText,
      syncHeight: () => syncHeight(false),
      handleVoiceEvent,
      getVoiceState: () => ({
        phase: voice.phase,
        finishMode: voice.finishMode,
        preDraft: voice.preDraft,
        text: voice.text,
      }),
    };
  }

  window.SwarmComposer = { create: createComposer, prettyModel, groupModels, closestVariant };
})();
