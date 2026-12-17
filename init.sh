#!/usr/bin/env bash
# workspace 初始化脚本。
# - 主 workspace：按 repos.txt 把子仓库 clone 到 repos/。
# - 任务 worktree：任务目录是本仓库的 git worktree，任务目录里的 repos/<仓库>
#   是主 workspace 的 repos/<仓库> 的子 worktree。
# - 生成 development/ 下的 skills 软链和目录权限，校验知识库索引。
# 兼容 macOS 自带的 bash 3.2。
set -euo pipefail

usage() {
  cat <<'EOF'
用法：
  ./init.sh [<仓库>...]                           初始化仓库，生成 skills 软链和目录权限
                                                  （主 workspace 里 clone；任务 worktree 里开子 worktree）
  ./init.sh --worktree <分支名> [<仓库>...]       开任务 worktree：全部仓库开子 worktree，
                                                  指定的仓库检出同名分支，其余仓库停在远端默认分支
  ./init.sh --remove-worktree <分支名> [--force]  删除任务 worktree；有未提交或未推送的改动时拒绝
  ./init.sh --prune                              清理主 workspace 和各子仓库里失效的 worktree 记录

分支名必须是 feature/<slug> 或 fix/<slug>，任务目录是 <主workspace>-<slug>，与主 workspace 同级。

通用参数：
  --dry-run   只打印会执行的改动，不执行
  -h, --help  显示本说明

环境变量：
  WORKSPACE_GIT_BASE  子仓库 clone 地址的前缀，默认取本仓库 origin 地址去掉最后一段
EOF
}

# ---------- 输出与执行 ----------

log()  { printf '%s\n' "$*"; }
warn() { printf 'warning: %s\n' "$*" >&2; }
die()  { printf 'error: %s\n' "$*" >&2; exit 1; }

DRY_RUN=0
# 执行一条改动命令；dry-run 时只打印
run() {
  if [ "$DRY_RUN" -eq 1 ]; then
    printf 'dry-run:'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

CLONED=0
WORKTREES=0
SKIPPED=0
FAILED=0
FAIL_LINES=""
fail() {
  FAILED=$((FAILED + 1))
  FAIL_LINES="${FAIL_LINES}  $1"$'\n'
  printf 'fail    %s\n' "$1"
}

# ---------- 参数 ----------

MODE="init"
BRANCH=""
FORCE=0
NAMES=""

set_mode() {
  [ "$MODE" = "init" ] || die "--worktree、--remove-worktree、--prune 只能用一个"
  MODE="$1"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --worktree)        set_mode worktree; BRANCH="${2:-}"; [ -n "$BRANCH" ] || die "--worktree 后面要跟分支名"; shift ;;
    --remove-worktree) set_mode remove;   BRANCH="${2:-}"; [ -n "$BRANCH" ] || die "--remove-worktree 后面要跟分支名"; shift ;;
    --prune)           set_mode prune ;;
    --force)           FORCE=1 ;;
    --dry-run)         DRY_RUN=1 ;;
    -h|--help)         usage; exit 0 ;;
    -*)                usage >&2; die "未知参数：$1" ;;
    *)                 NAMES="$NAMES $1" ;;
  esac
  shift
done

[ "$FORCE" -eq 0 ] || [ "$MODE" = "remove" ] || die "--force 只能和 --remove-worktree 一起用"
case "$MODE" in
  remove|prune) [ -z "$NAMES" ] || die "--remove-worktree、--prune 不接仓库名" ;;
esac

# ---------- 定位主 workspace ----------

ROOT="$(cd "$(dirname "$0")" && pwd -P)"
TOP="$(git -C "$ROOT" rev-parse --show-toplevel 2>/dev/null)" || die "$ROOT 不在 git 仓库里"
[ "$(cd "$TOP" && pwd -P)" = "$ROOT" ] || die "init.sh 必须在 workspace 根目录"
GIT_DIR_ABS="$(git -C "$ROOT" rev-parse --path-format=absolute --git-dir)"
COMMON_DIR="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir)"
MAIN="$(cd "$(dirname "$COMMON_DIR")" && pwd -P)"
IS_LINKED=0
[ "$GIT_DIR_ABS" = "$COMMON_DIR" ] || IS_LINKED=1

