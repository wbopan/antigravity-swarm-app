// @ts-ignore: node:sqlite has no types here; the test only needs a real SQLite.
import { DatabaseSync } from "node:sqlite";
import { beforeEach, describe, expect, it } from "vitest";
import { Board } from "../src/board";
import { instructions } from "../src/prompts";
import { channelOf, mentions, parseCwd, parseModel, uniqueName } from "../src/text";

function setup(prepare?: (db: any) => void) {
  const db = new DatabaseSync(":memory:");
  prepare?.(db);
  const sql = {
    exec(query: string, ...bindings: any[]) {
      if (!bindings.length && query.includes(";")) { db.exec(query); return { toArray: () => [] }; }
      const statement = db.prepare(query);
      const rows = /^\s*(SELECT|INSERT[^;]*RETURNING)/i.test(query) ? statement.all(...bindings) : (statement.run(...bindings), []);
      return { toArray: () => rows as any[] };
    },
  };
  const sent: any[] = [];
  const named: any[] = [];  // the agent directory each machine gets, kept apart from the turns and snapshots
  const online = new Set(["mac"]);
  let clock = 1_800_000_000_000;
  const alarms: number[] = [];
  const board = new Board(sql, { connected: (m) => online.has(m), send: (m, message: any) => online.has(m) && ((message.type === "names" ? named : sent).push(message), true), alarm: (at) => alarms.push(at) }, () => (clock += 1000));
  const tick = (ms: number) => { clock += ms; };
  const engines = {
    antigravity: { models: ["gemini-3.8-flash-low", "gemini-3.8-pro-high"], default: "gemini-3.8-pro-high" },
    "claude-code": { models: ["opus", "haiku"], default: "opus" },
  };
  board.receive("mac", { type: "hello", home: "~", engines, busy: [] });
  const end = (agent: string, stop = "end_turn", error?: string) => board.receive("mac", { type: "turn_end", agent, turn: board.agent(agent)!.turn, stop, error });
  const call = (agent: string, tool: string, args: any = {}) => board.call(board.agent(agent)!, tool, args);
  return { board, sent, named, online, end, call, engines, alarms, tick };
}

describe("text", () => {
  it("names, channels and mentions", () => {
    expect(uniqueName("Parser", (n) => n === "parser")).toBe("parser-2");
    expect(uniqueName("user", () => false)).toBe("user-2");
    expect(channelOf("/infra-ops")).toBe("infra-ops");
    expect(channelOf("#infra")).toBe("infra");
    expect(channelOf("infra/x")).toBeNull();
    expect(mentions("@lead done, see a@b.com and ~/x/@y; cc @parser-2.")).toEqual(["lead", "parser-2"]);
  });
  it("cwd and model spellings", () => {
    const machines = { linux: { home: "~/work" } };
    expect(parseCwd("linux:", null, machines)).toEqual({ machine: "linux", path: "~/work" });
    expect(parseCwd("~/x", { machine: "mac", path: "~" }, machines)).toEqual({ machine: "mac", path: "~/x" });
    expect(parseCwd("nope:~/x", null, machines)).toMatch(/unknown machine/);
    const engines = { "claude-code": { models: ["opus", "haiku"], default: "opus" } };
    expect(parseModel("claude-code", null, engines)).toEqual({ engine: "claude-code", model: "opus" });
    expect(parseModel("haiku", { engine: "claude-code", model: "opus" }, engines)).toEqual({ engine: "claude-code", model: "haiku" });
    expect(parseModel("claude-code/gpt", null, engines)).toMatch(/no model/);
  });
});

