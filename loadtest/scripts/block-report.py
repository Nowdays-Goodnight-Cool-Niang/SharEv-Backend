"""실패 시험(failure-run.sh) 하나의 잃은 번호 · 겹침 · 실패 요청을 센다.

    python3 -I loadtest/scripts/block-report.py loadtest/results <라벨>

읽는 것: <라벨>-events.txt(t0 · 사건 시각) · <라벨>-cards.csv(카운터 마지막 번호 · 카드 순번 · 계정) · <라벨>-cards-time.csv(카드 저장 시각)
        <라벨>.json(k6 요약 · N · 앱 주소) · <라벨>.samples.csv.gz(요청별 표본) · <라벨>-drain.txt(연결 비움 확인)

정의
- 카드를 처리한 앱 = k6 규칙((계정 id - 시작 계정 + 1) % 앱 수 → BASE_URLS 순서) · 사건 대상 앱은 새 인스턴스를 띄운 시각(start_ms) 전 저장 = 옛 인스턴스, 뒤 = 새 인스턴스
  (사건 시각 event_ms는 명령 직전에 찍으므로 실제로 죽기까지 옛 인스턴스가 조금 더 저장할 수 있다 · 새 인스턴스는 start_ms 전에 저장할 수 없다)
- 구간(블록) = 순번 // N(모든 받아 오기가 N개이고 0부터 정렬됨) · 블록마다 그 블록을 쓴 인스턴스는 하나여야 한다(겹침 검사)
- 잃은 번호(사건) = 옛 인스턴스 블록에서 쓰지 않은 번호 · 끝 꼬리 = 살아 있는 인스턴스 마지막 블록에서 쓰지 않은 번호
- 진행 중 실패 = 사건 전에 시작해 사건 뒤에 끝난 실패 요청 · 내려간 동안 실패 = 사건 뒤 시작한 실패 요청
  (k6는 name 태그를 주면 url 칸에도 이름을 적어 요청별 앱을 알 수 없다. 한계 아래 부하라 실패는 대상 앱에서만 난다고 보고 실패만 센다)
"""
import csv
import gzip
import json
import os
import sys
from collections import defaultdict

R, LABEL = sys.argv[1], sys.argv[2]
path = lambda suffix: f"{R}/{LABEL}{suffix}"

events = dict(line.strip().split("=", 1) for line in open(path("-events.txt")) if "=" in line)
event_ms, target = int(events["event_ms"]), events["target"]
split_ms = int(events.get("start_ms", event_ms))
summary = json.load(open(path(".json")))
meta = summary["meta"]
N = int(meta.get("rangeSize") or 1)
ACCOUNT_ID_START = int(meta.get("accountIdStart") or 1)
apps = [u.split("//")[1].split(":")[0] for u in meta["baseUrls"]]

last, cards = None, []
for kind, a, b in csv.reader(open(path("-cards.csv"))):
    if kind == "last":
        last = int(a)
    else:
        cards.append((int(a), int(b)))
saved_at = {int(o): int(t) for o, t in csv.reader(open(path("-cards-time.csv")))}

def instance(order, account):
    app = apps[(account - ACCOUNT_ID_START + 1) % len(apps)]
    if app != target:
        return app
    return f"{app}(옛)" if saved_at[order] < split_ms else f"{app}(새)"

blocks = defaultdict(lambda: {"used": 0, "instances": set()})
for order, account in cards:
    b = blocks[order // N]
    b["used"] += 1
    b["instances"].add(instance(order, account))

issued = last + 1
fetched_blocks = -(-issued // N)
shared = [k for k, b in blocks.items() if len(b["instances"]) > 1]
empty_blocks = [k for k in range(fetched_blocks) if k not in blocks]
per_instance = defaultdict(list)
for k, b in blocks.items():
    per_instance[next(iter(b["instances"]))].append(k)

lost_event, tails, other_unused = 0, {}, 0
for inst, ks in per_instance.items():
    ks.sort()  # 한 인스턴스가 받는 블록 번호는 늘 커진다(저장 순서는 뒤바뀔 수 있음) → 끝 = 가장 높은 번호
    unused = [min(N, issued - k * N) - blocks[k]["used"] for k in ks]
    if inst.endswith("(옛)"):
        lost_event += sum(unused)
    else:
        tails[inst] = unused[-1]
        other_unused += sum(unused[:-1])

inflight = defaultdict(int)
downtime = defaultdict(int)
with gzip.open(path(".samples.csv.gz"), "rt", newline="") as f:
    for row in csv.DictReader(f):
        if row["metric_name"] != "http_req_duration" or row.get("name") != "join" or row.get("status") == "201":
            continue
        end = float(row["timestamp"])
        start = end - float(row["metric_value"])
        status = row.get("status") or ""
        key = f"status {status or '?'} {row.get('error_code') or ''}".strip()
        if start < event_ms <= end:
            inflight[key] += 1
        elif start >= event_ms:
            downtime[key] += 1

drain = dict(kv.split("=", 1) for kv in (open(path("-drain.txt")).read() if os.path.exists(path("-drain.txt")) else "").split())
drain_line = "연결 비움(앱 풀 active+pending = 0): " + (
    "기록 없음" if not drain else "확인" if drain["drained"] == "1" else
    f"**미확인** · 마지막 busy {drain['busy']} · unknown {drain['unknown']}(1 = 조회 실패 있음) · 남은 요청이 있을 수 있어 확정된 측정값이 아니다")
unused_total = issued - len(cards)
out = [
    f"## {LABEL}",
    "",
    f"변형 {meta['variant']} · N {N} · 사건 {events['action']} {target} · t0+{(event_ms - int(events['t0_ms'])) / 1000:.1f}s · "
    f"다시 뜨기까지 {(int(events.get('up_ms', event_ms)) - event_ms) / 1000:.1f}s",
    drain_line,
    "",
    "| 항목 | 값 |",
    "|---|---|",
    f"| 발급 수(카운터 마지막 + 1) | {issued} |",
    f"| 카드 수 | {len(cards)} |",
    f"| 쓰지 않은 번호(발급 - 카드) | {unused_total} |",
    f"| 받아 온 블록 수 · 카드 없는 블록 | {fetched_blocks} · {len(empty_blocks)} |",
    f"| 두 인스턴스가 함께 쓴 블록(겹침) | {len(shared)} |",
    f"| 같은 순번 카드(UNIQUE) | {len(cards) - len({o for o, _ in cards})} |",
    f"| 사건으로 잃은 번호(옛 {target} 블록의 빈 번호) | {lost_event} (기준 N-1 = {N - 1}) |",
    f"| 끝 꼬리(인스턴스별) | {', '.join(f'{k} {v}' for k, v in sorted(tails.items()))} |",
    f"| 그 밖의 빈 번호(마지막이 아닌 블록) | {other_unused} |",
    f"| 진행 중 실패(사건 전 시작 · 뒤 끝남) | {dict(inflight) or '{}'} |",
    f"| 사건 뒤 시작해 실패한 요청 | {dict(downtime) or '{}'} |",
]
print("\n".join(out))
