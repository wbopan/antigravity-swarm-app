// The app's stream of changes (GET /v1/events), held by the Worker rather than the Hub object.
//
// A request open inside a Durable Object keeps it awake and billed for as long as it lasts, and the Mac app keeps
// this stream open all day: the Hub was awake 23 to 24 hours a day (2026-12-02). So the Worker answers the app and
// takes the changes from the Hub over a WebSocket the Hub accepts as hibernatable: the Hub then wakes only for what
// the runners send and sleeps in between. The Hub forwards what each runner streams, as it arrives:
//
//   {"h": status, "headers": {...}}   the main machine's answer began (the app gets this status and headers)
//   {"m": machine | null, "d": b64}   bytes of a machine's stream; null is the main machine, whose numbering the
//                                     app follows, so its events pass as they are; another machine's lose their
//                                     `seq`, and its own resets are dropped
//   {"r": machine}                    that machine's runner came back: the app missed its changes and reloads
//
// The Hub closing the socket (the main machine's stream ended or its runner left) ends the app's stream, and the
// app connects again. The runners' keepalives are not forwarded (each would wake the Hub); this side sends its own.

const KEEPALIVE_MS = 15_000;
const HEAD_TIMEOUT_MS = 45_000;

export interface FeedSocket {
  accept?(): void;
  addEventListener(type: "message" | "close" | "error", listener: (event: any) => void): void;
  close(code?: number, reason?: string): void;
}

function fromBase64(data: string): Uint8Array {
  return Uint8Array.from(atob(data), (c) => c.charCodeAt(0));
}

/** The app's response for a feed socket the Hub accepted: waits for the main machine's head, then streams. */
export function feedResponse(ws: FeedSocket, keepaliveMs = KEEPALIVE_MS): Promise<Response> {
  ws.accept?.();
  const encoder = new TextEncoder();
  const decoders = new Map<string, TextDecoder>();
  const pending = new Map<string, string>();
  let controller: ReadableStreamDefaultController<Uint8Array> | null = null;
  let closed = false;
  let timer: ReturnType<typeof setInterval> | undefined;
  const early: Uint8Array[] = [];

  const enqueue = (bytes: Uint8Array) => {
    if (closed) return;
    if (!controller) return void early.push(bytes);
    try { controller.enqueue(bytes); } catch { finish(); }
  };
  const finish = () => {
    if (closed) return;
    closed = true;
    clearInterval(timer);
    try { controller?.close(); } catch { /* already closed */ }
    try { ws.close(1000, "done"); } catch { /* already closed */ }
  };

  /** Another machine's bytes: whole events only, without their seq and without that machine's own resets. */
  const other = (machine: string, bytes: Uint8Array) => {
    let decoder = decoders.get(machine);
    if (!decoder) decoders.set(machine, (decoder = new TextDecoder()));
    let text = (pending.get(machine) ?? "") + decoder.decode(bytes, { stream: true });
    for (let end = text.indexOf("\n\n"); end >= 0; end = text.indexOf("\n\n")) {
      const event = text.slice(0, end + 2);
      text = text.slice(end + 2);
      if (!event.startsWith("data: ")) continue;
      const data = JSON.parse(event.slice(6));
      if (data.type === "reset") continue;
      delete data.seq;
      enqueue(encoder.encode(`data: ${JSON.stringify(data)}\n\n`));
    }
    pending.set(machine, text);
  };

  return new Promise<Response>((resolve) => {
    let headed = false;
    const fail = (status: number, error: string) => {
      if (headed) return finish();
      headed = true;
      finish();
      resolve(Response.json({ error }, { status }));
    };
    const giveUp = setTimeout(() => fail(504, "no answer"), HEAD_TIMEOUT_MS);
    ws.addEventListener("message", (event) => {
      const m = JSON.parse(typeof event.data === "string" ? event.data : new TextDecoder().decode(event.data));
      if (m.h !== undefined) {
        clearTimeout(giveUp);
        if (headed) return;
        headed = true;
        if (m.h < 200 || m.h >= 300) {
          finish();
          return resolve(new Response(null, { status: m.h, headers: m.headers }));
        }
        const stream = new ReadableStream<Uint8Array>({
          start: (c) => {
            controller = c;
            for (const bytes of early.splice(0)) c.enqueue(bytes);
            timer = setInterval(() => enqueue(encoder.encode(": ping\n\n")), keepaliveMs);
          },
          cancel: () => finish(),
        });
        resolve(new Response(stream, { status: m.h, headers: m.headers }));
      } else if (m.d !== undefined) {
        if (m.m) other(m.m, fromBase64(m.d));
        else enqueue(fromBase64(m.d));
      } else if (m.r !== undefined) {
        decoders.delete(m.r);
        pending.delete(m.r);
        enqueue(encoder.encode('data: {"type":"reset"}\n\n'));
      }
    });
    ws.addEventListener("close", () => { clearTimeout(giveUp); fail(503, "机器离线"); });
    ws.addEventListener("error", () => { clearTimeout(giveUp); fail(503, "机器离线"); });
  });
}
