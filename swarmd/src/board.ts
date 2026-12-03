// The board itself: agents, posts, conversations, the wake rule and the nine tools.
// It knows nothing about Workers; hub.ts gives it SQLite and the runners' sockets.

import { channelOf, cut, mentions, parseCwd, parseModel, slug, stamp, uniqueName } from "./text";
import type { EngineInfo } from "./text";

export type Row = Record<string, any>;
export interface Sql { exec(query: string, ...bindings: any[]): { toArray(): Row[] } }
/** The runners' connections, by machine name. */
export interface Link {
  connected(machine: string): boolean; send(machine: string, message: object): boolean;
  /** Asks to be woken (`due`) at this time, in ms, if nothing earlier is set. */
  alarm?(at: number): void;
}

const PAGE = 30;
/** How many agents outside the caller's group `agents` lists, one line each. */
const OTHERS = 60;
const SYSTEM = "agentix";

// An agent's `name` column is its id: unique, what `to` and every tool's `agent` argument use. `display_name` is
// what the app calls it (the id when empty), `brief_title` one line on what it is doing, shown under the name.
const SCHEMA = `
CREATE TABLE IF NOT EXISTS agents (
  name TEXT PRIMARY KEY, token TEXT NOT NULL UNIQUE, parent TEXT, channel TEXT NOT NULL,
  machine TEXT NOT NULL, cwd TEXT NOT NULL, engine TEXT NOT NULL, model TEXT NOT NULL,
  display_name TEXT NOT NULL DEFAULT '', brief_title TEXT NOT NULL DEFAULT '', session_id TEXT, working INTEGER NOT NULL DEFAULT 0, turn INTEGER NOT NULL DEFAULT 0,
  delivered INTEGER NOT NULL, wait_channel TEXT, wait_since INTEGER, last_post INTEGER,
  created INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0);
CREATE TABLE IF NOT EXISTS posts (seq INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT NOT NULL, sender TEXT NOT NULL, title TEXT NOT NULL DEFAULT '', text TEXT NOT NULL, ts INTEGER NOT NULL);
-- Who each post is addressed to. Until 2026-11-30 these were the @names in its text, hence the name.
CREATE TABLE IF NOT EXISTS mentions (name TEXT NOT NULL, seq INTEGER NOT NULL, PRIMARY KEY (name, seq)) WITHOUT ROWID;
CREATE TABLE IF NOT EXISTS steps (agent TEXT NOT NULL, step INTEGER NOT NULL, role TEXT NOT NULL, tool TEXT, text TEXT NOT NULL, ts INTEGER NOT NULL, key TEXT, PRIMARY KEY (agent, step)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS steps_key ON steps (agent, key) WHERE key IS NOT NULL;
CREATE TABLE IF NOT EXISTS inbox (id INTEGER PRIMARY KEY AUTOINCREMENT, agent TEXT NOT NULL, text TEXT NOT NULL, ts INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS plans (lead TEXT PRIMARY KEY, body TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS progress (agent TEXT PRIMARY KEY, body TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS seen (agent TEXT NOT NULL, channel TEXT NOT NULL, PRIMARY KEY (agent, channel)) WITHOUT ROWID;
-- Posts written for later (the post tool's at), sent by due() when their time comes.
CREATE TABLE IF NOT EXISTS later (id INTEGER PRIMARY KEY AUTOINCREMENT, sender TEXT NOT NULL, channel TEXT NOT NULL, title TEXT NOT NULL, text TEXT NOT NULL, recipients TEXT NOT NULL, at INTEGER NOT NULL);
CREATE TABLE IF NOT EXISTS machines (name TEXT PRIMARY KEY, home TEXT NOT NULL, engines TEXT NOT NULL, seen INTEGER NOT NULL);
`;

const STATUSES = ["pending", "working", "completed", "cancelled"];
export interface Step {
  id: string; title: string; status: string; indent?: number; involved?: string[];
  count?: { current: number; total: number; unit: string }; progress?: number; eta?: number; path?: string;
  /** When the step last changed, in seconds: the app greys a working step's figures that have gone stale. */
  updated: number;
}
export interface Progress { updated: number; groups: { title: string; steps: Step[] }[] }

export class Refusal extends Error {}
const refuse = (message: string): never => { throw new Refusal(message); };

/** A title or name: one line, at most 80 characters. */
function oneLine(value: unknown): string {
  return String(value ?? "").replace(/\s+/g, " ").trim().slice(0, 80);
}

function integer(value: unknown, name: string): number | undefined {
  if (value === undefined || value === null || value === "") return undefined;
  const n = Number(value);
  return Number.isInteger(n) && n >= 0 ? n : refuse(`${name} must be a whole number`);
}

function list(value: unknown): string[] {
  if (value === undefined || value === null) return [];
  return (Array.isArray(value) ? value.map(String) : String(value).split(/[\s,]+/)).filter(Boolean);
}

function integers(value: unknown, name: string): number[] | undefined {
  if (value === undefined || value === null) return undefined;
  return list(value).map((x) => integer(x, name) as number);
}

export class Board {
  constructor(private sql: Sql, private link: Link, private now: () => number = Date.now) {
    sql.exec(SCHEMA);
    // Until 2026-11-30 an agent had one `title` and a post none: the title is the brief title now, and an agent has a
    // display name beside its id.
    for (const change of [
      "ALTER TABLE agents RENAME COLUMN title TO brief_title",
      "ALTER TABLE agents ADD COLUMN display_name TEXT NOT NULL DEFAULT ''",
      "ALTER TABLE posts ADD COLUMN title TEXT NOT NULL DEFAULT ''",
      // 1 while a spawned agent asked to be pinned has no conversation yet: the pin goes out once its session is known.
      "ALTER TABLE agents ADD COLUMN pin_pending INTEGER NOT NULL DEFAULT 0",
      // 1 when archive was requested while the agent was in a turn: archive takes effect once the turn ends naturally.
      "ALTER TABLE agents ADD COLUMN archive_pending INTEGER NOT NULL DEFAULT 0",
      // What the turn in flight took off the board (JSON), put back when the runner says the input never reached it.
      "ALTER TABLE agents ADD COLUMN taken TEXT",
    ]) {
      try { sql.exec(change); } catch { /* done already */ }
    }
    // Until 2026-11-29 channels were paths (/a/b) and posts had one number for the whole board. Channels are flat
    // ids now and `n` counts a channel's posts from 1; `seq` stays the board's own order, which agents never see.
    try {
      sql.exec("ALTER TABLE posts ADD COLUMN n INTEGER NOT NULL DEFAULT 0");
    } catch { /* the column is there */ }
    sql.exec("CREATE INDEX IF NOT EXISTS posts_channel ON posts (channel, n)");
    // 2026-12-01 / 2026-12-03: runners installed with a branch in the machine name's place dialed
    // /exec/claude/project-thread-kmemjh or /exec/main and left phantom rows in `machines`.
    sql.exec("DELETE FROM machines WHERE name IN ('claude', 'main') AND NOT EXISTS (SELECT 1 FROM agents WHERE machine = machines.name)");
    if (!this.one("SELECT 1 FROM posts WHERE n = 0 LIMIT 1")) return;
    for (const [table, column] of [["agents", "channel"], ["agents", "wait_channel"], ["posts", "channel"]]) {
      sql.exec(`UPDATE ${table} SET ${column} = replace(substr(${column}, 2), '/', '-') WHERE ${column} LIKE '/%'`);
    }
    sql.exec("UPDATE agents SET wait_channel = NULL, wait_since = NULL WHERE wait_channel = ''");
    sql.exec("UPDATE posts SET n = (SELECT count(*) FROM posts q WHERE q.channel = posts.channel AND q.seq <= posts.seq)");
    sql.exec("INSERT OR IGNORE INTO seen SELECT sender, channel FROM posts");
    sql.exec("INSERT OR IGNORE INTO seen SELECT m.name, p.channel FROM mentions m JOIN posts p ON p.seq = m.seq");
    sql.exec("INSERT OR IGNORE INTO seen SELECT name, channel FROM agents");
  }

  private all(query: string, ...bindings: any[]): Row[] { return this.sql.exec(query, ...bindings).toArray(); }
  private one(query: string, ...bindings: any[]): Row | undefined { return this.all(query, ...bindings)[0]; }

  // Records --------------------------------------------------------------------------------------

