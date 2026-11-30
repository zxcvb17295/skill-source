#!/usr/bin/env python3
"""Redmine 工作回顧：收集我碰過的單、套用分類規則、算出統計、產生本機圖表頁。

只用標準函式庫。環境變數：
  REDMINE_URL        例如 https://redmine.example.com（不要結尾斜線也行）
  REDMINE_API_KEY    Redmine「我的帳戶」右側的 API 存取金鑰
  REDMINE_INSECURE   設成 1 時不驗證 HTTPS 憑證（公司自簽憑證才用）
  REDMINE_REVIEW_DIR 資料夾，預設 ~/.redmine-review

子指令：
  collect [--refresh]          抓單並存快取（增量：updated_on 沒變的單不重抓）
  digest [--project 名稱] [--limit N]
                               沒給 --project：列每個專案的年度單量與工時
                               給了：列該專案每張單一行，供判斷領域與技能
  unmatched [--limit N]        列出 taxonomy.json 分不到領域的單（先列主做、工時多的）
  stats                        套用 taxonomy.json，寫出 stats.json 並印摘要
  chart [--out 路徑]           產生本機圖表頁（單一 HTML，不連外網）
"""
import argparse
import concurrent.futures as cf
import json
import os
import re
import ssl
import sys
import urllib.error
import urllib.parse
import urllib.request
from collections import Counter, defaultdict
from datetime import datetime, timezone
from pathlib import Path

for s in (sys.stdout, sys.stderr):
    try:
        s.reconfigure(encoding="utf-8")
    except Exception:
        pass

HERE = Path(__file__).resolve().parent
DIR = Path(os.environ.get("REDMINE_REVIEW_DIR") or Path.home() / ".redmine-review")
CACHE = DIR / "issues.json"
TAXO = DIR / "taxonomy.json"
STATS = DIR / "stats.json"
DESC_MAX, NOTE_MAX = 600, 400


def die(msg):
    print(f"錯誤：{msg}", file=sys.stderr)
    sys.exit(2)


# ---------- HTTP ----------

def api(path, params=None):
    base = (os.environ.get("REDMINE_URL") or "").rstrip("/")
    key = os.environ.get("REDMINE_API_KEY") or ""
    if not base or not key:
        die("沒設定 REDMINE_URL 或 REDMINE_API_KEY。Windows 用 "
            "`setx REDMINE_URL https://...` 與 `setx REDMINE_API_KEY <金鑰>`，重開終端機後再跑。")
    url = f"{base}{path}"
    if params:
        url += "?" + urllib.parse.urlencode(params)
    req = urllib.request.Request(url, headers={"X-Redmine-API-Key": key, "Accept": "application/json"})
    ctx = ssl._create_unverified_context() if os.environ.get("REDMINE_INSECURE") == "1" else None
    for attempt in range(3):
        try:
            with urllib.request.urlopen(req, timeout=60, context=ctx) as r:
                return json.load(r)
        except urllib.error.HTTPError as e:
            if e.code == 401:
                die("401：API key 錯誤，或 Redmine 管理員沒開「啟用 REST web service」。")
            if e.code in (403, 404):
                return None
            if attempt == 2:
                die(f"{e.code} {path}")
        except urllib.error.URLError as e:
            if "CERTIFICATE_VERIFY_FAILED" in str(e):
                die("HTTPS 憑證驗證失敗。公司自簽憑證時設 REDMINE_INSECURE=1。")
            if attempt == 2:
                die(f"連不上 {base}：{e.reason}")


def paged(path, key, params):
    out, offset = [], 0
    while True:
        page = api(path, {**params, "limit": 100, "offset": offset}) or {}
        items = page.get(key, [])
        out += items
        offset += len(items)
        if not items or offset >= page.get("total_count", 0):
            return out, page.get("total_count", 0)


# ---------- collect ----------

