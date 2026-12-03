#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
sources_dir="$repo_root/sources"
skills_dir="$repo_root/skills"

fail() {
  printf '錯誤：%s\n' "$1" >&2
  exit 1
}

[[ -d "$sources_dir" ]] || fail "找不到 sources/ 目錄"
mkdir -p "$skills_dir"

# .skillignore lists source directories (globs relative to sources/) whose
# SKILL.md must not become a skill link: test fixtures, other-agent variants.
ignore_globs=()
if [[ -f "$repo_root/.skillignore" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line%%#*}"
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -n "$line" ]] && ignore_globs+=("$line")
  done < "$repo_root/.skillignore"
fi

# Claude Code ships built-in commands with these names; a skill linked under
# the same name is not loaded, so it is linked as <source>-<name> instead.
reserved_names=(ship steward)

is_reserved() {
  local name="$1" reserved
  for reserved in "${reserved_names[@]}"; do
    [[ "$name" == "$reserved" ]] && return 0
  done
  return 1
}

is_ignored() {
  local rel="$1" glob
  for glob in ${ignore_globs[@]+"${ignore_globs[@]}"}; do
    # shellcheck disable=SC2053
    [[ "$rel" == $glob ]] && return 0
  done
  return 1
}

# Generated skill links are separate filesystem entries from their source
# submodules. Remove only generated links whose source target has disappeared.
for link_path in "$skills_dir"/*; do
  [[ -L "$link_path" ]] || continue
  link_target="$(readlink "$link_path")"
  case "$link_target" in
    ../sources/*)
      if [[ ! -e "$link_path" ]]; then
        rm "$link_path"
        printf '已移除失效 skill link：%s\n' "$(basename "$link_path")"
      elif is_ignored "${link_target#../sources/}"; then
        rm "$link_path"
        printf '已移除 .skillignore 略過的 skill link：%s\n' "$(basename "$link_path")"
      fi
      ;;
  esac
done

found=false
while IFS= read -r skill_file; do
  [[ -n "$skill_file" ]] || continue
  skill_dir="$(dirname "$skill_file")"
  case "$skill_dir/" in
    */in-progress/*) continue ;;
  esac
  is_ignored "${skill_dir#"$sources_dir"/}" && continue

  skill_name="$(basename "$skill_dir")"
  source_rel="${skill_dir#"$repo_root"/}"
  link_target="../$source_rel"

  # Claude Code names a skill's command after its link (directory) name, so when
  # the SKILL.md frontmatter name differs, link under the frontmatter name:
  # a directory literally named "skill" is too generic (Agent-Reach -> agent-reach),
  # and gstack's "ship" would clash with the built-in /ship (gstack-ship).
  # The awk strips CR so CRLF SKILL.md files work too.
  frontmatter_name="$(awk '{sub(/\r$/,"")} NR==1 && $0!="---"{exit} NR>1 && $0=="---"{exit} NR>1 && sub(/^name:[[:space:]]*/,""){sub(/[[:space:]]+$/,""); print; exit}' "$skill_file")"
  if [[ "$frontmatter_name" != "$skill_name" ]]; then
    if [[ "$frontmatter_name" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]]; then
      old_link="$skills_dir/$skill_name"
      if [[ -L "$old_link" && "$(readlink "$old_link")" == "$link_target" ]]; then
        rm "$old_link"
        printf '已移除舊名稱 skill link：%s\n' "$skill_name"
      fi
      skill_name="$frontmatter_name"
    fi
  fi

  if is_reserved "$skill_name"; then
    source_name="${source_rel#sources/}"
    source_name="${source_name%%/*}"
    old_link="$skills_dir/$skill_name"
    if [[ -L "$old_link" && "$(readlink "$old_link")" == "$link_target" ]]; then
      rm "$old_link"
      printf '已移除與內建指令同名的 skill link：%s\n' "$skill_name"
    fi
    skill_name="$source_name-$skill_name"
  fi

  link_path="$skills_dir/$skill_name"
  found=true

  if [[ -e "$link_path" || -L "$link_path" ]]; then
    if [[ -L "$link_path" && "$(readlink "$link_path")" == "$link_target" ]]; then
      continue
    fi
    if [[ -L "$link_path" ]]; then
      existing_target="$(readlink "$link_path")"
      case "$existing_target" in
        ../sources/*)
          existing_source="${existing_target#../sources/}"
          existing_source="${existing_source%%/*}"
          target_source="${link_target#../sources/}"
          target_source="${target_source%%/*}"
          if [[ "$existing_source" == "$target_source" ]]; then
            rm "$link_path"
            ln -s "$link_target" "$link_path"
            printf '已修正 skill link：%s -> %s\n' "$skill_name" "$link_target"
            continue
          fi
          alias_path="$skills_dir/$target_source-$skill_name"
          if [[ -L "$alias_path" && "$(readlink "$alias_path")" == "$link_target" ]]; then
            continue
          fi
          [[ ! -e "$alias_path" && ! -L "$alias_path" ]] || fail "skill 名稱衝突，來源前綴名稱也已使用：$alias_path"
          ln -s "$link_target" "$alias_path"
          printf '已加入來源前綴 skill：%s -> %s\n' "$(basename "$alias_path")" "$link_target"
          continue
          ;;
      esac
    fi
    fail "skill 名稱衝突或已有非自動 symlink：$link_path"
  fi

  ln -s "$link_target" "$link_path"
  printf '已加入 skill：%s -> %s\n' "$skill_name" "$link_target"
done < <(find "$sources_dir" -type d \( -name '.*' -o -name node_modules \) -prune -o -type f -name SKILL.md -print)

# Graphify publishes separate skill files per platform instead of SKILL.md.
# Materialize its Codex variant so the skill manifest is a regular file.
graphify_source="$sources_dir/graphify/graphify"
if [[ -f "$graphify_source/skill-codex.md" ]]; then
  graphify_dir="$skills_dir/graphify"
  [[ ! -L "$graphify_dir" ]] || fail "Graphify adapter 路徑必須是目錄：$graphify_dir"
  mkdir -p "$graphify_dir"

  graphify_manifest="$graphify_dir/SKILL.md"
  if [[ -L "$graphify_manifest" ]]; then
    unlink "$graphify_manifest"
  elif [[ -e "$graphify_manifest" && ! -f "$graphify_manifest" ]]; then
    fail "Graphify adapter 的 SKILL.md 不是一般檔案：$graphify_manifest"
  fi
  cp "$graphify_source/skill-codex.md" "$graphify_manifest"

  graphify_references="$graphify_dir/references"
  if [[ -L "$graphify_references" ]]; then
    unlink "$graphify_references"
  elif [[ -e "$graphify_references" ]]; then
    fail "Graphify adapter references 已存在且不是 symlink：$graphify_references"
  fi
  ln -s "../../sources/graphify/graphify/skills/codex/references" "$graphify_references"
  printf '已同步 Codex Graphify adapter：%s\n' "$graphify_dir"
  found=true
else
  graphify_dir="$skills_dir/graphify"
  graphify_manifest="$graphify_dir/SKILL.md"
  graphify_references="$graphify_dir/references"
  if [[ -f "$graphify_manifest" && -L "$graphify_references" && \
        "$(readlink "$graphify_references")" == '../../sources/graphify/graphify/skills/codex/references' ]]; then
    unlink "$graphify_references"
    rm "$graphify_manifest"
    rmdir "$graphify_dir"
    printf '已移除失效的 Codex Graphify adapter。\n'
  fi
fi

if [[ "$found" != true ]]; then
  printf 'sources/ 中沒有可用 skill。\n'
fi