# ---------- 工具函数 ----------

# 读 repos.txt：去掉注释和空行，校验仓库名
read_repos() {
  local file="$1" line
  [ -f "$file" ] || die "找不到 $file"
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(printf '%s' "$line" | tr -d '[:space:]')"
    [ -n "$line" ] || continue
    printf '%s' "$line" | grep -Eq '^[A-Za-z0-9._-]+$' || die "$file 里的仓库名不合法：$line"
    case "$line" in .|..) die "$file 里的仓库名不合法：$line" ;; esac
    printf '%s\n' "$line"
  done < "$file"
}

# $1 是否在空白分隔的列表 $2 里
contains() {
  case " $(printf '%s' "$2" | tr '\n' ' ') " in *" $1 "*) return 0 ;; esac
  return 1
}

# 命令行指定的仓库必须都在清单里
check_names_in_list() {
  local list="$1" n
  for n in $NAMES; do
    contains "$n" "$list" || die "仓库 $n 不在 repos.txt 里"
  done
}

repo_url() {
  local base
  if [ -n "${WORKSPACE_GIT_BASE:-}" ]; then
    base="${WORKSPACE_GIT_BASE%/}"
  else
    base="$(git -C "$MAIN" remote get-url origin 2>/dev/null)" || die "主 workspace 没有 origin，设置 WORKSPACE_GIT_BASE"
    base="${base%/*}"
  fi
  printf '%s/%s.git' "$base" "$1"
}

# 目录本身是 git 工作树（含 worktree）的根才算
is_worktree_root() {
  local dir="$1" top real
  [ -d "$dir" ] || return 1
  top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null)" || return 1
  real="$(cd "$dir" && pwd -P)" || return 1
  top="$(cd "$top" && pwd -P)" || return 1
  [ "$top" = "$real" ]
}

# 输出远端默认分支，例如 origin/main
default_branch() {
  local repo="$1" ref
  ref="$(git -C "$repo" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)"
  if [ -z "$ref" ]; then
    git -C "$repo" remote set-head origin --auto >/dev/null 2>&1 || true
    ref="$(git -C "$repo" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)"
  fi
  [ -n "$ref" ] || return 1
  printf '%s' "$ref"
}

# 输出检出了分支 $2 的 worktree 路径（仓库 $1 的所有 worktree 里找）
worktree_of_branch() {
  git -C "$1" worktree list --porcelain | awk -v ref="branch refs/heads/$2" '
    /^worktree / { path = substr($0, 10) }
    $0 == ref    { print path; exit }'
}

# 在仓库 $1 开 worktree 到 $2，检出分支 $3：本地有就用，远端有就跟踪，都没有就从默认分支新建
add_worktree_on_branch() {
  local repo="$1" dest="$2" branch="$3" base
  if git -C "$repo" show-ref --verify --quiet "refs/heads/$branch"; then
    run git -C "$repo" worktree add "$dest" "$branch"
  elif git -C "$repo" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
    run git -C "$repo" worktree add --track -b "$branch" "$dest" "origin/$branch"
  else
    base="$(default_branch "$repo")" || { warn "$repo 找不到远端默认分支"; return 1; }
    run git -C "$repo" worktree add --no-track -b "$branch" "$dest" "$base"
  fi
}

# 把已存在、detached 且干净的子 worktree $1 切到分支 $2（规则同上）
switch_to_branch() {
  local dest="$1" branch="$2" base
  if git -C "$dest" symbolic-ref -q HEAD >/dev/null; then
    return 1   # 已经在别的分支上，不动
  fi
  [ -z "$(git -C "$dest" status --porcelain)" ] || return 1
  if git -C "$dest" show-ref --verify --quiet "refs/heads/$branch"; then
    run git -C "$dest" switch -q "$branch"
  elif git -C "$dest" show-ref --verify --quiet "refs/remotes/origin/$branch"; then
    run git -C "$dest" switch -q --track -c "$branch" "origin/$branch"
  else
    base="$(default_branch "$dest")" || return 1
    run git -C "$dest" switch -q --no-track -c "$branch" "$base"
  fi
}

