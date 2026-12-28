#!/usr/bin/env bash
# 유량 제어 회차 하나(flow 변형 · 같은 빌드 · 설정만 다름). 장면 A = 계단 · 장면 B = 일정한 부하 중 DB 용량 하락.
#   loadtest/scripts/flow-run.sh <A|B> <라벨>
#   예) FLOW_MODE=concurrency FLOW_MAX_CONCURRENT=32 HIKARI_CONNECTION_TIMEOUT=2500 loadtest/scripts/flow-run.sh A flowA-conc
# 앱 설정(compose로 넘김): FLOW_MODE(off) · FLOW_MAX_CONCURRENT(32) · FLOW_RATE(33) · FLOW_BURST(33) · HIKARI_CONNECTION_TIMEOUT(30000)
# 공통: LATENCY(20 ms) · REQ_TIMEOUT(10s) · WARMUP_RATE(10) · WARMUP_HOLD(30s)
# 장면 A: STEPS(30,60,100,120,140,170,200) · STEP_SECONDS(10)
# 장면 B: RATE(100) · SECS(60) · WINDOW(5) · DROP_AT(20) · DROP_FOR(20) · DROP_LATENCY(45)
#   t0 + DROP_AT초에 toxiproxy 지연을 LATENCY → DROP_LATENCY로 올리고 DROP_FOR초 뒤 되돌린다(API 호출 전후 시각 · 읽어 본 값을 events에 남김).
# 순서: 스택(DB 볼륨째 새로) → 로그인 → 지연 · 실측 왕복 → 예열(다른 행사) → 본 회차(샘플러 셋) → 앱 로그 · 정합성 → (B) 하락 지연 실측 → flow-report.py → 내림(KEEP_STACK이 비면)
set -euo pipefail
cd "$(dirname "$0")/../.."

scene="${1:?장면(A | B)}"
label="${2:?라벨}"
latency="${LATENCY:-20}"
req_timeout="${REQ_TIMEOUT:-10s}"
R=loadtest/results
mkdir -p "$R"
compose=(docker compose -f compose.loadtest.yaml)
api="${TOXIPROXY_API:-http://127.0.0.1:8474}"
now_ms() { python3 -I -c 'import time; print(int(time.time() * 1000))'; }
sleep_until_ms() { python3 -I -c 'import sys, time; time.sleep(max(0.0, int(sys.argv[1]) / 1000 - time.time()))' "$1"; }
toxic_latency() { curl -fsS "$api/proxies/postgres/toxics" | { grep -o '"latency":[0-9]*' || true; } | head -1 | cut -d: -f2; }
set_latency() { # 이미 있는 toxic의 값만 바꾼다(지우고 다시 만들면 그 사이 지연 0인 순간이 생긴다)
  curl -fsS -o /dev/null -X POST "$api/proxies/postgres/toxics/latency" -H 'Content-Type: application/json' \
    -d "{\"attributes\":{\"latency\":$1,\"jitter\":0}}"
}

case "$scene" in
  A)
    steps="${STEPS:-30,60,100,120,140,170,200}"
    step_seconds="${STEP_SECONDS:-10}"
    window_seconds=0
    total=$(echo "$steps" | tr ',' '\n' | awk -v t="$step_seconds" '{s += $1 * t} END {print s}')
    duration=$((step_seconds * $(echo "$steps" | tr ',' '\n' | wc -l)))
    ;;
  B)
    rate="${RATE:-100}"
    secs="${SECS:-60}"
    steps="$rate"
    step_seconds="$secs"
    window_seconds="${WINDOW:-5}"
    drop_at="${DROP_AT:-20}"
    drop_for="${DROP_FOR:-20}"
    drop_latency="${DROP_LATENCY:-45}"
    total=$((rate * secs))
    duration="$secs"
    ;;
  *) echo "장면은 A | B 입니다: $scene" >&2; exit 1 ;;
