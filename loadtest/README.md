# 로컬 부하 측정(가입 · 순번 발급)

가입(`POST /gatherings/{id}/cards`)을 앱 3대에 열린 모델로 건다. 두 빌드 변형(`before` · `after`)과 DB 왕복 지연을 바꿔 가며 잰다.
운영 코드(`src/main`)는 측정 때문에 바꾸지 않는다. 재는 도구는 모두 앱 밖에 있다(설정 파일 · 가짜 OAuth 서버 · JVM 에이전트 · k6 · SQL).

```
k6 ──▶ app1 · app2 · app3 ──▶ toxiproxy(지연 주입) ──▶ postgres
              ├──────────────▶ redis(세션 공유)
              ├──────────────▶ fake-kakao(가짜 카카오 OAuth · WireMock)
              └─(TRACING=on)─▶ jaeger(추적)
```

| 구성 | 위치 |
|---|---|
| 스택 | `compose.loadtest.yaml` · `Dockerfile.loadtest`(변형 jar만 복사) |
| 빌드 변형 | `scripts/build-variant.sh before\|after` → `build/<변형>.jar` · `variants/before.patch` |
| 앱 설정(jar 밖) | `config/application-loadtest.properties` → 컨테이너 `/config` · `SPRING_CONFIG_ADDITIONAL_LOCATION` |
| 로그인 | `fake-kakao/mappings`(카카오 인가 · 토큰 · `/v2/user/me` 모양) · 앱의 OAuth2 로그인 흐름을 그대로 탄다 |
| 스키마·시드 | `db-init` 서비스가 `ddl.sql` + `sql/seed.sql`(계정 9,000 · oauth_accounts 9,000 · 팀 1)을 한 번만 적용 |
| 부하 | `k6/join.js` · `scripts/run-k6.sh` |
| 계단 회차 | `scripts/ladder-run.sh`(한 행사에 도착률 계단 · 회차 하나 전 과정) · `scripts/ladder-report.py`(계단별 표) |
| 실패 시험 | `scripts/failure-run.sh`(일정한 부하에서 앱 하나 kill / restart) · `scripts/block-report.py`(잃은 번호 · 겹침 · 실패 요청) |
| 유량 제어 | `scripts/flow-matrix.sh`(변형 4개 x 장면 2개) · `scripts/flow-run.sh`(회차 하나 · 장면 A 계단 / B 용량 하락) · `scripts/flow-report.py`(계단 · 5초 창별 표) |
| 보조 | `scripts/create-gatherings.sh` · `scripts/sample-pg.sh` · `scripts/sample-hikari.sh` · `scripts/sample-docker.sh` · `scripts/measure-rtt.sh` · `scripts/integrity.sh` · `scripts/latency.sh` · `scripts/fetch-otel-agent.sh` · `scripts/lib-cleanup.sh`(회차 스크립트가 끝날 때의 정리) |
| 결과 | `results/`(요약 JSON · 409 로그 · 샘플러 CSV) · `build/` · `tools/`와 함께 git에 올리지 않음 |

명령은 모두 리포 루트에서 실행한다. zsh에서 `GID`는 예약 변수(그룹 id)이므로 행사 id 변수 이름으로 쓰지 않는다.

## 실행 순서

```bash
# 1. 빌드 변형(임시 worktree에서 빌드 · 추적 파일만 들어가므로 비밀 설정이 jar에 없다)
loadtest/scripts/build-variant.sh after     # HEAD + 작업 트리의 추적 파일 변경
loadtest/scripts/build-variant.sh before    # 위 + 순번 획득을 트랜잭션 안으로 되돌린 한 줄

# 2. 스택 기동: postgres · redis · toxiproxy · fake-kakao → db-init(스키마·시드 한 번) → app1~3
VARIANT=after docker compose -f compose.loadtest.yaml up -d --build
for p in 8081 8082 8083; do curl -s localhost:$p/actuator/health; echo; done   # 셋 다 {"status":"UP",...}

# 3. 예열(앱을 띄우거나 바꾼 직후 · 다른 행사 · 낮은 도착률. 아래 '알려진 문제' 참고)
WARMUP=$(loadtest/scripts/create-gatherings.sh 1 warmup)
RATES=10 HOLD=30s GATHERING_IDS=$WARMUP LABEL=warmup loadtest/scripts/run-k6.sh

# 4. 행사 생성: 단계마다 새 행사 하나(번호 상한 9,000 · 카운터를 되돌리지 않음)
GATHERINGS=$(loadtest/scripts/create-gatherings.sh 3 baseline)

# 5. 샘플러(선택): 1초마다 DB 잠금 대기 · 활성 연결 / 앱별 Hikari active · pending · idle(기본 600초 뒤 또는 kill로 멈춤)
loadtest/scripts/sample-pg.sh loadtest/results/baseline-pg.csv &
loadtest/scripts/sample-hikari.sh loadtest/results/baseline-hikari.csv &

# 6. 부하: 단계 3개(도착률 100 · 200 · 400/s) · 단계마다 행사를 9,000까지 채움
RATES=100,200,400 GATHERING_IDS=$GATHERINGS P99_MS=<X> LABEL=baseline loadtest/scripts/run-k6.sh

# 7. 샘플러 정지 · 정합성(+ 409를 받았는데 카드가 없는 계정)
kill %1 %2
loadtest/scripts/integrity.sh "$GATHERINGS" "$(ls -t loadtest/results/baseline-*.409.log | head -1)"

# 8. 내리기(-v: DB 볼륨까지 지움 = 스키마·시드를 처음부터 다시)
docker compose -f compose.loadtest.yaml down -v
```

