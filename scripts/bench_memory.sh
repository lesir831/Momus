#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

BENCH_SIZE_MB="${BENCH_SIZE_MB:-24}"
SETTLE_SEC="${SETTLE_SEC:-2}"
IDLE_WAIT_SEC="${IDLE_WAIT_SEC:-8}"
TARGET_IDLE_MB="${TARGET_IDLE_MB:-15}"

if [[ -z "${DAEMON_BIN:-}" ]]; then
  echo "==> Building release MomusDaemon..."
  cd "$REPO_ROOT"
  swift build -c release --product MomusDaemon >/dev/null
  BIN_DIR="$(swift build -c release --show-bin-path)"
  DAEMON_BIN="$BIN_DIR/MomusDaemon"
fi

if [[ ! -x "$DAEMON_BIN" ]]; then
  echo "ERROR: MomusDaemon binary not executable at: $DAEMON_BIN" >&2
  exit 1
fi

TMP_ROOT="$(mktemp -d "${TMPDIR:-/tmp}/momus-bench.XXXXXXXX")"
DATA_DIR="$TMP_ROOT/data"
PAYLOAD_FILE="$TMP_ROOT/payload-${BENCH_SIZE_MB}mb.bin"
LOG_FILE="$TMP_ROOT/daemon.log"
DAEMON_PID=""

