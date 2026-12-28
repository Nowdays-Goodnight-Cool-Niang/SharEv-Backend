// SharE:v 가입(POST /gatherings/{id}/cards) 부하 시험 · 열린 모델(ramping-arrival-rate)
// 실행 방법과 환경변수는 loadtest/README.md. 보통은 loadtest/scripts/run-k6.sh로 부른다.
//
// 모드
// - 단계(RATES): 단계 하나 = 행사 하나에 도착률 R로 가입(단계마다 새 행사 · 단계 사이 쉼).
// - 계단(STEPS): 행사 하나에 도착률을 계단처럼 올린다(계단마다 STEP_SECONDS). 요청마다 계단 번호(step) 태그가 붙는다.
// - 로그인(MODE=login): 계정마다 OAuth 로그인만 하고 세션 쿠키를 <RUN_ID>.sessions.json으로 남긴다.
//   가입 회차는 SESSIONS_FILE로 그 파일을 읽는다(SharedArray라 VU마다 복사하지 않음 · 로그인을 회차마다 다시 하지 않음).
//
// - 반복 하나 = 계정 하나의 가입. 한 행사 안에서 계정이 겹치지 않는다. 그래서 409가 나오면 '이미 가입'일 수 없고
//   순번 겹침(UNIQUE 위반이 JOIN_ALREADY로 바뀐 것)으로 의심한다. 409를 받은 계정은 로그로 남겨 회차 끝 SQL로 확인한다.
// - 로그인은 앱의 진짜 OAuth2 흐름을 탄다(가짜 카카오 = fake-kakao). 가입은 로그인한 앱의 다음 앱으로 보낸다(세션 공유 확인 겸 라운드로빈).
import http from 'k6/http';
import exec from 'k6/execution';
import { SharedArray } from 'k6/data';
import { Counter, Rate } from 'k6/metrics';

const CAPACITY = 9000; // 행사당 번호 상한(ShareCodeConverter CAPACITY)

const MODE = __ENV.MODE || 'join'; // join | login
const BASE_URLS = list(__ENV.BASE_URLS || 'http://app1:8080,http://app2:8080,http://app3:8080');
const RATES = list(__ENV.RATES || '10').map(Number);
const STEPS = list(__ENV.STEPS || '').map(Number);
const STEP_SECONDS = seconds(__ENV.STEP_SECONDS || '10s');
// 계단 모드에서 요청마다 '시작 시각 기준 시간창' 태그(win)를 붙인다(초 · 0이면 붙이지 않음). 계단 하나를 5초 창으로 나눠 볼 때 쓴다.
const WINDOW_SECONDS = seconds(__ENV.WINDOW_SECONDS || '0s');
const GATHERING_IDS = list(__ENV.GATHERING_IDS || '');
const RAMP = seconds(__ENV.RAMP || '0s');
const HOLD = __ENV.HOLD ? seconds(__ENV.HOLD) : null; // 없으면 단계마다 행사를 상한까지 채우는 시간
const GAP = seconds(__ENV.GAP || '10s'); // 단계 사이 쉼 · 계단 끝 마무리 대기(gracefulStop)
const ACCOUNTS = Number(__ENV.ACCOUNTS || CAPACITY);
const ACCOUNT_ID_START = Number(__ENV.ACCOUNT_ID_START || 1);
const LOGIN_BATCH = Number(__ENV.LOGIN_BATCH || 100);
const REQ_TIMEOUT = __ENV.REQ_TIMEOUT || '60s'; // 가입 요청 시간 제한(k6 기본값 60s)
// p99 기준값(ms). 처리량 = dropped 0 · 오류 0 · p99 < X를 지킨 최대 도착률. 기본값은 임시이며 X는 정해서 넘긴다.
const P99_MS = Number(__ENV.P99_MS || 1000);
const RUN_ID = __ENV.RUN_ID || `${__ENV.LABEL || 'join'}-${Date.now()}`;
const RESULTS_DIR = __ENV.RESULTS_DIR || '/results';
const SESSIONS_FILE = __ENV.SESSIONS_FILE || '';