짧은 스모크(초당 10 · 10초 · 100건 · 로그인 200개만). 위 1 · 2단계로 빌드하고 스택을 띄운 상태에서 실행한다:

```bash
GATHERING=$(loadtest/scripts/create-gatherings.sh 1 smoke)
ACCOUNTS=200 RATES=10 HOLD=10s GATHERING_IDS=$GATHERING LABEL=smoke loadtest/scripts/run-k6.sh
loadtest/scripts/integrity.sh "$GATHERING" "$(ls -t loadtest/results/smoke-*.409.log | head -1)"
```

## 계단 회차(한 행사에 몰릴 때 어디서 무너지나)

```bash
loadtest/scripts/ladder-run.sh <before|after> <DB 지연 ms> <계단 도착률,쉼표> [라벨]
loadtest/scripts/ladder-run.sh after 5 100,150,200,250 ladder-after-5ms
```

1. 스택을 DB 볼륨째 새로 띄운다.
2. 계단 가입 총수만큼 로그인해 세션 파일을 남긴다(`MODE=login`).
3. 지연을 주입하고 실측 왕복을 잰다(`measure-rtt.sh` · `SELECT 1` 200번 · 앱과 같은 toxiproxy 경로).
4. 다른 행사로 예열한다(10/s · 30초).
5. 본 계단을 돈다: 행사 하나 · `ramping-arrival-rate` · 계단마다 `STEP_SECONDS`(10초). 샘플러 셋(pg · hikari · docker)이 함께 돈다.
6. 앱 로그 · 정합성을 모으고 `<라벨>-report.md`(계단별 표)와 `<라벨>-report.json`을 쓴 뒤 스택을 내린다.

- 제약: 계단 가입 총수(도착률 합 x 계단 초) <= 9,000(행사 하나의 번호 칸). 한 행사 안에서 계정은 겹치지 않는다.
- 요청 시간 제한은 `REQ_TIMEOUT`(기본 10s)이다. VU는 `MAX_VUS`(기본 가장 높은 계단 x 1.5)를 처음부터 다 만들어 둔다(`PRE_VUS`).
- 계단별 표의 정의는 `ladder-report.py` 첫머리에 있다. 성공률은 성공 / (보냄 + dropped)이다. 지연은 그 계단에서 시작한 요청 기준이다. 성공 완료/초 · dropped · 샘플러 값은 계단 시간창 기준이다. 판정은 성공률 >= 99% 이고 p99 <= `P99_MS`(기본 1000)이다.
- dropped 원인: 그 시간창 VU 최대가 `MAX_VUS`에 닿았으면 'VU 소진(응답 지연)'이고, 아니면 'VU 여유 있음(k6 쪽)'이다.
- 결과 파일: `<라벨>.json`(k6 요약) · `<라벨>.samples.csv.gz`(요청별 표본) · `<라벨>.409.log`(콘솔 · t0 · 409 계정) · `<라벨>-{pg,hikari,docker}.csv` · `<라벨>-applog.txt` · `<라벨>-integrity.txt` · `<라벨>-rtt.txt` · `<라벨>-drain.txt`(회차 끝에 앱 풀이 비었는지 · 못 비웠으면 보고서에 '미확인'으로 표시) · `<라벨>-report.{md,json}`.

## 실패 시험(구간 임대의 잃은 번호 · 겹침)

