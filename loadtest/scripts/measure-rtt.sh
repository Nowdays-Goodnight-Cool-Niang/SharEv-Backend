#!/usr/bin/env bash
# 앱과 같은 길(compose 네트워크 → toxiproxy → postgres)로 SELECT 1 왕복을 재서 최소 · 중앙값 · p90 · 최대(ms)를 출력한다.
#   loadtest/scripts/measure-rtt.sh [횟수=200]
# psql의 \timing(문장 하나 = 왕복 하나)을 쓴다. 지연 주입(latency.sh) 뒤에 부른다.
set -euo pipefail
cd "$(dirname "$0")/../.."

n="${1:-200}"
docker compose -f compose.loadtest.yaml run --rm --no-deps -T -e PGHOST=toxiproxy -e PGPORT=15432 --entrypoint sh db-init -c "
  { echo '\\timing on'; i=0; while [ \$i -lt $n ]; do echo 'SELECT 1;'; i=\$((i+1)); done; } | psql -X -At" 2> /dev/null \
  | { grep -o 'Time: [0-9.]*' || true; } | awk '{print $2}' | sort -n \
  | awk '{a[NR]=$1} END {if (NR == 0) {print "rtt_ms n=0"; exit 1}; p90=int(NR*0.9); if (p90 < 1) p90=1; printf "rtt_ms n=%d min=%.2f p50=%.2f p90=%.2f max=%.2f\n", NR, a[1], a[int((NR+1)*0.5)], a[p90], a[NR]}'
