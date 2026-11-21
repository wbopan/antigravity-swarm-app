# Swarm

A native iPhone, iPad and Mac app for [Antigravity CLI](https://antigravity.google) (`agy`)
swarms: a coordinator and its named workers, laid out like a chat app. You get the
coordinator's conversation, a members panel, and each worker's own conversation, which you
can message directly.

> **Snapshot, not maintained.** This is a one-time export of a personal project, shared as is.
> There will be no updates, and issues and pull requests will not be answered. It was built
> against a specific agy version and reads agy's private on-disk formats, so a newer agy may
> break it. Fork it freely.

## How it fits together

```
iPhone / iPad / Mac app  ──HTTP + server-sent events──▶  swarmd (Python, on your Mac)
                                                            │
                                                            ├─ one `agy acp` process (sends prompts, streams replies)
                                                            └─ reads ~/.gemini/antigravity-cli/ (transcripts, swarm boards)
```

- **`server/swarmd.py`** is the backend. It runs on the Mac where you are signed in to agy,
  uses only the Python standard library (3.9+, the system `python3` is fine) and listens on
  `127.0.0.1:41120` by default. The full HTTP API is listed in the file's docstring.
  - Transcripts are read straight from Antigravity's conversation files
    (`~/.gemini/antigravity-cli/conversations/<id>.db`: SQLite with one protobuf message per step,
    decoded by hand). Conversations from the Antigravity desktop app (`~/.gemini/antigravity/`)
    show too, read only.
  - One `agy acp --dangerously-skip-permissions` process creates conversations, sends prompts
    and streams text while a turn runs.
  - Swarms are followed from `~/.gemini/antigravity-cli/brain/<coordinator>/.system_generated/swarm/`
    (`members.json`, `board.jsonl`). A message to a worker goes straight to that worker's
    conversation.
  - Your pins, sections, titles and archive flags live in `~/.local/share/swarmd/organize.json`.
    Nothing is written into Antigravity's folders except the few `settings.json` keys the app's
    Settings screen changes.
  - Timings and failures (from swarmd, agy's log and the app) are kept for 15 days in
    `~/.local/share/swarmd/telemetry.db`. They stay on your Mac.
- **`app/`** is the SwiftUI app (one target for iPhone, iPad and Mac Catalyst). The chat
  transcript and composer are a local web page (`app/Swarm/Web/`) inside a `WKWebView`.

## Requirements

- A Mac with Antigravity CLI installed (`~/.local/bin/agy` by default) and signed in. Run `agy`
  once in Terminal and finish the sign-in there.
- Xcode 27 or newer (the app targets iOS 27 / Mac Catalyst and Swift 6) and
  [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`brew install xcodegen`).
- An Apple Developer account to sign the app for a device. Running in the Simulator or as a Mac
  app on your own Mac works with a free account.

## 1. Run swarmd

Try it in the foreground first:

```sh
python3 server/swarmd.py
curl localhost:41120/v1/health
```

To keep it running in the background as a launchd user agent (`local.swarmd`, log in
`~/.local/share/swarmd/swarmd.log`):

```sh
bash server/install.sh
```

Environment variables (pass them to either command; `install.sh` writes them into the agent):

| Variable | Default | Meaning |
|---|---|---|
| `SWARMD_HOST` | `127.0.0.1` | Address to listen on. Use `0.0.0.0` to reach it from your phone. |
| `SWARMD_PORT` | `41120` | Port. |
| `SWARMD_TOKEN` | empty | When set, every request must send `Authorization: Bearer <token>`. |
| `SWARMD_AGY` | `~/.local/bin/agy` | Path to the agy binary. |
| `SWARMD_NO_AGY` | empty | Set to `1` to run read only, without starting agy (handy for a second test copy on another port). |

Restarting swarmd also stops its agy process, which ends every running turn. `install.sh` waits
until no conversation is busy; `FORCE=1` skips the wait.

## 2. Reach it from your devices

- **Mac app on the same Mac:** nothing to do, the default address `http://127.0.0.1:41120` works.
- **iPhone / iPad:** swarmd must listen on a reachable address. **Always set a token** when you do
  this: swarmd drives agy with permissions skipped, so anyone who can reach it can run commands on
  your Mac.

  ```sh
  SWARMD_HOST=0.0.0.0 SWARMD_TOKEN=$(openssl rand -hex 24) bash server/install.sh
  ```

  Then use your Mac's LAN address or `.local` name (`http://my-mac.local:41120`), or better, a
  private network such as Tailscale (`http://100.x.y.z:41120`). Do not expose the port to the
  internet. If you put it behind an HTTPS reverse proxy, make sure the proxy streams
  server-sent events (`/v1/events`) without buffering; swarmd never compresses responses.

Enter the address and token in the app under **Settings**. You can also bake defaults into your
build (next step).

## 3. Build the app

```sh
cd app
cat > Config/Local.xcconfig <<'CFG'
DEVELOPMENT_TEAM = ABCDE12345
SWARM_BUNDLE_ID = com.yourname.swarm
// Optional defaults for Settings. xcconfig treats // as a comment, hence the $().
SWARM_DEFAULT_BASE = http:/$()/my-mac.local:41120
SWARM_DEFAULT_TOKEN = your-token
CFG
xcodegen
open Swarm.xcodeproj
```

Pick the Swarm scheme and run it on a simulator, your device, or "My Mac (Mac Catalyst)".
`Config/Local.xcconfig` and the generated `Swarm.xcodeproj` are git-ignored.

The web part has its own check that renders demo snapshots and runs interaction tests in
headless Chromium (needs Node and Playwright):

```sh
node app/scripts/web-shots.js /tmp/swarm-shots
```

The backend's tests: `cd server && python3 -m unittest test_swarmd`.

## Where to fill in your own values

| What | Where |
|---|---|
| Apple team id, bundle id | `app/Config/Local.xcconfig` (`DEVELOPMENT_TEAM`, `SWARM_BUNDLE_ID`) |
| Default server address and token | `app/Config/Local.xcconfig`, or the app's Settings screen |
| swarmd address, port, token, agy path | environment variables above |
| Folders offered for a new conversation | `FOLDERS` near the top of `server/swarmd.py` (`~/Projects`, `~/src`, `~/Repos`) |

## Notes

- Some server-side strings (default titles, a few error messages) are in Chinese; the app's
  interface is in English.
- Icons are [Material Symbols](https://github.com/google/material-design-icons) (Apache License 2.0).
- Antigravity is a Google product; this project is not affiliated with Google.

## License

MIT, see [LICENSE](LICENSE).
