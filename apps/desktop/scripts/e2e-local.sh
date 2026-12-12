#!/usr/bin/env bash
# NyaDesk local end-to-end test:
#   Worker (wrangler dev) + net A (host side) + host + net B (UI side) + net-cli connect
# Verifies signaling, hole punching, QUIC auth, and that H.264 frames arrive.
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"
LOG="$ROOT/logs/e2e"
# Signaling Worker lives in the monorepo (apps/server by default).
SERVER_DIR=${NYADESK_SERVER_DIR:-$ROOT/../server}
if [ ! -f "$SERVER_DIR/package.json" ]; then
  echo "[e2e] signaling Worker not found at $SERVER_DIR" >&2
  echo "[e2e] expected the monorepo checkout at apps/server or set NYADESK_SERVER_DIR" >&2
  exit 1
fi
rm -rf "$LOG"
mkdir -p "$LOG/data-a" "$LOG/data-b"

PIDS=""
port_pids() {
  netstat -ano 2>/dev/null | grep -F ':8787' | grep -F 'LISTENING' |
    awk '{print $NF}' | sort -u
}
cleanup() {
  # wrangler can respawn workerd while its tree is being killed, and npx adds
  # detached shim layers; retry over a few rounds until the port is free.
  for _ in 1 2 3 4 5; do
    for pid in $PIDS $(port_pids); do
      taskkill //F //T //PID "$pid" >/dev/null 2>&1 || kill "$pid" 2>/dev/null || true
    done
    sleep 0.4
  done
}
trap cleanup EXIT

if [ -n "$(port_pids)" ]; then
  echo "[e2e] port 8787 is already in use; stop the existing dev server first" >&2
  exit 1
fi

wait_http() {
  for _ in $(seq 1 120); do
    if curl -sf --max-time 1 http://127.0.0.1:8787/v1/health >/dev/null; then
      return 0
    fi
    sleep 1
  done
  echo "[e2e] worker did not become ready" >&2
  tail -30 "$LOG/worker.log" >&2
  return 1
}

wait_log() {
  local file=$1 pat=$2
  for _ in $(seq 1 40); do
    if grep -q "$pat" "$file" 2>/dev/null; then
      return 0
    fi
    sleep 1
  done
  echo "[e2e] timeout waiting for '$pat' in $file" >&2
  tail -30 "$file" >&2
  return 1
}

echo "[e2e] staging FFmpeg runtime"
bash "$ROOT/scripts/ffmpeg-deps.sh" || echo "[e2e] warning: FFmpeg DLLs not staged"

echo "[e2e] building binaries"
(cd ../network && go build -o "$ROOT/../core/target/debug/nyadesk-net" ./cmd/nyadesk-net)
(cd ../network && go build -o "$ROOT/../core/target/debug/net-cli" ./cmd/net-cli)
cargo build -p nyadesk-host --quiet --manifest-path "$ROOT/../core/Cargo.toml"

echo "[e2e] starting Worker"
( cd "$SERVER_DIR" && exec node node_modules/wrangler/bin/wrangler.js dev --port 8787 --local --persist-to .wrangler/e2e ) > "$LOG/worker.log" 2>&1 &
PIDS=$!
wait_http

CODEC_VAL=${E2E_CODEC:-h264}
cat > "$LOG/data-a/settings.json" <<EOF
{
  "server_url": "http://127.0.0.1:8787",
  "stun": [],
  "auto_accept": true,
  "allow_control": true,
  "fps": 60,
  "bitrate_kbps": 8000,
  "resolution": "auto",
  "codec": "$CODEC_VAL"
}
EOF
if [ -n "${E2E_CODEC:-}" ]; then
  echo "[e2e] host codec=$E2E_CODEC"
fi

# net-cli drives the daemon over IPC from a helper binary that is neither
# nyadesk nor nyadesk-host, so the daemon's process-identity allowlist would
# reject it. Opt the two test daemons out; a normal daemon never sets this.
export NYADESK_IPC_ALLOW_UNVERIFIED_PEERS=1

echo "[e2e] starting net A (host side)"
"$ROOT/../core/target/debug/nyadesk-net" --profile e2ea --data-dir "$LOG/data-a" \
  --server http://127.0.0.1:8787 --log-level debug > "$LOG/neta.log" 2>&1 &
