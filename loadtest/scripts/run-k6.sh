#!/usr/bin/env bash
# k6를 compose 네트워크 안에서 돌리고(호스트에 k6 불필요) 회차 기록을 요약 JSON에 함께 남긴다.
#   RATES=10 GATHERING_IDS=<id> HOLD=10s LABEL=smoke loadtest/scripts/run-k6.sh
# 결과: loadtest/results/<RUN_ID>.json(요약) · <RUN_ID>.409.log(409를 받은 계정 · integrity.sh가 읽음)
# 회차 기록(변형 · 빌드 · 풀 · DB 지연 · 앱 CPU · 계측)은 실행 중인 app1 컨테이너와 toxiproxy에서 읽는다.
set -euo pipefail
cd "$(dirname "$0")/../.."

compose=(docker compose -f compose.loadtest.yaml)
app_env() { "${compose[@]}" exec -T app1 printenv "$1" 2> /dev/null || true; }

RUN_ID="${RUN_ID:-${LABEL:-join}-$(date -u +%Y%m%dT%H%M%SZ)}"
VARIANT="$(app_env VARIANT)"
BUILD_INFO="$("${compose[@]}" exec -T app1 cat /app/build.txt | tr '\n' ' ')"
POOL_SIZE="$(app_env SPRING_DATASOURCE_HIKARI_MAXIMUM_POOL_SIZE)"
RANGE_SIZE="$(app_env RANGE_SIZE)"
FLOW_INFO="mode=$(app_env FLOW_MODE) maxConcurrent=$(app_env FLOW_MAX_CONCURRENT) rate=$(app_env FLOW_RATE) burst=$(app_env FLOW_BURST)"
HIKARI_CONNECTION_TIMEOUT="$(app_env HIKARI_CONNECTION_TIMEOUT)"
if app_env JAVA_TOOL_OPTIONS | grep -q -- '-javaagent'; then
  TRACING_STATE="on(sampling=$(app_env OTEL_TRACES_SAMPLER_ARG))"
else
  TRACING_STATE="off"
fi
DB_LATENCY_MS="$(curl -fsS "${TOXIPROXY_API:-http://127.0.0.1:8474}/proxies/postgres/toxics" \
  | { grep -o '"latency":[0-9]*' || true; } | head -1 | cut -d: -f2)"
DB_LATENCY_MS="${DB_LATENCY_MS:-0}"
APP_CPUS="$(docker inspect --format '{{.HostConfig.NanoCpus}}' "$("${compose[@]}" ps -q app1)" | awk '{print $1 / 1e9}')"
export RUN_ID VARIANT BUILD_INFO POOL_SIZE RANGE_SIZE FLOW_INFO HIKARI_CONNECTION_TIMEOUT TRACING_STATE DB_LATENCY_MS APP_CPUS

vars=(RUN_ID VARIANT BUILD_INFO POOL_SIZE RANGE_SIZE FLOW_INFO HIKARI_CONNECTION_TIMEOUT TRACING_STATE DB_LATENCY_MS APP_CPUS
  BASE_URLS RATES GATHERING_IDS RAMP HOLD GAP ACCOUNTS ACCOUNT_ID_START LOGIN_BATCH
  P99_MS PRE_VUS MAX_VUS SETUP_TIMEOUT
  MODE SESSIONS_FILE STEPS STEP_SECONDS WINDOW_SECONDS REQ_TIMEOUT K6_CSV_TIME_FORMAT)
env_args=()
for name in "${vars[@]}"; do
  if [ -n "${!name:-}" ]; then
    env_args+=(-e "${name}=${!name}")
  fi
done

mkdir -p loadtest/results
echo "run=${RUN_ID} variant=${VARIANT} flow=(${FLOW_INFO}) hikariConnectionTimeout=${HIKARI_CONNECTION_TIMEOUT} tracing=${TRACING_STATE} dbLatencyMs=${DB_LATENCY_MS}"
"${compose[@]}" run --rm "${env_args[@]}" k6 run --console-output "/results/${RUN_ID}.409.log" "$@" /scripts/join.js