# 主 workspace 必须已经把清单里的仓库全部 clone 下来
check_main_complete() {
  local list="$1" n missing=""
  for n in $list; do
    is_worktree_root "$MAIN/repos/$n" || missing="$missing $n"
  done
  [ -z "$missing" ] || die "主 workspace（${MAIN}）还缺这些仓库：${missing}。先在主 workspace 运行 ./init.sh"
}

# 版本号比较：$1 >= $2
version_ge() {
  awk -v a="$1" -v b="$2" 'BEGIN {
    na = split(a, x, "."); nb = split(b, y, ".")
    for (i = 1; i <= (na > nb ? na : nb); i++) {
      if ((x[i] + 0) > (y[i] + 0)) exit 0
      if ((x[i] + 0) < (y[i] + 0)) exit 1
    }
    exit 0 }'
}

# ---------- setup：skills 软链、目录权限、索引校验、版本检查 ----------

# 列出目录 $1 下带 SKILL.md 的子目录名
skill_names() {
  local d
  [ -d "$1" ] || return 0
  for d in "$1"/*/; do
    [ -f "${d}SKILL.md" ] && basename "$d"
  done
  return 0
}

DEV_PREFIX="../../skills/"
COMMON_PREFIX="../../../common/skills/"

# 在 $1 下建软链 $2 -> $3；已是本脚本的软链就更新，其他内容不动
ensure_link() {
  local dir="$1" name="$2" target="$3" path cur
  path="$dir/$name"
  if [ -L "$path" ]; then
    cur="$(readlink "$path")"
    [ "$cur" = "$target" ] && return 0
    case "$cur" in
      "$DEV_PREFIX"*|"$COMMON_PREFIX"*) run ln -sfn "$target" "$path"; return 0 ;;
    esac
    warn "$path 是指向 $cur 的软链，不是本脚本生成的，不动"
  elif [ -e "$path" ]; then
    warn "$path 已存在且不是软链（私人 skill？），不动；同名的团队 skill 不会生效"
  else
    run ln -s "$target" "$path"
  fi
}

setup_skills() {
  local w="$1" dev common wanted n host_dir entry cur
  dev="$(skill_names "$w/development/skills")"
  common="$(skill_names "$w/common/skills")"
  wanted="$dev"
  for n in $common; do
    if contains "$n" "$dev"; then
      warn "skill $n 在 development/ 和 common/ 都有，用 development/ 的"
    else
      wanted="$wanted $n"
    fi
  done
  for host_dir in "$w/development/.claude/skills" "$w/development/.agents/skills"; do
    [ -d "$host_dir" ] || run mkdir -p "$host_dir"
    for n in $dev; do ensure_link "$host_dir" "$n" "$DEV_PREFIX$n"; done
    for n in $common; do
      contains "$n" "$dev" || ensure_link "$host_dir" "$n" "$COMMON_PREFIX$n"
    done
    # 清理本脚本生成、但对应 skill 已删除的软链
    [ -d "$host_dir" ] || continue
    for entry in "$host_dir"/*; do
      [ -L "$entry" ] || continue
      cur="$(readlink "$entry")"
      case "$cur" in
        "$DEV_PREFIX"*|"$COMMON_PREFIX"*)
          contains "$(basename "$entry")" "$wanted" || run rm "$entry" ;;
      esac
    done
  done
  log "skills  $(printf '%s' "$wanted" | wc -w | tr -d ' ') 个已链接到 development/.claude/skills 和 development/.agents/skills"
}

json_escape() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }

write_file() {
  local path="$1" content="$2"
  if [ "$DRY_RUN" -eq 1 ]; then
    log "dry-run: 写入 $path"
  else
    mkdir -p "$(dirname "$path")"
    printf '%s' "$content" > "$path"
  fi
}

setup_permissions() {
  local w="$1" repos common f
  repos="$w/repos"
  common="$w/common"
  f="$w/development/.claude/settings.local.json"
  if [ ! -e "$f" ]; then
    write_file "$f" "{
  \"permissions\": {
    \"additionalDirectories\": [
      \"$(json_escape "$repos")\",
      \"$(json_escape "$common")\"
    ]
  }
}
"
    log "perm    已生成 $f"
  elif ! grep -qF "\"$(json_escape "$repos")\"" "$f" || ! grep -qF "\"$(json_escape "$common")\"" "$f"; then
    warn "$f 已存在，不覆盖；请在 permissions.additionalDirectories 里加上 \"$repos\" 和 \"$common\""
  fi
  f="$w/development/.codex/config.toml"
  if [ ! -e "$f" ]; then
    write_file "$f" "# init.sh 生成：放开 workspace 的 repos/ 和 common/
[sandbox_workspace_write]
writable_roots = [\"$(json_escape "$repos")\", \"$(json_escape "$common")\"]
"
    log "perm    已生成 $f"
  elif ! grep -qF "\"$(json_escape "$repos")\"" "$f"; then
    warn "$f 已存在，不覆盖；请在 sandbox_workspace_write.writable_roots 里加上 \"$repos\" 和 \"$common\""
  fi
}

# 索引里每个「- 路径：说明」的路径都必须存在
check_indexes() {
  local w="$1" idx dir n line rel
  for idx in "$w/common/knowledge_base/INDEX.md" "$w/development/knowledge_base/INDEX.md"; do
    [ -f "$idx" ] || continue
    dir="$(dirname "$idx")"
    n=0
    while IFS= read -r line || [ -n "$line" ]; do
      n=$((n + 1))
      case "$line" in
        "- "*"："*)
          rel="${line#- }"
          rel="${rel%%：*}"
          [ -e "$dir/$rel" ] || fail "${idx#"$w"/}:$n 指向的 $rel 不存在"
          ;;
      esac
    done < "$idx"
  done
}

check_versions() {
  local v
  if command -v claude >/dev/null 2>&1; then
    v="$(claude --version 2>/dev/null | awk '{print $1}')"
    if [ -n "$v" ] && ! version_ge "$v" "2.1.277"; then
      warn "Claude Code $v 低于 2.1.277，读不到 AGENTS.md，请升级"
    fi
  fi
}

setup_workspace() {
  local w="$1"
  if [ ! -d "$w" ]; then
    log "dry-run: 跳过 $w 的 setup（目录还不存在）"
    return 0
  fi
  setup_skills "$w"
  setup_permissions "$w"
  check_indexes "$w"
  check_versions
}

summary() {
  log ""
  log "汇总：clone $CLONED 个，新开子 worktree $WORKTREES 个，跳过 $SKIPPED 个，失败 $FAILED 个"
  if [ "$FAILED" -gt 0 ]; then
    printf '%s' "$FAIL_LINES"
    exit 1
  fi
}

# ---------- 各模式 ----------

cmd_init() {
  local list n dest src base targets
  list="$(read_repos "$ROOT/repos.txt")"
  check_names_in_list "$list"
  targets="${NAMES:-$list}"
  if [ "$IS_LINKED" -eq 1 ]; then
    check_main_complete "$list"
  fi
  for n in $targets; do
    dest="$ROOT/repos/$n"
    if [ -e "$dest" ]; then
      if is_worktree_root "$dest"; then
        SKIPPED=$((SKIPPED + 1)); log "skip    ${n}（已存在）"
      else
        fail "${n}：$dest 已存在但不是 git 仓库，不覆盖"
      fi
      continue
    fi
    if [ "$IS_LINKED" -eq 0 ]; then
      log "clone   $n ← $(repo_url "$n")"
      if run git clone -q -- "$(repo_url "$n")" "$dest"; then
        CLONED=$((CLONED + 1))
      else
        fail "${n}：git clone 失败"
      fi
    else
      src="$MAIN/repos/$n"
      run git -C "$src" fetch -q origin || { fail "${n}：fetch 失败"; continue; }
      if base="$(default_branch "$src")" && run git -C "$src" worktree add -q --detach "$dest" "$base"; then
        WORKTREES=$((WORKTREES + 1)); log "worktree ${n}（detached，${base}）"
      else
        fail "${n}：开子 worktree 失败"
      fi
    fi
  done
  setup_workspace "$ROOT"
  summary
}

cmd_worktree() {
  local slug list task existing n src dest base
  case "$BRANCH" in
    feature/*|fix/*) slug="${BRANCH#*/}" ;;
    *) die "分支名必须是 feature/<slug> 或 fix/<slug>：$BRANCH" ;;
  esac
  printf '%s' "$slug" | grep -Eq '^[a-z0-9][a-z0-9._-]*$' || die "slug 只能用小写字母、数字和 ._-：$slug"
  git check-ref-format --branch "$BRANCH" >/dev/null 2>&1 || die "分支名不合法：$BRANCH"

  list="$(read_repos "$MAIN/repos.txt")"
  check_main_complete "$list"
  check_names_in_list "$list"
  task="$(dirname "$MAIN")/$(basename "$MAIN")-$slug"

  # 预检：任何冲突都在动手之前报出来，避免留下半成品目录
  local conflicts="" e
  e="$(worktree_of_branch "$MAIN" "$BRANCH")"
  if [ -n "$e" ] && [ "$e" != "$task" ]; then
    conflicts="${conflicts}  workspace：分支 $BRANCH 已在 $e 检出"$'\n'
  elif [ -z "$e" ] && [ -e "$task" ]; then
    conflicts="${conflicts}  workspace：$task 已存在，但不是分支 $BRANCH 的 worktree"$'\n'
  fi
  for n in $NAMES; do
    dest="$task/repos/$n"
    e="$(worktree_of_branch "$MAIN/repos/$n" "$BRANCH")"
    if [ -n "$e" ] && [ "$e" != "$dest" ]; then
      conflicts="${conflicts}  ${n}：分支 $BRANCH 已在 $e 检出"$'\n'
    elif [ -z "$e" ] && [ -e "$dest" ]; then
      if git -C "$dest" symbolic-ref -q HEAD >/dev/null || [ -n "$(git -C "$dest" status --porcelain)" ]; then
        conflicts="${conflicts}  ${n}：$dest 已存在，且不是干净的 detached HEAD，不能切到 $BRANCH"$'\n'
      fi
    fi
  done
  if [ -n "$conflicts" ]; then
    printf '有以下冲突，没有做任何改动：\n%s' "$conflicts" >&2
    exit 1
  fi

  # workspace 本身
  run git -C "$MAIN" fetch -q origin
  existing="$(worktree_of_branch "$MAIN" "$BRANCH")"
  if [ -n "$existing" ]; then
    [ "$existing" = "$task" ] || die "分支 $BRANCH 已在 $existing 检出"
    log "skip    workspace（$task 已存在）"
  else
    [ ! -e "$task" ] || die "$task 已存在，但不是分支 $BRANCH 的 worktree"
    add_worktree_on_branch "$MAIN" "$task" "$BRANCH" || die "开 workspace worktree 失败"
    log "worktree workspace → ${task}（${BRANCH}）"
  fi

  # 全部子仓库
  for n in $list; do
    src="$MAIN/repos/$n"
    dest="$task/repos/$n"
    run git -C "$src" fetch -q origin || { fail "${n}：fetch 失败"; continue; }
    if contains "$n" "$NAMES"; then
      existing="$(worktree_of_branch "$src" "$BRANCH")"
      if [ -n "$existing" ]; then
        if [ "$existing" = "$dest" ]; then
          SKIPPED=$((SKIPPED + 1)); log "skip    ${n}（已在 ${BRANCH}）"
        else
          fail "${n}：分支 $BRANCH 已在 $existing 检出"
        fi
      elif [ -e "$dest" ]; then
        if switch_to_branch "$dest" "$BRANCH"; then
          log "switch  $n → $BRANCH"
        else
          fail "${n}：$dest 已存在，且不是干净的 detached HEAD，不切换分支"
        fi
      elif add_worktree_on_branch "$src" "$dest" "$BRANCH"; then
        WORKTREES=$((WORKTREES + 1)); log "worktree ${n}（${BRANCH}）"
      else
        fail "${n}：开子 worktree 失败"
      fi
    else
      if [ -e "$dest" ]; then
        SKIPPED=$((SKIPPED + 1)); log "skip    ${n}（已存在）"
      elif base="$(default_branch "$src")" && run git -C "$src" worktree add -q --detach "$dest" "$base"; then
        WORKTREES=$((WORKTREES + 1)); log "worktree ${n}（detached，${base}）"
      else
        fail "${n}：开子 worktree 失败"
      fi
    fi
  done

  setup_workspace "$task"
  summary
  log "下一步：cd $task/development && claude"
}