  agent(name: string): Row | undefined { return this.one("SELECT * FROM agents WHERE name = ?", name); }
  /** The agent whose conversation this is. */
  bySession(session: string): Row | undefined { return this.one("SELECT * FROM agents WHERE session_id = ?", session); }
  /** The number of a channel's newest post. */
  head(channel: string): number { return this.one("SELECT max(n) AS n FROM posts WHERE channel = ?", channel)?.n ?? 0; }
  /** The board's newest post, in the order agents never see. */
  private top(): number { return this.one("SELECT max(seq) AS seq FROM posts")?.seq ?? 0; }
  /** An agent has seen a channel once it has read it, posted in it or been handed a post from it. */
  private touch(agent: string, channel: string): void { this.sql.exec("INSERT OR IGNORE INTO seen (agent, channel) VALUES (?, ?)", agent, channel); }
  /** A post as agents cite it: its number inside `home`, channel#n elsewhere. */
  private cite(p: Row, home: string): number | string { return p.channel === home ? p.n : `${p.channel}#${p.n}`; }

  machines(): Record<string, { home: string; engines: Record<string, EngineInfo> }> {
    return Object.fromEntries(this.all("SELECT * FROM machines ORDER BY name").map((m) => [m.name, { home: m.home, engines: JSON.parse(m.engines) }]));
  }

  /** Each agent's id by the id of its conversation. */
  idsBySession(): Record<string, string> {
    return Object.fromEntries(this.all("SELECT session_id, name FROM agents WHERE session_id IS NOT NULL").map((a) => [a.session_id, a.name]));
  }

  /** The machine that runs the conversation with this id, when it is an agent's. */
  machineOf(session: string): string | undefined {
    return this.one("SELECT machine FROM agents WHERE session_id = ?", session)?.machine;
  }

  state(a: Row): string {
    return !this.link.connected(a.machine) ? "offline" : a.working ? "working" : "idle";
  }

  /** An agent as tools show it: a list item of two lines.
   *  - parser (Parser): idle, under lead, waiting on login-timeout. 排查登录超时的根因
   *    mac:~/w, claude-code/opus, last post login-timeout#2, conversation 3f2a… */
  record(a: Row, me?: Row): string {
    const last = a.last_post && this.one("SELECT channel, n FROM posts WHERE seq = ?", a.last_post);
    const where = [
      `${a.machine}:${a.cwd}`, `${a.engine}/${a.model}`, last ? `last post ${this.cite(last, "")}` : "",
      a.session_id ? `conversation ${a.session_id}` : "",
    ].filter(Boolean).join(", ");
    return `${this.line(a, me)}\n  ${where}`;
  }

  /** The first line of a record, alone for agents outside the caller's group.
   *  - parser (Parser): idle, under lead. 排查登录超时的根因 */
  private line(a: Row, me?: Row): string {
    const label = [a.display_name && a.display_name !== a.name ? a.display_name : "", me?.name === a.name ? "you" : ""].filter(Boolean).join(", ");
    // What a monitor needs to see that nobody holds a piece of work: how long an idle agent has been quiet, and
    // whether it has a wake-up of its own coming.
    const wake = this.one("SELECT min(at) AS at FROM later WHERE sender = ? AND recipients LIKE ?", a.name, `%"${a.name}"%`)?.at as number | null;
    const last = this.one("SELECT max(ts) AS ts FROM steps WHERE agent = ?", a.name)?.ts as number | null;
    const quiet = !a.working && last ? Math.floor((this.now() - last) / 60_000) : 0;
    const state = [
      this.state(a), a.parent ? `under ${a.parent}` : "", a.wait_channel ? `waiting on ${a.wait_channel}` : "",
      quiet >= 30 ? `quiet for ${quiet >= 120 ? `${Math.floor(quiet / 60)} h` : `${quiet} min`}` : "",
      wake ? `wakes itself at ${stamp(wake)}` : "",
      a.archived ? "archived" : a.archive_pending ? "archiving when turn ends" : "",
    ].filter(Boolean).join(", ");
    return `- @${a.name}${label ? ` (${label})` : ""}: ${state}.${a.brief_title ? ` ${a.brief_title}` : ""}`;
  }

  private create(base: string, from: Row | null, place: { machine: string; path: string }, model: { engine: string; model: string }, channel: string | null): Row {
    const name = uniqueName(base, (n) => !!this.agent(n));
    const token = [...crypto.getRandomValues(new Uint8Array(20))].map((b) => b.toString(16).padStart(2, "0")).join("");
    this.sql.exec(
      "INSERT INTO agents (name, token, parent, channel, machine, cwd, engine, model, delivered, created) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
      name, token, from?.name ?? null, channel ?? "", place.machine, place.path, model.engine, model.model, this.top(), this.now(),
    );
    return this.agent(name)!;
  }

  private place(input: unknown, own: Row | null): { machine: string; path: string } {
    const machines = this.machines();
    const place = parseCwd(input as string | undefined, own && { machine: own.machine, path: own.cwd }, machines);
    return typeof place === "string" ? refuse(`${place}. Machines: ${Object.keys(machines).join(", ") || "none connected yet"}`) : place;
  }

  private model(input: unknown, own: Row | null, machine: string): { engine: string; model: string } {
    const engines = this.machines()[machine]?.engines ?? {};
    const model = parseModel(input as string | undefined, own && { engine: own.engine, model: own.model }, engines);
    const known = Object.entries(engines).flatMap(([engine, info]) => info.models.map((m) => `${engine}/${m}`)).join(", ");
    if (typeof model === "string") return refuse(`${model}. ${machine} has: ${known || "no engines"}`);
    if (!(model.engine in engines)) return refuse(`${machine} does not run ${model.engine}. It has: ${known || "no engines"}`);
    return model;
  }

  // Posts and waking -----------------------------------------------------------------------------

  /** Appends a post and wakes whoever it is addressed to, and whoever waits on the channel. An @name in the text
   *  calls nobody. Returns its number in the channel and each addressee's state before waking. */
  post(sender: string, channel: string, title: string, text: string, to: string[], self = false): { seq: number; to?: Record<string, string> } {
    const n = this.head(channel) + 1;
    const seq: number = this.one("INSERT INTO posts (channel, n, sender, title, text, ts) VALUES (?, ?, ?, ?, ?, ?) RETURNING seq", channel, n, sender, title, text, this.now())!.seq;
    this.sql.exec("UPDATE agents SET last_post = ? WHERE name = ?", seq, sender);
    this.touch(sender, channel);
    const states: Record<string, string> = {};
    const wake: string[] = [];
    const ids = to.map((t) => t.replace(/^@/, "").trim()).filter(Boolean).map((t) => this.find(t)?.name ?? t);
    for (const name of new Set(ids)) {
      if (name === sender && !self) continue;
      const a = this.agent(name);
      states[name] = a ? this.state(a) : "unknown";
      if (!a) continue;
      this.sql.exec("INSERT OR IGNORE INTO mentions (name, seq) VALUES (?, ?)", name, seq);
      wake.push(name);
    }
    for (const w of this.all("SELECT name, wait_channel FROM agents WHERE wait_channel IS NOT NULL AND name != ?", sender)) {
      if (w.wait_channel === channel && !wake.includes(w.name)) wake.push(w.name);
    }
    for (const name of wake) this.pump(name);
    for (const lead of new Set([sender, ...wake].map((n) => this.lead(n)).filter(Boolean))) this.show(lead as string);
    return { seq: n, to: Object.keys(states).length ? states : undefined };
  }

  /** Sends the posts whose time has come and returns when the next one is due, in ms, or null. */
  due(): number | null {
    for (const p of this.all("SELECT * FROM later WHERE at <= ? ORDER BY at, id", this.now())) {
      this.sql.exec("DELETE FROM later WHERE id = ?", p.id);
      // A post one wrote for later may be addressed to oneself: that is how an agent sets its own wake-up.
      if (this.one("SELECT 1 FROM agents WHERE name = ? AND archived = 0", p.sender)) this.post(p.sender, p.channel, p.title, p.text, JSON.parse(p.recipients), true);
    }
    return this.one("SELECT min(at) AS at FROM later")?.at ?? null;
  }

  // The group as the app shows it ----------------------------------------------------------------

  /** An agent's group is everyone under the conversation the user started: the agents it started, and theirs. */
  private group(lead: string): Row[] {
    return this.all(
      "SELECT * FROM agents WHERE name IN (WITH RECURSIVE tree(name) AS (SELECT ? UNION SELECT a.name FROM agents a JOIN tree t ON a.parent = t.name) SELECT name FROM tree) ORDER BY created",
      lead,
    );
  }

  /** The agent whose conversation the app shows a group under: the one at the top, which nobody started. */
  lead(name: string): string | undefined {
    let a = this.agent(name);
    for (let i = 0; a?.parent && i < 50; i++) a = this.agent(a.parent) ?? { ...a, parent: null };
    return a?.name;
  }

