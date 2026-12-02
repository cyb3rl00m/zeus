#!/usr/bin/env bash
# Start ZEUS (or reuse a running backend) and open it in the browser.
#   launch-zeus.sh          start if needed, open browser
#   launch-zeus.sh --stop   shut down the backend (and the model it loaded)
#   launch-zeus.sh --status show whether it runs
set -uo pipefail
ZEUS_HOME="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")" && pwd)"
DATA="${ZEUS_DATA:-$HOME/.local/share/zeus}"
CONF="${ZEUS_CONFIG:-$HOME/.config/zeus/config.json}"
PY="${ZEUS_PYTHON:-$DATA/venv/bin/python}"
PIDFILE="$DATA/zeus.pid"
PORT="$( [[ -f "$CONF" ]] && python3 -c "import json;print(json.load(open('$CONF')).get('port',7860))" 2>/dev/null || echo 7860)"
URL="http://127.0.0.1:$PORT"
mkdir -p "$DATA/logs"

notify() { command -v notify-send >/dev/null && notify-send -i zeus "ZEUS" "$1"; echo "$1"; }
alive() { curl -fsS -m 2 "$URL/api/status" 2>/dev/null | grep -q '"phase"'; }
ours()  { [[ -f "$PIDFILE" ]] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; }

stop() {
  if alive; then curl -fsS -m 5 -X POST "$URL/api/shutdown" >/dev/null 2>&1; fi
  if ours; then
    pid=$(cat "$PIDFILE")
    for _ in $(seq 30); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
    kill -0 "$pid" 2>/dev/null && kill "$pid"
  fi
  rm -f "$PIDFILE"
  echo "ZEUS stopped."
}

case "${1:-}" in
  --stop) stop; exit 0;;
  --status) if alive; then echo "ZEUS running at $URL"; else echo "ZEUS not running"; fi; exit 0;;
esac

if alive; then
  echo "ZEUS already running at $URL"   # no duplicate backend
elif ss -ltn "sport = :$PORT" 2>/dev/null | grep -q LISTEN; then
  notify "Port $PORT is used by another program. Change \"port\" in $CONF."; exit 1
else
  [[ -x "$PY" ]] || { notify "ZEUS is not installed. Run $ZEUS_HOME/install-zeus.sh"; exit 1; }
  cd "$ZEUS_HOME/backend"
  # setsid: backend survives closing the launcher; it stops via the UI's Shut down button or --stop
  ZEUS_CONFIG="$CONF" ZEUS_DATA="$DATA" setsid "$PY" -m uvicorn zeus.main:app --host 127.0.0.1 --port "$PORT" \
    >> "$DATA/logs/backend.log" 2>&1 < /dev/null &
  echo $! > "$PIDFILE"
  for _ in $(seq 40); do alive && break; sleep 0.25; done
  alive || { notify "Backend failed to start. See $DATA/logs/backend.log"; rm -f "$PIDFILE"; exit 1; }
  notify "ZEUS started — loading Qwen3.8-27B (takes a minute)…"
fi

if [[ "${ZEUS_NO_BROWSER:-0}" != 1 ]]; then
  if command -v firefox >/dev/null; then firefox --new-window "$URL" >/dev/null 2>&1 &
  else xdg-open "$URL" >/dev/null 2>&1 & fi
fi
