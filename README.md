# planner-cc-workflow

通用的協作 skill：Claude 對話負責規劃與驗收，電腦上的 Claude Code 依交接指示自動實作。適用任何專案。

- `SKILL.md`：給 Claude 的說明。
- `automation/`：自動派工、GitHub 私人備份、手機通知。
- `references/`：交接指示範本、新專案 CLAUDE.md 要貼的章節。

## 用在新專案

1. 把 `automation/` 複製到專案的 `private/automation/`，並確認 `private/` 不進 git。
2. `projects.example.json` 改名為 `projects.json`，`github.example.json` 改名為 `github.json`，填入專案資訊。
3. 要手機通知：在 `ntfy_topic.txt` 放一個猜不到的頻道名稱，手機 ntfy App 訂閱同一個名稱，執行 `test-notify.bat`。
4. 點兩下 `start-watch.bat`。重開機後要再點一次。

需要：Windows、Claude Code、Git（大檔案另需 Git LFS）、Python 3。自動建立 repo 另需 GitHub CLI。

**不要提交**：`ntfy_topic.txt`、`discord_webhook.txt`、`projects.json`、`github.json`、`logs/`。

## 安裝成 skill

把整個資料夾壓成 zip，副檔名改成 `.skill`，在 Claude 存成 skill。修改以這個 repo 為準，改完後 Claude 帳號裡的也要更新一次。

## 版本

- v3.1（2027-01-03）：碰到用量上限時自動等重置再接續。
- v3（2026-12-30）：獨立成 repo，只留通用內容。
- v2（2026-12-30）：新增自動派工工具包、備份、通知、中斷接續、遠端操作規則。
- v1（2026-11）：只有流程文字的 skill。