  /** Names an agent's conversation in the app after its board name, at once: the sidebar row, the chat's title capsule and
   *  the member rows all read the conversation's title, which otherwise stays the engine's own summary of the first message
   * . The title is the one the user
   *  sets with Rename in the app, so the later rename wins; an empty name gives the engine's title back. */
  private retitle(name: string): void {
    const a = this.agent(name);
    if (a?.session_id) this.link.send(a.machine, { type: "organize", session: a.session_id, title: a.display_name });
  }

  /** Every agent's conversation and display name, to one machine or all: the runner turns an @id an agent writes into a link
   *  to that conversation, whichever group or machine it is in. Sent whole, on hello and when a name or conversation changes. */
  names(machine?: string): void {
    const agents = Object.fromEntries(this.all("SELECT name, session_id, display_name FROM agents WHERE session_id IS NOT NULL")
      .map((a) => [a.name, { session: a.session_id, label: a.display_name || undefined }]));
    for (const m of machine ? [machine] : Object.keys(this.machines())) if (this.link.connected(m)) this.link.send(m, { type: "names", agents });
  }

  /** Sends a group (its members, the posts of the channels they were started in) to the lead's machine, where the runner shows it the
   *  way it shows an Antigravity swarm. A whole snapshot each time, so a lost one is made up by the next. */
  show(leadName: string): void {
    const lead = this.agent(leadName);
    if (!lead?.session_id || !this.link.connected(lead.machine)) return;
    const members = this.group(lead.name).filter((m) => m.name !== lead.name);
    if (!members.length) return;
    const channels = [...new Set(members.map((m) => m.channel))];
    const posts = this.all(`SELECT * FROM posts WHERE channel IN (${channels.map(() => "?").join(",")}) ORDER BY seq DESC LIMIT 300`, ...channels).reverse();
    this.link.send(lead.machine, {
      type: "swarm", session: lead.session_id, name: lead.name, title: lead.brief_title, model: lead.model,
      members: members.map((m) => ({
        name: m.name, display_name: m.display_name || undefined, brief_title: m.brief_title || undefined, session: m.session_id, model: m.model,
        archived: m.archived ? true : undefined,
        // A worker started by another worker: the app draws who sits under whom. Under the lead it is left out.
        parent: m.parent && m.parent !== lead.name ? m.parent : undefined,
      })),
      posts: posts.map((p) => ({
        seq: p.seq, agent: p.sender, title: p.title || undefined, time: new Date(p.ts).toISOString(),
        // The app reads who a post is for from @names at its start, as in an Antigravity swarm.
        text: [...this.all("SELECT name FROM mentions WHERE seq = ? ORDER BY name", p.seq).map((m) => `@${m.name}`).filter((at) => !p.text.includes(at)), p.text].join(" "),
      })),
    });
  }

  // Progress: what an agent says of its own work, step by step ----------------------------------------

  /** An agent's progress as stored. A lead that only has a plan from before 2026-11-30 gets it as one group. */
  progressOf(name: string): Progress | null {
    const row = this.one("SELECT body FROM progress WHERE agent = ?", name);
    if (row) return JSON.parse(row.body);
    const old = this.one("SELECT body FROM plans WHERE lead = ?", name);
    if (!old) return null;
    const plan = JSON.parse(old.body);
    const status: Record<string, string> = { todo: "pending", doing: "working", done: "completed" };
    return {
      updated: 0,
      groups: [{
        title: plan.goal?.title ?? "",
        steps: (plan.threads ?? []).map((t: Row, i: number) => ({ id: String(i + 1), title: t.title, status: status[t.state] ?? "pending", involved: t.tasks ?? [], updated: 0 })),
      }],
    };
  }

  /** Sends an agent's progress to its machine, where the runner shows it in the agent's conversation. */
  tell(name: string): void {
    const a = this.agent(name);
    if (!a?.session_id || !this.link.connected(a.machine)) return;
    const progress = this.progressOf(a.name);
    if (progress) this.link.send(a.machine, { type: "progress", session: a.session_id, progress });
  }

  /** Stores an agent's progress and returns it as the checklist the user sees:
   *  - [ ] 改连接池 (fix), working: 3/8 files, parser */
  private keep(me: Row, progress: Progress): string {
    this.sql.exec("INSERT INTO progress (agent, body) VALUES (?, ?) ON CONFLICT (agent) DO UPDATE SET body = excluded.body", me.name, JSON.stringify(progress));
    this.tell(me.name);
    const box: Record<string, string> = { pending: "[ ]", working: "[ ]", completed: "[x]", cancelled: "[-]" };
    const groups = progress.groups.map((g) => [
      ...(g.title ? [`## ${g.title}`] : []),
      ...g.steps.map((s) => {
        const extra = [
          s.count ? `${s.count.current}/${s.count.total} ${s.count.unit}`.trim() : "",
          s.progress !== undefined ? `${Math.round(s.progress * 100)}%` : "",
          s.eta ? `expected ${stamp(s.eta * 1000)}` : "",
          s.involved?.length ? s.involved.join(", ") : "",
          s.path ? `output ${s.path}` : "",
        ].filter(Boolean).join(", ");
        const state = s.status === "working" || s.status === "cancelled" ? `, ${s.status}` : "";
        return `${s.indent ? "  " : ""}- ${box[s.status]} ${s.title} (${s.id})${state}${extra ? `${state ? ":" : ","} ${extra}` : ""}`;
      }),
    ].join("\n"));
    return `Progress saved. The user sees:\n\n${groups.join("\n\n")}`;
  }

  /** One step as given to a tool, checked. At most one of count, progress and eta is kept, in that order. */
  private progressStep(raw: Row, id: string, before?: Step): Step {
    const title = oneLine(raw.title ?? before?.title);
    if (!title) refuse("every step needs a title");
    const status = String(raw.status ?? before?.status ?? "pending");
    if (!STATUSES.includes(status)) refuse(`status is one of ${STATUSES.join(", ")}`);
    const step: Step = { id, title, status, updated: 0 };
    const indent = raw.indent === undefined ? before?.indent : integer(raw.indent, "indent");
    if (indent) step.indent = 1;
    const involved = raw.involved === undefined ? before?.involved : list(raw.involved).map((n) => this.find(n)?.name ?? n.replace(/^@/, ""));
    if (involved?.length) step.involved = involved;
    const given = (k: string) => raw[k] !== undefined && raw[k] !== null && raw[k] !== "";
    const fresh = given("count") || given("progress") || given("eta");
    const from = fresh ? raw : before ?? {};
    if (given("count") || (!fresh && before?.count)) {
      const c = from.count as Row;
      const current = Number(c?.current), total = Number(c?.total);
      if (!Number.isFinite(current) || !Number.isFinite(total) || total <= 0) refuse("count needs current and total, as numbers");
      step.count = { current, total, unit: oneLine(c.unit).slice(0, 16) };
    } else if (given("progress") || (!fresh && before?.progress !== undefined)) {
      const p = Number(from.progress);
      if (!(p >= 0 && p <= 1)) refuse("progress is a number from 0 to 1");
      step.progress = p;
    } else if (given("eta") || (!fresh && before?.eta)) {
      const at = typeof from.eta === "number" ? from.eta * 1000 : Date.parse(String(from.eta));
      if (!Number.isFinite(at)) refuse("eta is a time such as 2026-11-30T14:30+08:00");
      step.eta = Math.round(at / 1000);
    }
    const path = raw.path === undefined ? before?.path : String(raw.path ?? "").trim();
    if (path) step.path = path.slice(0, 400);
    const same = before && JSON.stringify({ ...before, updated: 0 }) === JSON.stringify(step);
    step.updated = same ? before.updated : Math.round(this.now() / 1000);
    return step;
  }

  /** Posts as a reader in `home` sees them, oldest first: a heading with the post's number (#12 in its own channel,
   *  channel#12 in another) and title, a line with sender, addressees and time, then the text as written. The runner
   *  reads them back the same way (runner.py md_posts). */
  private posts(rows: Row[], home: string): string {
    return rows.map((p) => {
      const to = this.all("SELECT name FROM mentions WHERE seq = ? ORDER BY name", p.seq).map((m) => m.name);
      const ref = p.channel === home ? `#${p.n}` : `${p.channel}#${p.n}`;
      return `## ${ref}${p.title ? ` ${p.title}` : ""}\nFrom ${p.sender}${to.length ? ` to ${to.join(", ")}` : ""}, ${stamp(p.ts)}\n\n${p.text}`;
    }).join("\n\n");
  }

