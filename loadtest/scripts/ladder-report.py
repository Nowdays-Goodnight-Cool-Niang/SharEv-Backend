"""계단 회차 하나를 계단별 표로 낸다(ladder-run.sh가 끝에 부른다).

    python3 -I loadtest/scripts/ladder-report.py loadtest/results <라벨>

읽는 것: <라벨>.json(k6 요약 · meta.ladder) · <라벨>.samples.csv.gz(k6 요청별 표본) · <라벨>.409.log(t0 · 409 계정)
        <라벨>-pg.csv · -hikari.csv · -docker.csv · -applog.txt · -integrity.txt · -rtt.txt · -drain.txt
쓰는 것: 표준 출력(마크다운) · <라벨>-report.json(계단별 수치 전체)

계단별 정의
- 계획 = 도착률 x 계단 초 · 보냄/성공/오류/지연 = 그 계단 안에서 '시작한' 가입 요청(k6 step 태그) 기준
- 성공률 = 성공 / (보냄 + dropped) = k6가 그 계단에 실제로 예정한 수 대비(보내지 못한 dropped도 실패로 셈)
- 성공 완료/초 = 그 계단 시간창 안에 '끝난' 201 수 / 계단 초(서버가 실제로 처리한 양)
- dropped · VU · CPU · Hikari · pg 잠금 대기 · 앱 로그 = 계단 시간창(t0 + i*T ~ t0 + (i+1)*T) 기준
- 판정 = 성공률 >= 99% 이고 p99 <= P99_MS · 한계 = 판정을 통과한 계단 중 가장 높은 도착률
"""
import csv
import gzip
import json
import math
import os
import re
import sys
from datetime import datetime, timezone

R, LABEL = sys.argv[1], sys.argv[2]


def path(suffix):
    return f"{R}/{LABEL}{suffix}"


def epoch_ms(text):
    text = text.strip().replace("Z", "+00:00")
    if "." in text:  # 나노초까지 오는 docker 로그 시각은 마이크로초로 자른다
        head, tail = text.split(".", 1)
        frac = re.match(r"\d+", tail).group(0)
        text = f"{head}.{frac[:6]}{tail[len(frac):]}"
    return datetime.fromisoformat(text).astimezone(timezone.utc).timestamp() * 1000


def percentile(values, q):
    if not values:
        return None
    values = sorted(values)
    k = (len(values) - 1) * q
    lo, hi = math.floor(k), math.ceil(k)
    return values[lo] + (values[hi] - values[lo]) * (k - lo)


summary = json.load(open(path(".json")))
meta = summary["meta"]
ladder = meta["ladder"]
steps, T = ladder["steps"], ladder["stepSeconds"]
p99_limit = meta["p99Ms"]
n = len(steps)

t0 = None
for line in open(path(".409.log"), errors="replace"):
    m = re.search(r"ladder_start t0=(\d+)", line)
    if m:
        t0 = int(m.group(1))
        break


def window(ts_ms):
    """시간창 번호(0..n-1) · 앞이면 -1 · 뒤면 n."""
    i = math.floor((ts_ms - t0) / (T * 1000))
    return -1 if i < 0 else (n if i >= n else i)


S = [
    dict(rate=r, planned=r * T, sent=0, ok=0, c409=0, c5xx=0, k6_timeout=0, conn_error=0, other=0, durations=[],
         ok_completed=0, dropped=0, vus_max=0, k6_cpu=0.0, pg_cpu=0.0, app_cpu=0.0, toxiproxy_cpu=0.0,
         hikari={}, lock_counter=[], lock_all=[], pg_active=[], app_conn_timeout=0)
    for r in steps
]
after = dict(ok_completed=0)

