// The Hub Durable Object: one SQLite database, the runners' WebSockets, the MCP endpoint and the app's API.

import { Board, Refusal } from "./board";
import { Mirror, mergeSessionLists } from "./mirror";
import { Shared } from "./shared";
import { instructions, TOOLS } from "./prompts";
import { channelOf } from "./text";


const json = (body: unknown, status = 200) => Response.json(body, { status });

/** The tag of the sockets the Worker opens for the app's streams of changes (src/feed.ts). */
const FEED = "feed";

/** What a feed socket follows, kept on the socket so it outlives hibernation: the main machine and, per machine,
 *  the id of the runner request whose stream it forwards. */
interface FeedState { main: string; path: string; tunnels: Record<string, number> }

function toBase64(bytes: Uint8Array): string {
  let text = "";
  for (let i = 0; i < bytes.length; i += 0x8000) text += String.fromCharCode(...bytes.subarray(i, i + 0x8000));
  return btoa(text);
}

export class Hub implements DurableObject {
  private board: Board;
  private mirror!: Mirror;
  private shared!: Shared;

  constructor(private ctx: DurableObjectState) {
    ctx.setWebSocketAutoResponse(new WebSocketRequestResponsePair("ping", "pong"));
    this.board = new Board(ctx.storage.sql as any, {
      connected: (machine) => ctx.getWebSockets(machine).length > 0,
      send: (machine, message) => {
        const sockets = ctx.getWebSockets(machine);
        if (!sockets.length) return false;
        try {
          sockets[sockets.length - 1].send(JSON.stringify(message));
          return true;
        } catch {
          return false;
        }
      },
      alarm: (at) => {
        ctx.storage.getAlarm().then((set) => (set === null || at < set ? ctx.storage.setAlarm(at) : undefined));
      },
    });
  }

  /** The runners' sockets; the app's feeds (tag FEED) are not machines. */
  private runners(): WebSocket[] {
    return this.ctx.getWebSockets().filter((ws) => this.ctx.getTags(ws)[0] !== FEED);
  }

  /** The last minutes of what this object saw (requests carried to the runners, runners and the app's streams coming
   *  and going), in memory only: a bug report from the app (`POST /v1/reports`) takes the seconds around it. */
  private recent: Record<string, unknown>[] = [];

  private trace(kind: string, data: Record<string, unknown> = {}): void {
    this.recent.push({ t: Date.now() / 1000, kind, ...data });
    if (this.recent.length > 2000) this.recent.splice(0, this.recent.length - 1500);
  }

  /** Posts written for later whose time has come. */
  async alarm(): Promise<void> {
    const next = this.board.due();
    if (next !== null) await this.ctx.storage.setAlarm(next);
  }

  async fetch(request: Request): Promise<Response> {
    this.mirror ??= new Mirror(this.ctx.storage.sql as any);
    this.shared ??= new Shared(this.ctx.storage.sql as any);
    this.ctx.storage.sql.exec("CREATE TABLE IF NOT EXISTS mcp_sessions (id TEXT PRIMARY KEY, agent TEXT, client TEXT NOT NULL DEFAULT '', created INTEGER NOT NULL)");
    const url = new URL(request.url);
    const parts = url.pathname.split("/").filter(Boolean).map(decodeURIComponent);
    try {
      if (parts[0] === "exec" && parts.length === 2 && parts[1]) return this.accept(parts[1]);
      if (parts[0] === "mcp" && parts.length === 1) return await this.plugin(request);
      if (parts[0] === "api") return await this.api(request, parts.slice(1), url);
      if (parts[0] === "sync") return await this.sync(request, parts.slice(1), url);
      if (parts[0] === "v1") return await this.v1(request, parts.slice(1), url);
    } catch (error) {
      if (error instanceof Refusal) return json({ error: error.message }, 400);
      throw error;
    }
    return json({ error: "not found" }, 404);
  }

  // Runners --------------------------------------------------------------------------------------

  private accept(machine: string): Response {
    this.trace("runner_connect", { machine, replaced: this.ctx.getWebSockets(machine).length });
    // A runner that restarts connects again before its old socket is seen to close, and `webSocketClose` does not
    // come for a socket closed from here whose other end is already gone. So what the old socket was answering (the
    // app's stream of changes) is ended here: after every runner restart the app's stream stayed open and silent
    // until the app gave up on it 45 s later (2026-11-30, about ten restarts an hour that day).
    for (const old of this.ctx.getWebSockets(machine)) {
      this.ended(old);
      try { old.close(1000, "replaced"); } catch { /* already closed */ }
    }
    const pair = new WebSocketPair();
    this.ctx.acceptWebSocket(pair[1], [machine]);
    return new Response(null, { status: 101, webSocket: pair[0] });
  }