esac
# 위에서 읽은 값만 쓴다. 호출한 쪽 환경의 k6 변수가 로그인 · 예열 회차(run-k6.sh가 그대로 넘김)에 새지 않게 지운다.
unset STEPS STEP_SECONDS WINDOW_SECONDS RATES HOLD RAMP GAP GATHERING_IDS ACCOUNTS PRE_VUS MAX_VUS SESSIONS_FILE MODE RUN_ID LABEL

"${compose[@]}" --profile tools --profile tracing down -v > /dev/null 2>&1 || true
. loadtest/scripts/lib-cleanup.sh
VARIANT=flow "${compose[@]}" up -d --build > /dev/null 2>&1
for _ in $(seq 1 90); do
  ok=0
  for p in 8081 8082 8083; do curl -fs "localhost:$p/actuator/health" > /dev/null 2>&1 && ok=$((ok + 1)); done
  [ "$ok" -eq 3 ] && break
  sleep 2
done
env_of() { "${compose[@]}" exec -T app1 printenv "$1"; }
{
  echo "scene=$scene label=$label apps_up=$ok variant=$(env_of VARIANT) total=$total"
  echo "app_env FLOW_MODE=$(env_of FLOW_MODE) FLOW_MAX_CONCURRENT=$(env_of FLOW_MAX_CONCURRENT) FLOW_RATE=$(env_of FLOW_RATE) FLOW_BURST=$(env_of FLOW_BURST) HIKARI_CONNECTION_TIMEOUT=$(env_of HIKARI_CONNECTION_TIMEOUT) POOL=$(env_of SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE)"
  echo "build $("${compose[@]}" exec -T app1 cat /app/build.txt | tr '\n' ' ')"
  echo "docker_vm $(docker info --format 'cpus={{.NCPU}} mem={{.MemTotal}}')"
  # 앱이 실제로 읽은 유량 제어 설정(JoinFlowConfig 기동 로그 · 앱마다 한 줄)
  "${compose[@]}" logs --no-log-prefix app1 app2 app3 2> /dev/null | grep -o 'join flow limiter: .*' || echo "join flow limiter: (기동 로그 없음)"
} | tee "$R/$label-setup.txt"

MODE=login ACCOUNTS="$total" RUN_ID="$label-login" loadtest/scripts/run-k6.sh > "$R/$label-login.txt" 2>&1
grep -E 'logged in' "$R/$label-login.txt"
sessions="/results/$label-login.sessions.json"

loadtest/scripts/latency.sh "$latency" > /dev/null
loadtest/scripts/measure-rtt.sh 200 | tee "$R/$label-rtt.txt"

warm=$(loadtest/scripts/create-gatherings.sh 1 "$label-warmup")
SESSIONS_FILE="$sessions" RATES="${WARMUP_RATE:-10}" HOLD="${WARMUP_HOLD:-30s}" GAP=5s GATHERING_IDS="$warm" \
  RUN_ID="$label-warmup" loadtest/scripts/run-k6.sh > "$R/$label-warmup.txt" 2>&1 || true
{ grep -E '^stage_1 rate' "$R/$label-warmup.txt" || echo "(예열 요약 없음)"; } | sed "s/^/[$label] warmup /"

gathering=$(loadtest/scripts/create-gatherings.sh 1 "$label")
echo "$gathering" > "$R/$label.gathering"
window=$((duration + 90))
rm -f "$R/$label.409.log" # k6는 이어 쓰므로 같은 라벨의 이전 t0가 남지 않게 지운다
loadtest/scripts/sample-pg.sh "$R/$label-pg.csv" "$window" &
spg=$!
loadtest/scripts/sample-hikari.sh "$R/$label-hikari.csv" "$window" &
shk=$!
loadtest/scripts/sample-docker.sh "$R/$label-docker.csv" "$window" &
sdk=$!
SESSIONS_FILE="$sessions" STEPS="$steps" STEP_SECONDS="${step_seconds}s" WINDOW_SECONDS="${window_seconds}s" \
  REQ_TIMEOUT="$req_timeout" GAP=10s GATHERING_IDS="$gathering" RUN_ID="$label" K6_CSV_TIME_FORMAT=unix_milli \
  loadtest/scripts/run-k6.sh --out "csv=/results/$label.samples.csv.gz" > "$R/$label-k6.txt" 2>&1 &
