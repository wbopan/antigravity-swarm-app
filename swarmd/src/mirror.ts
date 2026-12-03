// A copy of every machine's conversations as the runners serve them (summaries and slim transcript items),
// so they can be read while the machine is off. Filled by server/uplink.py.

import type { Row, Sql } from "./board";

const SCHEMA = `
CREATE TABLE IF NOT EXISTS sessions (
  id TEXT PRIMARY KEY, machine TEXT NOT NULL, summary TEXT NOT NULL, detail TEXT NOT NULL,
  archived INTEGER NOT NULL, worker INTEGER NOT NULL, sort REAL NOT NULL, stamp TEXT NOT NULL);
CREATE TABLE IF NOT EXISTS items (session TEXT NOT NULL, id TEXT NOT NULL, ord REAL NOT NULL, body TEXT NOT NULL, PRIMARY KEY (session, id)) WITHOUT ROWID;
CREATE INDEX IF NOT EXISTS items_ord ON items (session, ord);
CREATE TABLE IF NOT EXISTS meta (machine TEXT PRIMARY KEY, body TEXT NOT NULL);
`;

/** One request of the uplink: a conversation's record and a run of its items. `first` starts the conversation over. */
export interface Push {
  machine: string; id: string; summary: Row; detail: Row; archived: boolean; worker: boolean; stamp: string;
  first: boolean; items: Row[];
}

export class Mirror {
  constructor(private sql: Sql) {
    sql.exec(SCHEMA);
  }

  private all(query: string, ...bindings: any[]): Row[] { return this.sql.exec(query, ...bindings).toArray(); }

  /** What is stored of a machine, for the uplink to skip conversations that have not changed. */
  manifest(machine: string): Record<string, string> {
    return Object.fromEntries(this.all("SELECT id, stamp FROM sessions WHERE machine = ?", machine).map((s) => [s.id, s.stamp]));
  }

  push(p: Push): { items: number } {
    if (p.first) this.sql.exec("DELETE FROM items WHERE session = ?", p.id);
    for (const item of p.items) {
      this.sql.exec("INSERT OR REPLACE INTO items (session, id, ord, body) VALUES (?, ?, ?, ?)", p.id, String(item.id), Number(item.ord) || 0, JSON.stringify(item));
    }
    // The stamp is written with the last run of items, so a conversation cut short is pushed again.
    this.sql.exec(
      `INSERT INTO sessions (id, machine, summary, detail, archived, worker, sort, stamp) VALUES (?, ?, ?, ?, ?, ?, ?, ?)
       ON CONFLICT (id) DO UPDATE SET machine = excluded.machine, summary = excluded.summary, detail = excluded.detail,
         archived = excluded.archived, worker = excluded.worker, sort = excluded.sort, stamp = excluded.stamp`,
      p.id, p.machine, JSON.stringify(p.summary), JSON.stringify(p.detail), p.archived ? 1 : 0, p.worker ? 1 : 0,
      Number(p.summary.sort_at ?? p.summary.updated) || 0, p.stamp,
    );
    return { items: this.all("SELECT count(*) AS n FROM items WHERE session = ?", p.id)[0].n };
  }

  /** What a runner's GET /v1/sessions carries besides the conversations: his sections and the app's shared switches. */
  setMeta(machine: string, body: Row): void {
    this.sql.exec("INSERT OR REPLACE INTO meta (machine, body) VALUES (?, ?)", machine, JSON.stringify(body));
  }

  // The same answers a runner gives, from the copy, for when its machine is off -----------------------

  /** `except`: the machines that answered for themselves. */
  list(except: string[] = []): Row {
    // Like a runner, the list leaves out conversations nothing was ever said in.
    const rows = this.all("SELECT summary, archived, machine FROM sessions s WHERE worker = 0 AND (archived = 1 OR EXISTS (SELECT 1 FROM items i WHERE i.session = s.id)) ORDER BY sort DESC")
      .filter((r) => !except.includes(r.machine));
    const summaries = (archived: number) => rows.filter((r) => r.archived === archived).map((r) => JSON.parse(r.summary));
    const open = summaries(0);
    open.sort((a, b) => Number(!a.pinned) - Number(!b.pinned) || (a.pinned ? (Number(a.pinned_at) || 0) - (Number(b.pinned_at) || 0) : 0));
    const meta = this.all("SELECT body FROM meta LIMIT 1")[0];
    return { boot: "hub", seq: 0, sessions: open, archived: summaries(1), sections: [], prefs: {}, appPrefs: {}, ...(meta ? JSON.parse(meta.body) : {}) };
  }