  /** Starts a turn for an idle agent when something is due to it: the user's own messages first, then posts. */
  pump(name: string, retrying = false): void {
    const a = this.agent(name);
    if (!a || a.working || !this.link.connected(a.machine)) return;
    const direct = this.all("SELECT id, text FROM inbox WHERE agent = ? ORDER BY id", name);
    // An agent moved to another engine, machine or directory has no conversation there yet: its first turn starts
    // with the handoff, at once, whether or not anything else is due.
    const handoff = a.session_id ? null : this.one("SELECT text FROM steps WHERE agent = ? AND (key = 'engine' OR key LIKE 'move:%') AND step = (SELECT max(step) FROM steps WHERE agent = ?)", name, name)?.text as string | undefined;
    let text: string;
    let delivered: number = a.delivered;
    if (handoff) {
      text = this.handoff(a, handoff);
    } else if (direct.length) {
      text = direct.map((d) => d.text).join("\n\n");
    } else {
      const wait = a.wait_channel as string | null;
      const due = this.all(
        // One's own posts never come back, except a wake-up one wrote for later and addressed to oneself.
        `SELECT * FROM posts p WHERE (sender != ? OR EXISTS (SELECT 1 FROM mentions m WHERE m.name = ? AND m.seq = p.seq)) AND (
           (seq > ? AND EXISTS (SELECT 1 FROM mentions m WHERE m.name = ? AND m.seq = p.seq))
           OR (seq > ? AND channel = ?))
         ORDER BY seq LIMIT ?`,
        name, name, a.delivered, name, a.wait_since ?? 0, wait, PAGE + 1,
      );
      if (!due.length) return;
      const batch = due.slice(0, PAGE);
      delivered = Math.max(delivered, batch[batch.length - 1].seq);
      for (const channel of new Set(batch.map((p) => p.channel))) this.touch(name, channel);
      const selfWake = batch.every((p) => p.sender === name);
      text = (selfWake
        ? `New posts for you on the board, ${name} (scheduled wake-up). Answer on the board with the post tool if anyone needs to act. Your final message goes to the user: if there is nothing to add for them, end with only NO_REPLY.\n\n`
        : `New posts for you on the board, ${name}. Answer on the board with the post tool. Your final message goes to the user: if there is nothing to add for them, the message is not for them, or they asked you to stay quiet, end with only NO_REPLY.\n\n`)
        + this.posts(batch, "")
        + (due.length > PAGE ? "\n\nMore posts came than fit here: read their channels for the rest." : "");
    }
    // The standing instructions reach the model outside the conversation: Claude Code reads them from the MCP server,
    // Antigravity from the mcp-instructions SessionStart hook (plugins/_mcp_instructions_hook.py).
    const sent = this.link.send(a.machine, {
      type: "send", agent: name, turn: a.turn + 1, engine: a.engine, cwd: a.cwd, model: a.model,
      session_id: a.session_id, text,
      // the user's own words, held while the agent was busy, stay his message in its transcript; posts do not. The first
      // posts of an agent that has never had a conversation hold its brief, which its transcript shows as where it starts.
      by: direct.length && !handoff ? null : !handoff && !a.session_id ? "brief" : "board",
    });
    if (!sent) return;
    const taken = { delivered: a.delivered, wait_channel: a.wait_channel, wait_since: a.wait_since, inbox: handoff ? [] : direct.map((d) => d.text) };
    this.sql.exec("UPDATE agents SET taken = ? WHERE name = ?", JSON.stringify(taken), name);
    if (handoff) {}  // what was due stays due: it comes in the next turn, in the new conversation
    else if (direct.length) this.sql.exec("DELETE FROM inbox WHERE agent = ? AND id <= ?", name, direct[direct.length - 1].id);
    else this.sql.exec("UPDATE agents SET wait_channel = NULL, wait_since = NULL WHERE name = ?", name);
    this.sql.exec("UPDATE agents SET working = 1, turn = turn + 1, delivered = ? WHERE name = ?", delivered, name);
    this.step(name, "user", null, text, null);
    // Archive only files a worker away: whatever wakes it brings it back under its lead (or cancels a pending archive).
    if (a.archived) this.archive(this.agent(name)!, false, true);
    else if (a.archive_pending && !retrying) this.sql.exec("UPDATE agents SET archive_pending = 0 WHERE name = ?", name);
  }

  /** Moves an idle agent to another engine, machine or directory. A conversation cannot cross engines, machines or
   *  directories, so the agent keeps its id, channels and record on the board and gets a new conversation, which
   *  starts at once with the handoff. The old conversation is cancelled (its timers die with it) and archived in the app. */
  private move(a: Row, place: { machine: string; path: string }, model: { engine: string; model: string }): void {
    const placeChanged = place.machine !== a.machine || place.path !== a.cwd;
    const summary = placeChanged
      ? `Moved from ${a.machine}:${a.cwd} (${a.engine}/${a.model}, conversation ${a.session_id ?? "none"}) to ${place.machine}:${place.path} (${model.engine}/${model.model}).`
      : `Moved from ${a.engine}/${a.model} (conversation ${a.session_id ?? "none"}) to ${model.engine}/${model.model}.`;
    if (a.session_id) {
      this.link.send(a.machine, { type: "cancel", agent: a.name, session_id: a.session_id });
      this.link.send(a.machine, { type: "organize", session: a.session_id, archived: true, pinned: false });
    }
    this.sql.exec(
      "UPDATE agents SET machine = ?, cwd = ?, engine = ?, model = ?, session_id = NULL WHERE name = ?",
      place.machine, place.path, model.engine, model.model, a.name,
    );
    this.step(a.name, "system", null, summary, `move:${this.now()}`);
    this.pump(a.name);
  }

  private handoff(a: Row, moved: string): string {
    const last = this.one("SELECT max(step) AS step FROM steps WHERE agent = ?", a.name)?.step ?? 0;
    return [
      `[agentix] You are ${a.name}${a.display_name ? ` (${a.display_name})` : ""} on the board: ${a.brief_title || "no brief title yet"}. ${moved} `
        + "This is a new conversation and you remember nothing of the old one, but its record is on the board and the work is yours now.",
      `Catch up before anything else: read_conversation(agent="${a.name}", from_step=1) lists its ${last - 1} steps; fetch the ones that matter in full `
        + "(the user's messages, its replies, the briefs it was given) and read the channels it worked in. Take over its role, the open work and every "
        + "promise it made. Timers and background waits of the old conversation stopped with it: set again with your own tools whatever is still due. "
        + "Where it used tools you do not have, use your own equivalents.",
      "Anything addressed to you meanwhile arrives in your next turn. When you have caught up, end this turn with two or three lines to the user: "
        + "what you hold and what comes next.",
    ].join("\n\n");
  }

  // Runner messages ------------------------------------------------------------------------------

  step(agent: string, role: string, tool: string | null, text: string, key: string | null): void {
    if (key) {
      const old = this.one("SELECT step FROM steps WHERE agent = ? AND key = ?", agent, key);
      if (old) {
        this.sql.exec("UPDATE steps SET text = ?, tool = coalesce(?, tool) WHERE agent = ? AND step = ?", text, tool, agent, old.step);
        return;
      }
    }
    const next = (this.one("SELECT max(step) AS step FROM steps WHERE agent = ?", agent)?.step ?? 0) + 1;
    this.sql.exec("INSERT INTO steps (agent, step, role, tool, text, ts, key) VALUES (?, ?, ?, ?, ?, ?, ?)", agent, next, role, tool, text, this.now(), key);
  }

  /** A runner connected: remember what it offers, drop turns it no longer runs, deliver what waited. */
  hello(machine: string, m: Row): void {
    this.sql.exec(
      "INSERT INTO machines (name, home, engines, seen) VALUES (?, ?, ?, ?) ON CONFLICT (name) DO UPDATE SET home = excluded.home, engines = excluded.engines, seen = excluded.seen",
      machine, m.home ?? "~", JSON.stringify(m.engines ?? {}), this.now(),
    );
    const busy = new Set<string>([...(m.busy ?? []), ...(m.own ?? [])]);
    for (const a of this.all("SELECT name, working, parent, session_id FROM agents WHERE machine = ?", machine)) {
      if (a.working && !busy.has(a.name) && !busy.has(a.session_id)) this.sql.exec("UPDATE agents SET working = 0 WHERE name = ?", a.name);
      this.pump(a.name);
      this.finishTurn(a.name);
      if (!a.parent) this.show(a.name);
      this.tell(a.name);
    }
    this.names(machine);
  }