k6=$!

if [ "$scene" = "B" ]; then
  t0=""
  for _ in $(seq 1 600); do
    t0=$( { grep -o 'ladder_start t0=[0-9]*' "$R/$label.409.log" 2> /dev/null || true; } | head -1 | cut -d= -f2)
    [ -n "$t0" ] && break
    kill -0 "$k6" 2> /dev/null || break
    sleep 0.5
  done
  if [ -z "$t0" ]; then
    echo "[$label] 시작 신호(ladder_start)를 받지 못해 지연을 바꾸지 않고 끝냅니다 · $R/$label-k6.txt" >&2
    exit 1
  fi
  events="$R/$label-events.txt"
  echo "t0_ms=$t0" > "$events"
  echo "latency_before=$(toxic_latency)" >> "$events"
  sleep_until_ms $((t0 + drop_at * 1000))
  echo "drop_req_ms=$(now_ms)" >> "$events"
  set_latency "$drop_latency"
  echo "drop_ack_ms=$(now_ms)" >> "$events"
  echo "latency_during=$(toxic_latency)" >> "$events"
  sleep_until_ms $((t0 + (drop_at + drop_for) * 1000))
  echo "restore_req_ms=$(now_ms)" >> "$events"
  set_latency "$latency"
  echo "restore_ack_ms=$(now_ms)" >> "$events"
  echo "latency_after=$(toxic_latency)" >> "$events"
  tr '\n' ' ' < "$events"; echo
fi

wait "$k6" || true
# 서버에 남은 요청(클라이언트가 시간 초과로 버린 것 포함)이 다 끝날 때까지 기다린다(최대 60초 · 앱 풀 active+pending = 0).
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
# 연결 대기 포기선이 실제로 몇 ms였는지(Hikari 메시지에 찍힌 값별 건수)
{ grep -o 'request timed out after [0-9]*ms' "$R/$label-applog.txt" || true; } | { grep -o '[0-9]*' || true; } \
  | awk 'NR == 1 {min = $1; max = $1} {n++; if ($1 < min) min = $1; if ($1 > max) max = $1} END {if (n) printf "messages=%d min=%dms max=%dms\n", n, min, max; else print "messages=0"}' \
  > "$R/$label-conn-timeout-values.txt"
loadtest/scripts/integrity.sh "$gathering" "$R/$label.409.log" > "$R/$label-integrity.txt" 2>&1 || true
# 발급 번호 · 카드 시각(빈 번호가 어디서 생겼는지 볼 때)
"${compose[@]}" exec -T postgres psql -U postgres -d share_me -At -F, -c \
  "SELECT join_order, account_id, (EXTRACT(EPOCH FROM created_at) * 1000)::BIGINT FROM cards WHERE gathering_id = '$gathering' ORDER BY join_order" \
  > "$R/$label-cards.csv" || true
rm -f "$R/$label-login.sessions.json"

if [ "$scene" = "B" ]; then
  # 하락 구간의 실측 왕복(본 회차 밖에서 잰다 · 회차 중에 재면 측정 컨테이너가 CPU를 나눠 쓴다)
  set_latency "$drop_latency"
  { loadtest/scripts/measure-rtt.sh 200 || true; } | tee "$R/$label-rtt-drop.txt"
  set_latency "$latency" || true
fi

python3 -I loadtest/scripts/flow-report.py "$R" "$label" | tee "$R/$label-report.md"
finished=1
