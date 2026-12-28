"""유량 제어 회차 하나를 계단별(장면 A) · 5초 창별(장면 B) 표로 낸다(flow-run.sh가 끝에 부른다).

    python3 -I loadtest/scripts/flow-report.py loadtest/results <라벨>

읽는 것: <라벨>.json(k6 요약 · meta) · <라벨>.samples.csv.gz(요청별 표본) · <라벨>.409.log(t0)
        <라벨>-hikari.csv · -applog.txt · -integrity.txt · -rtt.txt · -setup.txt · -drain.txt · (B) -events.txt · -rtt-drop.txt
쓰는 것: 표준 출력(마크다운) · <라벨>-report.json

묶음(행)
- 장면 A(meta.windowSeconds = 0): 계단 하나 = 행 하나. 요청은 k6 step 태그(시작 시각 기준)로 묶는다.
- 장면 B(meta.windowSeconds > 0): 시작 뒤 W초 창 하나 = 행 하나(나누어떨어지지 않으면 마지막 창은 남은 길이). 요청은 k6 win 태그(시작 시각 기준)로 묶는다.
- 성공 완료/초 · dropped · Hikari · 앱 로그 연결 시간초과 = 그 시간창(t0 + i*W ~ t0 + (i+1)*W)에 '일어난' 것.
열
- 보냄 = 그 묶음에서 시작한 가입 요청 · 성공 = 201 · 거절 = 429(유량 제어) · 기타 오류 = 409 + 그 밖의 4xx + 5xx + 연결 오류
- k6 시간초과 = status 0 · error_code 1050(REQ_TIMEOUT) · dropped = k6가 VU가 모자라 보내지 못한 반복
- 성공 p50/p95/p99 = 201만 · 거절 p99 = 429만 · 전체 p99 = 모든 요청(이전 판정용)
- 거절 비율 = 거절 / 보냄(실패가 아님)
판정
- 새 판정(유량 제어) = 성공 p99 <= P99_MS · k6 시간초과 0 · 기타 오류 0 (거절은 따로 본다 · dropped는 열로만 보인다)
- 이전 판정 = 성공률(성공 / (보냄 + dropped)) >= 99% · 전체 p99 <= P99_MS (ladder-report.py와 같은 정의)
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


def read(suffix, default=""):
    p = path(suffix)
    return open(p, errors="replace").read() if os.path.exists(p) else default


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
W = meta.get("windowSeconds") or 0
p99_limit = meta["p99Ms"]
scene = "B" if W else "A"
total_ms = round(T * 1000) * len(steps)
if scene == "A":
    G, n, tag = T, len(steps), "step"
    G_ms = round(T * 1000)
    names = [f"{i} · {r}/s" for i, r in enumerate(steps)]
    rates = list(steps)
else:
    G, tag = W, "win"
    G_ms = W * 1000  # 반올림하지 않는다: k6 win 태그 = floor(경과 ms / (W * 1000))와 경계가 같아야 한다
    n = math.floor((total_ms - 1) / G_ms) + 1  # 마지막 ms가 든 창까지(올림과 같고, 오차로 길이 0인 창이 생기지 않는다)
    names = [f"{i * G_ms / 1000:g}-{min((i + 1) * G_ms, total_ms) / 1000:g}s" for i in range(n)]
    rates = [steps[0]] * n
lengths = [min(G_ms, total_ms - i * G_ms) / 1000 for i in range(n)]

t0 = None
for line in open(path(".409.log"), errors="replace"):
    m = re.search(r"ladder_start t0=(\d+)", line)
    if m:
        t0 = int(m.group(1))
        break


def window(ts_ms):
    """시간창 번호(0..n-1) · 앞이면 -1 · 뒤면 n."""
    i = math.floor((ts_ms - t0) / G_ms)
    return -1 if i < 0 else (n if i >= n or ts_ms - t0 >= total_ms else i)


S = [dict(name=names[i], rate=rates[i], sent=0, ok=0, rej=0, c409=0, c4xx=0, c5xx=0, k6_timeout=0, conn_error=0,
          other=0, ok_d=[], rej_d=[], all_d=[], ok_completed=0, dropped=0, vus_max=0, hikari={}, conn_timeout_log=0)
     for i in range(n)]
after = dict(ok_completed=0)

with gzip.open(path(".samples.csv.gz"), "rt", newline="") as f:
    for row in csv.DictReader(f):
        metric = row["metric_name"]
        ts = float(row["timestamp"])
        if metric == "http_req_duration" and row.get("name") == "join":
            tags = dict(kv.split("=", 1) for kv in (row.get("extra_tags") or "").split("&") if "=" in kv)
            if tag not in tags:
                continue
            s = S[min(int(tags[tag]), n - 1)]
            status = row.get("status") or ""
            d = float(row["metric_value"])
            s["sent"] += 1
            s["all_d"].append(d)
            if status == "201":
                s["ok"] += 1
                s["ok_d"].append(d)
                w = window(ts)
                if 0 <= w < n:
                    S[w]["ok_completed"] += 1
                elif w == n:
                    after["ok_completed"] += 1
            elif status == "429":
                s["rej"] += 1
                s["rej_d"].append(d)
            elif status == "409":
                s["c409"] += 1
            elif status.startswith("4"):
                s["c4xx"] += 1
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

for row in csv.DictReader(open(path("-hikari.csv"))):
    w = window(epoch_ms(row["ts"]))
    if 0 <= w < n:
        h = S[w]["hikari"].setdefault(row["app"], [0, 0])
        h[0] = max(h[0], float(row["active"] or 0))
        h[1] = max(h[1], float(row["pending"] or 0))

conn_timeout_total = 0
for line in open(path("-applog.txt"), errors="replace"):
    # 요청 하나가 연결을 못 받아 실패하면 원인 줄 하나가 남는다(앞은 docker가 붙인 시각)
    m = re.match(r"^(\S+) java\.sql\.SQLTransientConnectionException", line)
    if m:
        conn_timeout_total += 1
        w = window(epoch_ms(m.group(1)))
        if 0 <= w < n:
            S[w]["conn_timeout_log"] += 1

rows = []
for s, length in zip(S, lengths):
    errors = s["c409"] + s["c4xx"] + s["c5xx"] + s["conn_error"] + s["other"]
    ok_p = {q: percentile(s["ok_d"], v) for q, v in (("p50", 0.5), ("p95", 0.95), ("p99", 0.99))}
    rej_p99 = percentile(s["rej_d"], 0.99)
    all_p99 = percentile(s["all_d"], 0.99)
    scheduled = s["sent"] + s["dropped"]
    success_rate = s["ok"] / scheduled if scheduled else 0
    new_pass = ok_p["p99"] is not None and ok_p["p99"] <= p99_limit and s["k6_timeout"] == 0 and errors == 0
    old_pass = success_rate >= 0.99 and all_p99 is not None and all_p99 <= p99_limit
    rows.append(dict(
        name=s["name"], rate=s["rate"], sent=s["sent"], ok=s["ok"], rejected=s["rej"],
        rejected_ratio=round(s["rej"] / s["sent"], 4) if s["sent"] else 0,
        other_errors=errors, c409=s["c409"], c4xx=s["c4xx"], c5xx=s["c5xx"], conn_error=s["conn_error"], other=s["other"],
        k6_timeout=s["k6_timeout"], dropped=s["dropped"], vus_max=s["vus_max"],
        ok_p50=ok_p["p50"], ok_p95=ok_p["p95"], ok_p99=ok_p["p99"], rejected_p99=rej_p99, all_p99=all_p99,
        ok_completed_per_s=round(s["ok_completed"] / length, 1), success_rate=round(success_rate, 4),
        hikari={k: s["hikari"][k] for k in sorted(s["hikari"])}, conn_timeout_log=s["conn_timeout_log"],
        new_pass=new_pass, old_pass=old_pass,
    ))

fmt = lambda v: "-" if v is None else f"{v:.0f}" if v >= 100 else f"{v:.1f}"
setup = read("-setup.txt").strip().splitlines()
flow_lines = sorted(set(l for l in setup if l.startswith("join flow limiter")))
events = dict(l.strip().split("=", 1) for l in read("-events.txt").splitlines() if "=" in l)
drain = dict(kv.split("=", 1) for kv in read("-drain.txt").split())
drain_line = "연결 비움(앱 풀 active+pending = 0): " + (
    "기록 없음" if not drain else "확인" if drain["drained"] == "1" else
    f"**미확인** · 마지막 busy {drain['busy']} · unknown {drain['unknown']}(1 = 조회 실패 있음) · 남은 요청이 있을 수 있어 확정된 측정값이 아니다")
timeout_values = " · ".join(l.strip() for l in read("-conn-timeout-values.txt").splitlines()) or "-"

out = [f"## {LABEL} (장면 {scene})", "",
       f"flow {meta.get('flow')} · connectionTimeout {meta.get('hikariConnectionTimeoutMs')}ms · 풀 {meta['poolSize']} · "
       f"앱 CPU {meta['appCpus']} · DB 지연 {meta['dbLatencyMs']}ms · 실측 {read('-rtt.txt').strip()} · "
       f"{'계단' if scene == 'A' else '창'} {G}s · 요청 제한 {meta['reqTimeout']} · VU {ladder['preAllocatedVUs']}/{ladder['maxVUs']}",
       f"빌드 {meta['build']}",
       f"앱 기동 로그: {' | '.join(flow_lines) or '-'}",
       f"앱 로그 연결 시간초과 값: {timeout_values}",
       drain_line]
if scene == "B" and events:
    t0e = int(events["t0_ms"])
    rel = lambda k: f"{(int(events[k]) - t0e) / 1000:.2f}s" if k in events else "-"
    out.append(f"지연 바꿈(t0 기준): 올림 요청 {rel('drop_req_ms')} → 응답 {rel('drop_ack_ms')} · 되돌림 요청 {rel('restore_req_ms')} → 응답 {rel('restore_ack_ms')} · "
               f"toxic 값 전 {events.get('latency_before')} / 중 {events.get('latency_during')} / 뒤 {events.get('latency_after')} ms · "
               f"하락 지연 실측 {read('-rtt-drop.txt').strip() or '-'}")
out += ["",
        "| 행 | 도착률 | 보냄 | 성공 | 거절(429) | 거절 비율 | 기타 오류(409/4xx/5xx/연결) | k6 시간초과 | dropped | 성공 p50 | 성공 p95 | 성공 p99 | 거절 p99 | 전체 p99 (ms) | 성공 완료/초 | Hikari active/pending 최대(8081·8082·8083) | 앱 로그 연결 시간초과 | 새 판정 | 이전 판정(성공률) |",
        "|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|---|"]
for r in rows:
    hk = " · ".join(f"{int(a)}/{int(b)}" for a, b in r["hikari"].values()) or "-"
    out.append(
        f"| {r['name']} | {r['rate']} | {r['sent']} | {r['ok']} | {r['rejected']} | {r['rejected_ratio'] * 100:.1f}% | "
        f"{r['other_errors']} ({r['c409']}/{r['c4xx']}/{r['c5xx']}/{r['conn_error']}) | {r['k6_timeout']} | {r['dropped']} | "
        f"{fmt(r['ok_p50'])} | {fmt(r['ok_p95'])} | {fmt(r['ok_p99'])} | {fmt(r['rejected_p99'])} | {fmt(r['all_p99'])} | "
        f"{r['ok_completed_per_s']} | {hk} | {r['conn_timeout_log']} | {'통과' if r['new_pass'] else '실패'} | "
        f"{'통과' if r['old_pass'] else '실패'}({r['success_rate'] * 100:.1f}%) |")
tot = {k: sum(r[k] for r in rows) for k in ("sent", "ok", "rejected", "other_errors", "k6_timeout", "dropped", "conn_timeout_log")}
out += ["", f"합계: 보냄 {tot['sent']} · 성공 {tot['ok']} · 거절 {tot['rejected']} · 기타 오류 {tot['other_errors']} · "
            f"k6 시간초과 {tot['k6_timeout']} · dropped {tot['dropped']} · 앱 로그 연결 시간초과 {tot['conn_timeout_log']}(전체 {conn_timeout_total}) · "
            f"마지막 행 뒤에 끝난 성공 {after['ok_completed']}",
        "", "정합성:", "```", read("-integrity.txt").strip(), "```"]
print("\n".join(out))

json.dump(dict(label=LABEL, scene=scene, meta=meta, t0=t0, group_seconds=G, rows=rows, totals=tot,
               ok_completed_after_last=after["ok_completed"], conn_timeout_log_total=conn_timeout_total,
               events=events, setup=setup, drain=drain, integrity=read("-integrity.txt")),
          open(path("-report.json"), "w"), ensure_ascii=False, indent=2)