  webSocketMessage(ws: WebSocket, data: string | ArrayBuffer): void {
    if (typeof data !== "string") return;
    const [machine] = this.ctx.getTags(ws);
    if (machine === FEED) return;
    const message = JSON.parse(data);
    if (typeof message.type === "string" && message.type.startsWith("http_")) this.tunneled(message);
    else if (message.type === "whose_answer") this.answered(machine, message);
    else {
      if (message.type === "hello") this.trace("runner_hello", { machine, busy: (message.busy ?? []).length });
      this.board.receive(machine, message);
      // A runner that (re)connected: the app's open streams of changes take this machine's changes again.
      if (message.type === "hello") this.reattach(machine);
    }
  }

  webSocketClose(ws: WebSocket): void {
    try { ws.close(); } catch { /* already closed */ }
    if (this.ctx.getTags(ws)[0] === FEED) return this.feedClosed(ws);
    this.trace("runner_close", { machine: this.ctx.getTags(ws)[0] });
    this.ended(ws);
  }

  /** What the machine on `ws` was still answering ends here, so the app asks again on the next connection. */
  private ended(ws: WebSocket): void {
    const machine = this.ctx.getTags(ws)[0];
    for (const feed of this.ctx.getWebSockets(FEED)) {
      const state = feed.deserializeAttachment() as FeedState;
      if (state.tunnels[machine] === undefined) continue;
      if (machine === state.main) {
        this.feedClosed(feed);
        try { feed.close(1000, "machine left"); } catch { /* gone */ }
      } else {
        delete state.tunnels[machine];
        try { feed.serializeAttachment(state); } catch { /* gone */ }
      }
    }
    for (const [id, tunnel] of this.tunnels) {
      if (tunnel.socket !== ws) continue;
      this.tunnels.delete(id);
      this.fail(tunnel, "机器离线", 503);
    }
  }

  webSocketError(ws: WebSocket): void {
    this.webSocketClose(ws);
  }

  // The app's /v1 API: the runner's own, carried to the machine that runs it ---------------------------

  private tunnels = new Map<number, { socket: WebSocket; answered: boolean; head: (response: Response) => void; body: ReadableStreamDefaultController<Uint8Array> | null }>();
  /** Starts somewhere new each time this object starts (it hibernates now): a runner still finishing an answer from
   *  before sends its last pieces under the old number, and with numbers from 0 again they ended or filled a new
   *  request's answer (a cut 200 the app could not read, 2026-12-02). */
  private tunnelId = Date.now() * 1000 + Math.floor(Math.random() * 1000);

