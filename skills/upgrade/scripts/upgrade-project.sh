#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: upgrade-project.sh [--check] [--project <path>]

Upgrade the managed llm-wiki project structure in place. The default mode
applies the upgrade; --check reports drift without writing files and exits 10
when an upgrade is available.
USAGE
}

mode=apply
project=.
while [ "$#" -gt 0 ]; do
  case "$1" in
    --check)
      mode=check
      shift
      ;;
    --project)
      [ "$#" -ge 2 ] || { usage >&2; exit 2; }
      project="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'llm-wiki: unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

root="$(git -C "$project" rev-parse --show-toplevel 2>/dev/null || true)"
if [ -z "$root" ] || [ ! -d "$root/.llm-wiki" ] || [ ! -d "$root/wiki" ]; then
  printf 'llm-wiki: project is not bootstrapped (expected .llm-wiki/ and wiki/)\n' >&2
  exit 1
fi

config_path="$root/.llm-wiki/config.json"
config_needs_create=0
config_from_shared=0
common_dir="$(git -C "$root" rev-parse --path-format=absolute --git-common-dir)"
shared_state_dir="$common_dir/llm-wiki"
shared_post_path="$shared_state_dir/post-commit-refresh.sh"
shared_compile_path="$shared_state_dir/compile-log.sh"
shared_config_path="$shared_state_dir/config.json"
hook_path="$(git -C "$root" rev-parse --path-format=absolute --git-path hooks/post-commit)"
shared_headless_agent=""
if [ -f "$shared_config_path" ]; then
  shared_headless_agent="$(
    sed -nE 's/.*"headless_agent"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' \
      "$shared_config_path" | head -n 1
  )"
  case "$shared_headless_agent" in
    codex|claude|pi|opencode) ;;
    *)
      printf 'llm-wiki: unsupported or missing headless_agent in shared Git config: %s\n' \
        "$shared_config_path" >&2
      exit 1
      ;;
  esac
fi

infer_legacy_owner() {
  local file historical_commit historical_owner="" candidate_owner owners=()
  local codex_found=0 claude_found=0 pi_found=0 opencode_found=0
  local legacy_scripts=(
    "$root/.llm-wiki/refresh-wiki.sh"
    "$root/.llm-wiki/post-commit-refresh.sh"
  )

  for file in "${legacy_scripts[@]}"; do
    [ -f "$file" ] || continue
    # The pattern is intentionally literal; it detects the modern dispatcher.
    # shellcheck disable=SC2016
    if [ "$file" = "$root/.llm-wiki/post-commit-refresh.sh" ] && \
       grep -Fq 'case "$headless_agent" in' "$file"; then
      continue
    fi
    grep -Eq '(^|[^[:alnum:]_])codex[[:space:]]+exec([[:space:]]|$)' "$file" && codex_found=1
    grep -Eq '(^|[^[:alnum:]_])claude[[:space:]]+-p([[:space:]]|$)' "$file" && claude_found=1
    grep -Eq '(^|[^[:alnum:]_])pi[[:space:]]+(-p|--print)([[:space:]]|$)' "$file" && pi_found=1
    grep -Eq '(^|[^[:alnum:]_])opencode[[:space:]]+run([[:space:]]|$)' "$file" && opencode_found=1
  done

  while IFS= read -r historical_commit; do
    [ -n "$historical_commit" ] || continue
    candidate_owner="$(
      git -C "$root" show "$historical_commit:.llm-wiki/config.json" 2>/dev/null |
        sed -nE 's/.*"headless_agent"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' |
        head -n 1
    )"
    case "$candidate_owner" in
      codex|claude|pi|opencode)
        historical_owner="$candidate_owner"
        break
        ;;
    esac
  done < <(
    git -C "$root" log HEAD --diff-filter=AM --format=%H -- \
      .llm-wiki/config.json 2>/dev/null || true
  )
  if [ -n "$historical_owner" ]; then
    case "$historical_owner" in
      codex) codex_found=1 ;;
      claude) claude_found=1 ;;
      pi) pi_found=1 ;;
      opencode) opencode_found=1 ;;
    esac
  else
    # A checkout may sit on a defensive branch that predates bootstrap. Fall
    # back to all reachable refs, but refuse conflicting historical owners.
    while IFS= read -r historical_commit; do
      [ -n "$historical_commit" ] || continue
      candidate_owner="$(
        git -C "$root" show "$historical_commit:.llm-wiki/config.json" 2>/dev/null |
          sed -nE 's/.*"headless_agent"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' |
          head -n 1
      )"
      case "$candidate_owner" in
        codex) codex_found=1 ;;
        claude) claude_found=1 ;;
        pi) pi_found=1 ;;
        opencode) opencode_found=1 ;;
      esac
    done < <(
      git -C "$root" log --all --diff-filter=AM --format=%H -- \
        .llm-wiki/config.json 2>/dev/null || true
    )
  fi

  [ "$codex_found" -eq 0 ] || owners+=(codex)
  [ "$claude_found" -eq 0 ] || owners+=(claude)
  [ "$pi_found" -eq 0 ] || owners+=(pi)
  [ "$opencode_found" -eq 0 ] || owners+=(opencode)
  if [ "${#owners[@]}" -ne 1 ]; then
    if [ "${#owners[@]}" -eq 0 ]; then
      printf 'llm-wiki: cannot create .llm-wiki/config.json: no headless owner was found in legacy scripts or config history; restore the config or choose codex, claude, pi, or opencode explicitly\n' >&2
    else
      printf 'llm-wiki: cannot create .llm-wiki/config.json: multiple headless owners were found in legacy .llm-wiki scripts (%s); remove the ambiguity or create the config explicitly\n' "${owners[*]}" >&2
    fi
    return 1
  fi
  printf '%s\n' "${owners[0]}"
}