  receive(machine: string, m: Row): void {
    if (m.type === "hello") return this.hello(machine, m);
    if (m.type === "engines") {
      this.sql.exec("UPDATE machines SET engines = ? WHERE name = ?", JSON.stringify(m.engines), machine);
      return;
    }
    // What a runner says of a turn the user started from the app names the conversation, not the agent. Such a turn
    // is `working = 2`: nothing is delivered to the agent until it ends, as in a turn started from here.
    const a = m.agent ? this.agent(m.agent) : this.one("SELECT * FROM agents WHERE session_id = ? AND machine = ?", m.session_id, machine);
    if (!a || a.machine !== machine) return;
    if (m.type === "title") {  // the conversation's own title, from its engine: for an agent that was given no brief title
      if (a.brief_title) return;
      this.sql.exec("UPDATE agents SET brief_title = ? WHERE name = ?", String(m.title).slice(0, 80), a.name);
      return this.show(this.lead(a.name)!);
    }
    if (!m.agent) {
      if (m.type === "own_end") {
        if (a.working !== 2) return;
        this.sql.exec("UPDATE agents SET working = 0 WHERE name = ?", a.name);
        this.pump(a.name);
        this.finishTurn(a.name);
        return;
      }
      if (!a.working) {
        this.sql.exec("UPDATE agents SET working = 2 WHERE name = ?", a.name);
        // the user wrote to an archived (or pending-archive) agent in the app: bring it back / cancel pending archive.
        if (a.archived) this.archive(this.agent(a.name)!, false);
        else if (a.archive_pending) this.sql.exec("UPDATE agents SET archive_pending = 0 WHERE name = ?", a.name);
      }
      if (m.type !== "step") return;
    }
    if (m.type === "session") {
      this.sql.exec("UPDATE agents SET session_id = ?, pin_pending = 0 WHERE name = ?", m.session_id, a.name);
      if (a.pin_pending && !a.archived && !a.archive_pending) this.link.send(machine, { type: "organize", session: m.session_id, pinned: this.now() / 1000 });
      if (a.display_name) this.retitle(a.name);
      this.names();
      this.show(this.lead(a.name)!);
      this.tell(a.name);
    }

    else if (m.type === "step") this.step(a.name, m.role, m.tool ?? null, String(m.text ?? ""), m.key ?? null);
    else if (m.type === "turn_end") {
      if (m.turn !== a.turn) return;
      this.sql.exec("UPDATE agents SET working = 0 WHERE name = ?", a.name);
      let retrying = false;
      if (m.stop === "error" && m.undelivered && a.taken) {
        // The runner could not hand the input over: put back what the turn took, and the pump below sends it again.
        const t = JSON.parse(a.taken);
        this.sql.exec("UPDATE agents SET delivered = ?, wait_channel = ?, wait_since = ? WHERE name = ?", t.delivered, t.wait_channel, t.wait_since, a.name);
        for (const text of t.inbox) this.sql.exec("INSERT INTO inbox (agent, text, ts) VALUES (?, ?, ?)", a.name, text, this.now());
        this.step(a.name, "system", null, `Not delivered, sending again: ${m.error ?? "unknown error"}`, null);
        retrying = true;
      } else if (m.stop === "error") {
        // The input reached the conversation: no automatic resend, and whoever started the agent hears about it once.
        this.step(a.name, "system", null, `Turn failed: ${m.error ?? "unknown error"}`, null);
        if (a.parent && a.channel) this.post(SYSTEM, a.channel, `${a.name} 的回合失败`, `${a.name}'s turn failed and what it was given was not resent: ${cut(String(m.error ?? "unknown error"), 300)}`, [a.parent]);
      }
      this.pump(a.name, retrying);
      this.finishTurn(a.name);
    }
  }

  // The user's side (the app) -----------------------------------------------------------------------

  /** A new top-level agent in its own channel, started by the user's first message. */
  start(input: { name?: string; text: string; cwd: string; model: string }): Row {
    const place = this.place(input.cwd, null);
    const a = this.create(input.name || this.id(), null, place, this.model(input.model, null, place.machine), null);
    this.say(a.name, input.text);
    return this.agent(a.name)!;
  }

  /** A conversation that reached the board on its own: one the user started in the app (the runner reports it once it
   *  exists), or any conversation that has the agentix plugin and called a board tool or started (the plugin's MCP
   *  server and hooks). It becomes the same top-level agent `start` makes, once: asked again for the same conversation,
   *  the agent it already is. `name` is the older way, an agent asked for before its conversation existed. */
  adopt(machine: string, input: { name?: string; cwd?: string; engine?: string; model?: string; session_id?: string }): Row {
    if (input.name) {
      const a = this.existing(input.name);
      this.sql.exec("UPDATE agents SET session_id = ?, model = ?, pin_pending = 0 WHERE name = ?", String(input.session_id), String(input.model || a.model), a.name);
      if (a.pin_pending && !a.archived && !a.archive_pending) this.link.send(a.machine, { type: "organize", session: String(input.session_id), pinned: this.now() / 1000 });
      this.names();
      return { name: a.name };
    }
    const known = input.session_id ? this.bySession(String(input.session_id)) : undefined;
    if (known) {
      if (input.model && input.model !== known.model) this.sql.exec("UPDATE agents SET model = ? WHERE name = ?", String(input.model), known.name);
      return { name: known.name };
    }
    const a = this.create(this.id(), null, { machine, path: String(input.cwd || "~") }, { engine: String(input.engine || "unknown"), model: String(input.model ?? "") }, null);
    if (input.session_id) {
      this.sql.exec("UPDATE agents SET session_id = ? WHERE name = ?", String(input.session_id), a.name);
      this.show(a.name);
      this.names();
    }
    return { name: a.name };
  }

  /** A top-level agent's name, which is also its channel, is only an id: five random letters that can be said (tovik). */
  private id(): string {
    const letters = "bdfgklmnprstvzaeiou";
    return [...crypto.getRandomValues(new Uint8Array(5))].map((b, i) => letters[i % 2 ? 14 + (b % 5) : b % 14]).join("");
  }

  say(name: string, text: string): void {
    this.sql.exec("INSERT INTO inbox (agent, text, ts) VALUES (?, ?, ?)", name, text, this.now());
    this.pump(name);
  }

  stop(a: Row): void {
    if (a.working) this.link.send(a.machine, { type: "cancel", agent: a.name, session_id: a.session_id });
    this.sql.exec("UPDATE agents SET wait_channel = NULL, wait_since = NULL, delivered = ? WHERE name = ?", this.top(), a.name);
  }

  /** If an agent finished its turn with nothing new to do and had a pending archive, archive and unpin it now. */
  private finishTurn(name: string): void {
    const a = this.agent(name);
    if (!a || a.working || !a.archive_pending) return;
    if (a.parent) {
      this.archive(a, true, true);
    } else {
      this.sql.exec("UPDATE agents SET archive_pending = 0, pin_pending = 0 WHERE name = ?", a.name);
      if (a.session_id) this.link.send(a.machine, { type: "organize", session: a.session_id, archived: true, pinned: false });
    }
  }

  /** the user sent a message to a conversation from the app: cancel any pending archive on it. */
  cancelPendingArchive(session: string): void {
    const a = this.bySession(session);
    if (a?.archive_pending) this.sql.exec("UPDATE agents SET archive_pending = 0 WHERE name = ?", a.name);
  }

  /** The app archived or brought back a conversation: archiving a working agent is deferred until its turn ends
   *  (returns "pending" so the hub holds off sending archived:true to the runner). An idle worker is archived here
   *  and on its machine; an idle top-level agent is archived on its machine. */
  archiveConversation(session: string, archived: boolean): "archived" | "pending" | "unarchived" | "cancelled" | "unchanged" | "none" {
    const a = this.bySession(session);
    if (!a) return "none";
    if (a.parent) {
      const res = this.archive(a, archived);
      return res === "already_pending" ? "pending" : res;
    }
    if (archived && a.working) {
      this.sql.exec("UPDATE agents SET archive_pending = 1, pin_pending = 0 WHERE name = ?", a.name);
      return "pending";
    }
    if (!archived && a.archive_pending) {
      this.sql.exec("UPDATE agents SET archive_pending = 0 WHERE name = ?", a.name);
      return "cancelled";
    }
    return "none";
  }

