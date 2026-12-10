#!/usr/bin/env bash
# Samples PstscAgent performance stats: runs the binary inside the app with PSTSC_STATS=1
# (launching with open would lose stderr). Local sampling only: no build, no network.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
APP_NAME="PstscAgent"
APP_BIN="$ROOT/build/remoteapps.app/Contents/MacOS/$APP_NAME"
LOG="$ROOT/build/perf-baseline.log"
DURATION="${1:-90}"

usage() {
  cat <<'EOF'
Usage: ./scripts/perf-baseline.sh [seconds]

  seconds     how long to sample, 90 by default

Starts build/remoteapps.app/Contents/MacOS/PstscAgent with PSTSC_STATS=1, writing stdout/stderr
to build/perf-baseline.log (the previous log is kept as perf-baseline.log.bak). At the end it
stops the process (TERM, then KILL after 2 s), prints the [stats] lines and averages the last 10.
EOF
}

case "${1:-}" in
  -h|--help)
    usage
    exit 0
    ;;
esac

if ! [[ "$DURATION" =~ ^[0-9]+$ ]] || [ "$DURATION" -eq 0 ]; then
  echo "Error: seconds must be a positive integer, got: $DURATION" >&2
  usage >&2
  exit 2
fi

if [ ! -f "$APP_BIN" ]; then
  echo "Error: $APP_BIN not found" >&2
  echo "Run ./scripts/build-app.sh --no-install first" >&2
  exit 1
fi

if [ ! -x "$APP_BIN" ]; then
  echo "Error: $APP_BIN is not executable; rebuild it." >&2
  exit 1
fi

# Single instance: stop if PstscAgent is already running, or the samples would be wrong.
RUNNING_PIDS="$(pgrep -x "$APP_NAME" || true)"
if [ -n "$RUNNING_PIDS" ]; then
  echo "Error: $APP_NAME is already running (PID: $(printf '%s\n' "$RUNNING_PIDS" | tr '\n' ' '))" >&2
  echo "Quit the running $APP_NAME first, then run this script again." >&2
  exit 1
fi

# Back up the old log, then start a new one.
mkdir -p "$(dirname "$LOG")"
if [ -e "$LOG" ]; then
  mv -f "$LOG" "$LOG.bak"
  echo "Previous log backed up to $LOG.bak"
fi
: > "$LOG"

is_running() {
  local pid="$1" state
  state="$(ps -p "$pid" -o stat= 2>/dev/null | tr -d '[:space:]')"
  [ -n "$state" ] || return 1
  case "$state" in
    Z*) return 1 ;; # a zombie counts as exited
    *) return 0 ;;
  esac
}

stop_app() {
  local pid="$1" i
  # TERM first and wait up to 2 s; KILL if still alive, then reap the child.
  if ! kill -0 "$pid" 2>/dev/null; then
    wait "$pid" 2>/dev/null || true
    return 0
  fi
  kill -TERM "$pid" 2>/dev/null || true
  for i in $(seq 1 20); do
    is_running "$pid" || break
    sleep 0.1
  done
  if is_running "$pid"; then
    kill -KILL "$pid" 2>/dev/null || true
  fi
  wait "$pid" 2>/dev/null || true
}

PSTSC_STATS=1 "$APP_BIN" >"$LOG" 2>&1 &
APP_PID=$!
echo "Started $APP_NAME (PID $APP_PID, PSTSC_STATS=1)"
echo "Log: $LOG"

INTERRUPTED=0
trap 'stop_app "$APP_PID"' EXIT
trap 'INTERRUPTED=1' INT TERM

sleep 1
if ! is_running "$APP_PID"; then
  echo "Error: $APP_NAME exited right after launch; see the log: $LOG" >&2
  exit 1
fi

echo "Sampling for ${DURATION}s; press Ctrl-C to stop early..."
elapsed=0
while [ "$elapsed" -lt "$DURATION" ]; do
  sleep 1 || true
  if [ "$INTERRUPTED" -ne 0 ]; then
    break
  fi
  elapsed=$((elapsed + 1))
done
if [ "$INTERRUPTED" -ne 0 ]; then
  echo "Interrupted; sampling stopped early."
fi

if is_running "$APP_PID"; then
  echo "Stopping $APP_NAME (PID $APP_PID)..."
else
  echo "$APP_NAME exited during sampling."
fi
stop_app "$APP_PID"
trap - EXIT INT TERM

echo
echo "===== [stats] lines (from $LOG) ====="
if grep -q '^\[stats\]' "$LOG" 2>/dev/null; then
  grep '^\[stats\]' "$LOG"
else
  echo "(no [stats] lines in the log; the sample may be too short, or nothing was drawn)"
fi

# Average the last 10 parsable [stats] lines; skip on parse errors without changing the exit code.
STATS_TAIL="$(grep '^\[stats\] upd=' "$LOG" 2>/dev/null | tail -n 10 || true)"
if [ -z "$STATS_TAIL" ]; then
  echo
  echo "(no parsable [stats] lines; summary skipped)"
  exit 0
fi

SUMMARY="$(
  printf '%s\n' "$STATS_TAIL" | awk '
    {
      n++
      for (i = 1; i <= NF; i++) {
        t = $i
        eq = index(t, "=")
        if (eq == 0) continue
        name = substr(t, 1, eq - 1)
        val = substr(t, eq + 1)
        sub(/ms$/, "", val); sub(/%$/, "", val); sub(/MB\/s$/, "", val)
        if (val !~ /^[0-9]+(\.[0-9]+)?$/) continue
        if (name == "avg") {
          avg[key] += val
          if (key == "lat" && val + 0 > 0) { latN++; latSum += val }
        } else if (name == "max") {
          if (val + 0 > maxv[key] + 0) maxv[key] = val
        } else {
          key = name
          if (name == "upd") upd += val
          else if (name == "cpu") cpu += val
        }
      }
    }
    END {
      if (n == 0) exit 1
      printf "Samples: %d [stats] lines\n", n
      printf "upd:           avg %.1f per 5 s (about %.1f/s)\n", upd / n, upd / n / 5
      printf "images avg:    %.2f ms\n", avg["images"] / n
      printf "refreshes avg: %.2f ms\n", avg["refreshes"] / n
      printf "show avg:      %.2f ms (layer commit)\n", avg["show"] / n
      printf "input→frame:   avg %.0f ms / max %.0f ms (intervals with input only)\n", latN ? latSum / latN : 0, maxv["lat"]
      printf "cpu:           avg %.0f %%\n", cpu / n
    }
  ' 2>/dev/null
)" || SUMMARY=""

if [ -n "$SUMMARY" ]; then
  echo
  echo "===== Summary (last 10 lines) ====="
  printf '%s\n' "$SUMMARY"
else
  echo
  echo "(summary parsing failed; skipped)"
fi