if [ -f "$config_path" ]; then
  headless_agent="$(
    sed -nE 's/.*"headless_agent"[[:space:]]*:[[:space:]]*"([^"]+)".*/\1/p' \
      "$config_path" | head -n 1
  )"
  case "$headless_agent" in
    codex|claude|pi|opencode) ;;
    *)
      printf 'llm-wiki: unsupported or missing headless_agent in .llm-wiki/config.json\n' >&2
      exit 1
      ;;
  esac
else
  if [ -n "$shared_headless_agent" ]; then
    headless_agent="$shared_headless_agent"
    config_from_shared=1
  else
    headless_agent="$(infer_legacy_owner)" || exit 1
  fi
  config_needs_create=1
fi

if [ -n "$shared_headless_agent" ] && [ "$shared_headless_agent" != "$headless_agent" ]; then
  printf 'llm-wiki: refusing to replace canonical shared owner %s with branch-local owner %s; reconcile .llm-wiki/config.json from the canonical checkout first\n' \
    "$shared_headless_agent" "$headless_agent" >&2
  exit 1
fi

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
plugin_root="$(cd "$script_dir/../../.." && pwd)"
post_template="$plugin_root/templates/post-commit-refresh.sh"
refresh_template="$plugin_root/templates/refresh-wiki.sh"
compile_template="$plugin_root/templates/compile-log.sh"
scheduler_template="$plugin_root/templates/install-systemd-scheduler.sh"
for template in "$post_template" "$refresh_template" "$compile_template" "$scheduler_template"; do
  if [ ! -f "$template" ]; then
    printf 'llm-wiki: bundled template missing: %s\n' "$template" >&2
    exit 1
  fi
done

HOOK_BEGIN='# BEGIN LLM WIKI POST-COMMIT'
HOOK_END='# END LLM WIKI POST-COMMIT'
LOG_BEGIN='<!-- BEGIN GENERATED WIKI LOG FRAGMENTS -->'
LOG_END='<!-- END GENERATED WIKI LOG FRAGMENTS -->'

