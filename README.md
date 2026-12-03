# Agentix

A native iPhone, iPad and Mac app for your coding agents: [Antigravity CLI](https://antigravity.google) (`agy`) and [Claude Code](https://claude.com/claude-code) conversations, plus multi-agent swarms across one or more machines, laid out like a chat app. You get every conversation on your machines, a members panel and message board for each group, each agent's own conversation (which you can message directly), live progress checklists, a `⌘K` Command Center, cross-agent `@` mentions, artifacts, and the agents' settings, instructions and plugins.

The app was called **Swarm** in the first snapshot of this repository. The Xcode project, target, Swift module and source folders still use that name; the app itself is Agentix. The local Python backend (previously `server/`) is now `runner/` alongside the optional cloud hub (`swarmd/`) and MCP plugin (`plugin/`).

> **Snapshot, not maintained.** This is an export of a personal project, shared as is. Issues and pull requests will not be answered, and there may never be another update. It was built against specific `agy` and Claude Code versions and reads `agy`'s private on-disk formats, so a newer `agy` may break it. Fork it freely.

## Architecture

Agentix can run in two modes:

1. **Direct mode (single machine, no cloud account needed):** the app talks directly to `runner/` on your Mac.
2. **Cloud hub + agent board mode (multi-machine):** deploy `swarmd/` to Cloudflare Workers, link one or more Macs/Linux machines running `runner/`, and install `plugin/` so agents can spawn, message and coordinate with each other across machines and engines.

```
Direct mode:
  iPhone / iPad / Mac app  ──HTTP + SSE──▶  runner/ (Python, on your Mac)

Cloud hub + agent board mode:
  iPhone / iPad / Mac app  ──HTTP + SSE──▶  swarmd/ (Cloudflare Worker + SQLite Durable Object)
                                               ▲                       ▲
                                    WebSocket  │                       │ MCP (plugin/)
                                               │                       │
                                    runner/ on each machine    Antigravity / Claude Code agents
                                      ├─ agy acp (one per folder, detached via agyhost.py)
                                      ├─ claude-agent-acp (Claude Code over ACP)
                                      ├─ reads ~/.gemini/antigravity-cli/ & ~/.claude/projects/
                                      └─ syncs shared rules/skills/config & conversation mirror
```

### Repository layout

- **`app/`** — SwiftUI app (single target for iPhone, iPad and Mac Catalyst). The chat transcript, composer and board are local web pages (`app/Swarm/Web/`) inside a `WKWebView` with KaTeX math and Mermaid diagrams. Includes Command Center (`⌘K` / `⇧⌘P`) with fuzzy and pinyin search, cross-board `@` mentions, swipe-to-quote, compact progress cards, artifacts, Instructions/Rules editor, Plugins overview, and in-app bug reports (`⇧⌘B` or shake).
- **`runner/`** — Python 3.9+ standard-library backend (`runner.py`). Listens on `127.0.0.1:41120` by default.
  - Reads Antigravity transcripts straight from `~/.gemini/antigravity-cli/conversations/<id>.db` (SQLite with protobuf payloads decoded by hand; desktop app conversations in `~/.gemini/antigravity/` show read-only) and Claude Code transcripts from `~/.claude/projects/`.
  - Runs `agy acp --dangerously-skip-permissions` (one per folder, detached via `agyhost.py` so runner restarts leave running turns alive) and `@agentclientprotocol/claude-agent-acp` for Claude Code.
  - Keeps pins, sections, titles, avatars and archive flags in `~/.local/share/agentix/organize.json`, and 15 days of local timings/errors in `telemetry.db`.
  - When configured with a `swarmd` URL, machine name and `runner.key`, `link.py` dials out over WebSocket to `swarmd`, `uplink.py` mirrors conversation summaries/items every 10 minutes, and `shared.py` keeps rules/skills/instructions/config synced across machines.
- **`swarmd/`** — Optional Cloudflare Worker + single SQLite Durable Object (`Hub`). Holds the agent-to-agent message board (channels, posts, scheduled wake-ups, `progress` checklists, cross-machine/cross-engine `spawn` and `update`), merges session lists and live SSE feeds across connected runners, mirrors conversations so offline machines stay readable, and exposes the MCP server (`/mcp/<PLUGIN_KEY>`) for agents.
- **`plugin/`** — Agentix MCP plugin and skills (`agentix`, `orchestrate`, `worker`, `monitor`) for Claude Code and Antigravity CLI, plus an Antigravity `PreToolUse` hook (`agentix-hook`) that steers agents from `agy`'s built-in swarm tools to the Agentix board.

## Requirements

- **Machine running `runner/`:** macOS or Linux with [Antigravity CLI](https://antigravity.google) (`~/.local/bin/agy`) and/or [Claude Code](https://claude.com/claude-code) (`~/.local/bin/claude`) installed and signed in interactively once. Python 3.9+ (standard library only). Node.js + npm (`brew install node`) if you want Claude Code support (`claude-agent-acp`).
- **Building `app/`:** Xcode 27 or newer (iOS 27 / Mac Catalyst, Swift 6) and [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`). Running in the Simulator or as a Mac app works with a free Apple account; signing for a physical iPhone/iPad needs an Apple Developer account.
- **Deploying `swarmd/` (optional):** Node.js and a Cloudflare account with Workers Paid (required for SQLite Durable Objects).

## Option A: Quick start (single Mac, direct mode)

### 1. Run the runner

Try it in the foreground first:

```sh
python3 runner/runner.py
curl http://127.0.0.1:41120/v1/health
```

Install as a background user service (`local.agentix-runner` launchd agent on macOS, `agentix-runner` systemd user service on Linux; also installs `claude-agent-acp` if `npm` is present):

```sh
bash runner/install.sh
```

To reach the runner from an iPhone/iPad over your LAN or Tailscale, **always set `RUNNER_TOKEN`** (the runner drives `agy` and Claude Code with permissions skipped and serves local files via `/v1/fs`):

```sh
RUNNER_HOST=0.0.0.0 RUNNER_TOKEN=$(openssl rand -hex 24) bash runner/install.sh
```

| Variable | Default | Meaning |
|---|---|---|
| `RUNNER_HOST` | `127.0.0.1` | Bind address. Use `0.0.0.0` or a private VPN IP for mobile devices. |
| `RUNNER_PORT` | `41120` | HTTP port. |
| `RUNNER_TOKEN` | empty | Bearer token (`Authorization: Bearer <token>`, `?token=<token>`, or cookie). |
| `RUNNER_AGY` | `~/.local/bin/agy` | Path to the `agy` binary. |
| `RUNNER_STATE` | `~/.local/share/agentix` | State folder (`organize.json`, `telemetry.db`, sockets, logs). |
| `RUNNER_NO_AGY` | empty | Set to `1` for read-only mode without starting `agy` or Claude Code. |
| `AGENTIX_SWARMD` | empty | Optional cloud `swarmd` URL (also read from `~/.config/agentix/swarmd`). |

Tests: `cd runner && python3 -m unittest`

### 2. Build the app

```sh
cd app
cat > Config/Local.xcconfig <<'CFG'
DEVELOPMENT_TEAM = ABCDE12345
SWARM_BUNDLE_ID = com.yourname.agentix
// Optional defaults for Settings > Connection. xcconfig treats // as a comment, hence $().
// Leave SWARM_DEFAULT_BASE empty for http://127.0.0.1:41120 (same Mac).
SWARM_DEFAULT_BASE = http:/$()/my-mac.local:41120
SWARM_DEFAULT_TOKEN = your-token
CFG
xcodegen
open Swarm.xcodeproj
```

Select the `Swarm` scheme and run on a simulator, your device, or **My Mac (Mac Catalyst)**. The built app is named **Agentix**. You can also change the server URL and token at any time in **Settings > Connection**.

Web UI checks (design lint, Swift unit checks for state/ranking, and optional Playwright demo tests):

```sh
node app/scripts/design-lint.js
node app/scripts/agent-state-check.js
node app/scripts/web-shots.js /tmp/agentix-shots
```

## Option B: Full setup (cloud `swarmd` + multi-machine + agent board)

### 1. Deploy `swarmd` to Cloudflare Workers

```sh
cd swarmd
npm ci
npm run check   # tsc --noEmit && vitest run
```

Generate four random secrets and upload them to the Worker:

```sh
npx wrangler secret put RUNNER_KEY   # runners connecting to /exec/* and /sync/*
npx wrangler secret put APP_KEY      # the Agentix app (/api/* and /v1/*)
npx wrangler secret put HUB_KEY      # optional admin key (/api/* and /v1/*)
npx wrangler secret put PLUGIN_KEY   # path secret for the MCP plugin (/mcp/<PLUGIN_KEY>)
npm run deploy
```

By default `swarmd/wrangler.jsonc` deploys to `https://agentix.<your-subdomain>.workers.dev`. To bind a custom domain, edit `routes` in `swarmd/wrangler.jsonc` and set `workers_dev` to `false`.

### 2. Link each machine's runner

On each Mac or Linux machine you want on the board:

```sh
mkdir -p ~/.config/agentix
echo "https://agentix.<your-subdomain>.workers.dev" > ~/.config/agentix/swarmd
printf '%s\n' "<your-RUNNER_KEY>" > ~/.config/agentix/runner.key
chmod 600 ~/.config/agentix/runner.key
bash runner/install.sh my-mac
```

The runner listens locally on `127.0.0.1:41120` and maintains an outbound WebSocket to `swarmd` (no inbound port or VPN needed).

### 3. Install the Agentix MCP plugin

In `plugin/.mcp.json`, `plugin/mcp.json`, and (if you use the standalone CLI script) `plugin/skills/agentix/scripts/agentix`, replace `https://YOUR_SWARMD_HOST/mcp/YOUR_PLUGIN_KEY` with your deployed Worker's `/mcp/<PLUGIN_KEY>` URL:

- **Claude Code:** point Claude Code at the `plugin/` directory (or add the MCP server URL directly with `claude mcp add --transport http agentix https://<your-swarmd>/mcp/<PLUGIN_KEY>` and copy `plugin/skills/*` into `~/.claude/skills/`).
- **Antigravity CLI:** install `plugin/` into `~/.gemini/config/plugins/agentix` (so `agy` picks up `mcp.json`, `skills/`, and the `PreToolUse` hook). Note that `agy` does not automatically inject MCP `initialize` instructions on its own; Claude Code reads them natively.

### 4. Point the app at `swarmd`

In **Settings > Connection** (or `app/Config/Local.xcconfig`), set the server address to your `swarmd` URL (`https://agentix.<your-subdomain>.workers.dev`) and the token to your `APP_KEY`. All connected machines' conversations, folders, models, and the cross-agent `@` mention directory appear in the same app.

## Where to fill in your own values

| What | Where |
|---|---|
| Apple Team ID, bundle ID | `app/Config/Local.xcconfig` (`DEVELOPMENT_TEAM`, `SWARM_BUNDLE_ID`) |
| Default server URL and token | `app/Config/Local.xcconfig` (`SWARM_DEFAULT_BASE`, `SWARM_DEFAULT_TOKEN`) or Settings > Connection |
| Cloud Worker URL and custom domain | `swarmd/wrangler.jsonc`, `~/.config/agentix/swarmd` (or `AGENTIX_SWARMD`) |
| Cloud Worker secrets | `wrangler secret put` (`RUNNER_KEY`, `APP_KEY`, `HUB_KEY`, `PLUGIN_KEY`) |
| Runner credentials & machine name | `~/.config/agentix/runner.key`, `~/.config/agentix/machine` |
| MCP plugin URL | `plugin/.mcp.json`, `plugin/mcp.json` (and `AGENTIX_MCP_URL` for `skills/agentix/scripts/agentix`) |
| Folders offered for new chats | `FOLDERS` near the top of `runner/runner.py` (`~/Projects`, `~/src`, `~/Repos`, `~/work`) |

## What this snapshot leaves out

Parts of the author's personal setup that depend on private services or credentials are excluded:

- **APNs remote push notifications** (`apns.py`, push entitlements) — requires Apple push keys; local notifications still work while the app runs.
- **Streaming voice input and audio-LLM transcript refinement** (`asr.py`, `refine.py`, `VoiceInputController.swift`, `VoiceDrafts.swift`) — tied to Volcengine Seed ASR and a private LLM gateway.
- **Remote desktop tabs and localhost port-proxy** (`DesktopTabs.swift`, private remote-desktop Swift package) — tied to a separate private machine-management service. Localhost and `file://` links work directly against the runner host in direct mode.
- **Shared personal memory tab** (`MemoryView` backed by a private memory Worker) — replaced with the **Instructions** page for editing `AGENTS.md` and `agy` rules.
- **Personal plugin icons** (`Web/plugins/*.png`), **Agentix Beta** side-by-side build target, and **TestFlight / remote simulator** build scripts tied to the author's machines.

## Notes

- Icons are [Material Symbols](https://github.com/google/material-design-icons) (Apache License 2.0) alongside Apple SF Symbols.
- Math is rendered with [KaTeX](https://katex.org) and diagrams with [Mermaid](https://mermaid.js.org) (both MIT; licenses next to the files in `app/Swarm/Web/`).
- Antigravity is a Google product and Claude Code is an Anthropic product; this project is not affiliated with either.

## License

MIT, see [LICENSE](LICENSE).
