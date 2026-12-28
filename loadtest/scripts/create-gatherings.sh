#!/usr/bin/env bash
# 행사 N개를 만들고 id를 쉼표로 이어 출력한다(k6 GATHERING_IDS에 그대로 넣는다).
#   loadtest/scripts/create-gatherings.sh [개수=1] [이름=loadtest]
set -euo pipefail
cd "$(dirname "$0")/../.."

count="${1:-1}"
label="${2:-loadtest}"

docker compose -f compose.loadtest.yaml exec -T postgres \
  psql -U postgres -d share_me -v ON_ERROR_STOP=1 -At -q -v count="$count" -v label="$label" \
  < loadtest/sql/create-gatherings.sql \
  | paste -sd, -
