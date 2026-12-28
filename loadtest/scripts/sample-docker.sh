#!/usr/bin/env bash
# 약 2초마다 측정 스택 컨테이너의 CPU · 메모리를 CSV로 남긴다(k6가 병목인지 · 어디가 CPU 상한에 붙는지 보려고).
#   loadtest/scripts/sample-docker.sh <출력 CSV> [초=600]
# cpu_pct는 docker stats 값(코어 하나 = 100%). 앱 상한 APP_CPUS=1 → 100%, k6 상한 K6_CPUS=2 → 200%.
set -uo pipefail

out="${1:?출력 CSV 경로를 넘겨 주세요}"
seconds="${2:-600}"

echo "ts,container,cpu_pct,mem" > "$out"
end=$(($(date +%s) + seconds))
while [ "$(date +%s)" -lt "$end" ]; do
  ts="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  docker stats --no-stream --format '{{.Name}},{{.CPUPerc}},{{.MemUsage}}' 2> /dev/null \
    | grep '^sharev-loadtest' | sed -e 's/%//' -e "s/^/${ts},/" >> "$out"
done