  /** One conversation with the newest `limit` items older than `before` (an item id or an ord), as a runner pages them. */
  page(id: string, limit: number | null, before: string | null): Row | null {
    const session = this.all("SELECT detail FROM sessions WHERE id = ?", id)[0];
    if (!session) return null;
    let cutoff = Infinity;
    if (before) {
      const at = this.all("SELECT ord FROM items WHERE session = ? AND id = ?", id, before)[0];
      cutoff = at ? at.ord : Number.isFinite(Number(before)) ? Number(before) : -Infinity;
    }
    const bound = Number.isFinite(cutoff) ? cutoff : cutoff > 0 ? 1e300 : -1e300;
    const rows = this.all("SELECT body FROM items WHERE session = ? AND ord < ? ORDER BY ord DESC LIMIT ?", id, bound, limit === null ? -1 : limit + 1);
    const hasOlder = limit !== null && rows.length > limit;
    const items = rows.slice(0, limit ?? rows.length).reverse().map((r) => JSON.parse(r.body));
    return {
      boot: "hub", seq: 0, has_older: hasOlder, oldest_id: items[0]?.id ?? null,
      // Nothing can be sent while the machine that runs this conversation is off.
      session: { ...JSON.parse(session.detail), working: false, pose: "idle", question: null, can_send: false, offline: true, items },
    };
  }

  /** Counts for checking a migration against the machine. */
  /** The machine a conversation lives on, as far as the copies here know. */
  owner(id: string): string | undefined {
    return this.sql.exec("SELECT machine FROM sessions WHERE id = ?", id).toArray()[0]?.machine as string | undefined;
  }

  /** Machines by how many conversations they have copied here, most first. */
  machines(): string[] {
    return this.sql.exec("SELECT machine, count(*) AS n FROM sessions GROUP BY machine ORDER BY n DESC").toArray().map((r: Row) => String(r.machine));
  }

  census(): Row {
    return {
      sessions: this.all("SELECT machine, count(*) AS sessions, sum(archived) AS archived, sum(worker) AS workers FROM sessions GROUP BY machine"),
      items: this.all("SELECT count(*) AS items, sum(length(body)) AS characters FROM items")[0],
    };
  }

  counts(machine: string): Record<string, number> {
    return Object.fromEntries(this.all("SELECT session, count(*) AS n FROM items WHERE session IN (SELECT id FROM sessions WHERE machine = ?) GROUP BY session", machine).map((r) => [r.session, r.n]));
  }
}

/** Merges the primary runner's session list with the other online runners' lists and the mirror's
 *  offline copies, deduplicating by conversation id across both active and archived lists so live
 *  runners always win over stale mirror rows (for example if a runner connected under a different
 *  machine name or a conversation's archive state changed since the last uplink). */
export function mergeSessionLists(primary: Row, others: Row[], copies: Row): Row {
  const seen = new Set<string>();
  const sessions: Row[] = [];
  const archived: Row[] = [];
  const take = (target: Row[], rows: unknown) => {
    if (!Array.isArray(rows)) return;
    for (const row of rows) {
      const id = typeof row?.id === "string" ? row.id : "";
      if (id && seen.has(id)) continue;
      if (id) seen.add(id);
      target.push(row);
    }
  };
  for (const source of [primary, ...others, copies]) {
    take(sessions, source?.sessions);
    take(archived, source?.archived);
  }
  const at = (s: any) => Number(s.sort_at ?? s.updated) || 0;
  // Pinned chats stay in pin order whatever arrives; the rest follow the latest activity.
  sessions.sort((x: any, y: any) => Number(!x.pinned) - Number(!y.pinned)
    || (x.pinned ? (Number(x.pinned_at) || 0) - (Number(y.pinned_at) || 0) : at(y) - at(x)));
  archived.sort((x: any, y: any) => at(y) - at(x));
  return { ...primary, sessions, archived };
}