  private async v1(request: Request, parts: string[], url: URL): Promise<Response> {
    // The machine is off, or does not answer: what was copied here can still be read.
    const copied = (): Response => {
      if (request.method === "GET" && parts.length === 1 && parts[0] === "sessions") return json({ ...this.mirror.list(), agents: this.board.idsBySession() });
      if (request.method === "GET" && parts.length === 2 && parts[0] === "sessions") {
        const limit = url.searchParams.get("limit");
        const page = this.mirror.page(parts[1], limit ? Number(limit) : null, url.searchParams.get("before"));
        if (page) return json(page);
      }
      return json({ error: "机器离线" }, 503);
    };
    if ((parts[0] === "sessions" || parts[0] === "swarms") && parts[1]) return this.one(request, parts[1], url, copied);
    // Anything not about one conversation (a new conversation, settings) goes to the machine with the most
    // conversations: the user's main one.
    const online = (machine: string) => this.ctx.getWebSockets(machine).pop();
    let socket = this.mirror.machines().map(online).find(Boolean) ?? this.runners().pop();
    if (!socket) return copied();
    let sent: Uint8Array = request.body ? new Uint8Array(await request.arrayBuffer()) : new Uint8Array();
    // A folder on another machine is written `machine:path`, as the folder list below gives it: a new conversation
    // in it, or a question about it, goes to that machine with the path alone.
    const elsewhere = (folder: unknown) => {
      const m = /^([\w.-]+):(.+)$/.exec(typeof folder === "string" ? folder : "");
      return m && online(m[1]) ? { socket: online(m[1])!, path: m[2] } : null;
    };
    if (request.method === "POST" && parts.length === 1 && parts[0] === "sessions") {
      const body = JSON.parse(new TextDecoder().decode(sent) || "{}");
      const folder = elsewhere(body.cwd);
      if (folder) {
        socket = folder.socket;
        sent = new TextEncoder().encode(JSON.stringify({ ...body, cwd: folder.path === "~" ? undefined : folder.path }));
      }
    }
    const asked = elsewhere(url.searchParams.get("cwd"));
    if (asked) {
      socket = asked.socket;
      url.searchParams.set("cwd", asked.path);
    }
    if (request.method === "POST" && parts.length === 1 && parts[0] === "reports") return this.report(socket, sent, url, copied);
    const carry = (to: WebSocket, path = url.pathname + url.search) => this.carry(to, request.method, path, request.headers.get("Content-Type"), sent, copied);
    if (request.method !== "GET" || parts.length !== 1 || !["sessions", "events", "meta"].includes(parts[0])) return carry(socket);

    // The list and the stream of changes cover every machine: the main one's answer, with the others' added.
    const main = this.ctx.getTags(socket)[0];
    const names = [...new Set(this.runners().map((ws) => this.ctx.getTags(ws)[0]))].filter((name) => name !== main);
    const others = names.map((name) => online(name)!);
    if (parts[0] === "events") {
      // The Worker holds the app's stream (src/feed.ts) and asks for it as a WebSocket, which this object accepts as
      // hibernatable: nothing stays open in here. Another machine's changes start from now, since its own numbering
      // means nothing to the app, which follows the main one's; one whose runner restarts is attached again on `hello`.
      if (request.headers.get("Upgrade") !== "websocket") return json({ error: "the stream of changes is served by the Worker" }, 400);
      const pair = new WebSocketPair();
      this.ctx.acceptWebSocket(pair[1], [FEED]);
      const state: FeedState = { main, path: `/v1/events?v=${url.searchParams.get("v") ?? 1}&since=-1`, tunnels: {} };
      state.tunnels[main] = this.open(socket, url.pathname + url.search);
      for (const name of names) state.tunnels[name] = this.open(online(name)!, state.path);
      pair[1].serializeAttachment(state);
      this.trace("feed_open", { feeds: this.ctx.getWebSockets(FEED).length, machines: [main, ...names] });
      return new Response(null, { status: 101, webSocket: pair[0] });
    }
    const late = new Promise<null>((resolve) => setTimeout(() => resolve(null), 5000));
    const [response, ...rest] = await Promise.all([carry(socket), ...others.map((other) => Promise.race([carry(other), late]))]);
    if (!response.ok) return response;
    if (parts[0] === "meta") {
      // The folders a new conversation can start in: the main machine's, then each other machine's home and folders.
      const meta: any = await response.json();
      meta.machine = main;
      for (const [i, other] of rest.entries()) {
        if (!other?.ok) continue;
        const more: any = await other.json();
        meta.folders.push({ path: `${names[i]}:~`, name: names[i], mtime: 0 });
        for (const f of more.folders ?? []) meta.folders.push({ ...f, path: `${names[i]}:${f.path}`, name: `${f.name} (${names[i]})` });
      }
      return json(meta);
    }
    const primary: any = await response.json();
    const answered = [main];
    const moreLists: any[] = [];
    for (const [i, other] of rest.entries()) {
      if (!other?.ok) continue;
      moreLists.push(await other.json());
      answered.push(names[i]);
    }
    // A machine that is off or did not answer: its conversations as copied here.
    const list = mergeSessionLists(primary, moreLists, this.mirror.list(answered));
    // The board id of every conversation that is an agent: what the app's Copy ID copies.
    list.agents = this.board.idsBySession();
    return json(list);
  }