with gzip.open(path(".samples.csv.gz"), "rt", newline="") as f:
    for row in csv.DictReader(f):
        metric = row["metric_name"]
        ts = float(row["timestamp"])
        if metric == "http_req_duration" and row.get("name") == "join":
            tags = dict(kv.split("=", 1) for kv in (row.get("extra_tags") or "").split("&") if "=" in kv)
            if "step" not in tags:
                continue
            s = S[int(tags["step"])]
            status = row.get("status") or ""
            s["sent"] += 1
            s["durations"].append(float(row["metric_value"]))
            if status == "201":
                s["ok"] += 1
                w = window(ts)
                if 0 <= w < n:
                    S[w]["ok_completed"] += 1
                elif w == n:
                    after["ok_completed"] += 1
            elif status == "409":
                s["c409"] += 1
            elif status.startswith("5"):
                s["c5xx"] += 1
            elif status == "0" and row.get("error_code") == "1050":
                s["k6_timeout"] += 1
            elif status == "0":
                s["conn_error"] += 1
            else:
                s["other"] += 1
        elif metric in ("dropped_iterations", "vus"):
            w = window(ts)
            if 0 <= w < n:
                if metric == "dropped_iterations":
                    S[w]["dropped"] += int(float(row["metric_value"]))
                else:
                    S[w]["vus_max"] = max(S[w]["vus_max"], int(float(row["metric_value"])))

for row in csv.DictReader(open(path("-pg.csv"))):
    w = window(epoch_ms(row["ts"]))
    if 0 <= w < n:
        S[w]["lock_counter"].append(int(row.get("lock_wait_counter") or 0))
        S[w]["lock_all"].append(int(row["lock_wait"]))
        S[w]["pg_active"].append(int(row["active"]))

for row in csv.DictReader(open(path("-hikari.csv"))):
    w = window(epoch_ms(row["ts"]))
    if 0 <= w < n:
        h = S[w]["hikari"].setdefault(row["app"], [0, 0])
        h[0] = max(h[0], float(row["active"] or 0))
        h[1] = max(h[1], float(row["pending"] or 0))

for row in csv.DictReader(open(path("-docker.csv"))):
    w = window(epoch_ms(row["ts"]))
    if not (0 <= w < n):
        continue
    name, cpu = row["container"], float(row["cpu_pct"] or 0)
    key = "k6_cpu" if "-k6-run-" in name else "pg_cpu" if "postgres" in name else "toxiproxy_cpu" if "toxiproxy" in name else "app_cpu" if "-app" in name else None
    if key:
        S[w][key] = max(S[w][key], cpu)

for line in open(path("-applog.txt"), errors="replace"):
    # 요청 하나가 연결을 못 받아 실패하면 원인 줄 하나가 남는다(앞은 docker가 붙인 시각)
    m = re.match(r"^(\S+) java\.sql\.SQLTransientConnectionException", line)
    if m:
        w = window(epoch_ms(m.group(1)))
        if 0 <= w < n:
            S[w]["app_conn_timeout"] += 1

max_vus = ladder["maxVUs"]
rows, limit, first_fail = [], None, None
for i, s in enumerate(S):
    p = {q: percentile(s["durations"], v) for q, v in (("p50", 0.5), ("p95", 0.95), ("p99", 0.99))}
    scheduled = s["sent"] + s["dropped"]
    success = s["ok"] / scheduled if scheduled else 0
    passed = success >= 0.99 and p["p99"] is not None and p["p99"] <= p99_limit
    if passed:
        limit = s["rate"] if limit is None else max(limit, s["rate"])
    elif first_fail is None:
        first_fail = s["rate"]
    dropped_cause = "-" if s["dropped"] == 0 else ("VU 소진(응답 지연)" if s["vus_max"] >= max_vus else "VU 여유 있음(k6 쪽)")
    rows.append(dict(
        step=i, rate=s["rate"], planned=s["planned"], sent=s["sent"], ok=s["ok"], success_rate=round(success, 4),
        ok_completed_per_s=round(s["ok_completed"] / T, 1), p50=p["p50"], p95=p["p95"], p99=p["p99"],
        c409=s["c409"], c5xx=s["c5xx"], k6_timeout=s["k6_timeout"], conn_error=s["conn_error"], other=s["other"],
        dropped=s["dropped"], dropped_cause=dropped_cause, vus_max=s["vus_max"], app_conn_timeout_log=s["app_conn_timeout"],
        hikari={k: s["hikari"][k] for k in sorted(s["hikari"])},
        lock_counter_max=max(s["lock_counter"], default=0),
        lock_counter_mean=round(sum(s["lock_counter"]) / len(s["lock_counter"]), 2) if s["lock_counter"] else 0,
        lock_all_max=max(s["lock_all"], default=0), pg_active_max=max(s["pg_active"], default=0),
        k6_cpu_max=s["k6_cpu"], pg_cpu_max=s["pg_cpu"], app_cpu_max=s["app_cpu"], toxiproxy_cpu_max=s["toxiproxy_cpu"],
        passed=passed,
    ))