managed_hook_block() {
  cat <<'HOOK'
# BEGIN LLM WIKI POST-COMMIT
if [ "${HIVE_SKIP_LLM_WIKI_POST_COMMIT:-}" != "1" ]; then
  llm_wiki_project_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
  llm_wiki_common_dir="$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null || true)"
  llm_wiki_shared_runner="$llm_wiki_common_dir/llm-wiki/post-commit-refresh.sh"
  if [ -x "$llm_wiki_shared_runner" ]; then
    "$llm_wiki_shared_runner" --project "$llm_wiki_project_root" >/dev/null 2>&1 &
  elif [ -x ".llm-wiki/post-commit-refresh.sh" ]; then
    ".llm-wiki/post-commit-refresh.sh" >/dev/null 2>&1 &
  fi
  unset llm_wiki_project_root llm_wiki_common_dir llm_wiki_shared_runner
fi
# END LLM WIKI POST-COMMIT
HOOK
}

validate_hook_markers() {
  [ -f "$hook_path" ] || return 0
  local line inside=0
  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$line" = "$HOOK_BEGIN" ]; then
      if [ "$inside" -eq 1 ]; then
        printf 'llm-wiki: refusing to rewrite nested post-commit hook markers: %s\n' "$hook_path" >&2
        return 1
      fi
      inside=1
    elif [ "$line" = "$HOOK_END" ]; then
      if [ "$inside" -eq 0 ]; then
        printf 'llm-wiki: refusing to rewrite misordered post-commit hook markers: %s\n' "$hook_path" >&2
        return 1
      fi
      inside=0
    fi
  done <"$hook_path"
  if [ "$inside" -eq 1 ]; then
    printf 'llm-wiki: refusing to rewrite unmatched post-commit hook markers: %s\n' "$hook_path" >&2
    return 1
  fi
}

render_hook() {
  local output="$1" line inside=0 inserted=0
  : >"$output"
  if [ ! -f "$hook_path" ]; then
    printf '#!/usr/bin/env bash\n' >>"$output"
    managed_hook_block >>"$output"
    return
  fi

  while IFS= read -r line || [ -n "$line" ]; do
    if [ "$line" = "$HOOK_BEGIN" ]; then
      if [ "$inserted" -eq 0 ]; then
        managed_hook_block >>"$output"
        inserted=1
      fi
      inside=1
      continue
    fi
    if [ "$inside" -eq 1 ]; then
      if [ "$line" = "$HOOK_END" ]; then
        inside=0
      fi
      continue
    fi
    printf '%s\n' "$line" >>"$output"
  done <"$hook_path"

  if [ "$inserted" -eq 0 ]; then
    [ ! -s "$output" ] || printf '\n' >>"$output"
    managed_hook_block >>"$output"
  fi
}

validate_hook_markers

validate_log_markers() {
  log_needs_migration=0
  [ -f "$root/wiki/log.md" ] || { log_needs_migration=1; return 0; }

  local line inside=0 begins=0 ends=0 seen=0 reason=""
  while IFS= read -r line || [ -n "$line" ]; do
    if [[ "$line" == *"$LOG_BEGIN"* ]]; then
      seen=1
      begins=$((begins + 1))
      if [ "$line" != "$LOG_BEGIN" ] || [ "$inside" -eq 1 ] || [ "$begins" -gt 1 ]; then
        reason="nested, duplicate, or noncanonical BEGIN marker"
        break
      fi
      inside=1
    fi
    if [[ "$line" == *"$LOG_END"* ]]; then
      seen=1
      ends=$((ends + 1))
      if [ "$line" != "$LOG_END" ] || [ "$inside" -eq 0 ] || [ "$ends" -gt 1 ]; then
        reason="misordered, duplicate, or noncanonical END marker"
        break
      fi
      inside=0
    fi
  done <"$root/wiki/log.md"

  if [ -z "$reason" ] && { [ "$inside" -ne 0 ] || { [ "$seen" -eq 1 ] && { [ "$begins" -ne 1 ] || [ "$ends" -ne 1 ]; }; }; }; then
    reason="unmatched generated-log marker"
  fi
  if [ -n "$reason" ]; then
    printf 'llm-wiki: refusing to migrate malformed generated-log markers (%s): %s\n' "$reason" "$root/wiki/log.md" >&2
    return 1
  fi
  [ "$seen" -eq 1 ] || log_needs_migration=1
}

