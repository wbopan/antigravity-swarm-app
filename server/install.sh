#!/bin/bash
# Install or restart swarmd on this Mac as a launchd user agent, running from this checkout.
#   bash server/install.sh
# Optional environment, written into the agent: SWARMD_HOST (default 127.0.0.1),
# SWARMD_PORT (default 41120), SWARMD_TOKEN (bearer token the app must send), SWARMD_AGY
# (path to agy, default ~/.local/bin/agy). FORCE=1 restarts even while a conversation runs.
set -euo pipefail
LABEL=local.swarmd
DIR="$HOME/.local/share/swarmd"
SCRIPT="$(cd "$(dirname "$0")" && pwd)/swarmd.py"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
PORT=${SWARMD_PORT:-41120}
mkdir -p "$DIR" "$HOME/Library/LaunchAgents"
ENVXML=""
for k in SWARMD_HOST SWARMD_PORT SWARMD_TOKEN SWARMD_AGY; do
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
  <key>ThrottleInterval</key><integer>10</integer>
  <key>StandardOutPath</key><string>$DIR/swarmd.log</string>
  <key>StandardErrorPath</key><string>$DIR/swarmd.log</string>
</dict></plist>
PL
chmod 600 "$PLIST"
# A restart also stops agy acp, which ends every running turn and background task. Wait up to
# 30 minutes for every conversation to be idle and give up if one is still running.
if [ "${FORCE:-0}" != 1 ]; then
  busy=0
  for _ in $(seq 1 90); do
    busy=$(curl -s -m 10 -H "Authorization: Bearer ${SWARMD_TOKEN:-}" "localhost:$PORT/v1/sessions" | /usr/bin/python3 -c 'import json,sys; d=json.load(sys.stdin); print(sum(1 for s in d.get("sessions", []) if s.get("working") or s.get("busy")))' 2>/dev/null || echo 0)
    [ "$busy" = 0 ] && break
    echo "waiting for $busy running conversation(s) to finish"
    sleep 20
  done
  if [ "$busy" != 0 ]; then
    echo "still running after 30 minutes: not restarting (FORCE=1 to restart anyway)"
    exit 1
  fi
fi
launchctl bootout "gui/$(id -u)/$LABEL" 2>/dev/null || true
pkill -f "server/swarmd.py" 2>/dev/null || true
pkill -f "agy acp" 2>/dev/null || true
launchctl bootstrap "gui/$(id -u)" "$PLIST"
echo "swarmd started, log: $DIR/swarmd.log"