```bash
loadtest/scripts/build-variant.sh range    # range.jar(먼저 한 번)
RANGE_SIZE=100 loadtest/scripts/failure-run.sh range 0 60 120 kill app2 40 fail-kill-range100        # 40초에 SIGKILL · 10초 뒤 다시 띄움
RANGE_SIZE=100 loadtest/scripts/failure-run.sh range 0 60 120 restart app2 40 fail-restart-range100  # 40초에 정상 재시작
```

- 행사 하나에 일정한 도착률로 가입을 보내다가, 시작 t0 뒤 지정한 초에 대상 앱을 죽이거나 재시작한다. 사건 시각은 `<라벨>-events.txt`에 남는다.
- `block-report.py`는 카드를 앱 인스턴스별로 나눈다. 가입을 보낸 앱은 k6 규칙((계정 id − 시작 계정 + 1) % 앱 수)으로 정하고, 죽기 전과 뒤는 카드 저장 시각으로 가른다.
- 그다음 N개 블록마다 몇 개를 썼는지 센다. 이렇게 해서 사건으로 잃은 번호, 끝 꼬리, 그 밖의 빈 번호, 두 인스턴스가 함께 쓴 블록(겹침), 진행 중이던 요청과 내려간 동안의 실패를 셈한다.

## 빌드 변형

| 변형 | 내용 |
|---|---|
| `after` | HEAD + 작업 트리의 추적 파일 변경(`git diff HEAD`) · 지금 코드(순번 획득 = 오토커밋 한 문장) |
| `before` | `after` + `variants/before.patch` · `CardService.join`의 순번 획득을 `transactionTemplate.execute { … }` 안으로 되돌림(a7d7497 이전) |
| `flow` | `after` + `variants/flow.patch` · 가입 유량 제어(`CardController.join` 앞 · 서버마다 따로 셈 · `sharev.flow.join.mode` = off(기본) / concurrency / rate) · 실행 때 `FLOW_*`로 정함 · 패치에 시험(`FlowLimiterTest` · `JoinFlowConfigTest` · `CardControllerFlowTest`)도 들어 있음 |
| `range` | `after` + `variants/range.patch` · 순번 구간 임대(`CardJooqAdapter`가 행사별로 N개씩 받아 메모리에서 나눔 · N = 실행 때 `RANGE_SIZE` → `sharev.join-order.range-size` · 기본 1 = 가입마다 DB 한 번) · 패치에 시험(`CardJooqAdapterRangeTest`)도 들어 있음 |

- `build/<변형>.txt`: 기준 SHA · 얹은 diff의 sha256 · (after 밖) 얹은 패치 파일의 sha256(`patch_sha256` · `<변형>.diff`는 `git diff HEAD`라 패치가 새로 만든 파일이 빠진다) · 빌드 시각. 이미지에 `/app/build.txt`로 들어가고, `run-k6.sh`가 결과 JSON의 `meta.build`에 남긴다.
- `build/<변형>.diff`: HEAD에 얹은 변경 전체. 두 변형의 차이는 `diff loadtest/build/after.diff loadtest/build/before.diff`로 본다.
- 빌드는 `bootJar -x test`다. 기존 테스트 일부가 컴파일되지 않고, bootJar가 swagger 문서 때문에 test를 부르기 때문이다. 끝에 jar 안에 `application-prod`·`application-kakao` 설정이 없는지 확인한다.
- 변형 바꾸기: `VARIANT=before docker compose -f compose.loadtest.yaml up -d --build app1 app2 app3`. DB와 세션은 그대로 남는다. 바꾼 뒤에는 예열부터 다시 한다.

## 로그인(가짜 카카오 OAuth)

앱의 OAuth2 로그인 흐름(`SecurityConfig` oauth2Login → `CustomOAuth2UserComponent` → `KakaoUserInfoExtractor` → `OAuthAccountService.login`)을 코드 변경 없이 그대로 탄다. 카카오 대신 `fake-kakao`(WireMock)를 부를 뿐이다.

| 단계 | 요청 | 가짜 응답 |
|---|---|---|
| 1 | k6 → 앱 `GET /oauth2/authorization/kakao` | 앱이 인가 요청을 세션(Redis)에 두고 302 → `fake-kakao/oauth/authorize?...` |
| 2 | k6 → `fake-kakao/oauth/authorize?...&login_hint=000000042` | 302 → 앱 `redirect_uri?code=lt-000000042&state=…` |
| 3 | k6 → 앱 `/login/oauth2/code/kakao` | 앱이 `POST /oauth/token`(→ `access_token=lt-000000042`) · `GET /v2/user/me`(→ `id=3000000042` · `kakao_account.email` · `profile.nickname`)를 불러 로그인 성공 · 200 + 세션 쿠키 |