def collect(args):
    DIR.mkdir(parents=True, exist_ok=True)
    me = (api("/users/current.json") or {}).get("user") or die("讀不到 /users/current.json")
    my_id = me["id"]
    cache = json.loads(CACHE.read_text("utf-8")) if CACHE.exists() and not args.refresh else {}
    issues = cache.get("issues", {})
    print(f"我是 {me.get('lastname', '')}{me.get('firstname', '')}（id {my_id}），快取已有 {len(issues)} 張", file=sys.stderr)

    found = {}  # id -> updated_on（列表查詢才有）
    # Redmine 會默默忽略不認得的篩選、回傳全部單，用總數比對偵測
    all_total = (api("/issues.json", {"status_id": "*", "limit": 1}) or {}).get("total_count", 0)
    for flt in ("assigned_to_id", "author_id", "updated_by"):
        rows, total = paged("/issues.json", "issues", {"status_id": "*", flt: "me"})
        if flt == "updated_by" and total and total == all_total:
            print("注意：這台 Redmine 不支援 updated_by 篩選（回傳了全部單），略過；改由工時與 journals 補。", file=sys.stderr)
            continue
        for r in rows:
            found[r["id"]] = r.get("updated_on")
        print(f"{flt}=me：{total} 張", file=sys.stderr)

    entries, _ = paged("/time_entries.json", "time_entries", {"user_id": "me"})
    time_by_issue = defaultdict(lambda: {"hours": 0.0, "first": None, "last": None, "activities": Counter()})
    loose = defaultdict(float)  # 沒掛單的工時，依專案
    for t in entries:
        iid = (t.get("issue") or {}).get("id")
        if not iid:
            loose[t["project"]["name"]] += t.get("hours") or 0
            continue
        rec = time_by_issue[iid]
        rec["hours"] += t.get("hours") or 0
        d = t.get("spent_on")
        rec["first"] = min(filter(None, [rec["first"], d]))
        rec["last"] = max(filter(None, [rec["last"], d]))
        rec["activities"][(t.get("activity") or {}).get("name", "")] += t.get("hours") or 0
        found.setdefault(iid, None)
    print(f"工時紀錄：{len(entries)} 筆，掛在 {len(time_by_issue)} 張單", file=sys.stderr)
    unknown = [i for i, upd in found.items() if upd is None]
    for k in range(0, len(unknown), 100):  # 只從工時找到的單，批次查 updated_on 才能用快取
        ids = ",".join(map(str, unknown[k:k + 100]))
        for r in (api("/issues.json", {"status_id": "*", "issue_id": ids, "limit": 100}) or {}).get("issues", []):
            found[r["id"]] = r.get("updated_on")

    todo = [i for i, upd in found.items()
            if str(i) not in issues or upd is None or issues[str(i)].get("updated_on") != upd]
    print(f"要抓明細：{len(todo)} 張（其餘沿用快取）", file=sys.stderr)

    def fetch(iid):
        return iid, (api(f"/issues/{iid}.json", {"include": "journals"}) or {}).get("issue")

    done = 0
    with cf.ThreadPoolExecutor(max_workers=8) as ex:
        for iid, full in ex.map(fetch, todo):
            done += 1
            if done % 200 == 0:
                print(f"  {done}/{len(todo)}", file=sys.stderr)
            if full:
                issues[str(iid)] = slim(full, my_id)
            else:
                issues.pop(str(iid), None)

    for iid, rec in time_by_issue.items():
        if str(iid) in issues:
            issues[str(iid)]["time"] = {**rec, "activities": dict(rec["activities"])}
    for iss in issues.values():
        iss["roles"] = roles(iss, my_id)
        iss["year"] = activity_year(iss)

    CACHE.write_text(json.dumps({
        "me": {"id": my_id, "login": me.get("login"), "name": f"{me.get('lastname', '')}{me.get('firstname', '')}"},
        "base": os.environ.get("REDMINE_URL", "").rstrip("/"),
        "collected_at": datetime.now(timezone.utc).isoformat(timespec="seconds"),
        "loose_hours": dict(loose),
        "issues": issues,
    }, ensure_ascii=False), "utf-8")
    main = sum(1 for i in issues.values() if "主做" in i["roles"])
    years = sorted(i["year"] for i in issues.values() if i["year"])
    print(f"完成：{len(issues)} 張（主做 {main}），{years[0] if years else '-'}–{years[-1] if years else '-'}，存到 {CACHE}")