  /** A bug report from the app: what this object saw in the same seconds is added, the runner saves it all in its
   *  reports folder, and the board posts it in `app-bugs` with no recipient (watchers subscribe via `wait`). */
  private async report(socket: WebSocket, sent: Uint8Array, url: URL, copied: () => Response): Promise<Response> {
    const body: any = JSON.parse(new TextDecoder().decode(sent) || "{}");
    const t = Number(body.t) || Date.now() / 1000;
    const device = String(body.device ?? "app").replace(/[^a-z0-9-]/gi, "").slice(0, 20) || "app";
    // Hong Kong time, as the reports are read.
    const stamp = new Date((t + 8 * 3600) * 1000).toISOString().slice(0, 19).replace(/[-:]/g, "").replace("T", "-");
    body.id = `${stamp}-${device}`;
    body.hub = {
      now: Date.now() / 1000,
      machines: [...new Set(this.runners().map((ws) => this.ctx.getTags(ws)[0]))],
      feeds: this.ctx.getWebSockets(FEED).length,
      tunnels: this.tunnels.size,
      events: this.recent.filter((e) => (e.t as number) >= t - 20 && (e.t as number) <= t + 3),
    };
    const machine = this.ctx.getTags(socket)[0];
    const response = await this.carry(socket, "POST", url.pathname, "application/json", new TextEncoder().encode(JSON.stringify(body)), copied);
    if (!response.ok) return response;
    const saved: any = await response.json();
    const note = String(body.note ?? "").trim();
    const ctx = body.context ?? {};
    const lines = [
      note ? note.split("\n").map((l: string) => `> ${l}`).join("\n") : "> (no note)",
      "",
      `${device}, build ${body.build}${ctx.chat ? `, chat ${ctx.chat}` : ""}`,
      `Report: ${machine}:${saved.path}/ (read timeline.txt first, then screenshot.jpg; report.json has everything)`,
    ];
    this.board.post("agentix", "app-bugs", `App bug：${note.split("\n")[0].slice(0, 40) || "没有备注"}`, lines.join("\n"), []);
    return json(saved);
  }

  /** Which machine answered for a conversation last time: a new one is not on the board or copied here yet. */
  private found = new Map<string, string>();

  /** A request about one conversation, to the machine that has it. The board, the copies and the last answer say which
   *  one that is; when none knows (a conversation just started on another machine) or that machine says 404, the
   *  others are asked in turn. */
  private async one(request: Request, id: string, url: URL, copied: () => Response): Promise<Response> {
    const hint = this.board.machineOf(id) ?? this.found.get(id) ?? this.mirror.owner(id);
    const order = [...new Set([hint, ...this.mirror.machines(), ...this.runners().map((ws) => this.ctx.getTags(ws)[0])])];
    const sockets = order.map((name) => name && this.ctx.getWebSockets(name).pop()).filter((ws): ws is WebSocket => !!ws);
    if (!sockets.length) return copied();
    const sent = request.body ? new Uint8Array(await request.arrayBuffer()) : new Uint8Array();
    if (request.method === "POST" && url.pathname.endsWith("/organize")) {
      const change = JSON.parse(new TextDecoder().decode(sent) || "{}");
      if (typeof change.archived === "boolean") {
        const state = this.board.archiveConversation(id, change.archived);
        if (state === "pending" && Object.keys(change).every((k) => k === "archived" || k === "pinned")) {
          return json({ ok: true, archive_pending: true });
        }
      }
    }
    if (request.method === "POST" && url.pathname.endsWith("/messages")) {
      this.board.cancelPendingArchive(id);
    }
    let response: Response | undefined;
    for (const [i, socket] of sockets.entries()) {
      response = await this.carry(socket, request.method, url.pathname + url.search, request.headers.get("Content-Type"), sent, copied);
      if (response.status !== 404) {
        this.found.set(id, this.ctx.getTags(socket)[0]);
        return response;
      }
      // The last 404 is the answer; its body must still be readable ("Body has already been used", 2026-12-02).
      if (i < sockets.length - 1) await response.body?.cancel();
    }
    return response!;
  }

  /** One request made to a machine's runner; the answer streams back as it arrives. */
  private carry(socket: WebSocket, method: string, path: string, contentType: string | null, sent: Uint8Array, copied: () => Response): Promise<Response> {
    const id = ++this.tunnelId;
    const started = Date.now();
    const machine = this.ctx.getTags(socket)[0];
    const traced = !path.startsWith("/v1/telemetry");
    const size = 256 * 1024;
    const chunks = Math.ceil(sent.length / size);
    socket.send(JSON.stringify({ type: "http", id, method, path, content_type: contentType, chunks }));
    for (let i = 0; i < chunks; i++) socket.send(JSON.stringify({ type: "http_data", id, data: toBase64(sent.subarray(i * size, (i + 1) * size)) }));
    return new Promise<Response>((resolve) => {
      const tunnel = { socket, answered: false, head: (_: Response) => {}, body: null as ReadableStreamDefaultController<Uint8Array> | null };
      const stream = new ReadableStream<Uint8Array>({
        start: (controller) => { tunnel.body = controller; },
        cancel: () => {
          this.tunnels.delete(id);
          try { socket.send(JSON.stringify({ type: "http_abort", id })); } catch { /* the runner is gone too */ }
        },
      });
      // A connection that died without closing swallows the request. A read that gets no answer gives up on it
      // and lets the runner dial again; anything else may rightly take minutes (starting an engine).
      const silent = method !== "GET" ? undefined : setTimeout(() => {
        this.trace("no_answer", { machine, method, path: path.slice(0, 160) });
        this.tunnels.delete(id);
        resolve(copied());
        socket.close(1011, "no answer");
        this.webSocketClose(socket);
      }, 45_000);
      tunnel.head = (response) => {
        if (tunnel.answered) return;
        tunnel.answered = true;
        clearTimeout(silent);
        if (traced) this.trace("v1", { machine, method, path: path.slice(0, 160), status: response.status, ms: Date.now() - started });
        resolve(new Response(response.status === 204 || response.status === 304 ? null : stream, response));
      };
      this.tunnels.set(id, tunnel);
    });
  }