  /** Archive or bring back a worker: one flag, the same one the app's Archive sets, only for display. Archiving never
   *  stops a running turn: if the worker is in a turn, it is marked pending archive and archived (and unpinned) once
   *  the turn ends naturally; an idle worker is archived at once. A post or a message to it later wakes it and brings
   *  it back (or cancels a pending archive). */
  archive(a: Row, archived: boolean, fromTool = false): "archived" | "pending" | "already_pending" | "unarchived" | "cancelled" | "unchanged" {
    if (archived) {
      if (a.working) {
        if (a.archive_pending) return "already_pending";
        this.sql.exec("UPDATE agents SET archive_pending = 1, pin_pending = 0 WHERE name = ?", a.name);
        return "pending";
      }
      if (a.archived) {
        if (a.archive_pending) this.sql.exec("UPDATE agents SET archive_pending = 0 WHERE name = ?", a.name);
        return "unchanged";
      }
      this.sql.exec("UPDATE agents SET archived = 1, archive_pending = 0, pin_pending = 0, wait_channel = NULL, wait_since = NULL WHERE name = ?", a.name);
      if (fromTool && a.session_id) {
        this.link.send(a.machine, { type: "organize", session: a.session_id, archived: true, pinned: false });
      }
      const lead = this.lead(a.name);
      if (lead) this.show(lead);
      return "archived";
    }
    if (!a.archived && !a.archive_pending) return "unchanged";
    const wasArchived = !!a.archived;
    this.sql.exec("UPDATE agents SET archived = 0, archive_pending = 0 WHERE name = ?", a.name);
    if (wasArchived) {
      if (fromTool && a.session_id) this.link.send(a.machine, { type: "organize", session: a.session_id, archived: false });
      const lead = this.lead(a.name);
      if (lead) this.show(lead);
      return "unarchived";
    }
    return "cancelled";
  }

  list(): Row[] {
    return this.all("SELECT * FROM agents ORDER BY channel, created").map((a) => ({ ...a, state: this.state(a) }));
  }
  feed(channel: string, since: number): Row[] {
    return this.all("SELECT * FROM posts WHERE seq > ? ORDER BY seq", since).filter((p) => !channel || p.channel === channel);
  }
  conversation(name: string, from: number): Row[] {
    return this.all("SELECT step, role, tool, text, ts FROM steps WHERE agent = ? AND step >= ? ORDER BY step", name, from);
  }

  // The nine tools -------------------------------------------------------------------------------

  call(me: Row, tool: string, args: Row): { text: string; isError: boolean } {
    try {
      const handler = (this.tools as Record<string, (me: Row, args: Row) => string>)[tool];
      if (!handler) refuse(`no tool named ${tool}`);
      return { text: handler(me, args ?? {}), isError: false };
    } catch (error) {
      if (error instanceof Refusal) return { text: error.message, isError: true };
      throw error;
    }
  }

  /** A channel that is on the board. Only `spawn` begins one. */
  private channel(input: unknown): string {
    const channel = channelOf(String(input ?? "")) ?? refuse("channel is required: the name of a channel, such as the one your brief came from");
    return this.head(channel) ? channel : refuse(`there is no channel named ${channel}. A channel begins when an agent is spawned into it.`);
  }

  /** The agent a model means: its id, its name (what the app calls it), or its conversation id, whole or a unique
   *  prefix of at least 8 characters. Models see all three (the app, transcripts, brain/<id>/ paths), so every tool
   *  takes any of them. Ids win over names, names over conversations; an ambiguous name or prefix finds nobody. */
  find(ref: unknown): Row | undefined {
    const wanted = String(ref ?? "").trim().replace(/^@/, "");
    if (!wanted) return undefined;
    const exact = this.agent(wanted) ?? this.agent(wanted.toLowerCase()) ?? this.bySession(wanted) ?? this.bySession(wanted.toLowerCase());
    if (exact) return exact;
    const only = (rows: Row[]) => {
      const live = rows.filter((r) => !r.archived);
      return live.length === 1 ? live[0] : rows.length === 1 ? rows[0] : undefined;
    };
    return only(this.all("SELECT * FROM agents WHERE display_name != '' AND lower(display_name) = lower(?)", wanted))
      ?? (wanted.length >= 8 && /^[0-9a-f-]+$/i.test(wanted)
        ? only(this.all("SELECT * FROM agents WHERE session_id LIKE ? ESCAPE '\\'", `${wanted.toLowerCase().replace(/[%_\\]/g, "\\$&")}%`))
        : undefined);
  }

  private existing(ref: unknown): Row {
    const wanted = String(ref ?? "").trim().replace(/^@/, "");
    const names = this.all("SELECT name, display_name FROM agents WHERE archived = 0 ORDER BY name")
      .map((a) => (a.display_name && a.display_name !== a.name ? `${a.name} (${a.display_name})` : a.name));
    return this.find(wanted) ?? refuse(`no agent with the id, name or conversation id "${wanted}". Agents: ${names.join(", ")}`);
  }