// [쿠키 이름, 계정1 세션, 계정2 세션, ...]
const SHARED = SESSIONS_FILE
  ? new SharedArray('sessions', () => {
      const saved = JSON.parse(open(SESSIONS_FILE));
      // 세션 순서 = 계정 순서라 시작 계정이 다르면 409 로그 · 보고서의 계정이 실제 세션과 어긋난다.
      if (saved.accountIdStart !== ACCOUNT_ID_START) {
        throw new Error(`세션 파일의 시작 계정(${saved.accountIdStart})과 ACCOUNT_ID_START(${ACCOUNT_ID_START})가 다릅니다: ${SESSIONS_FILE}`);
      }
      return [saved.cookieName].concat(saved.sessions);
    })
  : null;

const LIMIT = Math.min(ACCOUNTS, CAPACITY, SHARED ? SHARED.length - 1 : CAPACITY);
const LADDER = MODE === 'join' && STEPS.length > 0;

let STAGES = [];
if (MODE === 'join' && LADDER) {
  if (GATHERING_IDS.length !== 1) {
    throw new Error(`계단 모드는 행사 하나만 씁니다(GATHERING_IDS ${GATHERING_IDS.length}개)`);
  }
  const total = STEPS.reduce((sum, rate) => sum + rate * STEP_SECONDS, 0);
  if (total > LIMIT) {
    throw new Error(`계단 가입 총수 ${total}건이 상한 ${LIMIT}을 넘습니다(행사당 9,000 · 로그인 계정 수)`);
  }
} else if (MODE === 'join') {
  if (GATHERING_IDS.length !== RATES.length) {
    throw new Error(`GATHERING_IDS(${GATHERING_IDS.length}개)와 RATES(${RATES.length}개)의 개수가 같아야 합니다(단계마다 새 행사)`);
  }
  STAGES = RATES.map((rate, i) => {
    const rampIterations = (rate * RAMP) / 2;
    const hold = HOLD !== null ? HOLD : Math.floor((LIMIT - rampIterations) / rate);
    const expected = Math.ceil(rampIterations + rate * hold);
    if (hold <= 0 || expected > LIMIT) {
      throw new Error(`단계 ${i + 1}: 예상 가입 ${expected}건이 상한 ${LIMIT}을 넘거나 유지 시간이 0입니다(RATE=${rate}, RAMP=${RAMP}s, HOLD=${hold}s)`);
    }
    return { name: `stage_${i + 1}`, rate, gatheringId: GATHERING_IDS[i], hold, expected };
  });
}

const GATHERING_BY_STAGE = Object.fromEntries(STAGES.map((s) => [s.name, s.gatheringId]));
const LADDER_MAX_VUS = Number(__ENV.MAX_VUS || Math.max(100, Math.ceil(Math.max(0, ...STEPS) * 1.5)));
const LADDER_PRE_VUS = Number(__ENV.PRE_VUS || LADDER_MAX_VUS);

const joinOk = new Rate('join_ok');
const join409 = new Counter('join_409');
const joinOtherError = new Counter('join_other_error');
// 429 = 유량 제어가 바로 돌려보낸 요청(flow 변형). 실패도 오류도 아닌 '거절'로 따로 센다.
const joinRejected = new Counter('join_rejected');
const joinSkipped = new Counter('join_skipped_over_limit');

export const options = {
  setupTimeout: __ENV.SETUP_TIMEOUT || '10m',
  summaryTrendStats: ['avg', 'min', 'med', 'p(90)', 'p(95)', 'p(99)', 'max'],
  scenarios: scenarios(),
  thresholds: thresholds(),
};

