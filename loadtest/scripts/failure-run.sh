#!/usr/bin/env bash
# 실패 시험: 한계 아래 일정한 부하(행사 하나)에서 앱 하나를 죽이거나(kill) 정상 재시작(restart)하고
# 잃은 번호 · 겹침 · 실패한 요청을 센다(block-report.py).
#   loadtest/scripts/failure-run.sh <변형> <DB 지연 ms> <도착률> <초> <kill|restart> <앱 서비스> <시작 뒤 몇 초> [라벨]
#   예) RANGE_SIZE=100 loadtest/scripts/failure-run.sh range 0 60 120 kill app2 40 fail-kill-range100
# kill    = docker kill(SIGKILL) → RESTART_AFTER초(기본 10) 뒤 docker compose start
# restart = docker compose stop(SIGTERM → 정상 종료) → docker compose start
# 환경변수: RANGE_SIZE · WARMUP_RATE(10) · WARMUP_HOLD(30s) · REQ_TIMEOUT(10s) · RESTART_AFTER(10) · KEEP_STACK(비면 내림)
set -euo pipefail
cd "$(dirname "$0")/../.."

variant="${1:?변형}"; latency="${2:?DB 지연 ms}"; rate="${3:?도착률}"; secs="${4:?초}"
action="${5:?kill | restart}"; target="${6:?앱 서비스(app1 | app2 | app3)}"; at="${7:?시작 뒤 몇 초}"
label="${8:-fail-${action}-${variant}}"
R=loadtest/results
mkdir -p "$R"
compose=(docker compose -f compose.loadtest.yaml)
total=$((rate * secs))
now_ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }
wait_up() {
  for _ in $(seq 1 120); do
    ok=0
    for p in "$@"; do curl -fs "localhost:$p/actuator/health" > /dev/null 2>&1 && ok=$((ok + 1)); done
    [ "$ok" -eq "$#" ] && return 0
    sleep 1
  done
  return 1
}
port_of() { case "$1" in app1) echo 8081 ;; app2) echo 8082 ;; app3) echo 8083 ;; esac; }

"${compose[@]}" --profile tools --profile tracing down -v > /dev/null 2>&1 || true
. loadtest/scripts/lib-cleanup.sh
VARIANT="$variant" "${compose[@]}" up -d --build > /dev/null 2>&1
wait_up 8081 8082 8083
echo "[$label] variant=$("${compose[@]}" exec -T app1 printenv VARIANT) N=$("${compose[@]}" exec -T app1 printenv RANGE_SIZE) rate=$rate secs=$secs action=$action target=$target at=${at}s"

MODE=login ACCOUNTS="$total" RUN_ID="$label-login" loadtest/scripts/run-k6.sh > "$R/$label-login.txt" 2>&1
sessions="/results/$label-login.sessions.json"
loadtest/scripts/latency.sh "$latency" > /dev/null
loadtest/scripts/measure-rtt.sh 200 | tee "$R/$label-rtt.txt"

warm=$(loadtest/scripts/create-gatherings.sh 1 "$label-warmup")
SESSIONS_FILE="$sessions" RATES="${WARMUP_RATE:-10}" HOLD="${WARMUP_HOLD:-30s}" GAP=5s GATHERING_IDS="$warm" \
  RUN_ID="$label-warmup" loadtest/scripts/run-k6.sh > "$R/$label-warmup.txt" 2>&1 || true

gathering=$(loadtest/scripts/create-gatherings.sh 1 "$label")
echo "$gathering" > "$R/$label.gathering"
rm -f "$R/$label.409.log" # k6는 이어 쓰므로 같은 라벨의 이전 t0가 남지 않게 지운다
loadtest/scripts/sample-pg.sh "$R/$label-pg.csv" $((secs + 90)) &
spg=$!
loadtest/scripts/sample-hikari.sh "$R/$label-hikari.csv" $((secs + 90)) &
shk=$!
loadtest/scripts/sample-docker.sh "$R/$label-docker.csv" $((secs + 90)) &
sdk=$!
SESSIONS_FILE="$sessions" STEPS="$rate" STEP_SECONDS="${secs}s" REQ_TIMEOUT="${REQ_TIMEOUT:-10s}" GAP=10s \
  GATHERING_IDS="$gathering" RUN_ID="$label" K6_CSV_TIME_FORMAT=unix_milli \
  loadtest/scripts/run-k6.sh --out "csv=/results/$label.samples.csv.gz" > "$R/$label-k6.txt" 2>&1 &
