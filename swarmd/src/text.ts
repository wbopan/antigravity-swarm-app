// Pure helpers: names, channels, mentions, the machine:path and engine/model spellings, plain-text helpers.

export const RESERVED = new Set(["user", "all", "agentix", "system"]);

export function slug(text: string): string {
  const s = text.toLowerCase().replace(/[^a-z0-9]+/g, "-").replace(/^-+|-+$/g, "").slice(0, 24).replace(/-+$/, "");
  return s;
}

/** `base`, or base-2, base-3 … when taken. */
export function uniqueName(base: string, taken: (name: string) => boolean): string {
  let name = slug(base) || "agent";
  if (!/^[a-z0-9]/.test(name)) name = "a" + name;
  if (!taken(name) && !RESERVED.has(name)) return name;
  for (let i = 2; ; i++) {
    const candidate = `${name.slice(0, 24 - String(i).length - 1)}-${i}`;
    if (!taken(candidate)) return candidate;
  }
}

/** A channel's id (letters, digits, - _ .), or null. Channels are flat; a leading / or # is ignored. */
export function channelOf(text: string): string | null {
  const s = text.trim().replace(/^[/#]/, "");
  return /^[A-Za-z0-9][A-Za-z0-9_.-]{0,39}$/.test(s) ? s : null;
}

/** The names a post calls on: @name not glued to a word, an address or a path before it. */
export function mentions(text: string): string[] {
  const out: string[] = [];
  for (const m of text.matchAll(/(^|[^A-Za-z0-9_./@-])@([a-z0-9][a-z0-9_-]*)/g)) {
    const name = m[2].replace(/[-_]+$/, "");
    if (!out.includes(name)) out.push(name);
  }
  return out;
}

export interface Place { machine: string; path: string }

/** "path", "machine:path" or "machine:" against the caller's own place. */
export function parseCwd(input: string | undefined, own: Place | null, machines: Record<string, { home: string }>): Place | string {
  const text = (input ?? "").trim();
  if (!text) return own ?? "cwd is required: write machine:path";
  const colon = text.indexOf(":");
  if (colon > 0 && text.slice(0, colon) in machines) {
    const machine = text.slice(0, colon);
    return { machine, path: text.slice(colon + 1).trim() || machines[machine].home || "~" };
  }
  if (colon > 0 && /^[a-z0-9][a-z0-9-]*$/i.test(text.slice(0, colon)) && !text.slice(colon + 1).startsWith("\\")) {
    return `unknown machine "${text.slice(0, colon)}"`;
  }
  if (!own) return "cwd needs a machine: write machine:path";
  return { machine: own.machine, path: text };
}

export interface EngineInfo { models: string[]; default: string }
export interface Model { engine: string; model: string }

/** "model", "engine/model" or "engine" against the caller's own engine. */
export function parseModel(input: string | undefined, own: Model | null, engines: Record<string, EngineInfo>): Model | string {
  const text = (input ?? "").trim();
  if (!text) return own ?? "model is required: write engine/model";
  if (text in engines) return { engine: text, model: engines[text].default };
  const slash = text.indexOf("/");
  if (slash > 0) {
    const engine = text.slice(0, slash), model = text.slice(slash + 1);
    if (!(engine in engines)) return `unknown engine "${engine}"`;
    if (!engines[engine].models.includes(model)) return `engine ${engine} has no model "${model}"`;
    return { engine, model };
  }
  if (!own) return "model needs an engine: write engine/model";
  if (!(own.engine in engines) || !engines[own.engine].models.includes(text)) return `engine ${own.engine} has no model "${text}"`;
  return { engine: own.engine, model: text };
}

export function cut(text: string, limit: number): string {
  const flat = text.replace(/\s+/g, " ").trim();
  return flat.length <= limit ? flat : `${flat.slice(0, limit)} … (cut, ${text.length} characters in full)`;
}

export function stamp(ts: number): string {
  return new Date(ts + 8 * 3600_000).toISOString().slice(0, 16).replace("T", " ");
}