# 检查 worktree $1 是否干净；不干净时输出原因
dirty_reason() {
  local d="$1" changes ahead
  changes="$(git -C "$d" status --porcelain | wc -l | tr -d ' ')"
  ahead="$(git -C "$d" rev-list --count HEAD --not --remotes)"
  [ "$changes" -eq 0 ] || printf '%s 个文件有未提交的改动；' "$changes"
  [ "$ahead" -eq 0 ] || printf '%s 个提交不在任何远端分支上；' "$ahead"
}

cmd_remove() {
  local task cwd d reason problems="" subs="" owner ans force_flag=""
  task="$(worktree_of_branch "$MAIN" "$BRANCH")"
  [ -n "$task" ] || die "没有找到检出分支 $BRANCH 的 workspace worktree"
  [ "$task" != "$MAIN" ] || die "不能删除主 workspace"
  cwd="$(pwd -P)"
  case "$cwd/" in "$task/"*) die "当前目录在要删除的 $task 里，请到主 workspace 运行" ;; esac
  [ "$ROOT" != "$task" ] || die "请用主 workspace 的 init.sh 删除：$MAIN/init.sh --remove-worktree $BRANCH"

  # 先检查，全部通过才删除
  reason="$(dirty_reason "$task")"
  [ -z "$reason" ] || problems="${problems}  workspace：${reason}"$'\n'
  for d in "$task"/repos/*; do
    [ -e "$d" ] || continue
    if ! is_worktree_root "$d"; then
      problems="${problems}  repos/$(basename "$d")：不是 git worktree，请手动处理"$'\n'
      continue
    fi
    owner="$(dirname "$(git -C "$d" rev-parse --path-format=absolute --git-common-dir)")"
    if [ "$owner" = "$d" ]; then
      problems="${problems}  repos/$(basename "$d")：是独立 clone，不是子 worktree，请手动处理"$'\n'
      continue
    fi
    reason="$(dirty_reason "$d")"
    [ -z "$reason" ] || problems="${problems}  repos/$(basename "$d")：${reason}"$'\n'
    subs="$subs $d"
  done

  if [ -n "$problems" ]; then
    printf '%s 有以下问题：\n%s' "$task" "$problems" >&2
    case "$problems" in *"请手动处理"*) die "拒绝删除" ;; esac
    [ "$FORCE" -eq 1 ] || die "拒绝删除。确认不要这些改动时加 --force"
    if [ "$DRY_RUN" -eq 0 ]; then
      printf '上面的改动会全部丢失，输入 yes 继续：' >&2
      read -r ans < /dev/tty || ans=""
      [ "$ans" = "yes" ] || die "已取消"
    fi
    force_flag="--force"
  fi

  for d in $subs; do
    owner="$(dirname "$(git -C "$d" rev-parse --path-format=absolute --git-common-dir)")"
    run git -C "$owner" worktree remove $force_flag "$d"
    log "remove  repos/$(basename "$d")"
  done
  run git -C "$MAIN" worktree remove $force_flag "$task"
  log "remove  $task"
  cmd_prune_quiet
  log "本地分支 $BRANCH 保留；要接着做时运行 ./init.sh --worktree $BRANCH <仓库>..."
}

cmd_prune_quiet() {
  local d
  run git -C "$MAIN" worktree prune
  for d in "$MAIN"/repos/*; do
    is_worktree_root "$d" && run git -C "$d" worktree prune
  done
  return 0
}

cmd_prune() {
  local d
  run git -C "$MAIN" worktree prune -v
  for d in "$MAIN"/repos/*; do
    is_worktree_root "$d" && run git -C "$d" worktree prune -v
  done
  log "prune 完成"
}

case "$MODE" in
  init)     cmd_init ;;
  worktree) cmd_worktree ;;
  remove)   cmd_remove ;;
  prune)    cmd_prune ;;
esac
