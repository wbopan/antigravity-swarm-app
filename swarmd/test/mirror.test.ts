// @ts-ignore: node:sqlite has no types here; the test only needs a real SQLite.
import { DatabaseSync } from "node:sqlite";
import { describe, expect, it } from "vitest";
import { Mirror, mergeSessionLists } from "../src/mirror";

function makeMirror() {
  const db = new DatabaseSync(":memory:");
  const sql = {
    exec(query: string, ...bindings: any[]) {
      if (!bindings.length && query.includes(";")) { db.exec(query); return { toArray: () => [] }; }
      const statement = db.prepare(query);
      const rows = /^\s*(SELECT|INSERT[^;]*RETURNING)/i.test(query) ? statement.all(...bindings) : (statement.run(...bindings), []);
      return { toArray: () => rows as any[] };
    },
  };
  return new Mirror(sql);
}

describe("mergeSessionLists", () => {
  it("deduplicates live runner sessions against stale mirror rows from another machine name", () => {
    // Deduplication case: my-mac accidentally connected under the name
    // "main", so linux-box became primary, "main" answered with my-mac's live chats,
    // and mirror.list(["linux-box", "main"]) also returned my-mac's mirrored chats.
    const mirror = makeMirror();
    mirror.push({
      machine: "my-mac",
      id: "mac-work",
      summary: { id: "mac-work", title: "Work (stale)", pinned: true, pinned_at: 100, updated: 500 },
      detail: { id: "mac-work" },
      archived: false,
      worker: false,
      stamp: "1",
      first: true,
      items: [{ id: "i1", ord: 1, kind: "user", text: "hi" }],
    });
    mirror.push({
      machine: "my-mac",
      id: "mac-recent",
      summary: { id: "mac-recent", title: "Recent (stale)", updated: 400 },
      detail: { id: "mac-recent" },
      archived: false,
      worker: false,
      stamp: "1",
      first: true,
      items: [{ id: "i1", ord: 1, kind: "user", text: "hi" }],
    });
    mirror.push({
      machine: "linux-box",
      id: "linux-personal",
      summary: { id: "linux-personal", title: "Personal", pinned: true, pinned_at: 200, updated: 600 },
      detail: { id: "linux-personal" },
      archived: false,
      worker: false,
      stamp: "1",
      first: true,
      items: [{ id: "i1", ord: 1, kind: "user", text: "hi" }],
    });

    const primary = {
      boot: "linux-boot",
      seq: 42,
      sections: ["Work"],
      prefs: { voice: true },
      sessions: [{ id: "linux-personal", title: "Personal", pinned: true, pinned_at: 200, updated: 600 }],
      archived: [],
    };
    const otherLive = {
      sessions: [
        { id: "mac-work", title: "Work (live)", pinned: true, pinned_at: 100, updated: 550 },
        { id: "mac-recent", title: "Recent (live)", updated: 450 },
      ],
      archived: [],
    };
    const copies = mirror.list(["linux-box", "main"]);
    // Without deduplication, mirror.list still returns both my-mac sessions.
    expect(copies.sessions.map((s: any) => s.id)).toEqual(["mac-work", "mac-recent"]);

    const merged = mergeSessionLists(primary, [otherLive], copies);
    expect(merged.boot).toBe("linux-boot");
    expect(merged.seq).toBe(42);
    expect(merged.sections).toEqual(["Work"]);
    expect(merged.sessions.map((s: any) => [s.id, s.title])).toEqual([
      ["mac-work", "Work (live)"],
      ["linux-personal", "Personal"],
      ["mac-recent", "Recent (live)"],
    ]);
    expect(merged.archived).toEqual([]);
  });

  it("lets live archive state win over stale mirror rows across active and archived lists", () => {
    const primary = {
      boot: "b1",
      seq: 1,
      sessions: [{ id: "unarchived-live", title: "Back", updated: 300 }],
      archived: [{ id: "archived-live", title: "Done", updated: 200 }],
    };
    const copies = {
      sessions: [
        { id: "archived-live", title: "Done (stale active)", updated: 150 },
        { id: "offline-only", title: "Offline", updated: 250 },
      ],
      archived: [
        { id: "unarchived-live", title: "Back (stale archived)", updated: 100 },
        { id: "offline-archived", title: "Old", updated: 50 },
      ],
    };

    const merged = mergeSessionLists(primary, [], copies);
    expect(merged.sessions.map((s: any) => s.id)).toEqual(["unarchived-live", "offline-only"]);
    expect(merged.archived.map((s: any) => s.id)).toEqual(["archived-live", "offline-archived"]);
  });

  it("sorts pinned by pinned_at ascending and unpinned by sort_at/updated descending", () => {
    const merged = mergeSessionLists(
      {
        sessions: [
          { id: "p2", pinned: true, pinned_at: 200, updated: 900 },
          { id: "r1", sort_at: 100, updated: 999 },
        ],
        archived: [{ id: "a1", updated: 10 }],
      },
      [
        {
          sessions: [
            { id: "p1", pinned: true, pinned_at: 100, updated: 100 },
            { id: "r2", updated: 500 },
          ],
          archived: [{ id: "a2", sort_at: 30, updated: 5 }],
        },
      ],
      { sessions: [], archived: [] },
    );
    expect(merged.sessions.map((s: any) => s.id)).toEqual(["p1", "p2", "r2", "r1"]);
    expect(merged.archived.map((s: any) => s.id)).toEqual(["a2", "a1"]);
  });
});