- 시드는 `oauth_accounts(KAKAO, '3' + 9자리 번호) → account_id = 번호`다. 그래서 로그인은 새 계정을 만들지 않고 handle이 있는(VERIFIED) 시드 계정을 찾는다.
- id를 `3000000000 + 번호`로 둔 이유: 실제 카카오 id처럼 Long 범위라 세션 직렬화 경로(RedisConfig의 Long 허용)가 실제와 같다.
- k6 `setup()`이 계정마다 이 세 단계를 거쳐 세션 쿠키를 받는다. 9,000명이면 수십 초가 걸린다.
- 가입은 로그인한 앱의 다음 앱으로 보낸다. 그래서 모든 가입이 다른 앱에서 만든 세션으로 들어간다(공유 Redis 확인 겸 라운드로빈).

## k6 환경변수(`k6/join.js`)

| 이름 | 기본값 | 뜻 |
|---|---|---|
| `RATES` | `10` | 단계별 도착률(초당 가입 수) · 쉼표로 여러 단계 |
| `GATHERING_IDS` | (필수) | 단계별 행사 id · `RATES`와 개수가 같아야 함 |
| `HOLD` | 행사를 상한까지 채우는 시간 | 단계마다 목표 도착률을 유지하는 시간(`10s` · `2m`) |
| `RAMP` | `0s` | 0에서 목표 도착률까지 올리는 시간 |
| `GAP` | `10s` | 단계 사이 쉼(앞 단계 마무리 대기 = gracefulStop) |
| `P99_MS` | `1000`(임시) | 단계별 p99 기준값 X(ms) |
| `ACCOUNTS` | `9000` | 로그인할 계정 수 = 단계당 최대 가입 수 |
| `ACCOUNT_ID_START` | `1` | 첫 계정 id(시드가 1..9000을 만든다) |
| `BASE_URLS` | `http://app1:8080,http://app2:8080,http://app3:8080` | 대상 앱 · 앱 1·2대 회차는 여기서 줄이고, 쓰지 않는 앱은 `docker compose -f compose.loadtest.yaml stop app3`로 내려 CPU를 비운다 |
| `PRE_VUS` · `MAX_VUS` | 도착률 x 0.5 · 그 4배 | 미리 만들 VU · 최대 VU |
| `LABEL` · `RUN_ID` | `join` · `<LABEL>-<UTC 시각>` | 결과 파일 이름 |
| `STEPS` · `STEP_SECONDS` | (없음) · `10s` | 계단 모드: 행사 하나(`GATHERING_IDS` 하나)에 도착률 계단 · 요청마다 `step` 태그 |
| `WINDOW_SECONDS` | `0s` | 계단 모드에서 요청마다 시작 시각 기준 시간창 태그(`win`)를 붙인다 · 계단 하나를 5초 창으로 나눠 볼 때(장면 B) |
| `REQ_TIMEOUT` | `60s` | 가입 요청 시간 제한(k6 시간 초과 = status 0 · error_code 1050) |
| `MODE` · `SESSIONS_FILE` | `join` · (없음) | `MODE=login`이면 로그인만 하고 `<RUN_ID>.sessions.json`을 남긴다 · 가입 회차는 `SESSIONS_FILE=/results/…`로 읽는다(SharedArray · 로그인 때와 `ACCOUNT_ID_START`가 다르면 실행을 거부) |

- 처리량 정의: 단계마다 `dropped_iterations` 0 · 가입 실패 0 · p99 < X를 모두 지킨 최대 도착률. 단계별 판정은 요약의 `[ok]` / `[FAIL]`과 JSON의 `thresholds`로 본다. k6 종료 코드 99는 기준을 하나라도 못 지켰다는 뜻이다(결과 파일은 남는다).
- 결과 `loadtest/results/<RUN_ID>.json`의 `meta`에는 변형 · 빌드 · 풀 크기 · DB 지연 · 앱 CPU · 계측 상태 · 단계(도착률 · 행사 · 유지 시간)가 들어간다. 이 값은 `run-k6.sh`가 app1 컨테이너와 toxiproxy에서 읽는다.

## 유량 제어(flow 변형)

가입 앞에 서버마다 따로 세는 유량 제어를 두고, 같은 빌드(`flow`)에서 설정만 바꿔 비교한다.

