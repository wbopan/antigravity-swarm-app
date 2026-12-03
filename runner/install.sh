#!/bin/bash
# Install or restart the Agentix runner as a user service running from this checkout: a launchd user agent on
# macOS, a systemd user unit on Linux.
#   bash runner/install.sh [machine-name]
#
# Modes:
# - Direct mode (no swarmd): omit machine-name, or pass no AGENTIX_SWARMD. Set RUNNER_HOST=0.0.0.0 and
#   RUNNER_TOKEN=<secret> if connecting from an iPhone/iPad over LAN/Tailscale.
# - Cloud swarmd mode: put your worker URL in AGENTIX_SWARMD (or ~/.config/agentix/swarmd), your runner key
#   in ~/.config/agentix/runner.key, and pass a machine name once (saved in ~/.config/agentix/machine).
#
# Optional environment, written into the service: RUNNER_HOST (default 127.0.0.1), RUNNER_PORT (default 41120),
# RUNNER_TOKEN, RUNNER_AGY (default ~/.local/bin/agy), RUNNER_STATE (default ~/.local/share/agentix),
# AGENTIX_SWARMD (e.g. https://agentix.example.com).
# Restarting the runner leaves running conversations alone: agyhost.py keeps the agy and Claude processes.
set -euo pipefail
LABEL=local.agentix-runner
SCRIPT="$(cd "$(dirname "$0")" && pwd)/runner.py"
STATE="${RUNNER_STATE:-$HOME/.local/share/agentix}"
MACHINE_FILE="$HOME/.config/agentix/machine"
EXISTING=$(tr -d '[:space:]' < "$MACHINE_FILE" 2>/dev/null || true)

if [ $# -ge 1 ] && [ -n "$1" ]; then
  MACHINE="$1"
  if [ -n "$EXISTING" ] && [ "$MACHINE" != "$EXISTING" ]; then
    echo "error: this machine is already named '$EXISTING' ($MACHINE_FILE)." >&2
    echo "Refusing to rename it to '$MACHINE'." >&2
    echo "To rename intentionally: rm '$MACHINE_FILE' and re-run." >&2
    exit 1
  fi
  if [[ ! "$MACHINE" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || [[ "$MACHINE" =~ ^(main|master|HEAD)$ ]]; then
    echo "error: invalid machine name '$MACHINE' (looks like a git branch or invalid identifier)." >&2
    exit 1
  fi
  mkdir -p "$HOME/.config/agentix"
  echo "$MACHINE" > "$MACHINE_FILE"
fi

mkdir -p "$STATE"

# Claude Code conversations go through claude-agent-acp (the Agent SDK's ACP adapter), which runs the claude binary
# in ~/.local/bin with that binary's own login. Skipped without npm: the runner then offers Antigravity only.
CLAUDE_ACP_VERSION=0.113.0
if command -v npm >/dev/null 2>&1 || [ -x /opt/homebrew/bin/npm ]; then
  if ! grep -q "\"version\": \"$CLAUDE_ACP_VERSION\"" "$STATE/claude-acp/node_modules/@agentclientprotocol/claude-agent-acp/package.json" 2>/dev/null; then
    mkdir -p "$STATE/claude-acp"
    (cd "$STATE/claude-acp" && { [ -f package.json ] || echo '{"private": true}' > package.json; } &&
     PATH="/opt/homebrew/bin:$PATH" npm i --no-audit --no-fund "@agentclientprotocol/claude-agent-acp@$CLAUDE_ACP_VERSION") ||
      echo "claude-agent-acp could not be installed: Claude Code conversations will not start"
  fi
else
  echo "npm not found: skipping claude-agent-acp (Claude Code conversations need Node.js)"
fi

if [ "$(uname)" = Darwin ]; then
  PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
  mkdir -p "$HOME/Library/LaunchAgents"
  ENVXML=""
  for k in RUNNER_HOST RUNNER_PORT RUNNER_TOKEN RUNNER_AGY RUNNER_STATE AGENTIX_SWARMD; do
    [ -n "${!k:-}" ] && ENVXML+="<key>$k</key><string>${!k}</string>"
  done
  cat > "$PLIST" <<PL
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array><string>/usr/bin/python3</string><string>$SCRIPT</string></array>
  <key>EnvironmentVariables</key><dict>$ENVXML</dict>
  <key>WorkingDirectory</key><string>$HOME</string>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>AbandonProcessGroup</key><true/>
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$STATE/runner.log</string>
  <key>StandardErrorPath</key><string>$STATE/runner.log</string>
</dict></plist>
PL
  chmod 600 "$PLIST"  # it may hold RUNNER_TOKEN
  launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null && break; sleep 1; done
  launchctl print "gui/$(id -u)/$LABEL" >/dev/null
else
  UNIT="$HOME/.config/systemd/user/agentix-runner.service"
  mkdir -p "$(dirname "$UNIT")"
  ENVLINES=""
  for k in RUNNER_HOST RUNNER_PORT RUNNER_TOKEN RUNNER_AGY RUNNER_STATE AGENTIX_SWARMD; do
    [ -n "${!k:-}" ] && ENVLINES+="Environment=$k=${!k}"$'\n'
  done
  cat > "$UNIT" <<UN
[Unit]
Description=Agentix runner
After=network-online.target

[Service]
ExecStart=/usr/bin/python3 $SCRIPT
${ENVLINES}Restart=always
RestartSec=5
KillMode=process
StandardOutput=append:$STATE/runner.log
StandardError=append:$STATE/runner.log

[Install]
WantedBy=default.target
UN
  chmod 600 "$UNIT"
  loginctl enable-linger "$USER" 2>/dev/null || true
  systemctl --user daemon-reload
  systemctl --user enable -q agentix-runner
  systemctl --user restart agentix-runner
fi
echo "runner started on ${RUNNER_HOST:-127.0.0.1}:${RUNNER_PORT:-41120}, log: $STATE/runner.log"
