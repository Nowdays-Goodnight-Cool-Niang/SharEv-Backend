#!/bin/sh
# db-init 컨테이너 안에서 돈다(compose.loadtest.yaml). 스키마가 이미 있으면 아무것도 하지 않는다.
set -eu

if [ "$(psql -Atc "SELECT to_regclass('public.cards') IS NOT NULL")" = "t" ]; then
  echo "schema already applied; skip"
  exit 0
fi

# ddl.sql + 시드를 트랜잭션 하나로 적용한다(중간에 실패하면 아무것도 남지 않음).
psql -v ON_ERROR_STOP=1 -v accounts="$ACCOUNTS" -1 -f /loadtest/ddl.sql -f /loadtest/seed.sql
echo "schema and seed applied (accounts=$ACCOUNTS)"
