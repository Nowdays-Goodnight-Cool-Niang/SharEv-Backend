#!/usr/bin/env bash
# 앱 → postgres 왕복마다 지연을 더한다(toxiproxy latency toxic · 응답 방향).
#   loadtest/scripts/latency.sh <ms>   # 0이면 지연을 뺀다
set -euo pipefail

ms="${1:?지연(ms)을 넘겨 주세요: 0 | 5 | 20 ...}"
api="${TOXIPROXY_API:-http://127.0.0.1:8474}"

curl -fsS -o /dev/null -X DELETE "${api}/proxies/postgres/toxics/latency" 2>/dev/null || true

if [ "$ms" -gt 0 ]; then
  curl -fsS -o /dev/null -X POST "${api}/proxies/postgres/toxics" \
    -H 'Content-Type: application/json' \
    -d "{\"name\":\"latency\",\"type\":\"latency\",\"stream\":\"downstream\",\"attributes\":{\"latency\":${ms},\"jitter\":0}}"
fi

echo "toxics: $(curl -fsS "${api}/proxies/postgres/toxics")"