```bash
loadtest/scripts/build-variant.sh flow
loadtest/scripts/flow-matrix.sh                    # 장면 A · B x 변형 none · timeout · rate · conc (회차마다 한 번)
FLOW_MODE=concurrency FLOW_MAX_CONCURRENT=32 HIKARI_CONNECTION_TIMEOUT=2500 loadtest/scripts/flow-run.sh B flowB-conc   # 회차 하나
```

| 변형 | 앱 설정(compose 환경변수 → `config/application-loadtest.properties`) |
|---|---|
| `none` | `FLOW_MODE=off` · `HIKARI_CONNECTION_TIMEOUT=30000`(Hikari 기본값 · 지금 동작) |
| `timeout` | `FLOW_MODE=off` · `HIKARI_CONNECTION_TIMEOUT=2500`(포기선만) |
| `rate` | `FLOW_MODE=rate` · `FLOW_RATE=33` · `FLOW_BURST=33` · 2500 |
| `conc` | `FLOW_MODE=concurrency` · `FLOW_MAX_CONCURRENT=32` · 2500 |

- 자리가 없으면 기다리지 않고 바로 429(`JOIN_BUSY`)다. k6는 429를 오류가 아닌 '거절'(`join_rejected`)로 따로 센다.
- 장면 A: 행사 하나 · 계단 30 · 60 · 100 · 120 · 140 · 170 · 200/s(계단마다 10초 · 합 8,200건 <= 9,000).
- 장면 B: 행사 하나 · 100/s 60초 · t0 + 20초에 toxiproxy 지연 20 → 45ms(이미 있는 toxic 값만 바꿈) · 20초 뒤 20ms로 되돌림. 바꾼 시각(API 호출 전후) · 읽어 본 값은 `<라벨>-events.txt`, 45ms 실측 왕복은 회차 뒤에 따로 잰 `<라벨>-rtt-drop.txt`.
- 표 정의(성공만의 지연 · 거절 p99 · 새 판정 · 이전 판정)는 `flow-report.py` 첫머리에 있다.
- 앱이 실제로 읽은 설정은 `<라벨>-setup.txt`(기동 로그 `join flow limiter: …`)에, 연결 대기 포기선이 실제로 몇 ms였는지는 `<라벨>-conn-timeout-values.txt`(Hikari 메시지의 `timed out after Nms`)에 남는다.

## 겹침 확인(앱 밖)

시험에서는 계정마다 행사에 한 번만 가입한다. 그래서 409가 나오면 '이미 가입'일 수 없다. 순번 겹침(UNIQUE `uk_cards_gatherings_join_order` 위반을 앱이 `JOIN_ALREADY`로 바꾼 것)으로 의심한다.

1. k6가 409를 `join_409`로 따로 센다. 기준은 0이다.
2. 409를 받은 계정마다 `join_409 gathering=… account=…` 한 줄을 `results/<RUN_ID>.409.log`에 남긴다(`--console-output`).
3. `integrity.sh <행사> <409 로그>`가 그 계정의 카드 유무를 본다(`sql/conflict-check.sql`). `got_409_without_card`가 겹침 수다.

정합성 표(`sql/integrity.sql`):

| 열 | 뜻 |
|---|---|
| `cards` | 가입 성공 수 |
| `max_join_order` | 가장 큰 번호 |
| `gaps` | 최대 번호 + 1 − 카드 수 = 0..최대 사이 빈 번호 |
| `issued` | 발급된 번호 수 |
| `issued_without_card` | 발급됐지만 카드가 없는 번호 |

## 계측(앱 밖 · 기본은 끔)

```bash
loadtest/scripts/fetch-otel-agent.sh    # OpenTelemetry Java 에이전트 2.24.0 → loadtest/tools/(한 번)
VARIANT=after TRACING=on OTEL_SAMPLING=1.0 COMPOSE_PROFILES=tracing docker compose -f compose.loadtest.yaml up -d
# UI: http://127.0.0.1:16686 · 서비스 sharev · 연산 "POST /gatherings/{gatheringId}/cards"
# 끄기: TRACING 없이 다시 up(변수를 비워야 꺼진다 · TRACING=off도 값이 있으므로 켜진다)
VARIANT=after docker compose -f compose.loadtest.yaml up -d app1 app2 app3
COMPOSE_PROFILES=tracing docker compose -f compose.loadtest.yaml stop jaeger
```