integrity = open(path("-integrity.txt")).read()
rtt = open(path("-rtt.txt")).read().strip()
drain = dict(kv.split("=", 1) for kv in (open(path("-drain.txt")).read() if os.path.exists(path("-drain.txt")) else "").split())
drain_line = "연결 비움(앱 풀 active+pending = 0): " + (
    "기록 없음" if not drain else "확인" if drain["drained"] == "1" else
    f"**미확인** · 마지막 busy {drain['busy']} · unknown {drain['unknown']}(1 = 조회 실패 있음) · 남은 요청이 있을 수 있어 확정된 측정값이 아니다")
fmt = lambda v: "-" if v is None else f"{v:.0f}" if v >= 100 else f"{v:.1f}"

out = [f"## {LABEL}", "",
       f"변형 {meta['variant']} · N {meta.get('rangeSize')} · DB 지연 {meta['dbLatencyMs']}ms · 실측 {rtt} · 풀 {meta['poolSize']} · 앱 CPU {meta['appCpus']} · "
       f"계단 {T}s · 요청 제한 {meta['reqTimeout']} · VU {ladder['preAllocatedVUs']}/{max_vus} · 빌드 {meta['build']}",
       drain_line, "",
       "| 계단 | 도착률 | 계획 | 보냄 | 성공률 | 성공 완료/초 | p50 | p95 | p99 (ms) | 409 | 5xx | k6 시간초과 | 연결오류 | dropped(원인) | VU 최대 | 앱 로그 연결대기 시간초과 | Hikari active/pending 최대(8081·8082·8083) | 카운터 잠금 대기 최대/평균 | Lock 대기 전체 최대 | pg active 최대 | CPU% 최대 k6/pg/앱/toxiproxy | 판정 |",
       "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
for r in rows:
    hk = " · ".join(f"{int(a)}/{int(b)}" for a, b in r["hikari"].values()) or "-"
    out.append(
        f"| {r['step']} | {r['rate']} | {r['planned']} | {r['sent']} | {r['success_rate'] * 100:.2f}% | {r['ok_completed_per_s']} | "
        f"{fmt(r['p50'])} | {fmt(r['p95'])} | {fmt(r['p99'])} | {r['c409']} | {r['c5xx']} | {r['k6_timeout']} | {r['conn_error']} | "
        f"{r['dropped']} ({r['dropped_cause']}) | {r['vus_max']} | {r['app_conn_timeout_log']} | {hk} | "
        f"{r['lock_counter_max']}/{r['lock_counter_mean']} | {r['lock_all_max']} | {r['pg_active_max']} | "
        f"{r['k6_cpu_max']:.0f}/{r['pg_cpu_max']:.0f}/{r['app_cpu_max']:.0f}/{r['toxiproxy_cpu_max']:.0f} | {'통과' if r['passed'] else '실패'} |")
out += ["", f"한계(성공률 >= 99% · p99 <= {p99_limit}ms를 지킨 가장 높은 도착률) = {limit} · 처음 실패한 계단 = {first_fail} · "
            f"마지막 계단 뒤에 끝난 성공 = {after['ok_completed']}", "", "정합성:", "```", integrity.strip(), "```"]
print("\n".join(out))

json.dump(dict(label=LABEL, meta=meta, rtt=rtt, t0=t0, steps=rows, limit=limit, first_fail=first_fail,
               ok_completed_after_last_step=after["ok_completed"], integrity=integrity, drain=drain),
          open(path("-report.json"), "w"), ensure_ascii=False, indent=2)
