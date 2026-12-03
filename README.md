# Skill Source

個人 skills 的唯一來源。每個上游 repository 以 Git submodule 放在 `sources/<source-name>`，主 repo 固定來源版本；`.gitmodules` 的 `branch` 設定記錄上游分支。可載入的 skill 則以 `skills/<skill-name>` symlink 指向來源 repo 中含有 `SKILL.md` 的目錄。

## 管理 sources

使用管理腳本查看、加入、移除或更新來源 repo：

```sh
./scripts/submodules.sh list
./scripts/submodules.sh add mattpocock-skills https://github.com/mattpocock/skills.git main
./scripts/submodules.sh pull mattpocock-skills
./scripts/submodules.sh remove mattpocock-skills
```

若 `sources/<name>` 已經是 origin URL 相同且工作目錄乾淨的 Git clone，`add` 會直接把它登記成 submodule，不會重新下載。

`pull` 不會替主 repo commit；更新後需檢查並提交新的 submodule 指標。`remove` 會先檢查來源有沒有未提交內容，並要求確認。`sync` 會依主 repo 固定的 submodule 版本初始化來源並同步 skill links，但不會安裝全域 symlink。

## 手動管理 skills

```sh
git submodule add -b <upstream-branch> <repository-url> sources/<source-name>
./scripts/sync-skill-links.sh
```

來源 repo 可以在根目錄提供一個 skill，也可以是包含多個 skills 的集合。同步腳本會為來源中非隱藏目錄內的 `SKILL.md` 建立平坦 skill links；`in-progress/` 目錄會略過。若不同來源有同名 skill，後加入的來源會以來源名稱作前綴建立 link，例如來源 `foo` 的 `retro` 會連成 `foo-retro`，保留原有 skill 名稱。Link 名稱預設是含 `SKILL.md` 的資料夾名稱；`SKILL.md` frontmatter 的 `name` 與資料夾名稱不同時，改用 frontmatter 的 `name`，並移除指向同一目標的舊資料夾名稱 link（例如 Agent-Reach 的 `agent_reach/skill` 會連成 `agent-reach`，gstack 的 `ship` 會連成 `gstack-ship`）。若決定出來的名稱仍與 Claude Code 內建指令同名（`ship`、`steward`），不會被載入，同步腳本會改連成「來源名稱-skill 名稱」。新增後提交 `.gitmodules`、submodule 指標與 `skills/` symlinks。

Graphify 的上游使用 `skill-codex.md` 和平台專屬 references，不是標準 `SKILL.md`。同步腳本會把 Codex 版複製成一般檔案 `skills/graphify/SKILL.md`，並連結 Codex references；更新 Graphify submodule 後再執行同步腳本即可更新 adapter。

不該變成 skill 的 `SKILL.md` 目錄（測試 fixture、給其他 agent 的變體）寫進根目錄的 `.skillignore`，每行一個相對於 `sources/` 的 glob，例如 `gstack/test/*`。同步腳本會略過這些目錄，並移除既有的對應 link。

自己寫的 skill 放在 `sources/local/<skill-name>/SKILL.md`。`sources/local/` 是一般目錄，不是 submodule，直接隨主 repo 版控；同步腳本會一樣建立 `skills/<skill-name>` link。依賴特定電腦資源的 skill（例如 `obsidian-vault` 需要本機的 Obsidian vault）要在第一步檢查資源是否存在，沒有時跳過。

例如 `mattpocock/skills` 是 skill 集合，不是單一 skill repo；它的 skills 位於 `skills/engineering/<name>`、`skills/productivity/<name>` 等子目錄。加入來源並執行同步後，個別 skill 才會出現在 `skills/<name>`。

移除來源時，使用 `git rm sources/<source-name>` 從主 repo 移除 submodule 記錄，再執行 `./scripts/sync-skill-links.sh` 清除失效的 skill links。只刪除來源資料夾不會自動刪除 `.gitmodules` 記錄或 symlink。

## 安裝

```sh
./install.sh
```

安裝器會初始化來源 submodules、切到 `.gitmodules` 指定的分支、補上新 skill links，並把 `~/.agents/skills` 和 `~/.claude/skills` 連到本 repo 的 `skills/`。若目標路徑已存在，安裝器會列出內容並要求確認後才移除。

### Windows（沒有 symlink 權限）

Windows 預設不允許一般使用者建立 symlink，`install.sh` 會因此建出資料夾副本而不是連結，請改用 `install.ps1`。它用 NTFS Junction 取代 symlink（在沒有開發人員模式、非系統管理員的 Windows 11 上實測可用），流程與 `install.sh` 相同：

```powershell
.\install.ps1 -WhatIf   # 只預覽，不變更
.\install.ps1           # 安裝
.\install.ps1 -Yes      # 目標已存在時不再詢問
```

