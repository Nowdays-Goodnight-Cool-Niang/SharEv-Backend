#!/usr/bin/env bash
# 유량 제어 비교 회차 전부: 변형 4개(같은 flow 빌드 · 설정만 다름) x 장면 2개(A 계단 · B 용량 하락) · 회차마다 한 번.
#   loadtest/scripts/flow-matrix.sh [접두어=flow] [장면=A,B] [변형=none,timeout,rate,conc]
# 변형
#   none    = 유량 제어 끔 · connectionTimeout 30000ms(지금 동작)
#   timeout = 유량 제어 끔 · connectionTimeout 2500ms(포기선만)
#   rate    = 토큰 버킷 33/s · burst 33 · 2500ms
#   conc    = 동시 처리 32 · 2500ms
# 결과 라벨: <접두어><장면>-<변형> (예: flowA-conc) · 표는 loadtest/results/<라벨>-report.md
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p loadtest/results

prefix="${1:-flow}"
scenes="${2:-A,B}"
variants="${3:-none,timeout,rate,conc}"

for scene in $(echo "$scenes" | tr ',' ' '); do
  for v in $(echo "$variants" | tr ',' ' '); do
    case "$v" in
      none) env_args=(FLOW_MODE=off HIKARI_CONNECTION_TIMEOUT=30000) ;;
      timeout) env_args=(FLOW_MODE=off HIKARI_CONNECTION_TIMEOUT=2500) ;;
      rate) env_args=(FLOW_MODE=rate FLOW_RATE=33 FLOW_BURST=33 HIKARI_CONNECTION_TIMEOUT=2500) ;;
      conc) env_args=(FLOW_MODE=concurrency FLOW_MAX_CONCURRENT=32 HIKARI_CONNECTION_TIMEOUT=2500) ;;
      *) echo "모르는 변형: $v" >&2; exit 1 ;;
    esac
    label="${prefix}${scene}-${v}"
    echo "=== $label (${env_args[*]}) $(date -u +%H:%M:%SZ)"
    env "${env_args[@]}" loadtest/scripts/flow-run.sh "$scene" "$label" > "loadtest/results/$label-run.txt" 2>&1 \
      || echo "[$label] flow-run.sh 실패(exit $?) · loadtest/results/$label-run.txt"
    { head -3 "loadtest/results/$label-report.md" 2> /dev/null || true; } | tail -1
  done
done
