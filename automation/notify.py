"""Tell Colin's phone (ntfy topic and/or his own Discord channel) what Claude Code has finished. No AI involved, costs no tokens.

Called by sync_github.py, which the watcher runs after every handoff. The address of the channel is a secret:
it lives only in discord_webhook.txt or ntfy_topic.txt next to this file (outside git) and is never printed or logged.
  python notify.py --test     # one test message
"""
import json
import re
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime
from pathlib import Path

HERE = Path(__file__).resolve().parent
SECRET, STATE, LOG = HERE / "discord_webhook.txt", HERE / "discord_state.json", HERE / "logs" / "notify.log"
TOPIC = HERE / "ntfy_topic.txt"  # the name of the channel in the ntfy app; no file = nothing is sent there
ALLOWED = re.compile(r"^https://(?:canary\.|ptb\.)?discord(?:app)?\.com/api/webhooks/\d+/[\w-]+$")


def log(text):
    LOG.parent.mkdir(exist_ok=True)
    with LOG.open("a", encoding="utf-8") as f:
        f.write(f"[{datetime.now():%Y-%m-%d %H:%M:%S}] {text}\n")


def address():
    if not SECRET.exists():
        return None
    for line in SECRET.read_text(encoding="utf-8-sig", errors="replace").splitlines():
        if ALLOWED.match(line.strip()):
            return line.strip()
    return None


def send(text):
    """To every channel that is set up. "sent" as soon as one of them took it."""
    jobs = []
    if address():
        body = {"content": text[:1900], "allowed_mentions": {"parse": []}}
        jobs.append((address(), body))
    topic = TOPIC.read_text(encoding="utf-8-sig").strip() if TOPIC.exists() else ""
    if re.fullmatch(r"[A-Za-z0-9_-]{20,64}", topic):
        first, _, rest = text.replace("**", "").partition("\n")
        jobs.append(("https://ntfy.sh/", {"topic": topic, "title": first[:200], "message": (rest or first)[:1500]}))
    if not jobs:
        return "no address"
    results = [post(url, body) for url, body in jobs]
    return "sent" if "sent" in results else results[0]


def post(url, body):
    req = urllib.request.Request(url, json.dumps(body).encode(), {"Content-Type": "application/json", "User-Agent": "CCNotifier (local, 1.0)"})
    result = "failed"
    for wait in (0, 3, 10):
        time.sleep(wait)
        try:
            with urllib.request.urlopen(req, timeout=20) as r:
                return "sent" if r.status in (200, 204) else f"HTTP {r.status}"
        except urllib.error.HTTPError as e:
            result = f"HTTP {e.code}"
            if e.code in (400, 401, 403, 404):
                return result
        except OSError as e:
            result = type(e).__name__
    return result


def plain(text):
    text = re.sub(r"\[([^\]]+)\]\([^)]+\)", r"\1", text)
    return re.sub(r"[*`]", "", text).strip()


def report(lines, most=2, width=170):
    """The first points of the report that Claude Code wrote itself."""
    try:
        at = max(i for i, l in enumerate(lines) if l.strip() == "## 回報")
    except ValueError:
        return []
    out = []
    for l in lines[at + 1:]:
        m = re.match(r"^(?:[-*]|\d+\.)\s+(.*)", l)
        if m:
            t = plain(m.group(1))
            out.append("• " + (t if len(t) <= width else t[:width].rstrip() + "…"))
        if len(out) == most:
            break
    return out


def finished():
    """(key, project, file, minutes) of the last run that ended, from the watcher's log."""
    text = (HERE / "logs" / "watcher.log").read_text(encoding="utf-8", errors="replace")
    ends = re.findall(r"^\[([\d\- :]+)\] \[([^\]]+)\] 結束 (\d{3}-\S+?\.md)", text, re.M)
    if not ends:
        return None
    end, project, name = ends[-1]
    starts = re.findall(r"^\[([\d\- :]+)\] \[" + re.escape(project) + r"\] 觸發 " + re.escape(name), text, re.M)
    minutes = None
    if starts:
        f = "%Y-%m-%d %H:%M:%S"
        minutes = round((datetime.strptime(end, f) - datetime.strptime(starts[-1], f)).total_seconds() / 60)
    return f"{end} {name}", project, name, minutes


def after_run(backup=""):
    try:
        run = finished()
        if not run:
            return
        key, _, name, minutes = run
        state = json.loads(STATE.read_text(encoding="utf-8")) if STATE.exists() else {}
        if state.get("last") == key:
            return  # the watcher has only been started again
        folder = HERE.parent / "handoff"
        lines = (folder / name).read_text(encoding="utf-8-sig", errors="replace").splitlines()
        title = lines[0].lstrip("# ").strip()
        status = lines[1].replace("狀態：", "").strip()
        waiting = []
        for f in sorted(folder.glob("[0-9][0-9][0-9]-*.md")):
            l = f.read_text(encoding="utf-8-sig", errors="replace").splitlines()
            if len(l) > 1 and l[1].strip() == "狀態：待執行" and [x for x in l if x.strip()][-1].strip() == "<!-- handoff-ready -->":
                waiting.append(l[0].lstrip("# ").strip())
        good = status.startswith("已完成")
        took = "" if minutes is None else f"（{minutes // 60} 小時 {minutes % 60} 分）" if minutes >= 60 else f"（{minutes} 分）"
        out = [f"{'✅ 完成' if good else '⚠️ 需要看一下'}：**{title}**{took}"]
        if not good:
            out.append(status)
        out += report(lines)
        if backup:
            out.append(f"💾 {plain(backup)}")
        if waiting:
            out.append(f"▶️ 接著做：{waiting[0]}（還有 {len(waiting)} 項）")
        elif not good:
            out.append("⏸️ 沒有其他工作在跑，請去找 Claude 處理。")
        else:
            out.append("🏁 **全部做完了**，可以去找 Claude 看成果。")
        result = send("\n".join(out))
        log(f"{name}: {result}")
        if result == "sent":
            STATE.write_text(json.dumps({"last": key}, ensure_ascii=False), encoding="utf-8")
    except Exception as e:  # a missing message must never disturb the work
        log(f"error: {type(e).__name__}")


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8", errors="replace")
    if "--test" in sys.argv:
        r = send("🔔 通知測試成功。之後 CC 每做完一項，會在這裡告訴你。")
        print({"sent": "成功！請看手機。", "no address": "還沒有設定通知頻道。"}.get(r, f"沒有送出（{r}），請檢查網址是否完整。"))
        if r == "sent" and not STATE.exists() and finished():
            STATE.write_text(json.dumps({"last": finished()[0]}, ensure_ascii=False), encoding="utf-8")
