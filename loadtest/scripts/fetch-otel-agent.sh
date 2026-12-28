#!/usr/bin/env bash
# OpenTelemetry Java 에이전트를 loadtest/tools/에 받는다(git에는 올리지 않음). 이미 있으면 건너뛴다.
#   loadtest/scripts/fetch-otel-agent.sh
set -euo pipefail
cd "$(dirname "$0")/../.."

version="${OTEL_AGENT_VERSION:-2.24.0}"
target="loadtest/tools/opentelemetry-javaagent.jar"

mkdir -p loadtest/tools
if [ ! -s "$target" ]; then
  curl -fsSL -o "$target" \
    "https://github.com/open-telemetry/opentelemetry-java-instrumentation/releases/download/v${version}/opentelemetry-javaagent.jar"
fi

echo "$target (v${version}) sha256=$(shasum -a 256 "$target" | cut -d' ' -f1)"
unzip -p "$target" META-INF/MANIFEST.MF | grep -i 'Implementation-Version' || true
