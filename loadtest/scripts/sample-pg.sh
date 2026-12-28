#!/usr/bin/env bash
# 1초마다 pg_stat_activity를 CSV로 남긴다(앱이 연 연결만 · 샘플러 자신은 뺌).
#   loadtest/scripts/sample-pg.sh <출력 CSV> [초=600]
#   lock_wait   = 잠금을 기다리는 연결(wait_event_type = 'Lock')
#   active      = 쿼리를 실행 중인 연결
#   idle_in_tx  = 트랜잭션을 연 채 쉬고 있는 연결(tx 방식에서 행 잠금을 쥔 채 왕복을 기다리는 구간)
#   total       = 앱이 연 연결 수
#   lock_wait_counter = 그중 순번 카운터(join_order_sequences) 문장을 실행하며 잠금을 기다리는 연결
# 회차와 함께 돌리려면 뒤에 &를 붙인다. 초가 지나거나 kill(TERM·INT)을 받으면 멈춘다.
set -uo pipefail
cd "$(dirname "$0")/../.."

out="${1:?출력 CSV 경로를 넘겨 주세요}"
seconds="${2:-600}"
app_name="sharev-sampler"
compose=(docker compose -f compose.loadtest.yaml)

sql="SELECT to_char(clock_timestamp() AT TIME ZONE 'UTC', 'YYYY-MM-DD\"T\"HH24:MI:SS.MS\"Z\"'),
       COUNT(*) FILTER (WHERE wait_event_type = 'Lock'),
       COUNT(*) FILTER (WHERE state = 'active'),
       COUNT(*) FILTER (WHERE state = 'idle in transaction'),
       COUNT(*),
       COUNT(*) FILTER (WHERE wait_event_type = 'Lock' AND query ILIKE '%join_order_sequences%')
FROM pg_stat_activity
WHERE datname = 'share_me'
  AND backend_type = 'client backend'
  AND application_name <> '${app_name}'"

# 멈출 때 컨테이너 안의 샘플러 세션을 끊는다(남은 세션이 다음 회차에 섞이지 않게).
stop() {
  "${compose[@]}" exec -T postgres psql -U postgres -d share_me -Atq \
    -c "SELECT pg_terminate_backend(pid) FROM pg_stat_activity WHERE application_name = '${app_name}'" \
    > /dev/null 2>&1 || true
}
trap stop INT TERM

echo "ts,lock_wait,active,idle_in_tx,total,lock_wait_counter" > "$out"
# 쿼리와 \watch를 한 입력으로 넘긴다(연결 하나로 1초마다 다시 실행).
printf '%s \\watch i=1 c=%s\n' "$sql" "$seconds" \
  | "${compose[@]}" exec -T -e PGAPPNAME="$app_name" postgres psql -U postgres -d share_me -At -F, 2> /dev/null \
  | grep --line-buffered -v '^$' >> "$out" &

wait $! || true
wait || true
