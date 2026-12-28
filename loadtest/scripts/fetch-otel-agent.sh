#!/usr/bin/env bash
# OpenTelemetry Java 에이전트를 loadtest/tools/에 받는다(git에는 올리지 않음). 요청한 버전의 온전한 파일이 이미 있으면 건너뛴다.
#   loadtest/scripts/fetch-otel-agent.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

version="${OTEL_AGENT_VERSION:-2.24.0}"
target="loadtest/tools/opentelemetry-javaagent.jar"

command -v unzip > /dev/null || { echo "unzip이 필요합니다(받은 jar 확인)" >&2; exit 1; }
mkdir -p loadtest/tools
unzip -tqq "$target" > /dev/null 2>&1 || rm -f "$target" # 깨진 파일은 새로 받지 못해도 남기지 않는다
cached="$(unzip -p "$target" META-INF/MANIFEST.MF 2> /dev/null | tr -d '\r' | sed -n 's/^Implementation-Version: //p' || true)"
if [ "$cached" != "$version" ]; then
  tmp="$target.tmp.$$"
  trap 'rm -f "$tmp"' EXIT
  curl -fsSL -o "$tmp" \
    "https://github.com/open-telemetry/opentelemetry-java-instrumentation/releases/download/v${version}/opentelemetry-javaagent.jar"
  unzip -tqq "$tmp"
  mv "$tmp" "$target"
fi

echo "$target (v${version}) sha256=$(shasum -a 256 "$target" | cut -d' ' -f1)"
unzip -p "$target" META-INF/MANIFEST.MF | grep -i 'Implementation-Version' || true
