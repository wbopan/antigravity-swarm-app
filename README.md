# Agentix

A native iPhone, iPad and Mac app for your coding agents: [Antigravity CLI](https://antigravity.google)
(`agy`) and [Claude Code](https://claude.com/claude-code) conversations, and agy swarms (a
coordinator and its named workers), laid out like a chat app. You get every conversation on your
Mac, a members panel and board for each swarm, each worker's own conversation (which you can
message directly), artifacts, and the agents' settings, instructions and plugins.

The app was called **Swarm** in the first snapshot of this repository. The Xcode project, target,
Swift module and source folders still use that name; the app itself is Agentix.

> **Snapshot, not maintained.** This is an export of a personal project, shared as is. Issues and
> pull requests will not be answered, and there may never be another update. It was built against
> specific agy and Claude Code versions and reads agy's private on-disk formats, so a newer agy may
> break it. Fork it freely.

## How it fits together

```
iPhone / iPad / Mac app  ──HTTP + server-sent events──▶  runner (Python, on your Mac)
                                                            │
                                                            ├─ `agy acp` processes, one per folder (prompts, streaming)
                                                            ├─ claude-agent-acp for Claude Code conversations
                                                            ├─ reads ~/.gemini/antigravity-cli/ (transcripts, swarm boards)
                                                            └─ reads ~/.claude/projects/ (Claude Code transcripts)
```