只想重建 `skills/` 的連結（例如更新 submodule 或 `.skillignore` 之後），執行 `.\scripts\sync-junctions.ps1 [-WhatIf]`。規則與 `sync-skill-links.sh` 相同，並會把 `core.symlinks=false` 留下的文字檔改成 Junction。可使用 Windows PowerShell 5.1 或 PowerShell 7。

Antigravity 在 Windows 上會略過 `~/.agents/skills` 底下的子層 Junction，只載入實體目錄；`install.ps1` 會順帶執行 `.\scripts\sync-antigravity-skills.ps1 [-WhatIf]`，將 `sources/` 的各個 skill 以 `robocopy /MIR` 增量複製到 `~/.gemini/config/skills/`（並記錄於 `.skill-source-managed.json` 以自動清理移除的 skill）。日後更新或新增 skill 後重跑該腳本或 `install.ps1` 即可同步。

- 已存在的 `~/.agents/skills`、`~/.claude/skills` 若不是指向本 repo 的 Junction，會先改名為 `*.bak-<時間>`，不會刪除；是 Junction 時只解除連結，不會碰到目標內容。
- Junction 目標是絕對路徑，repo 搬位置後需重新執行。Junction 只能指向本機磁碟上的目錄。
- 工作區的 Junction 與 Git 記錄的 symlink 不同，`git status` 會顯示 `skills/` 內大量項目被刪除。不要在這種工作區執行 `git add -A` 或 `git add skills/`；可用 `git ls-files skills | ForEach-Object { git update-index --skip-worktree $_ }` 讓 Git 忽略。需要更新 `skills/` 的 symlink 記錄時，請在有 symlink 權限的機器上用 `sync-skill-links.sh`。
- 實測在 `git reset --hard` 之後，`sources/graphify` 內被 `skills/graphify/references` Junction 指到的 8 個檔案不見了（原因未確認，推測是 Git 取代 `skills/` 項目時穿過了 Junction）。切換或 reset 這個 repo 後，若 `git -C sources/graphify status` 顯示檔案被刪除，用 `git -C sources/graphify checkout -- .` 還原。
- 工作區的 submodule 有未提交變更時，安裝器會停止。`core.symlinks=false` 時，上游的 symlink 檔案（例如 mattpocock 的 `AGENTS.md`）會是文字檔，若顯示為已修改，用 `git checkout -- <檔案>` 還原。

### WSL

WSL 不要讓 `~/.agents/skills` 連到 `/mnt/c/...`：Codex 啟動時會逐項掃描 skills，跨 Windows 磁碟解析連結會讓初始化拖到 2～3 分鐘。改在 WSL 內執行：

```sh
./scripts/sync-wsl-skills.sh --dry-run   # 只預覽
./scripts/sync-wsl-skills.sh             # 同步並切換入口
./scripts/sync-wsl-skills.sh --restore   # 還原成切換前的入口
```

腳本把 `sources/`（不含 `.git`）與 `skills/` 用 rsync 鏡像到 `~/.local/share/skill-source`（可用 `SKILL_SOURCE_WSL_DIR` 改），把指向 `/mnt/c` repo 的 Junction 改成鏡像內的 symlink，確認沒有連結跑出鏡像後，才把 `~/.agents/skills` 指過去；原入口改名成 `~/.agents/skills.bak-<時間>`。WSL 原生 Claude 的 `~/.claude-sub/skills`、`~/.claude-api/skills`（可用 `CLAUDE_SKILL_DIRS` 改）會逐個 skill 連到鏡像，不動 Claude 自己管理的 `synced/`；已從鏡像消失的 skill 連結會一併清掉，`--restore` 會移除全部這類連結。鏡像不會自動更新：skill-source 有 pull、新增或移除 skill 之後要在 WSL 重跑一次（`--delete` 會一併清掉已移除的 skill）。只讀取 Windows 端，不改 Windows 的 `~/.agents/skills`。

初版使用整個集合目錄的 symlink。若 Claude 無法載入該目錄，依設計再加入逐 skill symlink 與 macOS LaunchAgent 監看器。

## 更新

在 `sources/<source-name>` 執行 `git pull`，skill 會立即透過 symlink 使用更新後的檔案。接著回到此 repo 提交更新後的 submodule 指標，讓其他電腦也能取得相同版本：

```sh
git add sources/<source-name>
git commit -m "chore: update <source-name>"
```

其他電腦更新主 repo 後，執行安裝器即可。它使用 `git submodule update --merge`，保留來源 repo 分支並合併主 repo 記錄的版本：

```sh
git pull
./install.sh
```

`install.sh` 會初始化 submodules，並將 checkout 切到各自記錄的分支；它不會替主 repo 自動 commit 或 push。