def slim(f, my_id):
    mine = []
    for j in f.get("journals", []):
        if (j.get("user") or {}).get("id") != my_id:
            continue
        det = [{"name": d.get("name"), "old": d.get("old_value"), "new": d.get("new_value")}
               for d in j.get("details", []) if d.get("property") == "attr"]
        mine.append({"on": j.get("created_on"), "notes": (j.get("notes") or "")[:NOTE_MAX], "details": det})
    was_assignee = any(d.get("name") == "assigned_to_id" and str(my_id) in (str(d.get("new_value")), str(d.get("old_value")))
                       for j in f.get("journals", []) for d in j.get("details", []))
    return {
        "id": f["id"],
        "project": (f.get("project") or {}).get("name", ""),
        "parent": (f.get("parent") or {}).get("id"),
        "tracker": (f.get("tracker") or {}).get("name", ""),
        "status": (f.get("status") or {}).get("name", ""),
        "subject": f.get("subject", ""),
        "description": (f.get("description") or "")[:DESC_MAX],
        "author_me": (f.get("author") or {}).get("id") == my_id,
        "assignee_me": (f.get("assigned_to") or {}).get("id") == my_id,
        "was_assignee": was_assignee,
        "created_on": f.get("created_on"), "updated_on": f.get("updated_on"), "closed_on": f.get("closed_on"),
        "start_date": f.get("start_date"),
        "custom": {c["name"]: c.get("value") for c in f.get("custom_fields", []) if c.get("value") not in (None, "", [])},
        "my_journals": mine,
    }


def roles(i, my_id):
    hours = (i.get("time") or {}).get("hours", 0)
    acted = any(d["name"] in ("status_id", "done_ratio") for j in i["my_journals"] for d in j["details"])
    r = []
    if i["assignee_me"] or i["was_assignee"] or hours > 0 or acted:
        r.append("主做")
    if i["author_me"]:
        r.append("開單")
    if any(j["notes"] for j in i["my_journals"]):
        r.append("留言")
    return r or ["參與"]


def activity_year(i):
    dates = [j["on"] for j in i["my_journals"] if j.get("on")]
    t = i.get("time") or {}
    dates += [d for d in (t.get("first"),) if d]
    if i["author_me"]:
        dates.append(i["created_on"])
    if not dates:
        dates = [i.get("start_date") or i.get("created_on")]
    dates = [d for d in dates if d]
    return min(dates)[:4] if dates else None


def load():
    if not CACHE.exists():
        die(f"沒有快取 {CACHE}，先跑 collect。")
    return json.loads(CACHE.read_text("utf-8"))


def hours(i):
    return round((i.get("time") or {}).get("hours", 0), 1)


def line(i):
    tag = "/".join(i["roles"])
    h = f"，{hours(i)}h" if hours(i) else ""
    return f"#{i['id']} {i['year']} [{i['tracker']}] {i['subject'][:70]}（{tag}{h}）"


# ---------- digest / unmatched ----------