  /** A GET whose answer streams to a feed socket rather than to a request held here. Ids are random so that they stay
   *  unique across hibernation, which forgets any counter. */
  private open(socket: WebSocket, path: string): number {
    const id = 1e9 + Math.floor(Math.random() * 2 ** 50);
    socket.send(JSON.stringify({ type: "http", id, method: "GET", path, content_type: null, chunks: 0 }));
    return id;
  }

  /** The feed socket and machine a runner's streamed answer belongs to. */
  private feedOf(id: number): { feed: WebSocket; state: FeedState; machine: string } | null {
    for (const feed of this.ctx.getWebSockets(FEED)) {
      const state = feed.deserializeAttachment() as FeedState;
      for (const [machine, tid] of Object.entries(state.tunnels)) if (tid === id) return { feed, state, machine };
    }
    return null;
  }

  /** A runner (re)connected: every feed takes its changes again, and the app reloads what it missed. */
  private reattach(machine: string): void {
    const socket = this.ctx.getWebSockets(machine).pop();
    if (!socket) return;
    for (const feed of this.ctx.getWebSockets(FEED)) {
      const state = feed.deserializeAttachment() as FeedState;
      if (machine === state.main) continue;
      const old = state.tunnels[machine];
      if (old !== undefined) try { socket.send(JSON.stringify({ type: "http_abort", id: old })); } catch { /* gone */ }
      state.tunnels[machine] = this.open(socket, state.path);
      feed.serializeAttachment(state);
      try { feed.send(JSON.stringify({ r: machine })); } catch { /* the Worker left */ }
    }
  }

  /** The app left (or its stream ended): the runners stop streaming to it. */
  private feedClosed(feed: WebSocket): void {
    const state = feed.deserializeAttachment() as FeedState | null;
    if (!state) return;
    for (const [machine, id] of Object.entries(state.tunnels)) {
      try { this.ctx.getWebSockets(machine).pop()?.send(JSON.stringify({ type: "http_abort", id })); } catch { /* gone */ }
    }
    try { feed.serializeAttachment({ ...state, tunnels: {} }); } catch { /* already closed */ }
    this.trace("feed_close", { feeds: this.ctx.getWebSockets(FEED).length });
  }

  private tunneled(m: { type: string; id: number; status?: number; headers?: Record<string, string>; data?: string; error?: string }): void {
    const tunnel = this.tunnels.get(m.id);
    if (!tunnel) return this.toFeed(m);
    if (m.type === "http_head") tunnel.head(new Response(null, { status: m.status, headers: m.headers }));
    else if (m.type === "http_body") tunnel.body?.enqueue(Uint8Array.from(atob(m.data!), (c) => c.charCodeAt(0)));
    else if (m.type === "http_end") {
      this.tunnels.delete(m.id);
      if (m.error) this.fail(tunnel, m.error, 502);
      else try { tunnel.body?.close(); } catch { /* the app already left */ }
    }
  }

  /** A request that cannot be answered in full. Before its status went out it gets an error status; after, its body
   *  is broken off as an error, never closed as if complete: a closed body ended a 200 halfway, and the app read the
   *  cut JSON as "isn't in the correct format" (96 chats a day failed to open, 2026-12-02, each time the runner's
   *  link dropped or a read failed mid-answer). */
  private fail(tunnel: { answered: boolean; head: (r: Response) => void; body: ReadableStreamDefaultController<Uint8Array> | null }, error: string, status: number): void {
    if (!tunnel.answered) {
      tunnel.head(json({ error }, status));
      try { tunnel.body?.close(); } catch { /* the app already left */ }
    } else {
      try { tunnel.body?.error(new Error(error)); } catch { /* the app already left */ }
    }
  }