describe("board", () => {
  let t: ReturnType<typeof setup>;
  beforeEach(() => { t = setup(); });

  it("tells every machine each agent's conversation and name, so an @id becomes a link anywhere", () => {
    t.board.start({ name: "lead", text: "hello", cwd: "mac:~/w", model: "antigravity/gemini-3.8-flash-low" });
    t.board.receive("mac", { type: "session", agent: "lead", session_id: "s-lead" });
    expect(t.named.at(-1).agents).toEqual({ lead: { session: "s-lead" } });
    t.call("lead", "update", { name: "Lead" });
    expect(t.named.at(-1).agents).toEqual({ lead: { session: "s-lead", label: "Lead" } });
  });

  it("starts a top-level agent, which is in no channel, with the user's message", () => {
    const a = t.board.start({ name: "lead", text: "hello", cwd: "mac:~/w", model: "antigravity/gemini-3.8-flash-low" });
    expect(a.channel).toBe("");
    expect(t.sent).toHaveLength(1);
    expect(t.sent[0]).toMatchObject({ type: "send", agent: "lead", engine: "antigravity", model: "gemini-3.8-flash-low", cwd: "~/w", turn: 1, session_id: null });
    expect(t.sent[0].text).toBe("hello");
    // the user's own words stay his message in the transcript; posts are the board's.
    expect(t.sent[0].by).toBeNull();
    expect(() => t.board.start({ text: "x", cwd: "mac:~", model: "codex/x" })).toThrow(/unknown engine/);
  });

  it("a post written for later is sent at its time, and one to oneself wakes oneself", () => {
    t.board.start({ name: "lead", text: "go", cwd: "mac:~/w", model: "claude-code/haiku" });
    t.call("lead", "spawn", { id: "w", name: "w", channel: "files", brief_title: "T", brief: "work" });
    t.end("lead");
    t.end("w");
    const n = t.sent.length;
    const at = new Date(1_800_000_000_000 + 3_600_000).toISOString();
    expect(t.call("lead", "post", { channel: "files", title: "检查", to: ["lead"], text: "check the run", at }).text).toMatch(/^Will post in files at .* and wake lead\./);
    expect(t.alarms).toHaveLength(1);
    expect(t.call("w", "agents", {}).text).toMatch(/- @lead: idle, .*wakes itself at /);
    expect(t.board.due()).toBe(t.alarms[0]);
    expect(t.sent).toHaveLength(n);
    t.tick(3_600_000);
    expect(t.board.due()).toBeNull();
    expect(t.sent).toHaveLength(n + 1);
    expect(t.sent[n]).toMatchObject({ agent: "lead" });
    expect(t.sent[n].text).toContain("check the run");
    expect(t.call("lead", "post", { channel: "files", title: "T", text: "x", at: "soon" }).text).toMatch(/at is a time/);
  });

  it("spawn, report back, merge mentions that arrive mid-turn", () => {
    t.board.start({ name: "lead", text: "go", cwd: "mac:~/w", model: "claude-code/haiku" });
    const spawned = t.call("lead", "spawn", { id: "lead", name: "lead", channel: "files", brief_title: "T lead", brief: "write a.txt and report to lead", model: "antigravity" });
    expect(spawned.text).toBe("The id lead was taken, so its id is lead-2. Started @lead-2 on mac:~/w with antigravity/gemini-3.8-pro-high. Its brief is files#1. It is working on it now. Not pinned: it runs in the background, and the user opens it from the agent list.");
    expect(t.sent[1]).toMatchObject({ agent: "lead-2", turn: 1 });
    expect(t.sent[1].text).toContain("write a.txt");
    expect(t.sent[1].by).toBe("brief");
    // lead is still working: both posts wait for its turn to end, then arrive as one turn.
    expect(t.call("lead-2", "post", { channel: "files", title: "T", to: ["lead"], text: "halfway" }).text).toBe("Posted files#2. @lead is working and gets it when its turn ends.");
    t.call("lead-2", "post", { channel: "files", title: "T", to: ["lead", "nobody"], text: "a.txt written" });
    // An @name in the text refers to an agent and wakes nobody.
    expect(t.call("lead", "post", { channel: "files", title: "T", text: "as @lead-2 said" }).text).toBe("Posted files#4. It woke nobody.\n@lead-2 is named in the text but not in `to`, so not woken. Post again with `to` if it has to act.");
    expect(t.call("lead-2", "post", { channel: "nowhere", title: "T", text: "x" }).text).toMatch(/no channel named nowhere/);
    expect(t.sent).toHaveLength(2);
    t.end("lead");
    expect(t.sent).toHaveLength(3);
    expect(t.sent[2].text).toContain("halfway");
    expect(t.sent[2].text).toContain("a.txt written");
    expect(t.sent[2].text).not.toContain("You are lead");
    // The spawner's own brief never comes back to it, and nothing is sent twice.
    t.end("lead");
    expect(t.sent).toHaveLength(3);
  });

  it("wait wakes once without a mention, and never on one's own post; each channel counts its own posts", () => {
    t.board.start({ name: "a", text: "go", cwd: "mac:~", model: "claude-code" });
    t.board.start({ name: "b", text: "go", cwd: "mac:~", model: "claude-code" });
    t.call("b", "spawn", { id: "w", name: "w", channel: "bees", brief_title: "B", brief: "hum" });
    t.call("a", "spawn", { id: "v", name: "v", channel: "ants", brief_title: "B", brief: "dig" });
    expect(t.sent).toHaveLength(4);
    // a has never read bees: joining it by accident is refused once.
    expect(t.call("a", "spawn", { id: "x", name: "x", channel: "bees", brief_title: "B", brief: "hum too" }).text).toMatch(/already exists \(1 posts\) and you have not read it/);
    expect(t.call("a", "read", { channel: "bees" }).text).toMatch(/^# bees\n\nAll 1 post\.\n\n## #1 B\nFrom b to w, /);
    expect(t.call("a", "wait", { since: 1, channel: "bees" }).text).toBe("Waiting for the next post in bees after #1. End your turn now: that post wakes you.");
    expect(t.call("a", "post", { channel: "ants", title: "T", text: "anyone?" }).text).toBe("Posted ants#2. It woke nobody.");
    t.end("a");
    expect(t.sent).toHaveLength(4);
    t.call("b", "post", { channel: "bees", title: "T", text: "yes" });
    expect(t.sent).toHaveLength(5);
    expect(t.sent[4]).toMatchObject({ agent: "a" });
    expect(t.sent[4].text).toContain("\n## bees#2 T\nFrom b, ");
    expect(t.sent[4].text).not.toContain("hum");
    expect(t.call("a", "read", { seqs: ["bees#1", "ants#2"] }).text).toMatch(/^## bees#1 B\n[^]*\n## ants#2 T\n/);
    expect(t.call("a", "read", { channel: "ants", since: 1 }).text).toMatch(/^# ants\n\nPosts after #1; the newest is #2\.\n\n## #2 T\n/);
    t.end("a");
    t.call("b", "post", { channel: "bees", title: "T", text: "again" });
    t.end("a");
    expect(t.sent).toHaveLength(5);
    expect(t.call("a", "wait", { channel: "bees" }).isError).toBe(true);
    expect(t.call("a", "spawn", { id: "x", name: "x", channel: "bees", brief_title: "B", brief: "hum too" }).text).toContain("Its brief is bees#4.");
  });

  it("offline agents get their posts when the machine returns; a failed turn tells the spawner", () => {
    t.board.start({ name: "lead", text: "go", cwd: "mac:~", model: "claude-code" });
    t.call("lead", "spawn", { id: "w", name: "w", channel: "work", brief_title: "T w", brief: "do it" });
    t.end("lead");
    t.end("w", "error", "quota exhausted");
    expect(t.sent[2].agent).toBe("lead");
    expect(t.sent[2].text).toContain("w's turn failed");
    t.online.delete("mac");
    expect(t.call("lead", "post", { channel: "work", title: "T", to: "w", text: "again" }).text).toBe("Posted work#3. @w is offline and gets it when its machine reconnects.");
    t.online.add("mac");
    t.board.receive("mac", { type: "hello", home: "~", engines: t.engines, busy: [] });
    expect(t.sent.at(-1)).toMatchObject({ agent: "w", turn: 2 });
    expect(t.board.agent("lead")!.working).toBe(0);
  });

  it("an input the runner could not hand over is sent again without telling the spawner", () => {
    t.board.start({ name: "lead", text: "go", cwd: "mac:~", model: "claude-code" });
    t.call("lead", "spawn", { id: "w", name: "w", channel: "work", brief_title: "T w", brief: "do it" });
    t.end("lead");
    const first = t.sent.at(-1)!;
    expect(first).toMatchObject({ agent: "w", turn: 1 });
    t.board.receive("mac", { type: "turn_end", agent: "w", turn: 1, stop: "error", error: "Connection reset by peer", undelivered: true });
    expect(t.sent.at(-1)).toMatchObject({ agent: "w", turn: 2, text: first.text });
    expect(t.sent.some((m: any) => m.agent === "lead" && m.text?.includes("turn failed"))).toBe(false);
    t.end("w");
    t.call("lead", "post", { channel: "work", title: "T", to: "w", text: "next" });
    t.board.receive("mac", { type: "turn_end", agent: "w", turn: 3, stop: "error", error: "Connection reset by peer", undelivered: true });
    expect(t.sent.at(-1)).toMatchObject({ agent: "w", turn: 4 });
    expect(t.sent.at(-1).text).toContain("next");
    t.end("w");
    expect(t.board.agent("w")!.working).toBe(0);
  });

  it("read, agents, update and read_conversation", () => {
    t.board.start({ name: "lead", text: "go", cwd: "mac:~/w", model: "claude-code" });
    t.call("lead", "spawn", { id: "w", name: "w", channel: "work", brief_title: "T w", brief: "do it" });
    t.board.receive("mac", { type: "step", agent: "w", role: "tool", tool: "Bash", key: "c1", text: "ls" });
    t.board.receive("mac", { type: "step", agent: "w", role: "tool", key: "c1", text: "ls\n" + "x".repeat(400) });
    t.board.receive("mac", { type: "step", agent: "w", role: "assistant", text: "done" });
    const read = t.call("w", "read", { channel: "work" }).text;
    expect(read).toMatch(/^# work\n\nAll 1 post\.\n\n## #1 T w\nFrom lead to w, \d{4}-\d\d-\d\d \d\d:\d\d\n\ndo it$/);
    expect(t.call("w", "read", { seqs: "work#1" }).text).toMatch(/^## work#1 T w\n/);
    const agents = t.call("lead", "agents").text;
    expect(agents).toMatch(/^## Your group\n\n- @lead \(you\): \w+\.\n  mac:~\/w, claude-code\/opus, last post work#1\n- @w: \w+, under lead\. T w\n/);
    expect(t.call("w", "agents", { channel: "work" }).text).toMatch(/^## Agents in work\n\n- @lead: /);
    expect(agents).toContain("- mac:~/w (started 2 agents here in 30 days)");
    expect(agents).toContain("- claude-code/opus (default)");
    const convo = t.call("lead", "read_conversation", { agent: "w" }).text;
    expect(convo).toMatch(/\n## Step \d+, tool Bash\n/);
    expect(convo).toContain("(cut, 403 characters in full)");
    expect(t.call("lead", "read_conversation", { agent: "w", steps: [2] }).text).toContain("x".repeat(400));
    expect(t.call("lead", "update", { agent: "w", model: "antigravity" }).isError).toBe(true);
    const updated = t.call("lead", "update", { agent: "w", model: "haiku", name: "Worker", brief_title: "改模型", stop: true }).text;
    expect(updated).toMatch(/^Updated w: name Worker; brief title 改模型; model claude-code\/haiku from its next turn; (its turn stopped|stop: it was not in a turn)\.\n\n- @w \(Worker\): \w+, under lead\. 改模型\n  mac:~\/w, claude-code\/haiku/);
    expect(t.sent.at(-1)).toMatchObject({ type: "cancel", agent: "w" });
    expect(t.call("lead", "update", { agent: "ghost", stop: true }).text).toMatch(/no agent with the id, name or conversation id "ghost"/);
  });

  it("moves an idle agent to another engine: a new conversation that starts with the handoff", () => {
    t.board.start({ name: "lead", text: "go", cwd: "mac:~/w", model: "claude-code" });
    t.call("lead", "spawn", { id: "w", name: "w", channel: "work", brief_title: "T w", brief: "do it", model: "antigravity" });
    t.board.receive("mac", { type: "session", agent: "w", session_id: "OLD" });
    t.board.receive("mac", { type: "step", agent: "w", role: "assistant", text: "did it" });
    expect(t.call("lead", "update", { agent: "w", model: "claude-code/haiku" }).isError).toBe(true);  // still in its turn
    t.end("w");
    t.call("lead", "post", { channel: "work", title: "T", to: ["w"], text: "one more" });
    t.end("w");
    const before = t.sent.length;
    expect(t.call("lead", "update", { agent: "w", model: "claude-code/haiku" }).text).toMatch(/^Updated w: engine claude-code\/haiku: a new conversation/);
    const out = t.sent.slice(before);
    expect(out.map((m) => m.type)).toEqual(["cancel", "organize", "send"]);
    expect(out[1]).toMatchObject({ session: "OLD", archived: true });
    expect(out[2]).toMatchObject({ agent: "w", engine: "claude-code", model: "haiku", session_id: null, by: "board" });
    expect(out[2].text).toContain('read_conversation(agent="w", from_step=1)');
    expect(out[2].text).toContain("Moved from antigravity/gemini-3.8-pro-high (conversation OLD)");
    // What came while it moved arrives in the next turn, in the new conversation.
    t.call("lead", "post", { channel: "work", title: "T", to: ["w"], text: "later" });
    t.board.receive("mac", { type: "session", agent: "w", session_id: "NEW" });
    t.end("w");
    expect(t.sent.at(-1)).toMatchObject({ type: "send", agent: "w", session_id: "NEW" });
    expect(t.sent.at(-1).text).toContain("later");
    expect(t.sent.at(-1).text).not.toContain("read_conversation");
  });

  it("moves an idle agent to another machine/cwd, including a second move after an engine move", () => {
    t.online.add("linux");
    t.board.receive("linux", { type: "hello", home: "~", engines: t.engines, busy: [] });
    t.board.start({ name: "lead", text: "go", cwd: "mac:~/w", model: "claude-code" });
    t.board.receive("mac", { type: "session", agent: "lead", session_id: "L1" });
    t.call("lead", "spawn", { id: "w", name: "Worker", channel: "work", brief_title: "T w", brief: "do it", model: "antigravity" });
    t.board.receive("mac", { type: "session", agent: "w", session_id: "W1" });
    t.end("w");
    // First move: engine change on mac.
    expect(t.call("lead", "update", { agent: "w", model: "claude-code/opus" }).isError).toBe(false);
    t.board.receive("mac", { type: "session", agent: "w", session_id: "W2" });
    t.end("w");
    // Busy refusal + moving with organize refusal.
    t.call("lead", "post", { channel: "work", title: "T", to: ["w"], text: "busy" });
    expect(t.call("lead", "update", { agent: "w", cwd: "linux:~/w" }).isError).toBe(true);
    t.end("w");
    expect(t.call("lead", "update", { agent: "w", cwd: "linux:~/w", pinned: true }).isError).toBe(true);
    // Second move: host change to linux.
    const before = t.sent.length;
    const moved = t.call("lead", "update", { agent: "w", cwd: "linux:~/w" });
    expect(moved.isError).toBe(false);
    expect(moved.text).toMatch(/^Updated w: cwd linux:~\/w: a new conversation/);
    const out = t.sent.slice(before);
    expect(out.map((m) => m.type)).toEqual(["cancel", "organize", "send"]);
    expect(out[1]).toMatchObject({ session: "W2", archived: true });
    expect(out[2]).toMatchObject({ agent: "w", engine: "claude-code", model: "opus", cwd: "~/w", session_id: null, by: "board" });
    expect(out[2].text).toContain("Moved from mac:~/w (claude-code/opus, conversation W2) to linux:~/w (claude-code/opus).");
    expect(out[2].text).toContain('read_conversation(agent="w", from_step=1)');
    expect(t.board.agent("w")).toMatchObject({ machine: "linux", cwd: "~/w", session_id: null });
    // New session on linux gets its title and receives subsequent posts.
    t.board.receive("linux", { type: "session", agent: "w", session_id: "W3" });
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "W3", title: "Worker" });
    t.board.receive("linux", { type: "turn_end", agent: "w", turn: t.board.agent("w")!.turn, stop: "end_turn" });
    t.call("lead", "post", { channel: "work", title: "After", to: ["w"], text: "on cloud" });
    const lastSend = t.sent.filter((m) => m.type === "send").at(-1);
    expect(lastSend).toMatchObject({ type: "send", agent: "w", session_id: "W3", cwd: "~/w" });
    expect(lastSend.text).toContain("on cloud");
  });
});

describe("migration", () => {
  it("an agent's old title becomes its brief title, and old posts get an empty title", () => {
    const t = setup((db) => {
      db.exec(`CREATE TABLE agents (name TEXT PRIMARY KEY, token TEXT NOT NULL UNIQUE, parent TEXT, channel TEXT NOT NULL,
        machine TEXT NOT NULL, cwd TEXT NOT NULL, engine TEXT NOT NULL, model TEXT NOT NULL,
        title TEXT NOT NULL DEFAULT '', session_id TEXT, working INTEGER NOT NULL DEFAULT 0, turn INTEGER NOT NULL DEFAULT 0,
        delivered INTEGER NOT NULL, wait_channel TEXT, wait_since INTEGER, last_post INTEGER,
        created INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE posts (seq INTEGER PRIMARY KEY AUTOINCREMENT, channel TEXT NOT NULL, sender TEXT NOT NULL, text TEXT NOT NULL, ts INTEGER NOT NULL, n INTEGER NOT NULL DEFAULT 1);
        INSERT INTO agents (name, token, channel, machine, cwd, engine, model, title, delivered, created) VALUES ('old', 't', 'work', 'mac', '~', 'claude-code', 'opus', '旧标题', 0, 0);
        INSERT INTO posts (channel, sender, text, ts) VALUES ('work', 'old', 'hi', 0);`);
    });
    expect(t.board.agent("old")).toMatchObject({ brief_title: "旧标题", display_name: "" });
    expect(t.call("old", "read", { channel: "work" }).text).not.toContain("title");
  });
});

describe("mirror", () => {
  it("lists and pages conversations the way a runner does", async () => {
    const { Mirror } = await import("../src/mirror");
    const db = new DatabaseSync(":memory:");
    const sql = {
      exec(query: string, ...bindings: any[]) {
        if (!bindings.length && query.includes(";")) { db.exec(query); return { toArray: () => [] }; }
        const statement = db.prepare(query);
        const rows = /^\s*SELECT/i.test(query) ? statement.all(...bindings) : (statement.run(...bindings), []);
        return { toArray: () => rows as any[] };
      },
    };
    const mirror = new Mirror(sql);
    const items = [1, 2, 3, 4, 5].map((n) => ({ id: `s${n}`, ord: n * 4, kind: "agent", text: `t${n}` }));
    const push = (id: string, extra: object, summary: object) => mirror.push({
      machine: "mac", id, summary: { id, pinned: false, updated: 5, ...summary }, detail: { id, can_send: true }, archived: false, worker: false, stamp: "x", first: true, items, ...extra });
    expect(push("a", {}, { sort_at: 9 })).toEqual({ items: 5 });
    push("b", {}, { pinned: true });
    push("c", { archived: true }, {});
    push("d", { worker: true }, {});
    mirror.setMeta("mac", { sections: ["Work"], prefs: { x: true } });
    const list = mirror.list();
    expect(list.sessions.map((s: any) => s.id)).toEqual(["b", "a"]);
    expect(list.archived.map((s: any) => s.id)).toEqual(["c"]);
    expect(list.sections).toEqual(["Work"]);
    const last = mirror.page("a", 2, null)!;
    expect(last.session.items.map((i: any) => i.id)).toEqual(["s4", "s5"]);
    expect(last).toMatchObject({ has_older: true, oldest_id: "s4", session: { can_send: false } });
    expect(mirror.page("a", 80, "s4")!.session.items.map((i: any) => i.id)).toEqual(["s1", "s2", "s3"]);
    expect(mirror.page("a", null, "9")!.session.items.map((i: any) => i.id)).toEqual(["s1", "s2"]);
    expect(mirror.page("a", 2, "nope")!.session.items).toEqual([]);
    expect(mirror.page("zzz", 2, null)).toBeNull();
    push("a", { items: items.slice(0, 2) }, {});
    expect(mirror.page("a", null, null)!.session.items).toHaveLength(2);
    expect(mirror.manifest("mac").a).toBe("x");
  });

  it("a conversation that reaches the board by its id is adopted once", () => {
    const t = setup();
    const first = t.board.adopt("mac", { session_id: "C1", cwd: "~/x", engine: "antigravity", model: "gemini-3.8-flash-low" });
    const again = t.board.adopt("mac", { session_id: "C1", engine: "antigravity", model: "gemini-3.8-pro-high" });
    expect(again.name).toBe(first.name);
    expect(t.board.bySession("C1")).toMatchObject({ name: first.name, model: "gemini-3.8-pro-high", machine: "mac", cwd: "~/x" });
    const outside = t.board.adopt("external", { engine: "claude-ai" });
    expect(t.board.agent(outside.name)).toMatchObject({ machine: "external", engine: "claude-ai", session_id: null });
  });

  it("a conversation started in the app is a top-level agent; its group is everyone started under it", () => {
    const t = setup();
    const made = t.board.adopt("mac", { cwd: "~/x", engine: "antigravity", model: "gemini-3.8-flash-low" });
    expect(made).toMatchObject({ name: expect.stringMatching(/^([bdfgklmnprstvz][aeiou]){2}[bdfgklmnprstvz]$/) });
    expect(t.sent).toHaveLength(0);
    const id = made.name;
    t.board.adopt("mac", { name: id, session_id: "S1", model: "gemini-3.8-flash-low" });
    t.call(id, "spawn", { id: "parser", name: "parser", channel: "parse", brief_title: "T parser", brief: "parse it" });
    t.call("parser", "spawn", { id: "lexer", name: "lexer", channel: "lex", brief_title: "T lexer", brief: "lex it" });
    expect(t.board.lead("lexer")).toBe(id);
    const shown = t.sent.filter((m) => m.type === "swarm").pop();
    expect(shown.members.map((m: any) => m.name)).toEqual(["parser", "lexer"]);
    // The conversation the user started takes its engine's title as its brief title, once; that starts no turn.
    t.board.receive("mac", { type: "title", session_id: "S1", title: "Waiting Around" });
    t.board.receive("mac", { type: "title", session_id: "S1", title: "Later" });
    expect(t.board.agent(id)).toMatchObject({ brief_title: "Waiting Around" });
    t.call(id, "spawn", { id: "untitled", name: "untitled", channel: "parse", brief_title: "B", brief: "wait" });
    // A spawn needs an id, a name, a brief title and a brief; a post a title.
    expect(t.call(id, "spawn", { id: "x", name: "x", channel: "parse", brief: "no title" }).text).toMatch(/id, name, brief_title, channel and brief are required/);
    expect(t.call(id, "spawn", { id: "y", channel: "parse", brief_title: "B", brief: "no name" }).text).toMatch(/id, name, brief_title, channel and brief are required/);
    expect(t.call(id, "post", { channel: "parse", text: "@parser hi" }).text).toMatch(/title and text are required/);
    // the user rearranges who sits under whom; nothing else moves.
    expect(t.call(id, "update", { under: "lexer" }).text).toMatch(/sits under it/);
    t.call("lexer", "update", { under: "" });
    expect(t.board.lead("lexer")).toBe("lexer");
    expect(t.sent.filter((m) => m.type === "swarm").pop().members.map((m: any) => m.name)).toEqual(["parser", "untitled"]);
    t.call("lexer", "update", { under: id });
    const last = t.sent.filter((m) => m.type === "swarm").pop();
    expect(last.members.map((m: any) => m.name)).toEqual(["parser", "lexer", "untitled"]);
    expect(last.posts.map((p: any) => p.text)).toEqual(["@parser parse it", "@lexer lex it", "@untitled wait"]);
  });

  it("a turn the user starts from the app: the agent is working, its steps are kept, posts wait for its end", () => {
    const t = setup();
    const id = t.board.adopt("mac", { cwd: "~/x", engine: "antigravity", model: "gemini-3.8-flash-low" }).name;
    t.board.adopt("mac", { name: id, session_id: "S1", model: "gemini-3.8-flash-low" });
    t.board.receive("mac", { type: "own_turn", session_id: "S1" });
    t.board.receive("mac", { type: "step", session_id: "S1", role: "user", text: "hello", key: "h-1" });
    t.board.receive("mac", { type: "step", session_id: "S1", role: "assistant", text: "hi", key: "h-2" });
    expect(t.board.state(t.board.agent(id)!)).toBe("working");
    t.board.say(id, "from the board");
    expect(t.sent.filter((m) => m.type === "send")).toHaveLength(0);
    // The runner dials again mid-turn: the turn is still its own.
    t.board.receive("mac", { type: "hello", home: "~", engines: t.engines, busy: [], own: ["S1"] });
    expect(t.board.state(t.board.agent(id)!)).toBe("working");
    t.board.receive("mac", { type: "own_end", session_id: "S1" });
    expect(t.sent.filter((m) => m.type === "send").map((m) => m.text)).toEqual(["from the board"]);
    expect(t.board.conversation(id, 0).map((s: any) => s.text).slice(0, 2)).toEqual(["hello", "hi"]);
    // During a turn started here, the same reports change nothing.
    t.board.receive("mac", { type: "own_turn", session_id: "S1" });
    t.board.receive("mac", { type: "own_end", session_id: "S1" });
    expect(t.board.state(t.board.agent(id)!)).toBe("working");
  });

  it("a lead's group goes to its machine as the app's swarm: members, posts", () => {
    const t = setup();
    t.board.start({ name: "lead", text: "go", cwd: "mac:~/x", model: "antigravity" });
    t.board.receive("mac", { type: "session", agent: "lead", session_id: "S1" });
    t.call("lead", "spawn", { id: "parser", name: "parser", channel: "parse", brief_title: "T parser", brief: "parse it" });
    t.board.receive("mac", { type: "session", agent: "parser", session_id: "S2" });
    t.call("lead", "update", { agent: "parser", name: "Parser" });
    t.call("parser", "post", { channel: "parse", title: "解析完成", to: ["lead"], text: "parsed" });
    expect(t.call("lead", "read", { channel: "parse" }).text).toContain("\n## #2 解析完成\nFrom parser to lead, ");
    const shown = t.sent.filter((m) => m.type === "swarm").pop();
    expect(shown.session).toBe("S1");
    expect(shown.members).toEqual([{ name: "parser", display_name: "Parser", brief_title: "T parser", session: "S2", model: "gemini-3.8-pro-high" }]);
    expect(shown.posts.map((p: any) => [p.agent, p.title, p.text])).toEqual([["lead", "T parser", "@parser parse it"], ["parser", "解析完成", "@lead parsed"]]);
  });

  it("an agent's progress goes to its machine, and one step can change on its own", () => {
    const t = setup();
    t.board.start({ name: "solo", text: "go", cwd: "mac:~/x", model: "antigravity" });
    t.board.receive("mac", { type: "session", agent: "solo", session_id: "S1" });
    const set = t.call("solo", "progress", { groups: [{ title: "Ship", steps: [
      { id: "synth", title: "Make samples", status: "working", involved: ["@a", "b"], count: { current: 3, total: 10, unit: "个样本" }, progress: 0.5 },
      { title: "Report", indent: 1, eta: "2026-11-30T14:30+08:00", path: "out/report.md" },
    ] }] });
    expect(set.isError).toBe(false);
    expect(set.text).toContain("3/10 个样本");
    let shown = t.sent.filter((m) => m.type === "progress").pop();
    expect(shown.session).toBe("S1");
    const [synth, report] = shown.progress.groups[0].steps;
    expect([synth.id, synth.status, synth.involved, synth.count, synth.progress]).toEqual(["synth", "working", ["a", "b"], { current: 3, total: 10, unit: "个样本" }, undefined]);
    expect([report.id, report.status, report.indent, report.eta, report.path]).toEqual(["2", "pending", 1, Date.parse("2026-11-30T14:30+08:00") / 1000, "out/report.md"]);

    expect(t.call("solo", "progress_step", { step: "synth", count: { current: 7, total: 10 } }).text).toContain("7/10");
    expect(t.call("solo", "progress_step", { step: "2", status: "working", progress: 0.25 }).isError).toBe(false);
    shown = t.sent.filter((m) => m.type === "progress").pop();
    expect(shown.progress.groups[0].steps.map((s: any) => [s.status, s.count?.current, s.progress, s.eta, s.path])).toEqual([
      ["working", 7, undefined, undefined, undefined], ["working", undefined, 0.25, undefined, "out/report.md"],
    ]);
    expect(t.call("solo", "progress_step", { step: "nope", status: "completed" }).text).toContain("the ids are synth, 2");
    expect(t.call("solo", "progress", { groups: [{ steps: [{ title: "x", status: "done" }] }] }).isError).toBe(true);
  });

  it("archiving an idle worker shows it archived; archiving a working one waits for its turn to end", () => {
    const t = setup();
    const lead = t.board.adopt("mac", { cwd: "~", engine: "antigravity", model: "gemini-3.8-flash-low" }).name;
    t.board.adopt("mac", { name: lead, session_id: "C", model: "gemini-3.8-flash-low" });
    t.call(lead, "spawn", { id: "monitor", name: "monitor", channel: "x", brief_title: "M", brief: "watch" });
    t.board.adopt("mac", { name: "monitor", session_id: "W1", model: "gemini-3.8-flash-low" });
    // Still in its first turn: archive from the app defers without cancelling.
    expect(t.board.archiveConversation("W1", true)).toBe("pending");
    expect(t.board.agent("monitor")).toMatchObject({ archived: 0, archive_pending: 1, working: 1 });
    expect(t.sent.some((m) => m.type === "cancel")).toBe(false);
    // Once the turn finishes naturally, it archives and unpins.
    t.end("monitor");
    expect(t.board.agent("monitor")).toMatchObject({ archived: 1, archive_pending: 0, working: 0 });
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "W1", archived: true, pinned: false });
    expect(t.sent.filter((m) => m.type === "swarm").pop().members.map((m: any) => m.archived)).toEqual([true]);
    t.board.archiveConversation("W1", false);
    expect(t.board.agent("monitor")).toMatchObject({ archived: 0 });
    t.board.archiveConversation("C", true);
    expect(t.board.agent(lead)).toMatchObject({ archived: 0 });
  });
  it("an archived worker is woken by a post or by the user, and comes back out of the archive", () => {
    const t = setup();
    t.board.start({ name: "lead", text: "go", cwd: "mac:~/w", model: "claude-code" });
    t.board.receive("mac", { type: "session", agent: "lead", session_id: "L1" });
    t.call("lead", "spawn", { id: "w", name: "Worker", channel: "work", brief_title: "T w", brief: "do it" });
    t.board.receive("mac", { type: "session", agent: "w", session_id: "W1" });
    t.end("w");
    expect(t.call("lead", "update", { agent: "w", archive: true }).text).toContain("archived");
    expect(t.board.agent("w")).toMatchObject({ archived: 1 });
    const before = t.sent.length;
    expect(t.call("lead", "post", { channel: "work", title: "Again", to: ["w"], text: "one more" }).text).toContain("w was idle and is woken now");
    const out = t.sent.slice(before);
    expect(out.find((m) => m.type === "organize")).toEqual({ type: "organize", session: "W1", archived: false });
    expect(out.find((m) => m.type === "send")).toMatchObject({ agent: "w", session_id: "W1" });
    expect(out.find((m) => m.type === "send").text).toContain("one more");
    expect(t.board.agent("w")).toMatchObject({ archived: 0 });
    expect(t.sent.filter((m) => m.type === "swarm").pop().members.map((m: any) => m.archived)).toEqual([undefined]);
    t.end("w");
    // Archived from the app, then the user writes to it there: the board takes it back too.
    t.board.archiveConversation("W1", true);
    t.board.receive("mac", { type: "own_start", session_id: "W1" });
    expect(t.board.agent("w")).toMatchObject({ archived: 0, working: 2 });
    t.board.receive("mac", { type: "own_end", session_id: "W1" });
    // A message the user sends through the board does the same.
    t.board.archiveConversation("W1", true);
    t.board.say("w", "hello again");
    expect(t.board.agent("w")).toMatchObject({ archived: 0, working: 1 });
  });
  it("a rename names the agent's conversation in the app at once, and a new conversation gets the name too", () => {
    const t = setup();
    const lead = t.board.adopt("mac", { cwd: "~", engine: "claude-code", model: "opus" }).name;
    t.board.adopt("mac", { name: lead, session_id: "C", model: "opus" });
    t.call(lead, "update", { name: "Personal" });
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "C", title: "Personal" });
    t.call(lead, "update", { name: "" });
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "C", title: "" });
    t.call(lead, "spawn", { id: "parser", name: "Parser", channel: "x", brief_title: "P", brief: "parse" });
    expect(t.sent.filter((m) => m.type === "organize")).toHaveLength(2);
    t.board.receive("mac", { type: "session", agent: "parser", session_id: "W1" });
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "W1", title: "Parser" });
  });
  it("spawn pinned pins the new agent once its conversation exists; unpinned by default", () => {
    const t = setup();
    const lead = t.board.adopt("mac", { cwd: "~", engine: "claude-code", model: "opus" }).name;
    t.board.adopt("mac", { name: lead, session_id: "C", model: "opus" });
    expect(t.call(lead, "spawn", { id: "a", name: "A", channel: "x", brief_title: "A", brief: "a", pinned: true }).text).toContain("Pinned");
    expect(t.sent.some((m) => m.type === "organize" && "pinned" in m)).toBe(false);
    t.board.receive("mac", { type: "session", agent: "a", session_id: "W1" });
    expect(t.sent.find((m) => m.type === "organize" && "pinned" in m)).toMatchObject({ session: "W1", pinned: expect.any(Number) });
    t.call(lead, "spawn", { id: "b", name: "B", channel: "y", brief_title: "B", brief: "b", pinned: true });
    t.board.adopt("mac", { name: "b", session_id: "W2", model: "opus" });
    t.call(lead, "spawn", { id: "c", name: "C", channel: "z", brief_title: "C", brief: "c" });
    t.board.receive("mac", { type: "session", agent: "c", session_id: "W3" });
    t.board.receive("mac", { type: "session", agent: "a", session_id: "W1" });
    expect(t.sent.filter((m) => m.type === "organize" && "pinned" in m).map((m) => m.session)).toEqual(["W1", "W2"]);
  });
  it("update archive archives an idle worker immediately, defers a working one, and cancels pending archive on new work", () => {
    const t = setup();
    const lead = t.board.adopt("mac", { cwd: "~", engine: "antigravity", model: "gemini-3.8-flash-low" }).name;
    t.board.adopt("mac", { name: lead, session_id: "C", model: "gemini-3.8-flash-low" });
    t.call(lead, "spawn", { id: "monitor", name: "monitor", channel: "x", brief_title: "M", brief: "watch" });
    t.board.adopt("mac", { name: "monitor", session_id: "W1", model: "gemini-3.8-flash-low" });
    // Working: update(archive=true) defers, does not cancel, shows in agents, and refuses pin while pending.
    expect(t.call(lead, "update", { agent: "monitor", archive: true }).text).toContain("will archive when its current turn ends");
    expect(t.sent.some((m) => m.type === "cancel")).toBe(false);
    expect(t.board.agent("monitor")).toMatchObject({ archived: 0, archive_pending: 1, working: 1 });
    expect(t.call(lead, "agents").text).toContain("archiving when turn ends");
    expect(t.call(lead, "update", { agent: "monitor", pinned: true }).isError).toBe(true);
    expect(t.call(lead, "update", { agent: "monitor", archive: true }).text).toContain("already waiting for its turn to end");
    // A new post arriving before turn_end wakes it for the next turn and cancels the pending archive.
    t.call(lead, "post", { channel: "x", title: "More", to: ["monitor"], text: "keep going" });
    t.end("monitor");
    expect(t.board.agent("monitor")).toMatchObject({ archived: 0, archive_pending: 0, working: 1 });
    // Pending archive survives an undelivered retry and takes effect once the retried turn completes.
    expect(t.call(lead, "update", { agent: "monitor", archive: true }).text).toContain("will archive when its current turn ends");
    t.board.receive("mac", { type: "turn_end", agent: "monitor", turn: t.board.agent("monitor")!.turn, stop: "error", error: "reset", undelivered: true });
    expect(t.board.agent("monitor")).toMatchObject({ archived: 0, archive_pending: 1, working: 1 });
    t.end("monitor");
    expect(t.board.agent("monitor")).toMatchObject({ archived: 1, archive_pending: 0, working: 0 });
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "W1", archived: true, pinned: false });
    expect(t.call(lead, "update", { agent: "monitor", archive: true }).text).toContain("archive: it already was");
    expect(t.call(lead, "update", { agent: "monitor", archive: false }).text).toContain("brought back from the archive");
    expect(t.board.agent("monitor")).toMatchObject({ archived: 0 });
    // Idle worker archives immediately.
    expect(t.call(lead, "update", { agent: "monitor", archive: true }).text).toContain("archived: the app lists it under Archived");
    expect(t.board.agent("monitor")).toMatchObject({ archived: 1, archive_pending: 0 });
    // Top-level idle archives immediately; top-level working defers until own_end.
    expect(t.call(lead, "update", { archive: true }).text).toContain("archived in the app");
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "C", archived: true, pinned: false });
    expect(t.board.agent(lead)).toMatchObject({ archived: 0 });
    t.board.receive("mac", { type: "own_turn", session_id: "C" });
    const before = t.sent.length;
    expect(t.call(lead, "update", { archive: true }).text).toContain("will archive in the app when its current turn ends");
    expect(t.sent.slice(before).some((m) => m.type === "organize")).toBe(false);
    t.board.receive("mac", { type: "own_end", session_id: "C" });
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "C", archived: true, pinned: false });
  });
  it("archiving unpins an agent, unarchiving does not re-pin it, and archived agents cannot be pinned", () => {
    const t = setup();
    const lead = t.board.adopt("mac", { cwd: "~", engine: "claude-code", model: "opus" }).name;
    t.board.adopt("mac", { name: lead, session_id: "C", model: "opus" });
    t.call(lead, "spawn", { id: "w", name: "Worker", channel: "x", brief_title: "W", brief: "work", pinned: true });
    t.board.receive("mac", { type: "session", agent: "w", session_id: "W1" });
    t.end("w");
    // Archiving sends pinned: false along with archived: true.
    expect(t.call(lead, "update", { agent: "w", archive: true }).isError).toBe(false);
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "W1", archived: true, pinned: false });
    // Cannot pin an archived worker, nor archive + pin in one call.
    expect(t.call(lead, "update", { agent: "w", pinned: true }).isError).toBe(true);
    expect(t.call(lead, "update", { agent: "w", archive: true, pinned: true }).isError).toBe(true);
    expect(t.call(lead, "update", { archive: true, pinned: true }).isError).toBe(true);
    // Unarchiving (directly or by waking with a post) does NOT restore pin.
    expect(t.call(lead, "update", { agent: "w", archive: false }).isError).toBe(false);
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "W1", archived: false });
    expect(t.call(lead, "update", { agent: "w", archive: true }).isError).toBe(false);
    t.call(lead, "post", { channel: "x", title: "Wake", to: ["w"], text: "back" });
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "W1", archived: false });
    t.end("w");
    // Explicitly unarchiving and pinning in one call works in a single organize message.
    expect(t.call(lead, "update", { agent: "w", archive: true }).isError).toBe(false);
    expect(t.call(lead, "update", { agent: "w", archive: false, pinned: true }).isError).toBe(false);
    expect(t.sent.filter((m) => m.type === "organize").pop()).toMatchObject({ session: "W1", archived: false, pinned: expect.any(Number) });
    // Archiving a freshly spawned pinned worker before its session arrives defers archive and clears pin_pending.
    t.call(lead, "spawn", { id: "early", name: "Early", channel: "x", brief_title: "E", brief: "work", pinned: true });
    expect(t.call(lead, "update", { agent: "early", archive: true }).isError).toBe(false);
    const before = t.sent.length;
    t.board.receive("mac", { type: "session", agent: "early", session_id: "W2" });
    expect(t.sent.slice(before).some((m) => m.type === "organize" && "pinned" in m)).toBe(false);
    expect(t.board.agent("early")).toMatchObject({ archived: 0, archive_pending: 1 });
    t.end("early");
    expect(t.board.agent("early")).toMatchObject({ archived: 1, archive_pending: 0 });
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "W2", archived: true, pinned: false });
  });
  it("update sets the section and mark of an agent's conversation, as the app's menu does", () => {
    const t = setup();
    const lead = t.board.adopt("mac", { cwd: "~", engine: "antigravity", model: "gemini-3.8-flash-low" }).name;
    t.board.adopt("mac", { name: lead, session_id: "C", model: "gemini-3.8-flash-low" });
    const last = () => t.sent.filter((m) => m.type === "organize").pop();
    expect(t.call(lead, "update", { section: "Work", shape: "Cloud", face: "happy", color: "blue" }).text).toContain("in section Work");
    expect(last()).toEqual({ type: "organize", session: "C", section: "Work", shape: "nuage", face: "heureux", color: "#0099D4" });
    t.call(lead, "update", { section: "", shape: "galet", color: "#5e6ad2", face: "" });
    expect(last()).toEqual({ type: "organize", session: "C", section: "", shape: "galet", face: "", color: "#5E6AD2" });
    expect(t.call(lead, "update", { shape: "star" }).isError).toBe(true);
    expect(t.call(lead, "update", { color: "beige" }).isError).toBe(true);
    t.call(lead, "spawn", { id: "monitor", name: "monitor", channel: "x", brief_title: "M", brief: "watch" });
    t.board.adopt("mac", { name: "monitor", session_id: "W1", model: "gemini-3.8-flash-low" });
    expect(t.call(lead, "update", { agent: "monitor", section: "Work" }).isError).toBe(true);
    expect(t.call(lead, "update", { agent: "monitor", color: "red" }).text).toContain("color #E63329");
  });
  it("update pinned pins an agent's conversation on its machine, as the app's Pin does", () => {
    const t = setup();
    const lead = t.board.adopt("mac", { cwd: "~", engine: "antigravity", model: "gemini-3.8-flash-low" }).name;
    t.board.adopt("mac", { name: lead, session_id: "C", model: "gemini-3.8-flash-low" });
    t.call(lead, "spawn", { id: "monitor", name: "monitor", channel: "x", brief_title: "M", brief: "watch" });
    expect(t.call(lead, "update", { agent: "monitor", pinned: true }).isError).toBe(true);
    t.board.adopt("mac", { name: "monitor", session_id: "W1", model: "gemini-3.8-flash-low" });
    expect(t.call(lead, "update", { agent: "monitor", pinned: true }).text).toContain("pinned under its lead");
    const pin = t.sent.filter((m) => m.type === "organize").pop();
    expect(pin).toMatchObject({ session: "W1" });
    expect(pin.pinned).toBeGreaterThan(0);
    expect(t.call(lead, "update", { pinned: true }).text).toContain("pinned in the chat list");
    expect(t.sent.filter((m) => m.type === "organize").pop()).toMatchObject({ session: "C" });
    expect(t.call(lead, "update", { agent: "monitor", pinned: false }).text).toContain("unpinned");
    expect(t.sent.filter((m) => m.type === "organize").pop()).toEqual({ type: "organize", session: "W1", pinned: false });
  });
  it("any agent argument takes its id, its name or its conversation id; agents lists the whole board", () => {
    const t = setup();
    t.board.start({ name: "assistant", text: "go", cwd: "mac:~", model: "claude-code" });
    t.board.receive("mac", { type: "session", agent: "assistant", session_id: "aaaa1111-0000-4000-8000-000000000001" });
    const iris = t.board.adopt("mac", { cwd: "~", engine: "antigravity", model: "gemini-3.8-flash-low", session_id: "b9d3b66a-1234-4000-8000-00000000abcd" }).name;
    t.call(iris, "update", { name: "Iris" });
    // Iris sees assistant although it is in another group, with its conversation id.
    const listed = t.call(iris, "agents").text;
    expect(listed).toMatch(/^## Your group\n\n- @\w+ \(Iris, you\): idle\.\n  mac:~, antigravity\/gemini-3\.8-flash-low, conversation b9d3b66a-1234-4000-8000-00000000abcd\n\n## Other agents\n\n- @assistant: \w+\.\n/);
    // Its conversation id, a prefix of it, or a name all find the agent, and the result says where it now sits.
    expect(t.call(iris, "update", { under: "aaaa1111-0000-4000-8000-000000000001" }).text).toMatch(new RegExp(`^Updated ${iris}: now under assistant \\(was top level\\)\\.\\n\\n- @${iris} \\(Iris, you\\): idle, under assistant\\.`));
    expect(t.call("assistant", "read_conversation", { agent: "b9d3b66a" }).text).toMatch(new RegExp(`^# ${iris}\\n`));
    expect(t.call("assistant", "read_conversation", { agent: "iris" }).text).toMatch(new RegExp(`^# ${iris}\\n`));
    expect(t.call("assistant", "read_conversation", { agent: "b9d3" }).isError).toBe(true);
    // Posts addressed by name or conversation id reach the agent under its id.
    t.call("assistant", "spawn", { id: "helper", name: "helper", channel: "help", brief_title: "H", brief: "help" });
    const posted = t.call("helper", "post", { channel: "help", title: "Done", text: "ok", to: ["aaaa1111-0000-4000-8000-000000000001"] }).text;
    expect(posted).toMatch(/^Posted help#2\. @assistant /);
    expect(t.call("assistant", "read", { channel: "help", seqs: "2" }).text).toContain("From helper to assistant,");
    expect(t.call("assistant", "update", { agent: "nobody" }).text).toContain(`${iris} (Iris)`);
  });
  it("board wakes remind about NO_REPLY, standing instructions fit under 4000 chars, and to: ['user'] is removed", () => {
    const t = setup();
    const doc = instructions({ name: "lead", parent: null });
    expect(doc.length).toBeLessThan(4000);
    expect(doc).toContain("NO_REPLY");
    expect(doc).not.toContain("post to user");

    t.board.start({ name: "lead", text: "go", cwd: "mac:~/w", model: "claude-code/haiku" });
    t.call("lead", "spawn", { id: "w", name: "w", channel: "files", brief_title: "T", brief: "work" });
    t.end("lead");
    t.end("w");

    // `user` is no longer treated as a special push recipient.
    const toUser = t.call("w", "post", { channel: "files", title: "Ping", to: ["user"], text: "hi" }).text;
    expect(toUser).toContain("is not an agent on the board");
    expect(toUser).not.toContain("push notification");

    // Post from another agent wakes with NO_REPLY reminder and preserves runner wake prefix.
    t.call("w", "post", { channel: "files", title: "Status", to: ["lead"], text: "still running" });
    const wakeOther = t.sent.filter((m) => m.type === "send" && m.agent === "lead").pop();
    expect(wakeOther.text).toMatch(/^New posts for you on the board, lead\..*end with only NO_REPLY\./);
    t.end("lead");

    // Scheduled self-wake includes scheduled wake-up framing + NO_REPLY reminder and keeps wake prefix.
    const at = new Date(1_800_000_000_000 + 60_000).toISOString();
    t.call("lead", "post", { channel: "files", title: "Check", to: ["lead"], text: "check status", at });
    t.tick(60_000);
    t.board.due();
    const wakeSelf = t.sent.filter((m) => m.type === "send" && m.agent === "lead").pop();
    expect(wakeSelf.text).toMatch(/^New posts for you on the board, lead \(scheduled wake-up\)\..*end with only NO_REPLY\./);
  });

  it("removes unused phantom claude/main machine rows on startup", () => {
    const t = setup((db) => {
      db.exec(`
        CREATE TABLE machines (name TEXT PRIMARY KEY, home TEXT NOT NULL, engines TEXT NOT NULL, seen INTEGER NOT NULL);
        CREATE TABLE agents (
          name TEXT PRIMARY KEY, token TEXT NOT NULL UNIQUE, parent TEXT, channel TEXT NOT NULL,
          machine TEXT NOT NULL, cwd TEXT NOT NULL, engine TEXT NOT NULL, model TEXT NOT NULL,
          display_name TEXT NOT NULL DEFAULT '', brief_title TEXT NOT NULL DEFAULT '', session_id TEXT, working INTEGER NOT NULL DEFAULT 0, turn INTEGER NOT NULL DEFAULT 0,
          delivered INTEGER NOT NULL, wait_channel TEXT, wait_since INTEGER, last_post INTEGER,
          created INTEGER NOT NULL, archived INTEGER NOT NULL DEFAULT 0, pin_pending INTEGER NOT NULL DEFAULT 0, archive_pending INTEGER NOT NULL DEFAULT 0, taken TEXT);
      `);
      db.prepare("INSERT INTO machines (name, home, engines, seen) VALUES (?, '~', '{}', 1)").run("main");
      db.prepare("INSERT INTO machines (name, home, engines, seen) VALUES (?, '~', '{}', 1)").run("claude");
      db.prepare("INSERT INTO machines (name, home, engines, seen) VALUES (?, '~', '{}', 1)").run("linux-box");
    });
    expect(Object.keys(t.board.machines()).sort()).toEqual(["linux-box", "mac"]);
  });

  it("unaddressed channel posts wake only watchers waiting on that channel", () => {
    const t = setup();
    t.board.start({ name: "lead", text: "go", cwd: "mac:~/w", model: "claude-code/haiku" });
    t.call("lead", "spawn", { id: "bug-watch", name: "Bug Watch", channel: "bugs", brief_title: "Watch bugs", brief: "watch" });
    t.end("lead");
    t.end("bug-watch");

    // First post creates app-bugs with no recipients: nobody is woken.
    const first = t.board.post("agentix", "app-bugs", "App bug：first", "details 1", []);
    expect(first.seq).toBe(1);
    expect(first.to).toBeUndefined();
    expect(t.sent.filter((m) => m.type === "send" && m.agent === "lead").length).toBe(1);
    expect(t.sent.filter((m) => m.type === "send" && m.agent === "bug-watch").length).toBe(1);

    // Watcher subscribes with wait(channel="app-bugs", since=1); second unaddressed post wakes only the watcher.
    expect(t.call("bug-watch", "wait", { channel: "app-bugs", since: 1 }).isError).toBe(false);
    const second = t.board.post("agentix", "app-bugs", "App bug：second", "details 2", []);
    expect(second.seq).toBe(2);
    expect(t.sent.filter((m) => m.type === "send" && m.agent === "lead").length).toBe(1);
    const wakes = t.sent.filter((m) => m.type === "send" && m.agent === "bug-watch");
    expect(wakes.length).toBe(2);
    expect(wakes[1].text).toContain("app-bugs#2");
    expect(wakes[1].text).toContain("details 2");
  });
});