def digest(args):
    data = load()
    iss = list(data["issues"].values())
    if args.project:
        rows = [i for i in iss if i["project"] == args.project]
        if not rows:
            die(f"沒有專案「{args.project}」。不帶 --project 跑一次看專案名稱。")
        rows.sort(key=lambda i: (-("主做" in i["roles"]), -hours(i), i["id"]))
        for i in rows[: args.limit]:
            print(line(i))
        if len(rows) > args.limit:
            print(f"…還有 {len(rows) - args.limit} 張，加大 --limit 看更多")
        return
    by = defaultdict(lambda: {"n": 0, "main": 0, "h": 0.0, "years": Counter()})
    for i in iss:
        b = by[i["project"]]
        b["n"] += 1
        b["main"] += "主做" in i["roles"]
        b["h"] += hours(i)
        b["years"][i["year"]] += 1
    print(f"{data['me']['name']}，共 {len(iss)} 張，收集於 {data['collected_at']}")
    for p, b in sorted(by.items(), key=lambda kv: -kv[1]["n"]):
        ys = " ".join(f"{y}:{n}" for y, n in sorted(b["years"].items(), key=lambda kv: kv[0] or ""))
        print(f"- {p}：{b['n']} 張（主做 {b['main']}），{round(b['h'], 1)}h ｜ {ys}")
    if data.get("loose_hours"):
        print("沒掛單的工時：" + "、".join(f"{p} {round(h, 1)}h" for p, h in data["loose_hours"].items()))


# ---------- taxonomy ----------

def load_taxo():
    if not TAXO.exists():
        die(f"沒有 {TAXO}。依 SKILL.md 的格式寫一份。")
    t = json.loads(TAXO.read_text("utf-8"))
    def comp(words):
        out = []
        for w in words:
            out.append(re.compile(w[3:], re.I) if w.startswith("re:") else re.compile(re.escape(w), re.I))
        return out
    doms = {d: {"projects": set(v.get("projects", [])), "kw": comp(v.get("keywords", []))}
            for d, v in t.get("domains", {}).items()}
    skills = {s: comp(ws) for s, ws in t.get("skills", {}).items()}
    return doms, skills


def text_of(i):
    return " ".join([i["subject"], i["description"], i["project"], i["tracker"],
                     " ".join(str(v) for v in i.get("custom", {}).values()),
                     " ".join(j["notes"] for j in i["my_journals"])])


def classify(i, doms):
    txt, head = text_of(i), f"{i['subject']} {i['tracker']}"
    # 標題與追蹤標籤命中算 3 分，只在描述或留言命中算 1 分，避免描述裡的零碎用語蓋過主題
    score = {d: sum(3 if k.search(head) else 1 if k.search(txt) else 0 for k in v["kw"]) for d, v in doms.items()}
    best = max(score.values(), default=0)
    if best:
        tied = [d for d, s in score.items() if s == best]
        for d in tied:
            if i["project"] in doms[d]["projects"]:
                return d
        return tied[0]
    for d, v in doms.items():
        if i["project"] in v["projects"]:
            return d
    return None


def unmatched(args):
    data = load()
    doms, _ = load_taxo()
    rows = [i for i in data["issues"].values() if classify(i, doms) is None]
    rows.sort(key=lambda i: (-("主做" in i["roles"]), -hours(i), i["id"]))
    total = len(data["issues"])
    print(f"未分類 {len(rows)}/{total} 張（{round(100 * len(rows) / max(total, 1))}%），"
          f"其中主做 {sum('主做' in i['roles'] for i in rows)}")
    for i in rows[: args.limit]:
        print(f"{line(i)} ｜ {i['project']}")


# ---------- stats ----------