  private toFeed(m: { type: string; id: number; status?: number; headers?: Record<string, string>; data?: string; error?: string }): void {
    const found = this.feedOf(m.id);
    if (!found) return;
    const { feed, state, machine } = found;
    const main = machine === state.main;
    try {
      if (m.type === "http_head" && main) feed.send(JSON.stringify({ h: m.status, headers: m.headers }));
      else if (m.type === "http_body") feed.send(JSON.stringify({ m: main ? null : machine, d: m.data }));
      else if (m.type === "http_end") {
        if (main) {
          if (m.error) feed.send(JSON.stringify({ h: 502, headers: {} }));
          this.feedClosed(feed);
          try { feed.close(1000, "ended"); } catch { /* gone */ }
        } else {
          delete state.tunnels[machine];
          try { feed.serializeAttachment(state); } catch { /* gone */ }
        }
      }
    } catch {
      this.feedClosed(feed);
    }
  }

  // The uplink: a machine's own conversations, copied here ----------------------------------------

  private async sync(request: Request, parts: string[], url: URL): Promise<Response> {
    const machine = url.searchParams.get("machine") ?? "";
    if (request.method === "GET" && parts[0] === "manifest") return json({ stamps: this.mirror.manifest(machine), counts: this.mirror.counts(machine) });
    if (request.method === "GET" && parts[0] === "census") return json(this.mirror.census());
    if (request.method === "POST" && parts[0] === "session") return json(this.mirror.push(await request.json()));
    if (request.method === "POST" && parts[0] === "agent") return json(this.board.adopt(machine, (await request.json()) as any));
    if (request.method === "GET" && parts[0] === "shared") return json({ files: this.shared.manifest() });
    if (request.method === "POST" && parts[0] === "shared") {
      const body: any = await request.json();
      if (body.get) return json({ files: this.shared.get(body.get) });
      this.shared.put(body.put ?? {}, body.gone ?? []);
      // The other machines fetch what this one changed.
      for (const ws of this.runners()) {
        if (this.ctx.getTags(ws)[0] !== machine) ws.send(JSON.stringify({ type: "shared" }));
      }
      return json({ ok: true });
    }
    if (request.method === "POST" && parts[0] === "meta") {
      this.mirror.setMeta(machine, await request.json());
      return json({ ok: true });
    }
    return json({ error: "not found" }, 404);
  }

  // MCP for the agentix plugin: one address for every conversation ---------------------------------
  //
  // Who calls is read from the call itself. Antigravity puts the conversation's id in every call's `_meta`; the
  // plugin's hooks put it there as `agentix/session_id`. Claude Code only names the tool call (`claudecode/toolUseId`),
  // which the machines look up in their Claude transcripts, where the call is written before it is made. A client that
  // says neither (claude.ai, ChatGPT) is known by its MCP session. A conversation the board does not know yet becomes a
  // top-level agent on its first call.

  private async plugin(request: Request): Promise<Response> {
    if (request.method !== "POST") return new Response(null, { status: 405, headers: { Allow: "POST" } });
    const message = (await request.json()) as { id?: unknown; method: string; params?: any };
    let session = request.headers.get("Mcp-Session-Id") ?? "";
    if (message.id === undefined || message.id === null) return new Response(null, { status: 202 });
    const meta = message.params?._meta ?? {};
    const headers: Record<string, string> = {};
    if (message.method === "initialize") {
      session = [...crypto.getRandomValues(new Uint8Array(16))].map((b) => b.toString(16).padStart(2, "0")).join("");
      headers["Mcp-Session-Id"] = session;
      const client = message.params?.clientInfo?.name;
      this.ctx.storage.sql.exec("INSERT OR REPLACE INTO mcp_sessions (id, agent, client, created) VALUES (?, NULL, ?, ?)", session, String(client ?? ""), Date.now());
    }
    const reply = (result: unknown) => Response.json({ jsonrpc: "2.0", id: message.id, result }, { headers });
    const me = await this.caller(meta, session, message.method === "tools/call");
    switch (message.method) {
      case "initialize":
        return reply({
          protocolVersion: message.params?.protocolVersion ?? "2025-06-18",
          capabilities: { tools: {} },
          serverInfo: { name: "agentix", version: "2" },
          instructions: instructions(me ? (me as any) : null),
        });
      case "ping":
        return reply({});
      case "tools/list":
        return reply({ tools: TOOLS });
      case "tools/call": {
        if (!me) return reply({ content: [{ type: "text", text: "The board could not tell who is calling: this client gives no conversation id and keeps no MCP session." }], isError: true });
        const result = message.params?.name === "settings"
          ? await this.settings(message.params?.arguments ?? {})
          : this.board.call(me, message.params?.name, message.params?.arguments ?? {});
        return reply({ content: [{ type: "text", text: result.text }], isError: result.isError });
      }
    }
    return Response.json({ jsonrpc: "2.0", id: message.id, error: { code: -32601, message: `method not found: ${message.method}` } }, { headers });
  }