function scenarios() {
  if (MODE === 'login') {
    return { login: { executor: 'shared-iterations', vus: 1, iterations: 1, exec: 'noop' } };
  }
  if (LADDER) {
    // 계단: 도착률을 0초 만에 다음 값으로 바꾸고 STEP_SECONDS 동안 유지한다.
    const stages = [];
    STEPS.forEach((rate, i) => {
      if (i > 0) stages.push({ target: rate, duration: '0s' });
      stages.push({ target: rate, duration: `${STEP_SECONDS}s` });
    });
    return {
      ladder: {
        executor: 'ramping-arrival-rate',
        startRate: STEPS[0],
        timeUnit: '1s',
        stages,
        preAllocatedVUs: LADDER_PRE_VUS,
        maxVUs: LADDER_MAX_VUS,
        gracefulStop: `${GAP}s`,
      },
    };
  }
  const result = {};
  let start = 0;
  for (const stage of STAGES) {
    const vus = Math.max(10, Math.ceil(stage.rate * 0.5));
    result[stage.name] = {
      executor: 'ramping-arrival-rate',
      startTime: `${start}s`,
      startRate: RAMP > 0 ? 0 : stage.rate,
      timeUnit: '1s',
      stages: [
        ...(RAMP > 0 ? [{ target: stage.rate, duration: `${RAMP}s` }] : []),
        { target: stage.rate, duration: `${stage.hold}s` },
      ],
      preAllocatedVUs: Number(__ENV.PRE_VUS || vus),
      maxVUs: Number(__ENV.MAX_VUS || vus * 4),
      gracefulStop: `${GAP}s`,
    };
    start += RAMP + stage.hold + GAP;
  }
  return result;
}

function thresholds() {
  if (MODE === 'login') return {};
  const result = {
    join_409: ['count==0'],
    join_skipped_over_limit: ['count==0'],
  };
  if (LADDER) {
    result['dropped_iterations{scenario:ladder}'] = ['count>=0']; // 보고용(계단별 판정은 ladder-report.py)
    STEPS.forEach((rate, i) => {
      result[`http_req_duration{name:join,step:${i}}`] = [`p(99)<${P99_MS}`];
      result[`http_reqs{name:join,step:${i}}`] = ['count>=0'];
      result[`join_ok{step:${i}}`] = ['rate>=0.99'];
    });
    return result;
  }
  for (const stage of STAGES) {
    result[`http_req_duration{scenario:${stage.name},name:join}`] = [`p(99)<${P99_MS}`];
    result[`http_reqs{scenario:${stage.name},name:join}`] = ['count>=0']; // 단계별 건수 보고용
    result[`dropped_iterations{scenario:${stage.name}}`] = ['count==0'];
    result[`join_ok{scenario:${stage.name}}`] = ['rate==1'];
  }
  return result;
}

// 계정마다 앱의 OAuth2 로그인을 끝까지 탄다:
//   1) 앱 /oauth2/authorization/kakao → 302(가짜 카카오 인가 주소 · 인가 요청은 세션 = Redis에 저장)
//   2) 가짜 카카오 /oauth/authorize?...&login_hint=<9자리 번호> → 302(앱 콜백 · code)
//   3) 앱 /login/oauth2/code/kakao → 앱이 토큰·사용자 정보를 가짜 카카오에서 받아 로그인 성공(200 · 세션 쿠키)
// 계정마다 쿠키 통을 따로 쓰고, 끝난 세션 쿠키를 계정 순서대로 넘긴다. SESSIONS_FILE이 있으면 로그인하지 않는다.
export function setup() {
  if (SHARED && MODE === 'join') {
    return { cookieName: SHARED[0] };
  }

  const sessions = [];
  let cookieName = null;

  for (let start = 0; start < LIMIT; start += LOGIN_BATCH) {
    const users = [];
    for (let i = start; i < Math.min(start + LOGIN_BATCH, LIMIT); i++) {
      users.push({ accountId: ACCOUNT_ID_START + i, app: BASE_URLS[i % BASE_URLS.length], jar: new http.CookieJar() });
    }

    const params = (user, name) => ({ jar: user.jar, redirects: 0, tags: { name } });
    const location = (res, user, step) => {
      if (res.status !== 302 || !res.headers.Location) {
        throw new Error(`로그인 ${step} 실패: account=${user.accountId} status=${res.status} body=${res.body}`);
      }
      return res.headers.Location;
    };

    const started = http.batch(users.map((u) => ['GET', `${u.app}/oauth2/authorization/kakao`, null, params(u, 'login_start')]));
    const authorized = http.batch(users.map((u, k) => {
      const hint = String(u.accountId).padStart(9, '0');
      return ['GET', `${location(started[k], u, 'start')}&login_hint=${hint}`, null, params(u, 'login_authorize')];
    }));
    const finished = http.batch(users.map((u, k) => ['GET', location(authorized[k], u, 'authorize'), null, params(u, 'login_callback')]));

    finished.forEach((res, k) => {
      const user = users[k];
      const cookies = user.jar.cookiesForURL(user.app);
      const names = Object.keys(cookies);
      if (res.status !== 200 || names.length !== 1 || jsonBody(res).id !== user.accountId) {
        throw new Error(`로그인 콜백 실패: account=${user.accountId} status=${res.status} cookies=${names} body=${res.body}`);
      }
      cookieName = names[0];
      sessions.push(cookies[cookieName][0]);
    });
  }

  return { cookieName, accountIdStart: ACCOUNT_ID_START, sessions };
}