  private tools = {
    post: (me: Row, args: Row) => {
      const text = String(args.text ?? "").trim();
      const title = oneLine(args.title);
      if (!text || !title) refuse("title and text are required");
      const channel = this.channel(args.channel);
      if (args.at !== undefined && args.at !== null && args.at !== "") {
        const at = Date.parse(String(args.at));
        if (!Number.isFinite(at)) refuse("at is a time with its zone, such as 2026-11-30T14:30+08:00");
        if (at > this.now()) {
          this.sql.exec("INSERT INTO later (sender, channel, title, text, recipients, at) VALUES (?, ?, ?, ?, ?, ?)", me.name, channel, title, text, JSON.stringify(list(args.to)), at);
          this.link.alarm?.(at);
          return `Will post in ${channel} at ${stamp(at)} (UTC+8)${list(args.to).length ? ` and wake ${list(args.to).join(", ")}` : ""}. Nothing is posted until then, and it is dropped if you are archived first.`;
        }
      }
      const made = this.post(me.name, channel, title, text, list(args.to));
      const says: Record<string, string> = {
        idle: "was idle and is woken now", working: "is working and gets it when its turn ends",
        offline: "is offline and gets it when its machine reconnects",
        unknown: "is not an agent on the board and got nothing (see `agents`)",
      };
      const to = Object.entries(made.to ?? {}).map(([name, state]) => `@${name} ${says[state] ?? state}.`);
      const lines = [`Posted ${channel}#${made.seq}. ${to.length ? to.join(" ") : "It woke nobody."}`];
      // Models write @id out of habit and expect it to ring: say who was named in the text and not woken.
      const named = mentions(text).filter((name) => name !== me.name && !(name in (made.to ?? {})) && this.agent(name));
      if (named.length) lines.push(`${named.map((n) => `@${n}`).join(", ")} ${named.length > 1 ? "are" : "is"} named in the text but not in \`to\`, so not woken. Post again with \`to\` if ${named.length > 1 ? "they have" : "it has"} to act.`);
      return lines.join("\n");
    },

    read: (me: Row, args: Row) => {
      const since = integer(args.since, "since");
      const cited = list(args.seqs);
      const channel = cited.length && cited.every((c) => c.includes("#") && !c.startsWith("#")) ? "" : this.channel(args.channel);
      let rows: Row[];
      let more = false;
      if (cited.length) {
        rows = cited.flatMap((text) => {
          const [, other, n] = /^(?:(.+)#)?(\d+)$/.exec(text.replace(/^#/, "")) ?? refuse(`"${text}" is not a post: write 12, or channel#12 for another channel`);
          return this.all("SELECT * FROM posts WHERE channel = ? AND n = ?", other ? this.channel(other) : channel, Number(n));
        });
      } else {
        rows = since === undefined
          ? this.all("SELECT * FROM posts WHERE channel = ? ORDER BY n DESC LIMIT ?", channel, PAGE).reverse()
          : this.all("SELECT * FROM posts WHERE channel = ? AND n > ? ORDER BY n LIMIT ?", channel, since, PAGE + 1);
        more = rows.length > PAGE;
        rows = rows.slice(0, PAGE);
      }
      for (const seen of new Set(rows.map((p) => p.channel).concat(channel || []))) this.touch(me.name, seen);
      const head = channel ? this.head(channel) : 0;
      const about = cited.length ? ""
        : !rows.length ? `No posts after #${since}; the newest is #${head}.`
        : since === undefined ? (rows[0].n > 1 ? `The latest ${rows.length} of ${head} posts. Older ones: read with since.` : `All ${head} post${head === 1 ? "" : "s"}.`)
        : `Posts after #${since}; the newest is #${head}.`;
      const tail = more ? [`More posts follow: read again with since=${rows[rows.length - 1].n}.`] : [];
      return [...(channel ? [`# ${channel}`] : []), ...(about ? [about] : []), ...(rows.length ? [this.posts(rows, channel)] : []), ...tail].join("\n\n");
    },

    wait: (me: Row, args: Row) => {
      const since = integer(args.since, "since") ?? refuse("since is required: the seq of the last post you have read in that channel");
      const channel = this.channel(args.channel);
      const seen = this.one("SELECT max(seq) AS seq FROM posts WHERE channel = ? AND n <= ?", channel, since)?.seq ?? 0;
      this.sql.exec("UPDATE agents SET wait_channel = ?, wait_since = ? WHERE name = ?", channel, seen, me.name);
      return `Waiting for the next post in ${channel} after #${since}. End your turn now: that post wakes you.`;
    },

    spawn: (me: Row, args: Row) => {
      const brief = String(args.brief ?? "").trim();
      const briefTitle = oneLine(args.brief_title);
      const required = "id, name, brief_title, channel and brief are required";
      const channel = channelOf(String(args.channel ?? "")) ?? refuse(`${required}; a channel is letters, digits and hyphens`);
      if (!String(args.id ?? "").trim() || !oneLine(args.name) || !brief || !briefTitle) refuse(required);
      const head = this.head(channel);
      if (head && !this.one("SELECT 1 FROM seen WHERE agent = ? AND channel = ?", me.name, channel)) {
        refuse(`A channel named ${channel} already exists (${head} posts) and you have not read it. Call read(channel="${channel}") first: if it is the right place for this agent, spawn again with the same channel; if it is someone else's work, choose another name.`);
      }
      const place = this.place(args.cwd, me);
      const model = this.model(args.model, me, place.machine);
      const a = this.create(String(args.id), me, place, model, channel);
      const pinned = args.pinned === true || args.pinned === "true";
      this.sql.exec("UPDATE agents SET display_name = ?, brief_title = ?, pin_pending = ? WHERE name = ?", oneLine(args.name), briefTitle, Number(pinned), a.name);
      const { seq, to } = this.post(me.name, channel, briefTitle, brief, [a.name]);
      const renamed = a.name === slug(String(args.id)) ? "" : `The id ${String(args.id).trim()} was taken, so its id is ${a.name}. `;
      const state = to?.[a.name] === "offline" ? `${place.machine} is offline: it starts when the machine reconnects.` : "It is working on it now.";
      const shown = pinned ? "Pinned: the user sees it in the sidebar." : "Not pinned: it runs in the background, and the user opens it from the agent list.";
      return `${renamed}Started @${a.name} on ${place.machine}:${place.path} with ${model.engine}/${model.model}. Its brief is ${channel}#${seq}. ${state} ${shown}`;
    },

    agents: (me: Row, args: Row) => {
      // In a channel: whoever posted there or was called on there. Without one: the caller's own group in full, then
      // every other agent on the board in one line, the most recently active first.
      const channel = args.channel ? this.channel(args.channel) : undefined;
      const sections: string[] = [];
      if (channel) {
        const rows = this.all(
          `SELECT * FROM agents WHERE archived = 0 AND (name IN (SELECT sender FROM posts WHERE channel = ?)
             OR name IN (SELECT m.name FROM mentions m JOIN posts p ON p.seq = m.seq WHERE p.channel = ?)) ORDER BY created`, channel, channel);
        sections.push(`## Agents in ${channel}`, rows.map((a) => this.record(a, me)).join("\n") || "None.");
      } else {
        const group = this.group(this.lead(me.name)!);
        const mine = new Set(group.map((a) => a.name));
        const others = this.all(
          `SELECT a.*, coalesce((SELECT ts FROM posts WHERE seq = a.last_post), a.created) AS active
             FROM agents a WHERE archived = 0 ORDER BY working DESC, active DESC`,
        ).filter((a) => !mine.has(a.name));
        const shown = others.slice(0, OTHERS);
        sections.push(
          "## Your group", group.map((a) => this.record(a, me)).join("\n"),
          "## Other agents", shown.map((a) => this.line(a)).join("\n") || "None.",
        );
        if (others.length > shown.length) sections.push(`${others.length - shown.length} less recently active agents are not listed; any tool still finds them by id, name or conversation id.`);
      }
      const machines = this.machines();
      const used = this.all("SELECT machine, cwd, count(*) AS n FROM agents WHERE created > ? GROUP BY machine, cwd ORDER BY n DESC", this.now() - 30 * 86400_000);
      const cwd: string[] = [];
      const models: string[] = [];
      for (const [name, machine] of Object.entries(machines)) {
        const offline = this.link.connected(name) ? "" : "offline, ";
        const top = used.filter((u) => u.machine === name).slice(0, 5);
        for (const u of top) cwd.push(`- ${name}:${u.cwd} (${offline}started ${u.n} agent${u.n === 1 ? "" : "s"} here in 30 days)`);
        if (!top.length) cwd.push(`- ${name}: (${offline}default directory ${machine.home})`);
        for (const [engine, info] of Object.entries(machine.engines)) {
          for (const m of info.models) {
            const line = `- ${engine}/${m}${m === info.default ? " (default)" : ""}`;
            if (!models.includes(line)) models.push(line);
          }
        }
      }
      return [
        ...sections,
        "## Where spawn can start agents (cwd)", cwd.join("\n") || "No machine has connected yet.",
        "## Models (model)", models.join("\n") || "None.",
      ].join("\n\n");
    },

    update: (me: Row, args: Row) => {
      const a = args.agent ? this.existing(args.agent) : me;
      // Checked before anything is written, so a refused call changes nothing.
      const place = args.cwd !== undefined ? this.place(args.cwd, a) : undefined;
      const targetPlace = place ?? { machine: a.machine, path: a.cwd };
      const placeChanged = targetPlace.machine !== a.machine || targetPlace.path !== a.cwd;
      const model = args.model !== undefined
        ? this.model(args.model, a, targetPlace.machine)
        : targetPlace.machine !== a.machine
          ? this.model(`${a.engine}/${a.model}`, a, targetPlace.machine)
          : undefined;
      const targetModel = model ?? { engine: a.engine, model: a.model };
      const engineChanged = targetModel.engine !== a.engine;
      const moving = placeChanged || engineChanged;
      if (moving && a.working) refuse(`${a.name} is in a turn; stop it first, then move it`);
      const over = args.under === undefined || !String(args.under).replace(/^@/, "").trim() ? null : this.existing(args.under);
      if (over && this.group(a.name).some((m) => m.name === over.name)) refuse(`${over.name} is ${a.name} or sits under it`);
      const archive = args.archive === undefined ? undefined : args.archive === true || args.archive === "true";
      const pin = args.pinned === undefined ? undefined : args.pinned === true || args.pinned === "true";
      // Archived (or pending-archive) agents cannot be pinned: archiving clears pin and bringing one back does not re-pin it.
      if (pin === true && (archive === true || (archive !== false && (!!a.archived || !!a.archive_pending)))) {
        refuse(archive === true
          ? "an archived agent cannot be pinned"
          : a.archive_pending
            ? `${a.name} is waiting to be archived when its turn ends; cancel archive (archive=false) before pinning`
            : `${a.name} is archived; unarchive it before pinning`);
      }
      // How the conversation looks and sits in the chat list: kept on its machine, as the app's own menu sets it.
      const look = lookOf(args);
      const section = args.section === undefined ? undefined : oneLine(args.section);
      if (section && a.parent) refuse(`${a.name} is shown under ${a.parent}; only a top-level conversation sits in a section`);
      const deferTopArchive = !a.parent && archive === true && !!a.working;
      const cancelTopPending = !a.parent && archive === false && !!a.archive_pending;
      const app = {
        ...look,
        ...(section === undefined ? {} : { section }),
        ...(archive !== undefined && !a.parent && !deferTopArchive && !cancelTopPending
          ? (archive ? { archived: true, pinned: false } : { archived: false })
          : {}),
      };
      if ((pin !== undefined || Object.keys(app).length) && (!a.session_id || moving)) {
        refuse(moving
          ? `${a.name} is moving to a new conversation; change pin, section or appearance after the new conversation starts`
          : `${a.name} has no conversation yet, so there is nothing to change in the app`);
      }
      const changed: string[] = [];
      if (args.name !== undefined) {
        this.sql.exec("UPDATE agents SET display_name = ? WHERE name = ?", oneLine(args.name), a.name);
        this.retitle(a.name);
        this.names();
        changed.push(`name ${oneLine(args.name) || "cleared (the app shows the id)"}`);
      }
      if (args.brief_title !== undefined) {
        this.sql.exec("UPDATE agents SET brief_title = ? WHERE name = ?", oneLine(args.brief_title), a.name);
        changed.push(`brief title ${oneLine(args.brief_title)}`);
      }
      if (moving) {
        this.move(a, targetPlace, targetModel);
        const target = placeChanged && engineChanged
          ? `${targetPlace.machine}:${targetPlace.path} with ${targetModel.engine}/${targetModel.model}`
          : placeChanged
            ? `cwd ${targetPlace.machine}:${targetPlace.path}`
            : `engine ${targetModel.engine}/${targetModel.model}`;
        changed.push(`${target}: a new conversation that picks up from its record starts now`);
      } else if (model) {
        this.sql.exec("UPDATE agents SET model = ? WHERE name = ?", model.model, a.name);
        changed.push(`model ${a.engine}/${model.model} from its next turn`);
      }
      const before = this.lead(a.name);
      if (args.under !== undefined) {
        // Who an agent sits under is only how the app groups conversations; posts and channels are untouched.
        this.sql.exec("UPDATE agents SET parent = ? WHERE name = ?", over?.name ?? null, a.name);
        changed.push(over ? `now under ${over.name} (was ${a.parent ?? "top level"})` : `now at the top level (was under ${a.parent ?? "nobody"})`);
      }
      if (args.name !== undefined || args.brief_title !== undefined || args.under !== undefined) for (const lead of new Set([before, this.lead(a.name)])) if (lead) this.show(lead);
      const stopped = args.stop === true || args.stop === "true";
      if (stopped) {
        this.stop(a);
        changed.push(a.working ? "its turn stopped" : "stop: it was not in a turn");
      }
      if (archive !== undefined && a.parent) {
        const res = this.archive(a, archive, !(archive === false && pin === true));
        if (res === "archived") changed.push("archived: the app lists it under Archived; a post to it wakes it and brings it back");
        else if (res === "pending") changed.push("will archive when its current turn ends (the running turn is not stopped)");
        else if (res === "already_pending") changed.push("archive: already waiting for its turn to end");
        else if (res === "unarchived") changed.push("brought back from the archive");
        else if (res === "cancelled") changed.push("archive cancelled (was waiting for its turn to end)");
        else changed.push(archive ? "archive: it already was" : "unarchive: it was not archived");
      } else if (deferTopArchive) {
        const already = !!a.archive_pending;
        this.sql.exec("UPDATE agents SET archive_pending = 1, pin_pending = 0 WHERE name = ?", a.name);
        changed.push(already ? "archive: already waiting for its turn to end" : "will archive in the app when its current turn ends");
      } else if (cancelTopPending) {
        this.sql.exec("UPDATE agents SET archive_pending = 0 WHERE name = ?", a.name);
        changed.push("archive cancelled (was waiting for its turn to end)");
      }
      if (pin !== undefined) {
        // The same pin the app's Pin sets, kept on the agent's machine: a new pin goes last in pin order, pinning again keeps its place.
        const extra = a.parent && archive === false && pin ? { archived: false } : {};
        this.link.send(a.machine, { type: "organize", session: a.session_id, ...extra, pinned: pin ? this.now() / 1000 : false });
        changed.push(pin ? (a.parent ? "pinned under its lead in the chat list" : "pinned in the chat list") : "unpinned");
      }
      if (Object.keys(app).length) {
        this.link.send(a.machine, { type: "organize", session: a.session_id, ...app });
        if (section !== undefined) changed.push(section ? `in section ${section}` : "out of its section");
        for (const key of ["shape", "face", "color"] as const) if (key in look) changed.push(look[key] ? `${key} ${look[key]}` : `${key} back to automatic`);
        if ("archived" in app) changed.push(archive ? "archived in the app" : "brought back from the archive");
      }
      return `${changed.length ? `Updated ${a.name}: ${changed.join("; ")}.` : `Nothing to change on ${a.name}.`}\n\n${this.record(this.agent(a.name)!, me)}`;
    },

    progress: (me: Row, args: Row) => {
      const groups = (Array.isArray(args.groups) ? args.groups : []).filter((g: Row) => g && Array.isArray(g.steps) && g.steps.length);
      if (!groups.length) refuse("groups needs at least one group with steps");
      const old = new Map((this.progressOf(me.name)?.groups ?? []).flatMap((g) => g.steps).map((s) => [s.id, s]));
      const ids = new Set<string>();
      let n = 0;
      const progress: Progress = {
        updated: Math.round(this.now() / 1000),
        groups: groups.slice(0, 6).map((g: Row) => ({
          title: oneLine(g.title),
          steps: g.steps.slice(0, 40).map((raw: Row) => {
            n += 1;
            let id = oneLine(raw.id).replace(/\s+/g, "-").slice(0, 24) || String(n);
            while (ids.has(id)) id = `${id}-${n}`;
            ids.add(id);
            const before = old.get(id);
            // Sent whole, a step is what was sent: nothing is carried over from before but when it last changed.
            const step = this.progressStep({ indent: 0, involved: [], path: "", ...raw }, id);
            if (before && JSON.stringify({ ...before, updated: 0 }) === JSON.stringify({ ...step, updated: 0 })) step.updated = before.updated;
            return step;
          }),
        })),
      };
      return this.keep(me, progress);
    },

    progress_step: (me: Row, args: Row) => {
      const progress = this.progressOf(me.name) ?? refuse("you have no progress yet: call `progress` first");
      const id = String(args.step ?? "").trim();
      for (const g of progress.groups) {
        const i = g.steps.findIndex((s) => s.id === id);
        if (i < 0) continue;
        const { step: _step, ...change } = args;
        g.steps[i] = this.progressStep(change, id, g.steps[i]);
        progress.updated = Math.round(this.now() / 1000);
        return this.keep(me, progress);
      }
      return refuse(`no step with the id ${id}; the ids are ${progress.groups.flatMap((g) => g.steps.map((s) => s.id)).join(", ")}`);
    },

    read_conversation: (_me: Row, args: Row) => {
      const a = this.existing(args.agent);
      const steps = integers(args.steps, "steps");
      const from = integer(args.from_step, "from_step");
      const head = `# ${a.name}\n\n${this.state(a)}, ${a.engine}/${a.model}.`;
      const show = (s: Row, text: string) => `## Step ${s.step}, ${s.role}${s.tool ? ` ${s.tool}` : ""}\n\n${text}`;
      if (steps?.length) {
        const rows = this.all(`SELECT * FROM steps WHERE agent = ? AND step IN (${steps.map(() => "?").join(",")}) ORDER BY step`, a.name, ...steps);
        return [head, ...rows.map((s) => show(s, s.text))].join("\n\n") + (rows.length ? "" : " No such steps.");
      }
      let rows = from === undefined
        ? this.all("SELECT * FROM steps WHERE agent = ? ORDER BY step DESC LIMIT ?", a.name, PAGE).reverse()
        : this.all("SELECT * FROM steps WHERE agent = ? AND step >= ? ORDER BY step LIMIT ?", a.name, from, PAGE + 1);
      const more = rows.length > PAGE;
      rows = rows.slice(0, PAGE);
      if (!rows.length) return `${head} No steps yet.`;
      const about = ` Steps ${rows[0].step} to ${rows[rows.length - 1].step}, each cut to about 300 characters; read_conversation with steps=[...] gives them in full.`;
      const tail = more ? [`More steps follow: from_step=${rows[rows.length - 1].step + 1}.`] : [];
      return [head + about, ...rows.map((s) => show(s, cut(s.text, 300))), ...tail].join("\n\n");
    },
  };
}

// The marks the app can draw (apps/swarm/ios/Swarm/Bloub.swift, Icons.swift): an English word or the app's own name.
const SHAPES: Record<string, string> = { round: "cercle", pebble: "galet", squircle: "squircle", capsule: "capsule", hexagon: "hexagone", drop: "goutte", cloud: "nuage", triangle: "triangle" };
const FACES: Record<string, string> = { neutral: "neutre", attentive: "attentif", happy: "heureux", curious: "curieux", proud: "fier", shy: "timide", excited: "excite", surprised: "surpris", bored: "blase" };
const COLORS: Record<string, string> = {
  red: "#E63329", orange: "#ED7D0F", yellow: "#FAB800", green: "#2BA159", teal: "#00A89E", blue: "#0099D4", indigo: "#5E6AD2",
  purple: "#8F5EA3", pink: "#ED70A6", brown: "#A2845E", lime: "#84B819", navy: "#2F4B9C", magenta: "#B8309A", gray: "#8E8E93",
};

/** The shape, face and color given to `update`, as the app stores them; an empty string goes back to automatic. */
function lookOf(args: Row): { shape?: string; face?: string; color?: string } {
  const out: { shape?: string; face?: string; color?: string } = {};
  const pick = (key: "shape" | "face", table: Record<string, string>) => {
    if (args[key] === undefined) return;
    const raw = oneLine(args[key]).toLowerCase();
    const value = !raw ? "" : table[raw] ?? (Object.values(table).includes(raw) ? raw : undefined);
    if (value === undefined) refuse(`${key} must be one of ${Object.keys(table).join(", ")}, or "" for automatic`);
    out[key] = value;
  };
  pick("shape", SHAPES);
  pick("face", FACES);
  if (args.color !== undefined) {
    const raw = oneLine(args.color);
    const value = !raw ? "" : COLORS[raw.toLowerCase()] ?? (/^#[0-9a-f]{6}$/i.test(raw) ? raw.toUpperCase() : undefined);
    if (value === undefined) refuse(`color must be one of ${Object.keys(COLORS).join(", ")}, a hex color like #0099D4, or "" for automatic`);
    out.color = value;
  }
  return out;
}