validate_log_markers
tmp_dir="$(mktemp -d)"
refresh_lock_ref="${LLM_WIKI_LOCK_REF:-refs/llm-wiki/refresh-lock}"
lock_owner_oid=""

cleanup() {
  if [ -n "$lock_owner_oid" ]; then
    git -C "$root" update-ref -d "$refresh_lock_ref" "$lock_owner_oid" \
      >/dev/null 2>&1 || true
  fi
  rm -rf "$tmp_dir"
}
trap cleanup EXIT
rendered_hook="$tmp_dir/post-commit"
render_hook "$rendered_hook"
compiled_log="$tmp_dir/log.md"

render_config() {
  cat <<JSON
{
  "headless_agent": "$headless_agent",
  "context_agents": ["claude", "codex", "pi"],
  "main_wiki_path": null,
  "created_by": "$headless_agent"
}
JSON
}

render_migrated_log() {
  local output="$1" compile_root="$tmp_dir/compile-root" legacy=""
  mkdir -p "$compile_root/wiki"
  if [ -d "$root/wiki/log.d" ]; then
    ln -s "$root/wiki/log.d" "$compile_root/wiki/log.d"
  else
    mkdir -p "$compile_root/wiki/log.d"
  fi
  bash "$compile_template" "$compile_root" --print >"$output"
  if [ -f "$root/wiki/log.md" ]; then
    legacy="$(
      LC_ALL=C awk '
        NR == 1 && $0 == "# Wiki Changelog" { in_header = 1; next }
        in_header && /^[[:space:]]*$/ { next }
        in_header && $0 == "Append-only log of all wiki operations." { in_header = 0; next }
        { in_header = 0; print }
      ' "$root/wiki/log.md" |
        LC_ALL=C awk '{ buf = (NR == 1 ? $0 : buf "\n" $0) }
          END { gsub(/^[[:space:]]+/, "", buf); gsub(/[[:space:]]+$/, "", buf); printf "%s", buf }'
    )"
  fi
  [ -z "$legacy" ] || printf '\n%s\n' "$legacy" >>"$output"
}

