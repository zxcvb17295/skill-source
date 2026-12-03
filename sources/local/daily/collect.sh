#!/usr/bin/env bash
# 收集某一天（台北時間）的日報素材，輸出純文字給 agent 讀。
# 用法：collect.sh [YYYY-MM-DD]，預設今天。macOS 的 bash 與 Windows 的 Git Bash 都能跑，需要 jq。
# 每台電腦可用環境變數調整：
#   OBSIDIAN_VAULT    vault 路徑（沒設定時由 obsidian-vault/vault-path.sh 從 Obsidian 設定找）
#   DAILY_REPO_ROOTS  要掃 git repo 的上層資料夾，用 : 分隔，預設 $HOME/Documents
set -uo pipefail
export TZ=CST-8  # POSIX 寫法的 UTC+8，macOS 與 Git Bash 都認得
LC_ALL=$(locale -a 2>/dev/null | grep -iE '^(en_US|C)\.utf-?8$' | head -1); export LC_ALL="${LC_ALL:-C}"

D="${1:-$(date +%F)}"
NEXT=$(date -d "$D +1 day" +%F 2>/dev/null || date -j -v+1d -f %F "$D" +%F)
HERE=$(cd "$(dirname "$0")" && pwd)
VERR=$(mktemp); VAULT=$(bash "$HERE/../obsidian-vault/vault-path.sh" 2>"$VERR")
IFS=: read -r -a ROOTS <<< "${DAILY_REPO_ROOTS:-$HOME/Documents}"
jqr() { jq "$@" | tr -d '\r'; }  # Windows 版 jq 會輸出 CRLF
MAX=300  # 每則訊息最多字數

# jq：UTC 時間字串 → 台北日期與時間
JQ_TPE='def tpe: sub("\\.[0-9]+"; "") | sub("\\+00:00$"; "Z") | fromdate + 28800;
        def day: tpe | strftime("%Y-%m-%d");
        def hm:  tpe | strftime("%H:%M");
        def noise: test("^\\s*(<|# AGENTS\\.md|Base directory for this skill|Caveat:|\\[Request interrupted|This session is being continued)");'

section() { printf '\n## %s\n' "$1"; }

section "0. Vault 與日報設定"
if [ -n "$VAULT" ]; then
  echo "vault：$VAULT"
  cat "$VERR"
  dn="$VAULT/.obsidian/daily-notes.json"
  if [ -f "$dn" ]; then
    DFOLDER=$(jqr -r '.folder // ""' "$dn"); DFORMAT=$(jqr -r '.format // ""' "$dn"); DTPL=$(jqr -r '.template // ""' "$dn")
    echo "Daily notes 設定：folder=${DFOLDER:-（vault 根目錄）} format=${DFORMAT:-YYYY-MM-DD} template=${DTPL:-（無）}"
  else
    DFOLDER=""; echo "Daily notes 設定：沒有 .obsidian/daily-notes.json"
  fi
  [ -f "$VAULT/AGENTS.md" ] && echo "AGENTS.md：有" || echo "AGENTS.md：沒有"
  [ -d "$VAULT/Projects" ] && echo "Projects/：有" || echo "Projects/：沒有"
else
  echo "找不到 vault：設定環境變數 OBSIDIAN_VAULT，或確認 Obsidian 有開過 vault。第 3、4、8 段只會收到 repo 裡的資料。"
  cat "$VERR"
  DFOLDER=""
fi
rm -f "$VERR"

# 第 1 到 8 段同時跑，各自寫進暫存檔，最後依序印出。
# Windows 上每次啟動 git 要半秒以上，所以每個 repo 也平行處理（DAILY_JOBS 調整同時數，預設 8）。
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
JOBS="${DAILY_JOBS:-8}"
TO=$(command -v timeout || command -v gtimeout || true)  # macOS 預設沒有 timeout
STATUS_TO="${DAILY_STATUS_TIMEOUT:-20}"  # 單一 repo 掃未追蹤檔的秒數上限
for root in "${ROOTS[@]}"; do for r in "$root"/*/; do [ -d "$r/.git" ] && printf '%s\0' "$r"; done; done > "$T/repos"
export D NEXT TO STATUS_TO T
# 下面兩個函式每個 repo 跑一次。Windows 上開 process 很貴，盡量用 bash 內建功能，少開子程序。

repo_log() {
  local log name="${1%/}"; name="${name##*/}"
  log=$(git -C "$1" log --all --since="$D 00:00" --until="$NEXT 00:00" \
        --format='%h %ad %s' --date=format:%H:%M 2>/dev/null)
  [ -n "$log" ] && printf '### %s\n%s\n' "$name" "$log"
}

