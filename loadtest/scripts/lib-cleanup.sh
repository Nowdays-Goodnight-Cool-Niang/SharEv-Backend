# 회차 스크립트(failure-run · flow-run · ladder-run)가 스택을 띄우기 직전에 source로 읽는다(부르는 쪽의 compose 배열을 씀).
# 스크립트가 어떻게 끝나든(중간 실패 · Ctrl-C 포함) 남은 백그라운드 작업을 멈추고, KEEP_STACK이 비어 있으면 지연을 풀고 스택을 내린다.
# 부르는 쪽은 맨 끝에서 finished=1을 둔다: bash 3.2는 trap이 있으면 set -u 오류를 종료 코드 0으로 끝내므로, 끝까지 못 갔으면 1로 바꾼다.
finished=""
cleanup() {
  local status=$? pids k6_containers
  pids="$(jobs -pr)"
  if [ -n "$pids" ]; then
    kill $pids 2> /dev/null || true
    wait 2> /dev/null || true
  fi
  # k6는 compose run 컨테이너라 run-k6.sh만 멈추면 부하가 계속 나간다.
  k6_containers="$(docker ps -q --filter label=com.docker.compose.project=sharev-loadtest --filter label=com.docker.compose.service=k6 2> /dev/null || true)"
  if [ -n "$k6_containers" ]; then
    docker rm -f $k6_containers > /dev/null 2>&1 || true
  fi
  if [ -z "${KEEP_STACK:-}" ]; then
    loadtest/scripts/latency.sh 0 > /dev/null 2>&1 || true
    "${compose[@]}" --profile tools --profile tracing down -v > /dev/null 2>&1 || true
  fi
  if [ -z "$finished" ] && [ "$status" -eq 0 ]; then
    exit 1
  fi
}
trap cleanup EXIT
# Ctrl-C는 정리한 뒤 SIGINT로 죽어야 부른 쪽(flow-matrix)도 다음 회차로 넘어가지 않고 멈춘다.
trap 'finished=1; trap - INT; kill -INT $$' INT