pin_existing_queued_sources() {
  local path name queued_sha update_line batch_size batch_count=0
  local updates="$tmp_dir/source-pin-updates" transaction="$tmp_dir/source-pins"
  batch_size="${LLM_WIKI_MAX_SOURCE_PIN_BATCH:-64}"
  [[ "$batch_size" =~ ^[1-9][0-9]*$ ]] || batch_size=64
  {
    shopt -s nullglob
    for path in \
      "$shared_state_dir/pending"/* \
      "$shared_state_dir/failed"/* \
      "$shared_state_dir/pending"/.[0-9a-fA-F]*.*; do
      [ -f "$path" ] || continue
      name="$(basename "$path")"
      queued_sha=""
      IFS=$'\t' read -r queued_sha _ <"$path" || true
      # A pre-upgrade worker may have stopped after writing the atomic temp but
      # before renaming it into the visible queue. Pin only temps that the
      # runtime can recover: a strict .<sha>.<pid> name whose record starts with
      # the same SHA. Leave incomplete and unrecognized files untouched.
      if [[ "$name" == .* ]]; then
        if [[ ! "$name" =~ ^\.([0-9a-fA-F]{40,64})\.[0-9]+$ ]] || \
           [ "$queued_sha" != "${BASH_REMATCH[1]:-}" ]; then
          continue
        fi
      fi
      if [[ "$queued_sha" =~ ^[0-9a-fA-F]{40,64}$ ]] && \
         git -C "$root" cat-file -e "${queued_sha}^{commit}" 2>/dev/null; then
        printf 'update refs/llm-wiki/sources/%s %s\n' "$queued_sha" "$queued_sha"
      else
        printf 'llm-wiki: warning: queued source is not an available commit: %s\n' \
          "${queued_sha:-unknown}" >&2
      fi
    done
    shopt -u nullglob
  } | LC_ALL=C sort -u >"$updates"
  : >"$transaction"
  while IFS= read -r update_line; do
    if [ "$batch_count" -eq 0 ]; then
      printf 'start\n' >"$transaction"
    fi
    printf '%s\n' "$update_line" >>"$transaction"
    batch_count=$((batch_count + 1))
    if [ "$batch_count" -ge "$batch_size" ]; then
      printf 'commit\n' >>"$transaction"
      git -C "$root" update-ref --stdin <"$transaction" || return 1
      batch_count=0
    fi
  done <"$updates"
  if [ "$batch_count" -gt 0 ]; then
    printf 'commit\n' >>"$transaction"
    git -C "$root" update-ref --stdin <"$transaction"
  fi
}

process_identity() {
  local pid="$1"
  if [ -r "/proc/$pid/stat" ]; then
    awk '{print $22}' "/proc/$pid/stat" 2>/dev/null || true
  else
    ps -o lstart= -p "$pid" 2>/dev/null |
      sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//'
  fi
}

lock_owner_stale() {
  local owner_oid="$1" owner pid identity current_identity
  owner="$(git -C "$root" cat-file -p "$owner_oid" 2>/dev/null || true)"
  IFS='|' read -r pid _ identity _ <<<"$owner"
  if [[ "$pid" =~ ^[0-9]+$ ]] && kill -0 "$pid" 2>/dev/null; then
    current_identity="$(process_identity "$pid")"
    if [ -z "$identity" ] || [ -z "$current_identity" ] || \
       [ "$identity" = "$current_identity" ]; then
      return 1
    fi
  fi
  return 0
}

acquire_refresh_lock() {
  local wait_seconds deadline now owner current_oid expected_oid zero_oid
  wait_seconds="${LLM_WIKI_LOCK_WAIT_SECONDS:-60}"
  [[ "$wait_seconds" =~ ^[0-9]+$ ]] || wait_seconds=60
  now="$(date +%s 2>/dev/null || echo 0)"
  deadline="$((now + wait_seconds))"
  owner="$$|$now|$(process_identity "$$")|${RANDOM:-0}"
  lock_owner_oid="$(printf '%s\n' "$owner" | git -C "$root" hash-object -w --stdin)"
  zero_oid="${lock_owner_oid//?/0}"

  while true; do
    current_oid="$(git -C "$root" rev-parse --verify --quiet "$refresh_lock_ref" 2>/dev/null || true)"
    if [ -z "$current_oid" ] || lock_owner_stale "$current_oid"; then
      expected_oid="${current_oid:-$zero_oid}"
      if git -C "$root" update-ref \
           "$refresh_lock_ref" "$lock_owner_oid" "$expected_oid" \
           2>/dev/null; then
        return 0
      fi
    fi
    now="$(date +%s 2>/dev/null || echo 0)"
    [ "$now" -ge "$deadline" ] && return 1
    sleep 1
  done
}

collect_linked_refresh_upgrades() {
  local record worktree_path
  local worktree_list="$tmp_dir/worktree-list"
  linked_refresh_upgrades=()
  git -C "$root" worktree list --porcelain -z >"$worktree_list"
  while IFS= read -r -d '' record; do
    case "$record" in
      worktree\ *) worktree_path="${record#worktree }" ;;
      *) continue ;;
    esac
    [ "$worktree_path" != "$root" ] || continue
    [ "$worktree_path" != "$shared_state_dir/refresh-worktree" ] || continue
    [ -d "$worktree_path/.llm-wiki" ] || continue
    [ ! -L "$worktree_path/.llm-wiki" ] || continue
    [ -d "$worktree_path/wiki" ] || continue
    if [ ! -x "$worktree_path/.llm-wiki/refresh-wiki.sh" ] || \
       ! cmp -s "$refresh_template" "$worktree_path/.llm-wiki/refresh-wiki.sh"; then
      linked_refresh_upgrades+=("$worktree_path")
    fi
  done <"$worktree_list"
}

append_linked_refresh_changes() {
  local worktree_path change existing item
  for worktree_path in "${linked_refresh_upgrades[@]}"; do
    change="linked worktree scheduler wrapper: $worktree_path/.llm-wiki/refresh-wiki.sh"
    existing=0
    for item in "${changes[@]}"; do
      if [ "$item" = "$change" ]; then
        existing=1
        break
      fi
    done
    [ "$existing" -eq 1 ] || changes+=("$change")
  done
}

if [ "$config_needs_create" -eq 1 ]; then
  rendered_config="$tmp_dir/config.json"
  if [ "$config_from_shared" -eq 1 ]; then
    cp "$shared_config_path" "$rendered_config"
  else
    render_config >"$rendered_config"
  fi
  canonical_config_source="$rendered_config"
else
  canonical_config_source="$config_path"
fi
if [ "$log_needs_migration" -eq 1 ]; then
  render_migrated_log "$compiled_log"
fi

changes=()
if [ "$config_needs_create" -eq 1 ]; then
  changes+=(".llm-wiki/config.json (inferred owner: $headless_agent)")
fi
post_needs_upgrade=0
if [ ! -x "$root/.llm-wiki/post-commit-refresh.sh" ] || \
   ! cmp -s "$post_template" "$root/.llm-wiki/post-commit-refresh.sh"; then
  post_needs_upgrade=1
  changes+=(".llm-wiki/post-commit-refresh.sh")
fi
refresh_needs_upgrade=0
if [ ! -x "$root/.llm-wiki/refresh-wiki.sh" ] || \
   ! cmp -s "$refresh_template" "$root/.llm-wiki/refresh-wiki.sh"; then
  refresh_needs_upgrade=1
  changes+=(".llm-wiki/refresh-wiki.sh")
fi
scheduler_script_needs_upgrade=0
if [ ! -x "$root/.llm-wiki/install-systemd-scheduler.sh" ] || \
   ! cmp -s "$scheduler_template" "$root/.llm-wiki/install-systemd-scheduler.sh"; then
  scheduler_script_needs_upgrade=1
  changes+=(".llm-wiki/install-systemd-scheduler.sh")
fi
linked_refresh_upgrades=()
collect_linked_refresh_upgrades
append_linked_refresh_changes
compile_needs_upgrade=0
if [ ! -x "$root/.llm-wiki/compile-log.sh" ] || \
   ! cmp -s "$compile_template" "$root/.llm-wiki/compile-log.sh"; then
  compile_needs_upgrade=1
  changes+=(".llm-wiki/compile-log.sh")
fi
shared_post_needs_upgrade=0
if [ ! -x "$shared_post_path" ] || ! cmp -s "$post_template" "$shared_post_path"; then
  shared_post_needs_upgrade=1
  changes+=("shared Git refresh runner")
fi
shared_compile_needs_upgrade=0
if [ ! -x "$shared_compile_path" ] || ! cmp -s "$compile_template" "$shared_compile_path"; then
  shared_compile_needs_upgrade=1
  changes+=("shared Git changelog compiler")
fi
shared_config_needs_upgrade=0
if [ ! -f "$shared_config_path" ] || ! cmp -s "$canonical_config_source" "$shared_config_path"; then
  shared_config_needs_upgrade=1
  changes+=("shared Git owner config")
fi
if [ ! -d "$root/wiki/log.d" ]; then
  changes+=("wiki/log.d/")
fi
if [ "$log_needs_migration" -eq 1 ]; then
  changes+=("wiki/log.md")
fi
hook_needs_upgrade=0
if [ ! -x "$hook_path" ] || ! cmp -s "$rendered_hook" "$hook_path"; then
  hook_needs_upgrade=1
  changes+=("post-commit hook")
fi
scheduler_status=0
"$scheduler_template" --check --project "$root" >/dev/null 2>&1 || scheduler_status=$?
case "$scheduler_status" in
  0) ;;
  10) changes+=("bounded repository-wide systemd scheduler") ;;
  20) changes+=("bounded repository-wide systemd scheduler (blocked: flock is required)") ;;
  *)
    printf 'llm-wiki: could not inspect the systemd scheduler\n' >&2
    exit 1
    ;;
esac

if [ "$mode" = check ]; then
  if [ "${#changes[@]}" -eq 0 ]; then
    printf 'llm-wiki: project structure is current: %s\n' "$root"
    exit 0
  fi
  printf 'llm-wiki: upgrade available: %s\n' "$root"
  printf '  - %s\n' "${changes[@]}"
  exit 10
fi

mkdir -p "$shared_state_dir"
if ! acquire_refresh_lock; then
  printf 'llm-wiki: upgrade deferred; refresh worker lock is busy\n' >&2
  exit 1
fi

if ! pin_existing_queued_sources; then
  printf 'llm-wiki: could not pin existing queued source commits\n' >&2
  exit 1
fi

# Re-enumerate registered worktrees under the shared refresh lock. A newly
# attached bootstrapped worktree must receive the same canonical scheduler
# wrapper during this repository-wide upgrade.
collect_linked_refresh_upgrades
append_linked_refresh_changes

if [ "${#changes[@]}" -eq 0 ]; then
  printf 'llm-wiki: already current: %s\n' "$root"
  exit 0
fi

mkdir -p "$root/.llm-wiki" "$root/wiki/log.d" "$shared_state_dir" "$(dirname "$hook_path")"
if [ "$config_needs_create" -eq 1 ]; then
  install -m 0644 "$rendered_config" "$config_path"
fi
if [ "$post_needs_upgrade" -eq 1 ]; then
  install -m 0755 "$post_template" "$root/.llm-wiki/post-commit-refresh.sh"
fi
if [ "$refresh_needs_upgrade" -eq 1 ]; then
  install -m 0755 "$refresh_template" "$root/.llm-wiki/refresh-wiki.sh"
fi
if [ "$scheduler_script_needs_upgrade" -eq 1 ]; then
  install -m 0755 "$scheduler_template" "$root/.llm-wiki/install-systemd-scheduler.sh"
fi
for worktree_path in "${linked_refresh_upgrades[@]}"; do
  [ -d "$worktree_path/.llm-wiki" ] || continue
  install -m 0755 "$refresh_template" \
    "$worktree_path/.llm-wiki/refresh-wiki.sh"
done
if [ "$compile_needs_upgrade" -eq 1 ]; then
  install -m 0755 "$compile_template" "$root/.llm-wiki/compile-log.sh"
fi
if [ "$shared_post_needs_upgrade" -eq 1 ]; then
  install -m 0755 "$post_template" "$shared_post_path"
fi
if [ "$shared_compile_needs_upgrade" -eq 1 ]; then
  install -m 0755 "$compile_template" "$shared_compile_path"
fi
if [ "$shared_config_needs_upgrade" -eq 1 ]; then
  install -m 0644 "$canonical_config_source" "$shared_config_path"
fi
scheduler_apply_status=0
"$root/.llm-wiki/install-systemd-scheduler.sh" --project "$root" || scheduler_apply_status=$?
if [ "$scheduler_apply_status" -eq 20 ]; then
  printf 'llm-wiki: warning: managed files were upgraded, but flock is required before the bounded systemd scheduler can be installed\n' >&2
elif [ "$scheduler_apply_status" -ne 0 ]; then
  printf 'llm-wiki: could not install the bounded systemd scheduler\n' >&2
  exit "$scheduler_apply_status"
fi
if [ "$log_needs_migration" -eq 1 ]; then
  install -m 0644 "$compiled_log" "$root/wiki/log.md"
fi
if [ "$hook_needs_upgrade" -eq 1 ]; then
  existing_mode=""
  [ ! -e "$hook_path" ] || existing_mode="$(stat -c '%a' "$hook_path" 2>/dev/null || stat -f '%Lp' "$hook_path" 2>/dev/null || true)"
  install -m 0755 "$rendered_hook" "$hook_path"
  [ -z "$existing_mode" ] || chmod "$existing_mode" "$hook_path"
  chmod +x "$hook_path"
fi

printf 'llm-wiki: upgrade complete: %s\n' "$root"
printf '  - %s\n' "${changes[@]}"