export function noop() {}

export default function (data) {
  const index = exec.scenario.iterationInTest;
  if (index >= LIMIT) {
    joinSkipped.add(1);
    return;
  }

  let gatheringId = GATHERING_BY_STAGE[exec.scenario.name];
  let stepTags = {};
  if (LADDER) {
    if (index === 0) {
      console.log(`ladder_start t0=${exec.scenario.startTime}`);
    }
    const elapsed = Date.now() - exec.scenario.startTime;
    const step = Math.min(STEPS.length - 1, Math.floor(elapsed / (STEP_SECONDS * 1000)));
    stepTags = { step: String(step) };
    if (WINDOW_SECONDS > 0) {
      stepTags.win = String(Math.floor(elapsed / (WINDOW_SECONDS * 1000)));
    }
    gatheringId = GATHERING_IDS[0];
  }

  const session = SHARED ? SHARED[index + 1] : data.sessions[index];
  // 로그인한 앱(index % n)의 다음 앱으로 보낸다: 모든 가입이 다른 앱에서 만든 세션으로 들어간다.
  const app = BASE_URLS[(index + 1) % BASE_URLS.length];
  const res = http.post(`${app}/gatherings/${gatheringId}/cards`, null, {
    cookies: { [data.cookieName]: { value: session, replace: true } },
    tags: { name: 'join', ...stepTags },
    timeout: REQ_TIMEOUT,
    responseCallback: http.expectedStatuses(201, 429),
  });

  const ok = res.status === 201;
  joinOk.add(ok, stepTags);
  if (ok) {
    return;
  }

  const code = jsonBody(res).code || 'none';
  if (res.status === 429) {
    joinRejected.add(1, { code, ...stepTags });
    return;
  }
  if (res.status === 409) {
    join409.add(1, { code, ...stepTags });
    // run-k6.sh가 --console-output으로 받아 두고 integrity.sh가 카드 유무를 확인한다.
    console.log(`join_409 gathering=${gatheringId} account=${ACCOUNT_ID_START + index} code=${code} step=${stepTags.step || '-'}`);
  } else {
    joinOtherError.add(1, { status: String(res.status), code, ...stepTags });
  }
}

export function handleSummary(data) {
  if (MODE === 'login') {
    const saved = data.setup_data || { cookieName: null, sessions: [] };
    return {
      stdout: `\n[${RUN_ID}] logged in ${saved.sessions.length} accounts (cookie=${saved.cookieName})\n`,
      [`${RESULTS_DIR}/${RUN_ID}.sessions.json`]: JSON.stringify(saved),
    };
  }

  const meta = {
    runId: RUN_ID,
    finishedAt: new Date().toISOString(),
    baseUrls: BASE_URLS,
    p99Ms: P99_MS,
    rampSeconds: RAMP,
    gapSeconds: GAP,
    accounts: LIMIT,
    accountIdStart: ACCOUNT_ID_START,
    reqTimeout: REQ_TIMEOUT,
    stages: STAGES,
    ladder: LADDER
      ? { steps: STEPS, stepSeconds: STEP_SECONDS, gatheringId: GATHERING_IDS[0], preAllocatedVUs: LADDER_PRE_VUS, maxVUs: LADDER_MAX_VUS }
      : null,
    // run-k6.sh가 앱 컨테이너·toxiproxy에서 읽어 넘기는 회차 기록(없으면 null)
    variant: __ENV.VARIANT || null,
    build: __ENV.BUILD_INFO || null,
    poolSize: __ENV.POOL_SIZE || null,
    rangeSize: __ENV.RANGE_SIZE || null,
    flow: __ENV.FLOW_INFO || null,
    hikariConnectionTimeoutMs: __ENV.HIKARI_CONNECTION_TIMEOUT || null,
    windowSeconds: WINDOW_SECONDS,
    dbLatencyMs: __ENV.DB_LATENCY_MS || null,
    appCpus: __ENV.APP_CPUS || null,
    tracing: __ENV.TRACING_STATE || null,
  };
  const { setup_data: _sessions, ...result } = data; // 세션 쿠키 목록은 결과 파일에 남기지 않는다

  return {
    stdout: brief(meta, result),
    [`${RESULTS_DIR}/${RUN_ID}.json`]: JSON.stringify({ meta, ...result }, null, 2),
  };
}