k6=$!

# 부하 시작(t0) 뒤 at초에 사건을 일으킨다
t0=""
for _ in $(seq 1 600); do
  t0=$( { grep -o 'ladder_start t0=[0-9]*' "$R/$label.409.log" 2> /dev/null || true; } | head -1 | cut -d= -f2)
  [ -n "$t0" ] && break
  kill -0 "$k6" 2> /dev/null || break
  sleep 1
done
if [ -z "$t0" ]; then
  echo "[$label] 시작 신호(ladder_start)를 받지 못해 사건을 일으키지 않고 끝냅니다 · $R/$label-k6.txt" >&2
  exit 1
fi
while [ "$(now_ms)" -lt $((t0 + at * 1000)) ]; do sleep 0.2; done
events="$R/$label-events.txt"
{
  echo "t0_ms=$t0"
  echo "action=$action"
  echo "target=$target"
} > "$events"
if [ "$action" = "kill" ]; then
  echo "event_ms=$(now_ms)" >> "$events"
  docker kill "$("${compose[@]}" ps -q "$target")" > /dev/null
  sleep "${RESTART_AFTER:-10}"
  echo "start_ms=$(now_ms)" >> "$events"
  "${compose[@]}" start "$target" > /dev/null 2>&1
else
  echo "event_ms=$(now_ms)" >> "$events"
  "${compose[@]}" stop "$target" > /dev/null 2>&1
  echo "start_ms=$(now_ms)" >> "$events"
  "${compose[@]}" start "$target" > /dev/null 2>&1
fi
wait_up "$(port_of "$target")" && echo "up_ms=$(now_ms)" >> "$events"
cat "$events" | tr '\n' ' '; echo

wait "$k6" || true
drained=0
for _ in $(seq 1 60); do
  busy=0
  unknown=0 # 조회에 실패한 앱이 있으면 비었다고 보지 않고 다시 묻는다
  for p in 8081 8082 8083; do
    for m in active pending; do
      if v=$(curl -fsS -m 1 "localhost:$p/actuator/metrics/hikaricp.connections.$m" 2> /dev/null | grep -o '"value":[0-9.]*' | head -1 | cut -d: -f2) && [ -n "$v" ]; then
        busy=$(awk -v a="$busy" -v b="$v" 'BEGIN {print a + b}')
      else
        unknown=1
      fi
    done
  done
  [ "$busy" = "0" ] && [ "$unknown" = "0" ] && drained=1 && break
  sleep 1
done
echo "drained=$drained busy=$busy unknown=$unknown" > "$R/$label-drain.txt" # 보고서가 읽어 미확인 회차를 밝힌다
kill "$spg" "$shk" "$sdk" 2> /dev/null || true
wait "$spg" "$shk" "$sdk" 2> /dev/null || true

"${compose[@]}" logs --timestamps --no-log-prefix app1 app2 app3 2> /dev/null \
  | grep -E 'Connection is not available|ERROR|Exception' | cut -c1-400 > "$R/$label-applog.txt" || true
loadtest/scripts/integrity.sh "$gathering" "$R/$label.409.log" > "$R/$label-integrity.txt" 2>&1 || true
"${compose[@]}" exec -T postgres psql -U postgres -d share_me -At -F, -c \
  "SELECT 'last', last_join_order, 0 FROM join_order_sequences WHERE gathering_id = '$gathering'
   UNION ALL
   SELECT 'card', join_order, account_id FROM cards WHERE gathering_id = '$gathering'" > "$R/$label-cards.csv"
"${compose[@]}" exec -T postgres psql -U postgres -d share_me -At -F, -c \
  "SELECT join_order, (EXTRACT(EPOCH FROM created_at) * 1000)::BIGINT FROM cards WHERE gathering_id = '$gathering'" > "$R/$label-cards-time.csv"
rm -f "$R/$label-login.sessions.json"

python3 -I loadtest/scripts/ladder-report.py "$R" "$label" > "$R/$label-report.md"
python3 -I loadtest/scripts/block-report.py "$R" "$label" | tee "$R/$label-blocks.md"
finished=1