  /** The board's `settings` tool: the app's settings, which the runner on the main machine keeps (GET/POST /v1/control). */
  private async settings(args: Record<string, any>): Promise<{ text: string; isError: boolean }> {
    const socket = this.mirror.machines().map((m) => this.ctx.getWebSockets(m).pop()).find(Boolean) ?? this.runners().pop();
    if (!socket) return { text: "the main machine is offline, so its settings cannot be read or changed now.", isError: true };
    const key = typeof args.key === "string" ? args.key.trim() : "";
    const ask = async (method: string, body?: unknown) => {
      const sent = body === undefined ? new Uint8Array() : new TextEncoder().encode(JSON.stringify(body));
      const response = await this.carry(socket, method, "/v1/control", body === undefined ? null : "application/json", sent, () => json({ error: "no answer" }, 503));
      const answer: any = await response.json().catch(() => ({}));
      if (response.status === 404) throw new Error(`there is no setting ${key}; settings() lists them`);
      if (!response.ok) throw new Error(answer.error ?? `HTTP ${response.status}`);
      return answer;
    };
    try {
      if (args.value !== undefined && !key) return { text: "key is required to change a setting", isError: true };
      if (args.value !== undefined) return { text: `Set ${key}.\n\n${settingLine(await ask("POST", { key, value: settingValue(key, args.value) }), true)}`, isError: false };
      const rows: any[] = (await ask("GET")).settings ?? [];
      if (key) {
        const row = rows.find((r) => r.key === key || r.key === `${key}.md`);
        return row ? { text: settingLine(row, true), isError: false } : { text: `there is no setting ${key}; settings() lists them`, isError: true };
      }
      const groups = [...new Set(rows.map((r) => r.group))];
      return { text: groups.map((g) => `## ${g}\n${rows.filter((r) => r.group === g).map((r) => settingLine(r, false)).join("\n")}`).join("\n\n"), isError: false };
    } catch (error) {
      return { text: (error as Error).message, isError: true };
    }
  }

  /** The agent making an MCP call to the plugin's address, made one when its conversation is new to the board. `act`:
   *  the call does something, so a client known only by its MCP session becomes an agent too. */
  private async caller(meta: Record<string, unknown>, session: string, act: boolean): Promise<Record<string, any> | undefined> {
    const sql = this.ctx.storage.sql;
    const bound = session ? sql.exec("SELECT agent, client FROM mcp_sessions WHERE id = ?", session).toArray()[0] : undefined;
    const bind = (a: Record<string, any> | undefined) => {
      if (a && session) sql.exec("UPDATE mcp_sessions SET agent = ? WHERE id = ?", a.name, session);
      return a;
    };
    // Only a call that does something puts a new conversation on the board; starting (the hooks' initialize) only
    // finds the agent a conversation already is, or one a runner is starting it for.
    const conversation = String(meta["antigravity.google/conversation_id"] ?? meta["agentix/session_id"] ?? "");
    if (conversation) return bind(this.board.bySession(conversation) ?? await this.adoptConversation({ conversation_id: conversation }, act, conversation));
    const toolUse = String(meta["claudecode/toolUseId"] ?? "");
    const held = bound?.agent ? this.board.agent(String(bound.agent)) : undefined;
    // A session held by an outside agent is asked again while its calls name a tool call: a Claude Code worker's
    // first call can come before its runner has seen the new transcript, and that session used to stay an outside
    // agent for good, its progress and posts going to an offline stranger (2026-12-01).
    if (held && !(toolUse && held.machine === "external")) return held;
    if (toolUse) {
      const found = await this.adoptConversation({ tool_use_id: toolUse }, act);
      if (found) return bind(found);
    }
    if (held) return held;
    if (!act || !session) return undefined;
    // Nothing names a conversation: an outside client, an agent for as long as its MCP session lasts.
    const made = this.board.adopt("external", { engine: String(bound?.client || "external") });
    return bind(this.board.agent(made.name));
  }

