#!/usr/bin/env bash
# 앱 → postgres 왕복마다 지연을 더한다(toxiproxy latency toxic · 응답 방향).
#   loadtest/scripts/latency.sh <ms>   # 0이면 지연을 뺀다
set -euo pipefail

ms="${1:?지연(ms)을 넘겨 주세요: 0 | 5 | 20 ...}"
api="${TOXIPROXY_API:-http://127.0.0.1:8474}"

# 404 = 걸린 지연이 없음(정상). 프록시 자체가 없는 404는 마지막 조회에서 걸린다.
code="$(curl -sS -o /dev/null -w '%{http_code}' -X DELETE "${api}/proxies/postgres/toxics/latency")"
case "$code" in
  2?? | 404) ;;
  *) echo "지연을 풀지 못했습니다: HTTP $code" >&2; exit 1 ;;
esac

if [ "$ms" -gt 0 ]; then
  curl -fsS -o /dev/null -X POST "${api}/proxies/postgres/toxics" \
    -H 'Content-Type: application/json' \
    -d "{\"name\":\"latency\",\"type\":\"latency\",\"stream\":\"downstream\",\"attributes\":{\"latency\":${ms},\"jitter\":0}}"
fi

toxics="$(curl -fsS "${api}/proxies/postgres/toxics")"
echo "toxics: $toxics"
