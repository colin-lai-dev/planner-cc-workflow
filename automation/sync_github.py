"""Back up this repo to a PRIVATE GitHub repo. Run by watch-handoff.ps1 after each run and at start.

Only adds: never forces, never deletes, never changes the repo's settings.
Stops when the repo is public, private files are tracked, or something looks like a key.
Prints one line for Colin. Exit codes: 0 pushed, 10 nothing new, 20 Colin has to do something, 1 failed (retried later).
"""
import json
import os
import re
import shutil
import subprocess
import sys
import urllib.error
import urllib.request
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
CFG = json.loads((Path(__file__).with_name("github.json")).read_text(encoding="utf-8"))
SLUG = CFG["repo"]
URL = CFG.get("url", f"https://github.com/{SLUG}.git")
API = CFG.get("api", f"https://api.github.com/repos/{SLUG}")
NOTES = CFG.get("notes", ["docs/ideas.md", "docs/PLAN.md"])  # written by the planner between runs
KEYS = r"sk-ant-[A-Za-z0-9]|gh[pousr]_[A-Za-z0-9]{30}|github_pat_[A-Za-z0-9]|AIza[0-9A-Za-z_-]{35}|AKIA[0-9A-Z]{16}|BEGIN [A-Z ]*PRIVATE KEY"
WARN_GB, STOP_GB = 7.0, 9.5  # the free LFS allowance is 10 GB
SAID = []
ENV = {**os.environ, "GIT_TERMINAL_PROMPT": "0", "GCM_INTERACTIVE": "never", "GH_PROMPT_DISABLED": "1"}


def run(*cmd, timeout=120):
    try:
        p = subprocess.run(cmd, cwd=ROOT, env=ENV, stdin=subprocess.DEVNULL, capture_output=True, timeout=timeout)
    except subprocess.TimeoutExpired:
        return 124, "timeout"
    out = (p.stdout + p.stderr).decode("utf-8", "replace").strip()
    return p.returncode, out


def done(code, text, detail=""):
    if detail:
        # never let a URL with credentials reach the log
        print(re.sub(r"//[^@/\s]+@", "//", detail)[-1500:])
    print(text)
    SAID.append(text)
    sys.exit(code)


def is_public():
    """An anonymous request sees only public repos: 200 = public, 404 = private or missing."""
    try:
        urllib.request.urlopen(urllib.request.Request(API, headers={"User-Agent": "cc-workflow-backup"}), timeout=30)
        return True
    except urllib.error.HTTPError as e:
        if e.code == 404:
            return False
        done(1, f"備份略過：無法確認 repo 是否為私人（HTTP {e.code}），下次再試。")
    except OSError as e:
        done(1, "備份略過：連不上 GitHub，下次再試。", str(e))


def main():
    code, tracked = run("git", "ls-files", "-z")
    if code:
        done(1, "備份失敗：讀不到 git 檔案清單。", tracked)
    bad = [f for f in tracked.split("\0") if f.startswith("private/") or re.search(r"(^|/)\.env(\.|$)", f) and not f.endswith(".example")]
    if bad:
        done(20, f"備份停止：不該上傳的檔案被納入 git（{bad[0]}）。")

    size = sum(p.stat().st_size for p in (ROOT / ".git/lfs/objects").rglob("*") if p.is_file()) / 1e9
    if size > STOP_GB:
        done(20, f"備份停止：大檔案已 {size:.1f} GB，接近 GitHub 免費額度 10 GB。")

    if is_public():
        done(20, f"備份停止：{SLUG} 是公開的，請先改成私人。")

    created = False
    code, out = run("git", "ls-remote", URL)
    if code:
        if not shutil.which("gh"):
            done(20, f"備份需要 Colin：請先在 GitHub 建立空的私人 repo「{SLUG}」，或在電腦上登入 GitHub。", out)
        code, out = run("gh", "repo", "create", SLUG, "--private")
        if code:
            done(20, f"備份需要 Colin：無法自動建立私人 repo「{SLUG}」，請手動建立或登入 GitHub。", out)
        created = True
        if is_public():
            done(20, f"備份停止：{SLUG} 是公開的，請先改成私人。")

    code, origin = run("git", "remote", "get-url", "origin")
    if code:
        code, out = run("git", "remote", "add", "origin", URL)
        if code:
            done(1, "備份失敗：無法設定 GitHub 位址。", out)
    elif origin != URL:
        done(20, "備份停止：origin 指向別的位址。")

    notes = [n for n in NOTES if (ROOT / n).exists()]
    if notes and run("git", "status", "--porcelain", "--", *notes)[1]:
        run("git", "add", "--", *notes)
        code, out = run("git", "commit", "-m", "docs: update the planning notes", "--", *notes)
        if code:
            done(1, "備份失敗：企劃筆記無法存成紀錄。", out)

    code, out = run("git", "grep", "-lIE", "-e", KEYS, "HEAD")
    if code == 0:
        done(20, "備份停止：檔案裡有像金鑰的內容（" + out.splitlines()[0] + "）。")
    if code != 1:
        done(1, "備份失敗：金鑰檢查沒有跑完。", out)

    changed = False
    for what in ("--all", "--tags"):
        code, out = run("git", "-c", "lfs.locksverify=false", "push", "--porcelain", "origin", what, timeout=3000)
        if code:
            done(1, "備份沒有完成，下次會自動接著上傳。", out)
        changed |= bool(re.search(r"^[ *]\t", out, re.M))
    warn = f"注意：大檔案已 {size:.1f} GB，免費額度是 10 GB。" if size > WARN_GB else ""
    if created:
        done(0, f"已建立私人 repo {SLUG} 並完成第一次備份。{warn}")
    done(0 if changed else 10, (f"已備份到 {SLUG}（私人）。" if changed else "備份：沒有新的內容。") + warn)


if __name__ == "__main__":
    sys.stdout.reconfigure(encoding="utf-8")
    try:
        main()
    finally:  # then tell his phone, whatever became of the backup
        try:
            import notify
            notify.after_run(SAID[-1] if SAID else "")
        except Exception:
            pass
