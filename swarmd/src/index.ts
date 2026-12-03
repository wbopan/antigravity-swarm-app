// swarmd, the cloud side of Agentix (Cloudflare Worker): every request goes to the one Hub object. Runners and the app carry a key, and so does the agentix plugin's MCP address.

import { feedResponse } from "./feed";

export { Hub } from "./hub";

// APP_KEY is the bearer token the Agentix app sends.
// PLUGIN_KEY is the secret path token in the Agentix MCP plugin URL (/mcp/<PLUGIN_KEY>).
interface Env { HUB: DurableObjectNamespace; RUNNER_KEY: string; HUB_KEY: string; APP_KEY: string; PLUGIN_KEY: string }

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const url = new URL(request.url);
    const path = url.pathname;
    const hub = env.HUB.get(env.HUB.idFromName("hub"), { locationHint: "apac" });
    // The plugin's address, /mcp/<key>: the Hub sees it as /mcp.
    const plugin = /^\/mcp\/([^/]+)$/.exec(path);
    if (plugin) {
      if (!env.PLUGIN_KEY || plugin[1] !== env.PLUGIN_KEY) return new Response("unauthorized\n", { status: 401 });
      url.pathname = "/mcp";
      return hub.fetch(new Request(url, request));
    }
    const under = (...prefixes: string[]) => prefixes.some((prefix) => path.startsWith(prefix));
    const keys = under("/exec/", "/sync/") ? [env.RUNNER_KEY] : under("/api/", "/v1/") ? [env.HUB_KEY, env.APP_KEY] : undefined;
    if (keys === undefined) return new Response("agentix\n", { status: path === "/" ? 200 : 404 });
    const bearer = request.headers.get("Authorization")?.replace(/^Bearer /, "");
    if (!(bearer && keys.includes(bearer))) return new Response("unauthorized\n", { status: 401 });
    // The app's stream of changes is held here, not in the Hub, which would stay awake for as long as it is open.
    if (request.method === "GET" && path === "/v1/events") {
      const headers = new Headers(request.headers);
      headers.set("Upgrade", "websocket");
      const answer = await hub.fetch(new Request(url, { headers }));
      return answer.webSocket ? feedResponse(answer.webSocket) : answer;
    }
    return hub.fetch(request);
  },
};
