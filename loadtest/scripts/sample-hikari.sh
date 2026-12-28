#!/usr/bin/env bash
# 1초마다 앱별 Hikari 풀 상태(/actuator/metrics)를 CSV로 남긴다.
#   loadtest/scripts/sample-hikari.sh <출력 CSV> [초=600]
#   active  = 빌려 간 연결 · pending = 연결을 기다리는 스레드 · idle = 놀고 있는 연결
# 회차와 함께 돌리려면 뒤에 &를 붙인다. 초가 지나거나 kill로 멈춘다.
set -uo pipefail

out="${1:?출력 CSV 경로를 넘겨 주세요}"
seconds="${2:-600}"
ports="${APP_PORTS:-8081 8082 8083}"

value() {
  curl -fsS -m 1 "http://127.0.0.1:$1/actuator/metrics/hikaricp.connections.$2" 2> /dev/null \
    | grep -o '"value":[0-9.]*' | head -1 | cut -d: -f2
}

# 시각은 밀리초까지(앱마다 읽기 직전). 짧은 시간창(5초)으로 나눌 때 다음 창 값이 앞 창에 섞이지 않게 한다.
now_iso() { python3 -I -c 'import datetime as d; print(d.datetime.now(d.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z")'; }

echo "ts,app,active,pending,idle" > "$out"
end=$(($(date +%s) + seconds))
while [ "$(date +%s)" -lt "$end" ]; do
  for port in $ports; do
    ts="$(now_iso)"
    echo "${ts},${port},$(value "$port" active),$(value "$port" pending),$(value "$port" idle)" >> "$out"
  done
  sleep 1
done