cleanup() {
  if [[ -n "$DAEMON_PID" ]] && kill -0 "$DAEMON_PID" 2>/dev/null; then
    kill -TERM "$DAEMON_PID" 2>/dev/null || true
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      kill -0 "$DAEMON_PID" 2>/dev/null || break
      sleep 0.1
    done
    kill -KILL "$DAEMON_PID" 2>/dev/null || true
  fi
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

pick_free_port() {
  python3 - <<'PY'
import socket
s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
}

PORT="${BENCH_PORT:-$(pick_free_port)}"
BASE_URL="http://127.0.0.1:$PORT"

json_field() {
  local json="$1" expr="$2"
  python3 - "$json" "$expr" <<'PY'
import json, sys
obj = json.loads(sys.argv[1])
cur = obj
for part in sys.argv[2].split("."):
    cur = cur[part]
print(cur)
PY
}

bytes_to_mb() {
  awk -v b="$1" 'BEGIN { printf "%.2f", b / 1048576.0 }'
}

kb_to_mb() {
  awk -v k="$1" 'BEGIN { printf "%.2f", k / 1024.0 }'
}

sample_memory() {
  local label="$1"
  local health_json phys_bytes res_bytes phys_mb res_mb rss_kb rss_mb fp_tool
  health_json="$(curl -fsS "$BASE_URL/api/health")"
  phys_bytes="$(json_field "$health_json" "memory.physicalFootprintBytes")"
  res_bytes="$(json_field "$health_json" "memory.residentBytes")"
  phys_mb="$(bytes_to_mb "$phys_bytes")"
  res_mb="$(bytes_to_mb "$res_bytes")"
  rss_kb="$(ps -o rss= -p "$DAEMON_PID" | tr -d '[:space:]')"
  rss_mb="$(kb_to_mb "${rss_kb:-0}")"

  fp_tool="n/a"
  if command -v footprint >/dev/null 2>&1; then
    local raw_fp
    raw_fp="$(footprint -p "$DAEMON_PID" 2>/dev/null | awk '/phys_footprint:/ {print $2, $3; exit}' || true)"
    if [[ -n "$raw_fp" ]]; then
      fp_tool="$raw_fp"
    fi
  fi

  printf '%s|%s|%s|%s|%s|%s\n' "$label" "$phys_bytes" "$phys_mb" "$res_mb" "$rss_mb" "$fp_tool"
}

echo "==> Starting MomusDaemon ($DAEMON_BIN) on $BASE_URL (data: $DATA_DIR)..."
"$DAEMON_BIN" --host 127.0.0.1 --port "$PORT" --data-dir "$DATA_DIR" --no-auto-dispatch >"$LOG_FILE" 2>&1 &
DAEMON_PID="$!"

ready=0
for _ in $(seq 1 50); do
  if curl -fsS "$BASE_URL/api/health" >/dev/null 2>&1; then
    ready=1
    break
  fi
  if ! kill -0 "$DAEMON_PID" 2>/dev/null; then
    echo "ERROR: MomusDaemon exited prematurely. Log:" >&2
    cat "$LOG_FILE" >&2
    exit 1
  fi
  sleep 0.1
done

if [[ "$ready" != 1 ]]; then
  echo "ERROR: MomusDaemon did not become healthy at $BASE_URL/api/health. Log:" >&2
  cat "$LOG_FILE" >&2
  exit 1
fi

sleep "$SETTLE_SEC"
IDLE_BEFORE="$(sample_memory "Idle (before)")"

echo "==> Creating benchmark task and generating ${BENCH_SIZE_MB} MB binary payload..."
TASK_JSON="$(curl -fsS -X POST "$BASE_URL/api/tasks" \
  -H 'Content-Type: application/json' \
  -d '{"taskName":"内存压测：流式上传与 Range 分片下载","agentName":"Codex","sessionId":"bench-session-001","projectName":"Momus","projectPath":"/tmp/momus-bench"}')"
TASK_ID="$(json_field "$TASK_JSON" "task.id")"

dd if=/dev/urandom of="$PAYLOAD_FILE" bs=1048576 count="$BENCH_SIZE_MB" 2>/dev/null

echo "==> Streaming upload (${BENCH_SIZE_MB} MB) to POST /api/tasks/$TASK_ID/upload..."
UPLOAD_JSON="$(curl -fsS -X POST \
  "$BASE_URL/api/tasks/$TASK_ID/upload?source=agent&filename=bench-payload.bin&title=BenchPayload" \
  -H 'Content-Type: application/octet-stream' \
  --data-binary "@$PAYLOAD_FILE")"
ARTIFACT_ID="$(json_field "$UPLOAD_JSON" "artifact.id")"
PEAK_UPLOAD="$(sample_memory "After upload")"

echo "==> Streaming full download + HTTP 206 Range reads..."
curl -fsS "$BASE_URL/api/artifacts/$ARTIFACT_ID/content" -o /dev/null
RANGE_STATUS_1="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Range: bytes=0-65535' "$BASE_URL/api/artifacts/$ARTIFACT_ID/content")"
RANGE_STATUS_2="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Range: bytes=1048576-2097151' "$BASE_URL/api/artifacts/$ARTIFACT_ID/content")"
RANGE_STATUS_3="$(curl -sS -o /dev/null -w '%{http_code}' -H 'Range: bytes=4194304-5242879' "$BASE_URL/api/artifacts/$ARTIFACT_ID/content")"
PEAK_DOWNLOAD="$(sample_memory "After download+Range")"

echo "==> Waiting ${IDLE_WAIT_SEC}s for idle memory trim..."
sleep "$IDLE_WAIT_SEC"
IDLE_AFTER="$(sample_memory "Idle (after trim)")"

peak_bytes=0
peak_line="$PEAK_UPLOAD"
for sample in "$IDLE_BEFORE" "$PEAK_UPLOAD" "$PEAK_DOWNLOAD" "$IDLE_AFTER"; do
  b="$(cut -d'|' -f2 <<<"$sample")"
  if (( b > peak_bytes )); then
    peak_bytes="$b"
    peak_line="$sample"
  fi
done

printf '\n=== MomusDaemon Memory Benchmark (%d MB streaming payload) ===\n' "$BENCH_SIZE_MB"
printf 'HTTP Range statuses: %s, %s, %s (expected 206)\n\n' "$RANGE_STATUS_1" "$RANGE_STATUS_2" "$RANGE_STATUS_3"
printf '%-22s | %-15s | %-12s | %-11s | %s\n' "Phase" "phys_footprint" "Mach RSS" "ps RSS" "footprint(1)"
printf '%-22s-+-%-15s-+-%-12s-+-%-11s-+-%s\n' "----------------------" "---------------" "------------" "-----------" "------------"
for row in "$IDLE_BEFORE" "$PEAK_UPLOAD" "$PEAK_DOWNLOAD" "$IDLE_AFTER"; do
  IFS='|' read -r r_label _ r_phys r_res r_ps r_fp <<<"$row"
  printf '%-22s | %12s MB | %9s MB | %8s MB | %s\n' "$r_label" "$r_phys" "$r_res" "$r_ps" "$r_fp"
done

after_mb="$(cut -d'|' -f3 <<<"$IDLE_AFTER")"
peak_mb="$(cut -d'|' -f3 <<<"$peak_line")"
printf '\nPeak phys_footprint: %s MB | After-idle phys_footprint: %s MB (target < %s MB)\n' "$peak_mb" "$after_mb" "$TARGET_IDLE_MB"

if awk -v a="$after_mb" -v t="$TARGET_IDLE_MB" 'BEGIN { exit !(a <= t) }'; then
  echo "PASS: Idle physical footprint is within the ${TARGET_IDLE_MB} MB target."
else
  echo "WARN: Idle physical footprint (${after_mb} MB) exceeded ${TARGET_IDLE_MB} MB target." >&2
fi