def stats(args):
    data = load()
    doms, skills = load_taxo()
    iss = [i for i in data["issues"].values() if i["year"]]
    years = sorted({i["year"] for i in iss})
    by_year = {y: {"issues": 0, "main": 0, "hours": 0.0, "domains": Counter()} for y in years}
    dom = defaultdict(lambda: {"issues": 0, "main": 0, "hours": 0.0, "years": Counter(), "projects": Counter(), "top": []})
    sk = defaultdict(lambda: {"issues": 0, "years": Counter(), "examples": []})
    for i in iss:
        d = classify(i, doms) or "未分類"
        main = "主做" in i["roles"]
        y = by_year[i["year"]]
        y["issues"] += 1; y["main"] += main; y["hours"] += hours(i)
        if main:
            y["domains"][d] += 1
        D = dom[d]
        D["issues"] += 1; D["main"] += main; D["hours"] += hours(i)
        D["years"][i["year"]] += main
        D["projects"][i["project"]] += 1
        D["top"].append(i)
        if not main:
            continue
        txt = text_of(i)
        for s, pats in skills.items():
            if any(p.search(txt) for p in pats):
                S = sk[s]
                S["issues"] += 1; S["years"][i["year"]] += 1; S["examples"].append(i)

    def ex(i):
        return {"id": i["id"], "year": i["year"], "subject": i["subject"][:80], "hours": hours(i), "project": i["project"]}

    rank = lambda i: (-("主做" in i["roles"]), -hours(i), -len(i["my_journals"]))
    out = {
        "me": data["me"]["name"], "base": data["base"], "collected_at": data["collected_at"],
        "years": years,
        "totals": {"issues": len(iss), "main": sum("主做" in i["roles"] for i in iss),
                   "hours": round(sum(hours(i) for i in iss) + sum(data.get("loose_hours", {}).values()), 1)},
        "by_year": {y: {**v, "hours": round(v["hours"], 1), "domains": dict(v["domains"])} for y, v in by_year.items()},
        "domains": {d: {"issues": v["issues"], "main": v["main"], "hours": round(v["hours"], 1),
                        "first": min((y for y, n in v["years"].items() if n), default=None),
                        "last": max((y for y, n in v["years"].items() if n), default=None),
                        "years": dict(v["years"]), "projects": dict(v["projects"].most_common(5)),
                        "top": [ex(i) for i in sorted(v["top"], key=rank)[:8]]}
                    for d, v in sorted(dom.items(), key=lambda kv: -kv[1]["main"])},
        "skills": {s: {"issues": v["issues"], "first": min(v["years"]), "last": max(v["years"]),
                       "years": dict(v["years"]),
                       "examples": [ex(i) for i in sorted(v["examples"], key=rank)[:5]]}
                   for s, v in sorted(sk.items(), key=lambda kv: min(kv[1]["years"]))},
        "top_issues": [ex(i) for i in sorted(iss, key=rank)[:20]],
    }
    STATS.write_text(json.dumps(out, ensure_ascii=False, indent=1), "utf-8")
    un = out["domains"].get("未分類", {}).get("issues", 0)
    print(f"寫出 {STATS}：{out['totals']}，未分類 {un} 張")
    for y in years:
        b = out["by_year"][y]
        print(f"{y}：{b['issues']} 張（主做 {b['main']}），{b['hours']}h ｜ " +
              "、".join(f"{d} {n}" for d, n in Counter(b["domains"]).most_common()))
    print("技能（首次出現年 → 最後一年，主做單數）：")
    for s, v in out["skills"].items():
        print(f"- {s}：{v['first']}→{v['last']}，{v['issues']} 張 ｜ " +
              " ".join(f"{y}:{n}" for y, n in sorted(v["years"].items())))


def chart(args):
    """stats.json 套進 report.template.html，產生不連外網的單檔圖表頁。"""
    if not STATS.exists():
        die("沒有 stats.json，先跑 stats。")
    payload = STATS.read_text("utf-8").replace("</", "<\\/")
    html = (HERE / "report.template.html").read_text("utf-8").replace("__STATS_JSON__", payload)
    out = Path(args.out) if args.out else DIR / "report.html"
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(html, "utf-8")
    print(f"寫出 {out}")

def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("collect"); c.add_argument("--refresh", action="store_true", help="忽略快取全部重抓")
    d = sub.add_parser("digest"); d.add_argument("--project"); d.add_argument("--limit", type=int, default=150)
    u = sub.add_parser("unmatched"); u.add_argument("--limit", type=int, default=80)
    sub.add_parser("stats")
    h = sub.add_parser("chart"); h.add_argument("--out", help="輸出路徑，預設 ~/.redmine-review/report.html")
    a = ap.parse_args()
    {"collect": collect, "digest": digest, "unmatched": unmatched, "stats": stats, "chart": chart}[a.cmd](a)


if __name__ == "__main__":
    main()