- `TRACING`이 비어 있지 않으면 `JAVA_TOOL_OPTIONS`에 `-javaagent:/otel/opentelemetry-javaagent.jar`가 붙는다. 앱 3대 모두, 변형과 무관하게 똑같이 붙는다.
- 샘플링은 `OTEL_SAMPLING`(parentbased_traceidratio · 기본 1.0)으로 정한다.
- 에이전트는 측정을 바꾼다. 처리량 회차는 끈 채로 돌리고, 켠 회차는 '어디서 시간이 드는지' 볼 때만 쓴다. 결과 JSON `meta.tracing`에 켜짐 여부와 샘플링이 남는다.
- 설정만으로 보는 지표: `/actuator/metrics/http.server.requests` · `/actuator/metrics/hikaricp.connections.pending` · `/actuator/metrics/hikaricp.connections.acquire`(앱별 · 127.0.0.1:8081~8083).

## DB 왕복 지연 주입(toxiproxy)

```bash
loadtest/scripts/latency.sh 0    # 지연 없음
loadtest/scripts/latency.sh 5    # 왕복마다 +5ms
loadtest/scripts/latency.sh 20   # 왕복마다 +20ms
```

스크립트가 하는 일(toxiproxy API · `127.0.0.1:8474`):

```bash
curl -X DELETE localhost:8474/proxies/postgres/toxics/latency
curl -X POST localhost:8474/proxies/postgres/toxics -H 'Content-Type: application/json' \
  -d '{"name":"latency","type":"latency","stream":"downstream","attributes":{"latency":5,"jitter":0}}'
```

지연은 postgres에서 앱으로 가는 방향에 붙는다. 그래서 문장 하나의 왕복이 그만큼 길어진다. 이미 열린 풀 연결에도 바로 걸린다. 샘플러와 `db-init`은 toxiproxy를 거치지 않는다.

## 알려진 문제: 앱당 동시 가입이 풀 크기에 이르면 30초 교착(수정 전 코드)

수정 전(a7d7497) 두 변형 모두에서 재현된다(2026-11-20 · 2026-11-23 · 콜드 스타트 직후 50/s · 결과 `results/prefix-*`). 앱마다 Hikari 연결 10개가 전부 빌려진 채 DB에서는 idle이었다. 빌린 스레드가 연결을 하나 더 기다리다 `connectionTimeout`(30초) 뒤 500으로 끝났다.

- 연결을 빌린 위치(설정만으로 켠 Hikari 누수 감지 `SPRING_DATASOURCE_HIKARI_LEAK_DETECTION_THRESHOLD=5000`로 확인): `CardService.validateJoinTarget`(`CardService.kt:70`) → `CardRepository.existsByGatheringIdAndAccountId`.
- 이 선언형 조회는 트랜잭션 없이 돈다(추적에서도 뒤에 `Transaction.commit`이 없다). `join`의 `NOT_SUPPORTED` 범위 안이라 이 조회의 EntityManager가 join 끝까지 연결을 쥔다.
- 그 상태에서 다음 단계가 연결을 하나 더 원한다. after는 오토커밋 발급(jOOQ), before는 발급 트랜잭션, 둘 다 저장 트랜잭션이다. 동시 요청이 풀 크기 이상이면 모두가 연결 하나씩을 쥐고 하나를 더 기다린다.
- 측정에 주는 영향: 도착률을 올리면 '잠금 시간'보다 먼저 이 교착 절벽(30초 단위 정지)을 만날 수 있다. 결과를 읽을 때 `hikaricp.connections.pending`과 앱 로그의 `Connection is not available`를 함께 본다.
- 예열은 낮은 도착률(10/s)로 한다. 콜드 스타트에서는 지연이 길어 동시 요청이 쉽게 쌓인다.
- 작업 트리의 수정(저장소 인터페이스 `@Transactional(readOnly = true)` · `JpaConfig`의 동기화 `SYNCHRONIZATION_ON_ACTUAL_TRANSACTION`)을 얹은 같은 시나리오 결과는 `results/fixed-*`다.

## 한계

- 앱 3대 · DB · Redis · fake-kakao · k6가 노트북 한 대(Docker VM)의 CPU를 나눠 쓴다. 절대 처리량은 용량이 아니다. 같은 조건에서 변형끼리 비교할 때만 쓴다. 회차마다 `docker stats`로 k6와 DB가 상한에 붙었는지 본다.
- setup의 세션 쿠키 목록(9,000개 ≈ 0.5MB)은 VU마다 복사된다.
- `/actuator/**`는 기존 SecurityConfig에서 permitAll이다. 로컬에서는 포트를 127.0.0.1에만 연다.