repo_status() {
  local r="$1" name="${1%/}" out="$T/st.$$" rc note="" ahead=0 l p n=0 i
  local -a lines=() paths=() st=()
  name="${name##*/}"
  # 未追蹤檔掃描遇到大量 junction／symlink 時可能要好幾分鐘，超時就只看已追蹤的檔案。
  # Windows 上 SIGTERM 殺不掉原生 git，要用 KILL；--no-optional-locks 讓被殺的 git 不留下 index.lock；
  # 輸出寫到檔案而不是 $(...)，因為殺掉後殘留的 git 子程序會佔著 pipe，$(...) 會等到它跑完。
  # --branch 的第一行帶 ahead 數，省掉另外跑 rev-list。
  ${TO:+$TO -s KILL "$STATUS_TO"} git --no-optional-locks -c core.quotePath=false -C "$r" status --short --branch \
    --untracked-files=normal > "$out" 2>/dev/null </dev/null
  rc=$?
  if [ $rc -eq 124 ] || [ $rc -eq 137 ]; then
    git --no-optional-locks -c core.quotePath=false -C "$r" status --short --branch --untracked-files=no > "$out" 2>/dev/null
    note="（未追蹤檔掃描超過 ${STATUS_TO} 秒，只列已追蹤的檔案）"
  fi
  while IFS= read -r l; do
    l="${l%$'\r'}"
    case "$l" in
      '## '*) [[ "$l" =~ \[ahead\ ([0-9]+) ]] && ahead="${BASH_REMATCH[1]}" ;;
      ''|*.DS_Store) ;;
      *) p="${l:3}"; p="${p##* -> }"; p="${p#\"}"; p="${p%\"}"; p="${p%/}"; lines+=("$l"); paths+=("$r$p") ;;
    esac
  done < "$out"
  rm -f "$out"
  # 只列今天動過的檔案，略過放了很久的舊變更；全部路徑一次交給 find
  # find -maxdepth 0 照參數順序輸出，所以可以循序比對（macOS 的 bash 3.2 沒有關聯陣列）
  if [ ${#paths[@]} -gt 0 ]; then
    i=0
    while IFS= read -r p; do
      while [ "$i" -lt ${#paths[@]} ] && [ "${paths[$i]}" != "$p" ]; do i=$((i+1)); done
      [ "$i" -lt ${#paths[@]} ] && { st+=("${lines[$i]}"); i=$((i+1)); }
    done < <(find "${paths[@]}" -maxdepth 0 -newermt "$D" 2>/dev/null)
    n=${#st[@]}
  fi
  [ "$n" -gt 0 ] && { printf '### %s（今天動過 %s 項）%s\n' "$name" "$n" "$note"; printf '%s\n' "${st[@]:0:15}"; }
  [ "$n" -eq 0 ] && [ -n "$note" ] && printf '### %s%s\n' "$name" "$note"
  [ "$n" -gt 15 ] && echo "…其餘 $((n-15)) 項略過"
  [ "$ahead" -gt 0 ] && printf '### %s：%s 個 commit 尚未 push\n' "$name" "$ahead"
}
export -f repo_log repo_status

# 每個 repo 的輸出先各寫一個檔，再照 repo 順序接起來，避免平行輸出交錯
per_repo() {  # $1 函式名稱，$2 輸出目錄
  mkdir -p "$2"
  local i=0
  local f
  while IFS= read -r -d '' r; do i=$((i+1)); printf -v f '%s/%04d' "$2" "$i"; printf '%s\0%s\0' "$r" "$f"; done < "$T/repos" \
    | xargs -0 -n 2 -P "$JOBS" bash -c "$1"' "$1" > "$2"' _
  cat "$2"/* 2>/dev/null
}

(
section "1. Git commit（${D}）"
per_repo repo_log "$T/log.d"
) > "$T/1" &

(
section "2. 未 commit 的變更"
if [ "$D" = "$(date +%F)" ]; then
  per_repo repo_status "$T/status.d"
else
  echo "（只在收集今天時檢查；過去日期略過）"
fi
) > "$T/2" &

(
section "3. EVENTS.log"
find "${ROOTS[@]}" ${VAULT:+"$VAULT/Projects"} -maxdepth 5 \
  \( -name node_modules -o -name .git -o -name target -o -name .venv \) -prune -o -name EVENTS.log -print 2>/dev/null | while read -r f; do
  out=$(jqr -r --arg d "$D" "$JQ_TPE"' select(.at and (.at|day)==$d)
        | "\(.at|hm) \(.event) \(.role // "")/\(.slug // "") \(.summary // "" | .[0:'$MAX'])"' "$f" 2>/dev/null)
  [ -n "$out" ] && printf '### %s\n%s\n' "${f#$HOME/}" "$out"
done

) > "$T/3" &

(
section "4. Vault 當天新增或修改的筆記"
[ -n "$VAULT" ] && find "$VAULT" -name '*.md' -newermt "$D" ! -newermt "$NEXT" -not -path '*/.obsidian/*' \
  | sed "s|^$VAULT/||" | sort

) > "$T/4" &

(
section "5. Claude Code 對話（使用者訊息）"
find "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/projects/" -name '*.jsonl' -newermt "$D" 2>/dev/null | while read -r f; do
  out=$(jqr -r --arg d "$D" "$JQ_TPE"'
        select(.type=="user" and (.isMeta|not) and .timestamp and (.timestamp|day)==$d)
        | (.message.content | if type=="string" then . else (map(select(.type=="text").text) | join(" ")) end) as $t
        | select(($t|length)>0 and ($t|noise|not))
        | "\(.timestamp|hm) [\(.cwd // "" | sub(env.HOME; "~"))] \($t | gsub("\\s+"; " ") | .[0:'$MAX'])"' "$f" 2>/dev/null)
  name=$(basename "$f" .jsonl); case "$name" in agent-*) name="${name}（subagent）";; esac
  [ -n "$out" ] && printf '### %s\n%s\n' "$name" "$out"
done

) > "$T/5" &

(
section "6. Codex 對話（使用者訊息與結尾回覆）"
find "$HOME/.codex/sessions/" -name '*.jsonl' -newermt "$D" 2>/dev/null | while read -r f; do
  out=$(jqr -r --arg d "$D" "$JQ_TPE"'
        select(.timestamp and (.timestamp|day)==$d)
        | if .type=="session_meta" then "cwd: \(.payload.cwd | sub(env.HOME; "~"))"
          elif .type=="response_item" and .payload.role=="user" then
            (.payload.content | map(.text // "") | join(" ")) as $t
            | select(($t|length)>0 and ($t|noise|not))
            | "\(.timestamp|hm) 使用者：\($t | gsub("\\s+"; " ") | .[0:'$MAX'])"
          elif .type=="event_msg" and .payload.type=="task_complete" then
            "\(.timestamp|hm) Codex：\(.payload.last_agent_message // "" | gsub("\\s+"; " ") | .[0:'$MAX'])"
          else empty end' "$f" 2>/dev/null)
  echo "$out" | grep -qE '^[0-9]{2}:[0-9]{2} ' && printf '### %s\n%s\n' "$(basename "$f" .jsonl)" "$out"
done

) > "$T/6" &

(
section "7. Antigravity 對話（使用者訊息與結尾回覆）"
AGY_DIR="${ANTIGRAVITY_CLI_DIR:-$HOME/.gemini/antigravity-cli}"
AGY_HOME_M=$(cygpath -m "$HOME" 2>/dev/null || echo "$HOME")
find "$AGY_DIR/brain/" -maxdepth 4 -path '*/.system_generated/logs/transcript.jsonl' -newermt "$D" 2>/dev/null | while read -r f; do
  id="${f%/.system_generated/logs/transcript.jsonl}"; id="${id##*/}"
  out=$(jqr -r --arg d "$D" "$JQ_TPE"'
        def ureq:
          (if contains("<USER_REQUEST>") then
             split("<USER_REQUEST>")[1] | split("</USER_REQUEST>")[0] | split("<ADDITIONAL_METADATA>")[0]
           else . end) | gsub("^\\s+|\\s+$"; "");
        select(.created_at and (.created_at|day)==$d)
        | if .type=="USER_INPUT" then
            ((.content // "") | ureq) as $t
            | select(($t|length)>0 and ($t|noise|not))
            | "\(.created_at|hm) 使用者：\($t | gsub("\\s+"; " ") | .[0:'$MAX'])"
          elif .type=="PLANNER_RESPONSE" and (has("tool_calls")|not) and ((.content // "")|length)>0 then
            "\(.created_at|hm) Antigravity：\(.content | gsub("\\s+"; " ") | .[0:'$MAX'])"
          else empty end' "$f" 2>/dev/null)
  if [ -n "$out" ]; then
    cwd=""
    [ -f "$AGY_DIR/history.jsonl" ] && cwd=$(jqr -r --arg id "$id" --arg hm "$AGY_HOME_M" --arg hp "$HOME" '
      select(.conversationId==$id and .workspace) | .workspace | gsub("\\\\"; "/")
      | if startswith($hm) then "~" + .[$hm|length:]
        elif startswith($hp) then "~" + .[$hp|length:]
        else . end' "$AGY_DIR/history.jsonl" 2>/dev/null | tail -1)
    printf '### %s\n' "$id"
    [ -n "$cwd" ] && printf 'cwd: %s\n' "$cwd"
    printf '%s\n' "$out"
  fi
done

) > "$T/7" &

(
section "8. 前一篇日報未完成的待處理"
# 檔名開頭是 YYYY-MM-DD 的筆記都算日報，日期取檔名前 10 個字
prev=""
[ -n "$VAULT" ] && prev=$(find "$VAULT/${DFOLDER}" -name '[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]*.md' -not -path '*/.obsidian/*' 2>/dev/null \
       | awk -F/ -v d="$D" '{n=substr($NF,1,10); if (n<d) print n"\t"$0}' | sort | tail -1 | cut -f2)
if [ -n "$prev" ]; then
  echo "來源：${prev#$VAULT/}"
  tr -d '\r' < "$prev" | grep -E '^\s*- \[ \] *[^ ]' | grep -v '~~' || echo "無"
else
  echo "無"
fi
) > "$T/8" &

wait
cat "$T"/[1-8]
