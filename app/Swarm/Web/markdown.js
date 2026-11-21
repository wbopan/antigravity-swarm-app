// Self-contained GFM Markdown renderer & syntax highlighter for Swarm.
// Zero external dependencies, offline-ready, strict HTML escaping.
"use strict";

(function () {
  function escapeHtml(value) {
    return String(value ?? "").replace(/[&<>"']/g, (ch) => ({
      "&": "&amp;",
      "<": "&lt;",
      ">": "&gt;",
      '"': "&quot;",
      "'": "&#39;",
    })[ch]);
  }

  function safeUrl(raw) {
    const trimmed = String(raw ?? "").trim();
    if (!trimmed) return "";
    if (/^(https?:|mailto:|swarm:|blob:|data:image\/)/i.test(trimmed)) return trimmed;
    if (trimmed.startsWith("/") || trimmed.startsWith("#")) return trimmed;
    return "";
  }

  // ---- Lightweight syntax highlighter ---------------------------------------

  const KW_COMMON = new Set([
    "async", "await", "break", "case", "catch", "class", "const", "continue",
    "default", "def", "defer", "del", "do", "elif", "else", "enum", "export",
    "extends", "extension", "false", "fileprivate", "finally", "fn", "for",
    "from", "func", "guard", "if", "impl", "import", "in", "init", "interface",
    "internal", "is", "lambda", "let", "match", "mut", "new", "nil", "none",
    "None", "not", "null", "open", "or", "override", "package", "pass",
    "private", "protocol", "pub", "public", "raise", "return", "self", "Self",
    "static", "struct", "super", "switch", "this", "throw", "throws", "trait",
    "true", "True", "False", "try", "type", "typeof", "undefined", "use",
    "var", "void", "where", "while", "with", "yield", "final", "actor", "some",
    "any", "nonisolated", "MainActor",
  ]);

  const KW_SH = new Set([
    "if", "then", "else", "elif", "fi", "for", "in", "do", "done", "while",
    "case", "esac", "function", "export", "local", "return", "exit", "set",
    "echo", "cd", "git", "sudo", "bash", "sh", "zsh",
  ]);

  function highlightDiff(code) {
    return code.split("\n").map((line) => {
      const e = escapeHtml(line);
      if (line.startsWith("+") && !line.startsWith("+++")) return `<span class="tok-add">${e}</span>`;
      if (line.startsWith("-") && !line.startsWith("---")) return `<span class="tok-del">${e}</span>`;
      if (line.startsWith("@@")) return `<span class="tok-type">${e}</span>`;
      return e;
    }).join("\n");
  }

  function highlight(code, lang) {
    const l = String(lang || "").toLowerCase().trim();
    if (l === "diff" || l === "patch") return highlightDiff(code);
    if (l === "text" || l === "txt" || l === "plain") return escapeHtml(code);

    const isShell = l === "sh" || l === "bash" || l === "zsh" || l === "shell";
    const isPy = l === "py" || l === "python";
    const isJson = l === "json";
    const kws = isShell ? KW_SH : KW_COMMON;

    const out = [];
    let i = 0;
    const n = code.length;

    while (i < n) {
      const ch = code[i];
      const next = code[i + 1];

      // Line comments
      if ((!isJson && ch === "/" && next === "/") || ((isPy || isShell || l === "yaml" || l === "yml" || l === "toml") && ch === "#")) {
        let j = code.indexOf("\n", i);
        if (j === -1) j = n;
        out.push(`<span class="tok-com">${escapeHtml(code.slice(i, j))}</span>`);
        i = j;
        continue;
      }

      // Block comments
      if (!isJson && ch === "/" && next === "*") {
        let j = code.indexOf("*/", i + 2);
        j = j === -1 ? n : j + 2;
        out.push(`<span class="tok-com">${escapeHtml(code.slice(i, j))}</span>`);
        i = j;
        continue;
      }

      // Triple-quoted strings (Python / Swift)
      if ((ch === '"' || ch === "'") && code[i + 1] === ch && code[i + 2] === ch) {
        const delim = ch + ch + ch;
        let j = code.indexOf(delim, i + 3);
        j = j === -1 ? n : j + 3;
        out.push(`<span class="tok-str">${escapeHtml(code.slice(i, j))}</span>`);
        i = j;
        continue;
      }

      // Single / double / template strings
      if (ch === '"' || ch === "'" || ch === "`") {
        let j = i + 1;
        while (j < n) {
          if (code[j] === "\\") { j += 2; continue; }
          if (code[j] === ch) { j += 1; break; }
          if (ch !== "`" && code[j] === "\n") break;
          j += 1;
        }
        const raw = code.slice(i, j);
        // JSON property keys
        if (isJson && ch === '"') {
          let k = j;
          while (k < n && (code[k] === " " || code[k] === "\t")) k += 1;
          if (code[k] === ":") {
            out.push(`<span class="tok-prop">${escapeHtml(raw)}</span>`);
            i = j;
            continue;
          }
        }
        out.push(`<span class="tok-str">${escapeHtml(raw)}</span>`);
        i = j;
        continue;
      }

      // Numbers
      if (/[0-9]/.test(ch) && (i === 0 || !/[A-Za-z0-9_$]/.test(code[i - 1]))) {
        let j = i;
        if (ch === "0" && (next === "x" || next === "X")) {
          j += 2;
          while (j < n && /[0-9a-fA-F_]/.test(code[j])) j += 1;
        } else {
          while (j < n && /[0-9._eE+-]/.test(code[j])) {
            if ((code[j] === "+" || code[j] === "-") && code[j - 1] !== "e" && code[j - 1] !== "E") break;
            j += 1;
          }
        }
        out.push(`<span class="tok-num">${escapeHtml(code.slice(i, j))}</span>`);
        i = j;
        continue;
      }

      // Decorators / Swift attributes
      if (ch === "@" && /[A-Za-z_]/.test(next || "")) {
        let j = i + 1;
        while (j < n && /[A-Za-z0-9_]/.test(code[j])) j += 1;
        out.push(`<span class="tok-kw">${escapeHtml(code.slice(i, j))}</span>`);
        i = j;
        continue;
      }

      // Identifiers & keywords
      if (/[A-Za-z_$]/.test(ch)) {
        let j = i + 1;
        while (j < n && /[A-Za-z0-9_$]/.test(code[j])) j += 1;
        const word = code.slice(i, j);
        if (kws.has(word)) {
          out.push(`<span class="tok-kw">${escapeHtml(word)}</span>`);
        } else if (/^[A-Z][A-Za-z0-9_]*$/.test(word) && word.length > 1) {
          out.push(`<span class="tok-type">${escapeHtml(word)}</span>`);
        } else if (code[j] === "(") {
          out.push(`<span class="tok-fn">${escapeHtml(word)}</span>`);
        } else {
          out.push(escapeHtml(word));
        }
        i = j;
        continue;
      }

      out.push(escapeHtml(ch));
      i += 1;
    }

    return out.join("");
  }

  // ---- Inline Markdown ------------------------------------------------------

  function renderInline(src) {
    const tokens = [];
    const hold = (html) => {
      const idx = tokens.length;
      tokens.push(html);
      return `\u0000T${idx}\u0000`;
    };

    // 1. Protect inline code spans first
    let s = String(src ?? "").replace(/(`+)([^`]+?)\1/g, (_, _ticks, inner) => {
      const special = api.inlineCode && api.inlineCode(inner);
      return hold(special || `<code>${escapeHtml(inner)}</code>`);
    });

    // 2. Escape remaining raw HTML
    s = escapeHtml(s);

    // 3. Images ![alt](url)
    s = s.replace(/!\[([^\]]*)\]\(([^)\s]+)\)/g, (_, alt, url) => {
      const safe = safeUrl(url);
      if (!safe) return alt;
      return hold(`<img src="${escapeHtml(safe)}" alt="${alt}" loading="lazy">`);
    });

    // 4. Links [label](url)
    s = s.replace(/\[([^\]]+)\]\(([^)\s]+)\)/g, (_, label, url) => {
      const safe = safeUrl(url);
      if (!safe) return label;
      return hold(`<a href="${escapeHtml(safe)}" rel="noopener noreferrer">${label}</a>`);
    });

    // 5. Bare URLs
    s = s.replace(/(^|[\s(>])(https?:\/\/[^\s<)]+[^\s<).,!?:;\]])/g, (m, pre, url) => {
      return pre + hold(`<a href="${escapeHtml(url)}" rel="noopener noreferrer">${url}</a>`);
    });

    // 6. Bold / Italic / Strikethrough
    s = s.replace(/\*\*([^*]+?)\*\*/g, "<strong>$1</strong>");
    s = s.replace(/__([^_]+?)__/g, "<strong>$1</strong>");
    s = s.replace(/~~([^~]+?)~~/g, "<del>$1</del>");
    s = s.replace(/(^|[^\w*])\*([^*\n]+?)\*(?!\*)/g, "$1<em>$2</em>");
    s = s.replace(/(^|[^\w_])_([^_\n]+?)_(?!\w)/g, "$1<em>$2</em>");

    // Restore placeholders
    s = s.replace(/\u0000T(\d+)\u0000/g, (_, idx) => tokens[Number(idx)] || "");
    return s;
  }

  // ---- Block Markdown -------------------------------------------------------

  function parseTableRow(line) {
    let body = line.trim();
    if (body.startsWith("|")) body = body.slice(1);
    if (body.endsWith("|")) body = body.slice(0, -1);
    return body.split("|").map((cell) => cell.trim());
  }

  function isTableDivider(line) {
    const cells = parseTableRow(line);
    return cells.length > 0 && cells.every((c) => /^:?-{2,}:?$/.test(c));
  }

  function renderCodeBlock(code, lang) {
    const cleanLang = String(lang || "").trim().split(/\s+/)[0] || "";
    const highlighted = highlight(code, cleanLang);
    return `<div class="md-code">` +
      `<div class="md-code-head">` +
      `<span class="md-code-lang">${escapeHtml(cleanLang || "code")}</span>` +
      `<button class="md-copy-btn" type="button" data-copy-code="1">` +
      `<span class="sym" style="--sym-url:url('symbols/content_copy.svg');--sym-size:13px"></span>` +
      `<span>Copy</span></button></div>` +
      `<pre><code>${highlighted}</code></pre></div>`;
  }

  const LIST_ITEM = /^(\s*)([-*+]|\d+[.)])\s+(.+)$/;

  // Removes the indentation the non-blank lines share.
  function dedent(lines) {
    const widths = lines.filter((l) => l.trim()).map((l) => l.match(/^\s*/)[0].length);
    if (!widths.length) return "";
    const cut = Math.min(...widths);
    return lines.map((l) => l.slice(Math.min(cut, l.match(/^\s*/)[0].length))).join("\n");
  }

  function render(markdown) {
    const text = String(markdown ?? "").replace(/\r\n?/g, "\n").trim();
    if (!text) return "";

    const lines = text.split("\n");
    const out = [];
    let i = 0;

    while (i < lines.length) {
      const raw = lines[i];
      const trimmed = raw.trim();

      if (!trimmed) { i += 1; continue; }

      // Fenced code block (``` or ~~~)
      const fence = trimmed.match(/^(`{3,}|~{3,})(.*)$/);
      if (fence) {
        const marker = fence[1][0];
        const len = fence[1].length;
        const lang = fence[2].trim();
        const codeLines = [];
        i += 1;
        while (i < lines.length) {
          const close = lines[i].trim();
          if (close.startsWith(marker.repeat(len)) && close.replace(new RegExp(`\\${marker}`, "g"), "").trim() === "") {
            i += 1;
            break;
          }
          codeLines.push(lines[i]);
          i += 1;
        }
        out.push(renderCodeBlock(codeLines.join("\n"), lang));
        continue;
      }

      // Heading
      const heading = trimmed.match(/^(#{1,6})\s+(.+)$/);
      if (heading) {
        const level = heading[1].length;
        out.push(`<h${level}>${renderInline(heading[2].trim())}</h${level}>`);
        i += 1;
        continue;
      }

      // Horizontal rule
      if (/^([-*_])\1{2,}$/.test(trimmed.replace(/\s+/g, ""))) {
        out.push("<hr>");
        i += 1;
        continue;
      }

      // GFM Table
      if (trimmed.includes("|") && i + 1 < lines.length && isTableDivider(lines[i + 1])) {
        const header = parseTableRow(lines[i]);
        const aligns = parseTableRow(lines[i + 1]).map((c) => {
          if (c.startsWith(":") && c.endsWith(":")) return "center";
          if (c.endsWith(":")) return "right";
          return "left";
        });
        const bodyRows = [];
        i += 2;
        while (i < lines.length) {
          const rowLine = lines[i].trim();
          if (!rowLine || !rowLine.includes("|")) break;
          bodyRows.push(parseTableRow(rowLine));
          i += 1;
        }
        // A cell's content in one span, so a card line has exactly two parts: the column name and the value.
        const cellHtml = (cell) => {
          const html = renderInline(cell ?? "");
          return html ? `<span>${html}</span>` : "";
        };
        const heads = header.map((cell) => renderInline(cell));
        // Each cell carries its column's name, so a narrow screen can show a row as a card of "name  value" lines.
        const labels = heads.map((h) => h.replace(/<[^>]*>/g, "").replace(/"/g, "&quot;"));
        const ths = heads.map((h, idx) => `<th style="text-align:${aligns[idx] || "left"}">${h}</th>`).join("");
        const trs = bodyRows.map((row) =>
          `<tr>${header.map((_, idx) => `<td data-label="${labels[idx]}" style="text-align:${aligns[idx] || "left"}">${cellHtml(row[idx])}</td>`).join("")}</tr>`
        ).join("");
        const cols = Math.min(Math.max(header.length, 1), 8);
        out.push(`<div class="md-table-wrap md-cols-${cols}"><table><thead><tr>${ths}</tr></thead><tbody>${trs}</tbody></table></div>`);
        continue;
      }

      // Blockquote
      if (trimmed.startsWith(">")) {
        const qLines = [];
        while (i < lines.length && lines[i].trim().startsWith(">")) {
          qLines.push(lines[i].trim().replace(/^>\s?/, ""));
          i += 1;
        }
        out.push(`<blockquote>${render(qLines.join("\n"))}</blockquote>`);
        continue;
      }

      // Lists (unordered / ordered / task list). Lines indented under an item (wrapped
      // text, code blocks, nested lists) belong to it, and blank lines between items keep
      // one list, so numbering runs on across code blocks.
      const listStart = raw.match(LIST_ITEM);
      if (listStart) {
        const indent = listStart[1].length;
        const ordered = /^\d/.test(listStart[2]);
        const tag = ordered ? "ol" : "ul";
        const first = ordered ? parseInt(listStart[2], 10) : 1;
        const items = [];
        while (i < lines.length) {
          const m = lines[i].match(LIST_ITEM);
          if (!m || m[1].length > indent + 1 || /^\d/.test(m[2]) !== ordered) break;
          i += 1;
          const body = [];
          while (i < lines.length) {
            const line = lines[i];
            if (line.trim() && line.match(/^\s*/)[0].length <= indent + 1) break;
            body.push(line);
            i += 1;
          }
          while (body.length && !body[body.length - 1].trim()) body.pop();
          // Lines right under the item that start no block of their own continue its text.
          const textLines = [m[3]];
          while (body.length && body[0].trim() && !/^(`{3,}|~{3,}|#{1,6}\s|>)/.test(body[0].trim()) && !LIST_ITEM.test(body[0])) {
            textLines.push(body.shift().trim());
          }
          const rest = dedent(body);
          const task = !ordered && m[3].match(/^\[( |x|X)\]\s+(.+)$/);
          if (task) {
            const checked = task[1].toLowerCase() === "x";
            items.push(`<li class="task-item"><span class="task-box${checked ? " checked" : ""}">${checked ? "✓" : ""}</span><span>${renderInline(task[2])}</span></li>`);
          } else {
            items.push(`<li>${textLines.map(renderInline).join("<br>")}${rest ? render(rest) : ""}</li>`);
          }
          // A blank line continues the list only when another item of it follows.
          let j = i;
          while (j < lines.length && !lines[j].trim()) j += 1;
          const next = j < lines.length && lines[j].match(LIST_ITEM);
          if (j > i) {
            if (!next || next[1].length > indent + 1 || /^\d/.test(next[2]) !== ordered) break;
            i = j;
          }
        }
        out.push(`<${tag}${ordered && first !== 1 ? ` start="${first}"` : ""}>${items.join("")}</${tag}>`);
        continue;
      }

      // Paragraph
      const para = [];
      while (i < lines.length) {
        const cur = lines[i];
        const curT = cur.trim();
        if (!curT) break;
        if (/^(`{3,}|~{3,})/.test(curT)) break;
        if (/^#{1,6}\s+/.test(curT)) break;
        if (curT.startsWith(">")) break;
        if (/^(\s*)([-*+]|\d+[.)])\s+/.test(cur)) break;
        if (/^([-*_])\1{2,}$/.test(curT.replace(/\s+/g, ""))) break;
        if (curT.includes("|") && i + 1 < lines.length && isTableDivider(lines[i + 1])) break;
        para.push(renderInline(curT));
        i += 1;
      }
      if (para.length) out.push(`<p>${para.join("<br>")}</p>`);
    }

    return out.join("");
  }

  // inlineCode(text) may return HTML to show instead of a plain code span (the app links member names).
  const api = { render, highlight, escapeHtml, inlineCode: null };
  window.SwarmMarkdown = api;
})();
