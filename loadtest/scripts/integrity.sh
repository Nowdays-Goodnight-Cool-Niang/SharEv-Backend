#!/usr/bin/env bash
# 회차 끝 정합성: 행사별 카드 수 · 최대 번호 · 빈 번호 + 409를 받았는데 카드가 없는 계정(= 순번 겹침).
#   loadtest/scripts/integrity.sh <행사 id[,행사 id...]> [loadtest/results/<RUN_ID>.409.log]
set -euo pipefail
cd "$(dirname "$0")/../.."

gids="${1:?행사 id(쉼표로 여러 개)를 넘겨 주세요}"
log="${2:-}"
psql=(docker compose -f compose.loadtest.yaml exec -T postgres psql -U postgres -d share_me -v ON_ERROR_STOP=1 -q)

"${psql[@]}" -v gids="$gids" < loadtest/sql/integrity.sql

if [ -z "$log" ]; then
  echo "(409 로그를 넘기지 않아 겹침 확인은 건너뜀)"
  exit 0
fi

pairs="$( { grep -o 'gathering=[0-9a-f-]* account=[0-9]*' "$log" || true; } \
  | sed -E 's/gathering=([0-9a-f-]*) account=([0-9]*)/\1:\2/' | paste -sd, -)"
echo "409 log: $log"
"${psql[@]}" -v pairs="$pairs" < loadtest/sql/conflict-check.sql