function brief(meta, data) {
  const metric = (name) => data.metrics[name];
  const value = (name, key) => (metric(name) ? metric(name).values[key] : 0);
  const passed = (name) => {
    const m = metric(name);
    if (!m || !m.thresholds) return '-';
    return Object.values(m.thresholds).every((t) => t.ok) ? 'ok' : 'FAIL';
  };

  const lines = [
    `\n[${meta.runId}] variant=${meta.variant} pool=${meta.poolSize} dbLatencyMs=${meta.dbLatencyMs} tracing=${meta.tracing}`,
  ];
  if (meta.ladder) {
    meta.ladder.steps.forEach((rate, i) => {
      const duration = `http_req_duration{name:join,step:${i}}`;
      const ok = `join_ok{step:${i}}`;
      lines.push(
        `step_${i} rate=${rate}/s | sent=${value(`http_reqs{name:join,step:${i}}`, 'count')}` +
          ` ok=${(value(ok, 'rate') * 100).toFixed(2)}% [${passed(ok)}]` +
          ` p50=${value(duration, 'med').toFixed(1)}ms p95=${value(duration, 'p(95)').toFixed(1)}ms` +
          ` p99=${value(duration, 'p(99)').toFixed(1)}ms [${passed(duration)} < ${meta.p99Ms}ms]`,
      );
    });
    lines.push(`dropped=${value('dropped_iterations{scenario:ladder}', 'count')} (계단별 나눔은 ladder-report.py)`);
  }
  for (const stage of meta.stages) {
    const duration = `http_req_duration{scenario:${stage.name},name:join}`;
    const reqs = `http_reqs{scenario:${stage.name},name:join}`;
    const dropped = `dropped_iterations{scenario:${stage.name}}`;
    const ok = `join_ok{scenario:${stage.name}}`;
    const count = value(reqs, 'count');
    lines.push(
      `${stage.name} rate=${stage.rate}/s gathering=${stage.gatheringId}` +
        ` | sent=${count} (${(count / (meta.rampSeconds + stage.hold)).toFixed(1)}/s)` +
        ` ok=${(value(ok, 'rate') * 100).toFixed(2)}% [${passed(ok)}]` +
        ` dropped=${value(dropped, 'count')} [${passed(dropped)}]` +
        ` p50=${value(duration, 'med').toFixed(1)}ms p95=${value(duration, 'p(95)').toFixed(1)}ms` +
        ` p99=${value(duration, 'p(99)').toFixed(1)}ms [${passed(duration)} < ${meta.p99Ms}ms]`,
    );
  }
  lines.push(
    `join_409=${value('join_409', 'count')} [${passed('join_409')}] join_rejected_429=${value('join_rejected', 'count')}` +
      ` join_other_error=${value('join_other_error', 'count')}` +
      ` skipped_over_limit=${value('join_skipped_over_limit', 'count')}`,
  );
  return `${lines.join('\n')}\n`;
}

function jsonBody(res) {
  try {
    return JSON.parse(res.body) || {};
  } catch (e) {
    return {};
  }
}

function list(value) {
  return value.split(',').map((s) => s.trim()).filter((s) => s.length > 0);
}

function seconds(value) {
  const match = /^(\d+(?:\.\d+)?)(ms|s|m)?$/.exec(String(value).trim());
  if (!match) {
    throw new Error(`시간 형식이 아닙니다: ${value} (예: 10s, 2m)`);
  }
  const n = Number(match[1]);
  return match[2] === 'm' ? n * 60 : match[2] === 'ms' ? n / 1000 : n;
}
