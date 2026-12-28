#!/usr/bin/env bash
# 계단 회차 하나: 한 행사(카운터 행 하나)에 도착률을 계단처럼 올려 어디서 무너지는지 본다.
#   loadtest/scripts/ladder-run.sh <변형 before|after> <DB 지연 ms> <계단 도착률,쉼표> [라벨]
#   예) loadtest/scripts/ladder-run.sh after 5 50,100,150,200 ladder-after-5ms
# 순서: 스택을 DB 볼륨째 새로 → 로그인(세션 파일) → 지연 주입 · 실측 왕복 → 예열(다른 행사 · 10/s · 30초)
#       → 본 계단(행사 하나 · 샘플러 셋) → 앱 로그 · 정합성 · 계단별 보고 → 스택 내림
# 환경변수: STEP_SECONDS(10) · REQ_TIMEOUT(10s) · MAX_VUS · PRE_VUS · P99_MS(1000) · WARMUP_RATE(10) · WARMUP_HOLD(30s) · KEEP_STACK(비면 내림)
# 예열 가입 수(WARMUP_RATE x WARMUP_HOLD)는 계단 가입 총수(= 로그인 계정 수) 이하여야 한다.
set -euo pipefail
cd "$(dirname "$0")/../.."

variant="${1:?변형(before | after)}"
latency="${2:?DB 지연(ms)}"
steps="${3:?계단 도착률(쉼표)}"
label="${4:-ladder-${variant}-${latency}ms}"
step_seconds="${STEP_SECONDS:-10}"
req_timeout="${REQ_TIMEOUT:-10s}"

R=loadtest/results
mkdir -p "$R"
compose=(docker compose -f compose.loadtest.yaml)
total=$(echo "$steps" | tr ',' '\n' | awk -v t="$step_seconds" '{s += $1 * t} END {print s}')

"${compose[@]}" --profile tools --profile tracing down -v > /dev/null 2>&1 || true
. loadtest/scripts/lib-cleanup.sh
VARIANT="$variant" "${compose[@]}" up -d --build > /dev/null 2>&1
for _ in $(seq 1 90); do
  ok=0
  for p in 8081 8082 8083; do curl -fs "localhost:$p/actuator/health" > /dev/null 2>&1 && ok=$((ok + 1)); done
  [ "$ok" -eq 3 ] && break
  sleep 2
done
echo "[$label] apps up=$ok variant=$("${compose[@]}" exec -T app1 printenv VARIANT) steps=$steps total=$total"

# 로그인(지연 없이) → 세션 파일
MODE=login ACCOUNTS="$total" RUN_ID="$label-login" loadtest/scripts/run-k6.sh > "$R/$label-login.txt" 2>&1
grep -E 'logged in' "$R/$label-login.txt"
sessions="/results/$label-login.sessions.json"

loadtest/scripts/latency.sh "$latency" > /dev/null
loadtest/scripts/measure-rtt.sh 200 | tee "$R/$label-rtt.txt"

# 예열: 다른 행사 · 낮은 도착률(본 계단 행사와 겹치지 않음)
warm=$(loadtest/scripts/create-gatherings.sh 1 "$label-warmup")
SESSIONS_FILE="$sessions" RATES="${WARMUP_RATE:-10}" HOLD="${WARMUP_HOLD:-30s}" GAP=5s GATHERING_IDS="$warm" \
  RUN_ID="$label-warmup" loadtest/scripts/run-k6.sh > "$R/$label-warmup.txt" 2>&1 || true
grep -E '^stage_1 rate' "$R/$label-warmup.txt" | sed "s/^/[$label] warmup /"

# 본 계단
gathering=$(loadtest/scripts/create-gatherings.sh 1 "$label")
echo "$gathering" > "$R/$label.gathering"
window=$((step_seconds * $(echo "$steps" | tr ',' '\n' | wc -l) + 60))
rm -f "$R/$label.409.log" # k6는 이어 쓰므로 같은 라벨의 이전 t0가 남지 않게 지운다
loadtest/scripts/sample-pg.sh "$R/$label-pg.csv" "$window" &
spg=$!
loadtest/scripts/sample-hikari.sh "$R/$label-hikari.csv" "$window" &
shk=$!
loadtest/scripts/sample-docker.sh "$R/$label-docker.csv" "$window" &
sdk=$!
SESSIONS_FILE="$sessions" STEPS="$steps" STEP_SECONDS="${step_seconds}s" REQ_TIMEOUT="$req_timeout" GAP=10s \
  GATHERING_IDS="$gathering" RUN_ID="$label" K6_CSV_TIME_FORMAT=unix_milli \
  loadtest/scripts/run-k6.sh --out "csv=/results/$label.samples.csv.gz" > "$R/$label-k6.txt" 2>&1 || true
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
loadtest/scripts/integrity.sh "$gathering" "$R/$label.409.log" > "$R/$label-integrity.txt" 2>&1 || true
rm -f "$R/$label-login.sessions.json"

python3 -I loadtest/scripts/ladder-report.py "$R" "$label" | tee "$R/$label-report.md"
finished=1