- **`server/`** is the backend, `runner.py`. It runs on the Mac where you are signed in to agy
  and/or Claude Code, uses only the Python standard library (3.9+, the system `python3` is fine)
  and listens on `127.0.0.1:41120` by default. The full HTTP API is listed in the file's docstring.
  - Antigravity transcripts are read straight from its conversation files
    (`~/.gemini/antigravity-cli/conversations/<id>.db`: SQLite with one protobuf message per step,
    decoded by hand). Conversations from the Antigravity desktop app (`~/.gemini/antigravity/`)
    show too, read only.
  - `agy acp --dangerously-skip-permissions` processes create conversations, send prompts and
    stream text while a turn runs, one per folder. Each runs under `agyhost.py`, detached from the
    runner, so restarting the runner does not stop running turns; the new runner connects again.
  - Claude Code conversations go through
    [claude-agent-acp](https://www.npmjs.com/package/@agentclientprotocol/claude-agent-acp), the
    Agent SDK's ACP adapter, which uses your own `claude` login. `install.sh` installs it with npm.
  - Swarms are followed from `~/.gemini/antigravity-cli/brain/<coordinator>/.system_generated/swarm/`
    (`members.json`, `board.jsonl`). A message to a worker goes straight to that worker's
    conversation.
  - Your pins, sections, titles, avatars and archive flags live in
    `~/.local/share/agentix/organize.json`. In agy's folders the runner only writes the
    `settings.json` keys, global instructions (`~/.gemini/AGENTS.md`), rules
    (`~/.gemini/config/rules/`) and plugin switches that you change in the app's Settings.
  - Timings and failures (from the runner, agy's log and the app) are kept for 15 days in
    `~/.local/share/agentix/telemetry.db`. They stay on your Mac.
  - Every 6 hours the runner runs `agy update` (and `claude update`), and moves idle agy
    processes onto a new binary.
- **`app/`** is the SwiftUI app (one target for iPhone, iPad and Mac Catalyst). The chat
  transcript, composer and swarm board are local web pages (`app/Swarm/Web/`) inside a `WKWebView`.

## Requirements

- A Mac with Antigravity CLI (`~/.local/bin/agy` by default) and/or Claude Code (`~/.local/bin/claude`,
  the native install) installed and signed in. Run `agy` / `claude` once in Terminal and finish the
  sign-in there.
- For Claude Code conversations: Node.js with npm (`brew install node`).
- Xcode 27 or newer (the app targets iOS 27 / Mac Catalyst and Swift 6) and
  [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- An Apple Developer account to sign the app for a device. Running in the Simulator or as a Mac
  app on your own Mac works with a free account.

## 1. Run the runner

Try it in the foreground first:

```sh
python3 server/runner.py
curl localhost:41120/v1/health
```

To keep it running in the background as a launchd user agent (`local.agentix-runner`, log in
`~/.local/share/agentix/runner.log`; on Linux a systemd user unit) and to install claude-agent-acp:

```sh
bash server/install.sh
```

The service runs `runner.py` from where you checked out this repository, so keep the checkout
where it is. Environment variables (pass them to either command; `install.sh` writes them into the
service):

| Variable | Default | Meaning |
|---|---|---|
| `RUNNER_HOST` | `127.0.0.1` | Address to listen on. Use `0.0.0.0` (or a VPN address) to reach it from your phone. |
| `RUNNER_PORT` | `41120` | Port. |
| `RUNNER_TOKEN` | empty | When set, every request must send `Authorization: Bearer <token>` (or `?token=<token>`, which pages opened in the app use). |
| `RUNNER_AGY` | `~/.local/bin/agy` | Path to the agy binary. |
| `RUNNER_STATE` | `~/.local/share/agentix` | Where the runner keeps its own state. |
| `RUNNER_NO_AGY` | empty | Set to `1` to run read only, without starting agy or Claude Code (handy for a second test copy on another port). |

Tests: `cd server && python3 -m unittest`.

## 2. Reach it from your devices

- **Mac app on the same Mac:** nothing to do, the default address `http://127.0.0.1:41120` works.
- **iPhone / iPad:** the runner must listen on a reachable address. **Always set a token** when you
  do this: the runner drives agy and Claude Code with permissions skipped and serves files from
  your Mac, so anyone who can reach it can run commands on your Mac.

  ```sh
  RUNNER_HOST=0.0.0.0 RUNNER_TOKEN=$(openssl rand -hex 24) bash server/install.sh
  ```

  Then use your Mac's LAN address or `.local` name (`http://my-mac.local:41120`), or better, a
  private network such as Tailscale. Do not expose the port to the internet. If you put it behind
  an HTTPS reverse proxy, make sure the proxy streams server-sent events (`/v1/events`) without
  buffering; the runner never compresses responses.

Enter the address and token in the app under **Settings > Connection**. You can also bake defaults
into your build (next step). Links to `localhost` pages and local files in an agent's answer open in
the app through the same address: the host is swapped for the runner's, and files are served by
the runner's `/v1/fs`.

## 3. Build the app

```sh
cd app
cat > Config/Local.xcconfig <<'CFG'
DEVELOPMENT_TEAM = ABCDE12345
SWARM_BUNDLE_ID = com.yourname.agentix
// Optional defaults for Settings. xcconfig treats // as a comment, hence the $().
SWARM_DEFAULT_BASE = http:/$()/my-mac.local:41120
SWARM_DEFAULT_TOKEN = your-token
CFG
xcodegen
open Swarm.xcodeproj
```

Pick the Swarm scheme and run it on a simulator, your device, or "My Mac (Mac Catalyst)". The
built app is named Agentix. `Config/Local.xcconfig`, the generated `Swarm.xcodeproj` and
`Swarm/Info.plist` are git-ignored.

The web part has its own checks. `web-shots.js` renders demo snapshots and runs interaction tests
in headless Chromium (needs Node and Playwright); a few of its timing-based tests are flaky on a
busy machine. `design-lint.js` checks the design rules in `app/DESIGN.md`.

```sh
node app/scripts/web-shots.js /tmp/agentix-shots
node app/scripts/design-lint.js
```

## Where to fill in your own values

| What | Where |
|---|---|
| Apple team id, bundle id | `app/Config/Local.xcconfig` (`DEVELOPMENT_TEAM`, `SWARM_BUNDLE_ID`) |
| Default server address and token | `app/Config/Local.xcconfig` (`SWARM_DEFAULT_BASE`, `SWARM_DEFAULT_TOKEN`), or the app's Settings |
| Runner address, port, token, agy path, state folder | environment variables above |
| Folders offered for a new conversation | `FOLDERS` near the top of `server/runner.py` (`~/Projects`, `~/src`, `~/Repos`, `~/work`) |

## What this snapshot leaves out

The author's own setup has a few parts that depend on private services. They are not in this
repository, and the app has no screens for them:

- a cloud hub that links several machines' runners, keeps a copy of their conversations and
  carries an agent-to-agent message board (and the Claude Code / agy plugin that talks to it);
  here the app talks to one runner directly;
- push notifications through APNs (they need the author's Apple key); the app still shows local
  notifications for unread conversations while it runs;
- streaming voice input (a hosted speech-to-text service plus an LLM pass);
- a remote desktop tab and localhost port forwarding through a private machine-management service;
- a shared-memory screen backed by a private service;
- TestFlight and remote-simulator build scripts tied to the author's machines.

## Notes

- Icons are [Material Symbols](https://github.com/google/material-design-icons) (Apache License 2.0).
  Math is rendered with [KaTeX](https://katex.org) and diagrams with [Mermaid](https://mermaid.js.org)
  (both MIT, licenses next to the files in `app/Swarm/Web/`).
- Antigravity is a Google product and Claude Code an Anthropic product; this project is not
  affiliated with either.

## License

MIT, see [LICENSE](LICENSE).
