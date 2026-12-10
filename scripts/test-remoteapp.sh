#!/bin/bash
# Smoke test: open one remote program as a RemoteApp (its own window) with stock FreeRDP.
# Usage: scripts/test-remoteapp.sh <remote PC address> <user> [program path]
# FreeRDP asks for the password in the terminal.
set -euo pipefail

host="${1:?give the remote PC address}"
user="${2:?give the user name}"
program="${3:-C:\\Windows\\System32\\notepad.exe}"

# Only the X11 client (xfreerdp) supports RemoteApp (RAIL); the SDL client does not.
client="$(command -v xfreerdp3 || command -v xfreerdp || true)"
if [[ -z "$client" ]]; then
  echo "xfreerdp not found: brew install freerdp" >&2
  exit 1
fi
if [[ ! -d /Applications/Utilities/XQuartz.app && ! -d /Applications/XQuartz.app ]]; then
  echo "xfreerdp needs XQuartz: brew install --cask xquartz (then log out and back in)" >&2
  exit 1
fi

exec "$client" \
  /v:"$host" /u:"$user" \
  /app:program:"$program" \
  /cert:tofu \
  +clipboard \
  /log-level:INFO