PIDS="$PIDS $!"
wait_log "$LOG/neta.log" "signaling ready"
DEV_A=$(grep -o 'device_id=[A-Z0-9]*' "$LOG/neta.log" | head -1 | cut -d= -f2)
if [ -z "$DEV_A" ]; then
  echo "[e2e] could not read device id for net A" >&2
  exit 1
fi
echo "[e2e] device A = $DEV_A"

echo "[e2e] starting host A"
HOST_INPUT=""
CLI_INPUT=""
if [ "${E2E_INPUT:-0}" = "1" ]; then
  HOST_INPUT="--dry-run-input"
  CLI_INPUT="--input-test"
fi
"$ROOT/../core/target/debug/nyadesk-host" --profile e2ea --auto-accept --mode control \
  --fps 15 --bitrate-kbps 2000 $HOST_INPUT > "$LOG/host.log" 2>&1 &
PIDS="$PIDS $!"

echo "[e2e] starting net B (UI side)"
"$ROOT/../core/target/debug/nyadesk-net" --profile e2eb --data-dir "$LOG/data-b" \
  --server http://127.0.0.1:8787 --log-level debug > "$LOG/netb.log" 2>&1 &
PIDS="$PIDS $!"
wait_log "$LOG/netb.log" "signaling ready"

if [ "${E2E_UI:-0}" = "1" ]; then
  UI="$ROOT/build/ui/Debug/nyadesk.exe"
  if [ ! -f "$UI" ]; then
    echo "[e2e] missing $UI; run 'make ui' first" >&2
    exit 1
  fi
  echo "[e2e] launching Qt UI (autoconnect $DEV_A)"
  SCREEN=$(cygpath -w "$LOG/ui.png")
  MAIN_SCREEN=$(cygpath -w "$LOG/ui-main.png")
  NYADESK_PROFILE=e2eb NYADESK_AUTOCONNECT="$DEV_A" NYADESK_SCREENSHOT="$SCREEN" \
    NYADESK_MAIN_SCREENSHOT="$MAIN_SCREEN" QT_ASSUME_STDERR_HAS_CONSOLE=1 \
    "$UI" > "$LOG/ui.log" 2>&1 &
  PIDS="$PIDS $!"
  sleep 10
  powershell -NoProfile -Command 'Get-Process nyadesk -ErrorAction SilentlyContinue | Select-Object Id,MainWindowTitle | Format-Table -AutoSize' | tee "$LOG/ui-windows.log"
  echo "[e2e] screenshots: $LOG/ui.png (remote), $LOG/ui-main.png (layout)"
  echo "[e2e] UI session running"
else
  PAIR_CODE=$("$ROOT/../core/target/debug/net-cli" pairing-create --profile e2ea)
  if [ -z "$PAIR_CODE" ]; then
    echo "[e2e] failed to create pairing code on net A" >&2
    exit 1
  fi
  echo "[e2e] connecting UI -> host (pairing_code=$PAIR_CODE)"
  # wrangler's local runtime occasionally restarts mid-run and kills in-flight
  # sessions; retry the connect once before failing the whole run.
  if ! "$ROOT/../core/target/debug/net-cli" connect --profile e2eb --device "$DEV_A" \
      --pairing-code "$PAIR_CODE" --mode control --wait 30s $CLI_INPUT | tee "$LOG/connect.log"; then
    echo "[e2e] connect attempt failed; retrying once"
    sleep 3
    PAIR_CODE=$("$ROOT/../core/target/debug/net-cli" pairing-create --profile e2ea)
    "$ROOT/../core/target/debug/net-cli" connect --profile e2eb --device "$DEV_A" \
        --pairing-code "$PAIR_CODE" --mode control --wait 30s $CLI_INPUT | tee "$LOG/connect.log"
  fi
  if [ "${E2E_INPUT:-0}" = "1" ]; then
    if grep -q "input event (dry run)" "$LOG/host.log"; then
      echo "[e2e] PASS input link: host received the dry-run key probe"
    else
      echo "[e2e] FAIL input link: host saw no input event" >&2
      tail -20 "$LOG/host.log" >&2
      exit 1
    fi
  fi
fi