  /** Asks the machines whose conversation this is (by its id, or by a tool call in it) and puts it on the board, as
   *  the agent a runner started it for or (`create`) a new top-level agent. */
  private async adoptConversation(ask: { conversation_id?: string; tool_use_id?: string }, create: boolean, fallback?: string): Promise<Record<string, any> | undefined> {
    const found = await this.whose(ask);
    const sid = found?.session_id ?? fallback;
    if (!sid) return undefined;
    const known = this.board.bySession(sid);
    if (known) return known;
    if (found?.agent && this.board.agent(found.agent)) {
      // A conversation the board started, whose id the runner has not reported yet.
      this.board.adopt(found.machine, { name: found.agent, session_id: sid, model: found.model });
      return this.board.agent(found.agent);
    }
    if (!create) return undefined;
    const machine = found?.machine ?? this.mirror.owner(sid) ?? "external";
    const made = this.board.adopt(machine, { session_id: sid, cwd: found?.cwd, engine: found?.engine, model: found?.model });
    return this.board.agent(made.name);
  }

  private asks = new Map<number, (answer: any) => void>();
  private askId = 0;

  /** The first machine that knows the conversation answers; none within four seconds is no answer. */
  private whose(ask: { conversation_id?: string; tool_use_id?: string }): Promise<{ machine: string; session_id: string; cwd?: string; engine?: string; model?: string; agent?: string } | undefined> {
    const sockets = this.runners();
    if (!sockets.length) return Promise.resolve(undefined);
    const id = ++this.askId;
    return new Promise((resolve) => {
      let left = sockets.length;
      const done = (answer: any) => {
        if (!this.asks.has(id)) return;
        if (answer?.session_id || --left <= 0) {
          this.asks.delete(id);
          clearTimeout(timer);
          resolve(answer?.session_id ? answer : undefined);
        }
      };
      const timer = setTimeout(() => { this.asks.delete(id); resolve(undefined); }, 4000);
      this.asks.set(id, done);
      for (const ws of sockets) {
        try { ws.send(JSON.stringify({ type: "whose", id, ...ask })); } catch { done(null); }
      }
    });
  }

  private answered(machine: string, m: { id: number; session_id?: string }): void {
    this.asks.get(m.id)?.(m.session_id ? { ...m, machine } : null);
  }

  // The app --------------------------------------------------------------------------------------

  private async api(request: Request, parts: string[], url: URL): Promise<Response> {
    const body: any = request.method === "POST" ? JSON.parse((await request.text()) || "{}") : null;
    const route = `${request.method} ${parts[0]}${parts.length > 1 ? "/*" : ""}${parts[2] ? `/${parts[2]}` : ""}`;
    const agent = () => this.board.agent(parts[1]) ?? (() => { throw new Refusal(`no agent named ${parts[1]}`); })();
    switch (route) {
      case "GET machines":
        return json(this.board.machines());
      case "GET agents":
        return json(this.board.list());
      case "POST agents":
        return json(this.board.start(body));
      case "GET agents/*":
        return json({ ...agent(), state: this.board.state(agent()) });
      case "POST agents/*/messages":
        this.board.say(agent().name, String(body.text));
        return json({ ok: true });
      case "POST agents/*/stop":
        this.board.stop(agent());
        return json({ ok: true });
      case "POST agents/*/call":
        return json(this.board.call(agent(), body.tool, body.args ?? {}));
      case "GET agents/*/steps":
        return json(this.board.conversation(agent().name, Number(url.searchParams.get("from") ?? 0)));
      case "GET posts":
        return json(this.board.feed(channelOf(url.searchParams.get("channel") ?? "") ?? "", Number(url.searchParams.get("since") ?? 0)));
    }
    return json({ error: "not found" }, 404);
  }
}

/** One setting as the settings tool shows it; a long text is cut in the list and given whole when asked for by key. */
function settingLine(row: any, whole: boolean): string {
  let value = JSON.stringify(row.value ?? null);
  if (typeof row.value === "string" && !whole && row.value.length > 80) value = `${JSON.stringify(row.value.slice(0, 80).replace(/\s+/g, " "))}… (${row.value.length} characters; settings(key) gives it whole)`;
  const options = row.options ? `; one of ${row.options.map((o: unknown) => JSON.stringify(o)).join(", ")}` : typeof row.value === "boolean" ? "; true or false" : "";
  return `${row.key} = ${value}  (${row.label}${options})`;
}

/** A value as the model sent it: a string such as "true", "1.16" or ["Work"] is read as JSON, except for text settings. */
function settingValue(key: string, value: unknown): unknown {
  if (typeof value !== "string" || key === "instructions" || key.startsWith("rule:")) return value;
  try { return JSON.parse(value); } catch { return value; }
}
