"""
찍는 대시보드의 Explore Loki 링크를 따라가 회차 구간의 로그를 남긴다(lc-infra #57).

#29 가 로그 패널을 지우고 실패와 유실 패널에 Explore Loki 로 가는 데이터 링크를 두었다. 대시보드 화면에는 그 로그가 찍히지 않아
링크가 여는 질의를 회차 구간으로 바꿔 다시 연다. 질의와 링크를 여기 다시 적지 않아 대시보드를 고치면 캡처도 따라간다.
같은 질의를 여러 패널이 나눠 쓰므로 질의마다 한 번만 남기고, 어느 패널의 링크인지는 목록(logs.txt)에 적는다.
링크에 줄의 라벨(${__field.labels.*})이 들어가면 누를 줄이 있어야 질의가 정해진다. 그 패널이 구간에 0 이 아닌 값을 낸 줄마다 채운다.
"""
import json
import re
import urllib.parse

import traces

# 질의마다 글로 남길 줄 수의 상한이다. Explore 의 기본 줄 수와 같다
LINE_LIMIT = 1000
# 판정식 밖의 패널 질의에 남는 Grafana 변수다. 트레이스 고르기(traces.py)와 같은 값으로 채운다
INTERVALS = ("$__rate_interval", "$__interval", "$__range")


def loki_links(node):
    if isinstance(node, dict):
        url = str(node.get("url", ""))
        if "/explore" in url and "loki" in urllib.parse.unquote(url):
            yield node
        for value in node.values():
            yield from loki_links(value)
    elif isinstance(node, list):
        for value in node:
            yield from loki_links(value)


def expr_of(link):
    panes = json.loads(urllib.parse.unquote(link["url"].split("panes=", 1)[1].split("&", 1)[0]))
    return next(iter(panes.values()))["queries"][0]["expr"]


def panel_links(dashboard):
    # 패널마다 그 패널에 걸린 Loki 링크를 돌려준다. 행 패널의 자식까지 본다
    for panel in traces.panels(dashboard):
        if panel.get("type") == "row":
            continue
        own = {k: v for k, v in panel.items() if k not in ("panels",)}
        for link in loki_links(own):
            yield panel, link


def nonzero_rows(grafana, panel, frm, to):
    # 패널의 질의를 회차 구간 전체에서 훑어 한 번이라도 0 이 아닌 값을 낸 줄의 라벨을 돌려준다
    window = f"{max(1, (int(to) - int(frm)) // 1000)}s"
    rows = []
    for target in panel.get("targets", []):
        expr = target.get("expr")
        if not expr:
            continue
        for name in INTERVALS:
            expr = expr.replace(name, traces.RATE_INTERVAL)
        for row in grafana.prometheus(f"max_over_time(({expr})[{window}:{traces.STEP}]) != 0", int(to) / 1000):
            rows.append(row["metric"])
    return rows


def slug(text):
    return re.sub(r"[^A-Za-z0-9._]+", "-", text).strip("-")


def select(grafana, uids, frm, to):
    """
    찍을 질의와 그 질의를 연 패널들, 따라가지 못한 링크를 돌려준다. 질의는 처음 나온 대시보드의 순서를 따른다
    """
    found, skipped = {}, []
    for uid in uids:
        dashboard = grafana.dashboard(uid)
        for panel, link in panel_links(dashboard):
            where = f'{dashboard.get("title", uid)} > {panel.get("title", "-")}'
            template = expr_of(link)
            if not traces.FIELD_LABEL.search(template):
                found.setdefault(template, {"name": uid.removeprefix("lc-"), "panels": []})["panels"].append(where)
                continue
            rows = nonzero_rows(grafana, panel, frm, to)
            filled = 0
            for labels in rows:
                query = traces.fill(template, labels, 0)
                if query is None:
                    continue
                values = [labels[k] for k in traces.FIELD_LABEL.findall(template) if k in labels]
                entry = found.setdefault(query, {"name": "-".join([uid.removeprefix("lc-")] + values), "panels": []})
                entry["panels"].append(f"{where} ({traces.describe(labels, template)})")
                filled += 1
            if not filled:
                skipped.append(f"{where}: 구간에 0 이 아닌 줄이 없어 따라가지 않았다")
    chosen = [{"expr": expr, **entry} for expr, entry in found.items()]
    for n, c in enumerate(chosen, start=1):
        c["file"] = f"logs/{n:02d}-{slug(c['name'])}"
    return chosen, skipped


def loki_lines(grafana, expr, frm, to):
    body = grafana.get("/api/datasources/proxy/uid/loki/loki/api/v1/query_range",
                       {"query": expr, "start": int(frm) * 1_000_000, "end": int(to) * 1_000_000,
                        "limit": LINE_LIMIT, "direction": "forward"})
    return sorted((int(ts), line) for stream in body["data"]["result"] for ts, line in stream["values"])


def write_text(path, chosen_one, lines):
    with open(path, "w", encoding="utf-8") as f:
        cut = f" (상한 {LINE_LIMIT} 줄에서 잘렸다)" if len(lines) >= LINE_LIMIT else ""
        f.write(f"로그 {len(lines)} 줄{cut}. 쿼리 {chosen_one['expr']}\n")
        f.write("이 질의를 여는 패널\n" + "".join(f"  {p}\n" for p in chosen_one["panels"]) + "\n")
        for _, line in lines:
            f.write(line.rstrip("\n") + "\n")


def write_list(path, chosen, skipped):
    with open(path, "w", encoding="utf-8") as f:
        f.write("번호\t파일\t줄 수\t패널\t쿼리\n")
        for n, c in enumerate(chosen, start=1):
            f.write(f'{n}\t{c["file"]}.txt\t{c.get("lines", "-")}\t{" / ".join(c["panels"])}\t{c["expr"]}\n')
        if skipped:
            f.write("\n" + "".join(f"{s}\n" for s in skipped))
