#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
production_post_template="$plugin_root/templates/post-commit-refresh.sh"
scheduled_template="$plugin_root/templates/refresh-wiki.sh"
tmp="$(mktemp -d)"
race_pid=""

cleanup() {
  if [ -n "$race_pid" ] && kill -0 "$race_pid" 2>/dev/null; then
    kill "$race_pid" 2>/dev/null || true
    wait "$race_pid" 2>/dev/null || true
  fi
  rm -rf "$tmp"
}
trap cleanup EXIT

# Production dispatch is intentionally limited to the configured provider
# binaries. Inject the arbitrary-command seam only into this disposable test
# copy so queue and locking paths can remain deterministic.
post_template="$tmp/post-commit-refresh-test-runner.sh"
awk '
  { print }
  $0 == "  local prompt=\"$1\"" {
    print "  if [ -n \"${LLM_WIKI_REFRESH_CMD:-}\" ]; then"
    print "    run_with_timeout \"${LLM_WIKI_REFRESH_TIMEOUT:-1800}\" \"$LLM_WIKI_REFRESH_CMD\" \"$refresh_root\" \"$prompt\" >>\"$log_file\" 2>&1"
    print "    return $?"
    print "  fi"
  }
' "$production_post_template" >"$post_template"
chmod +x "$post_template"
test "$(grep -Fc 'if [ -n "${LLM_WIKI_REFRESH_CMD:-}" ]; then' "$post_template")" -eq 1

wait_for_file() {
  local path="$1" attempts=100
  while [ ! -e "$path" ]; do
    attempts=$((attempts - 1))
    [ "$attempts" -gt 0 ] || return 1
    sleep 0.05
  done
}

wait_for_process_exit() {
  local pid="$1" attempts=150
  while kill -0 "$pid" 2>/dev/null; do
    attempts=$((attempts - 1))
    [ "$attempts" -gt 0 ] || return 1
    sleep 0.05
  done
}

project="$tmp/project"
provider="$tmp/provider.sh"
provider_runs="$tmp/provider-runs"

git init -q -b main "$project"
git -C "$project" config user.email test@example.invalid
git -C "$project" config user.name test
git -C "$project" config commit.gpgsign false
mkdir -p "$project/.llm-wiki" "$project/wiki" "$project/docs"
cp "$post_template" "$project/.llm-wiki/post-commit-refresh.sh"
cp "$scheduled_template" "$project/.llm-wiki/refresh-wiki.sh"
chmod +x "$project/.llm-wiki/"*.sh
printf '# wiki\n' >"$project/wiki/index.md"
printf '# initial\n' >"$project/docs/guide.md"
git -C "$project" add -A
git -C "$project" commit -qm init

common_dir="$(git -C "$project" rev-parse --path-format=absolute --git-common-dir)"
mkdir -p "$common_dir/llm-wiki"
cp "$post_template" "$common_dir/llm-wiki/post-commit-refresh.sh"
chmod +x "$common_dir/llm-wiki/post-commit-refresh.sh"

cat >"$provider" <<'PROVIDER'
#!/usr/bin/env bash
set -euo pipefail
root="$1"
printf '%s\n' "$root" >>"${PROVIDER_RUNS:?}"
mkdir -p "$root/wiki/log.d"
printf 'scheduled drain\n' >"$root/wiki/log.d/scheduled.md"
PROVIDER
chmod +x "$provider"

# Conflicting direct worker modes must fail before inspecting or mutating the
# project, even when both arguments are otherwise valid.
set +e
mutual_exclusion_output="$(
  bash "$post_template" --project "$project" --drain --retry-failed all 2>&1
)"
mutual_exclusion_status=$?
set -e
test "$mutual_exclusion_status" -eq 2
printf '%s\n' "$mutual_exclusion_output" | \
  grep -Fq -- '--drain and --retry-failed are mutually exclusive'

# An empty scheduled drain must neither infer work from HEAD nor prepare a
# disposable worktree. It must consume no provider/subscription invocation and
# leave circuit and source-ref state untouched. A stale shared runner that
# ignores arguments must be skipped in favor of a drain-capable local runner.
cat >"$common_dir/llm-wiki/post-commit-refresh.sh" <<'STALE_SHARED'
#!/usr/bin/env bash
touch "${STALE_SHARED_RAN:?}"
exit 98
STALE_SHARED
chmod +x "$common_dir/llm-wiki/post-commit-refresh.sh"
empty_head="$(git -C "$project" rev-parse HEAD)"
empty_refs_before="$(git -C "$project" for-each-ref --format='%(refname) %(objectname)' refs/llm-wiki)"
empty_objects_before="$(git -C "$project" count-objects -v | awk '$1 == "count:" { print $2 }')"
PATH=/usr/bin:/bin \
PROVIDER_RUNS="$provider_runs" \
STALE_SHARED_RAN="$tmp/stale-shared-ran" \
XDG_CACHE_HOME="$tmp/empty-cache" \
LLM_WIKI_REFRESH_CMD="$provider" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$project/.llm-wiki/refresh-wiki.sh"
test ! -e "$provider_runs"
test ! -e "$tmp/stale-shared-ran"
test ! -e "$common_dir/llm-wiki/pending/$empty_head"
test ! -e "$common_dir/llm-wiki/refresh-worktree"
test ! -e "$common_dir/llm-wiki/refresh-disabled"
test ! -e "$tmp/empty-cache"
test "$(git -C "$project" for-each-ref --format='%(refname) %(objectname)' refs/llm-wiki)" = "$empty_refs_before"
test "$(git -C "$project" count-objects -v | awk '$1 == "count:" { print $2 }')" = "$empty_objects_before"

cp "$post_template" "$common_dir/llm-wiki/post-commit-refresh.sh"
cat >"$project/.llm-wiki/post-commit-refresh.sh" <<'STALE_LOCAL'
#!/usr/bin/env bash
touch "${STALE_LOCAL_RAN:?}"
exit 99
STALE_LOCAL
chmod +x "$common_dir/llm-wiki/post-commit-refresh.sh" \
  "$project/.llm-wiki/post-commit-refresh.sh"

# Queue one historical source, then advance HEAD. --drain must process only the
# existing queue in the managed worktree and never enqueue the scheduler's HEAD.
printf '# queued source\n' >"$project/docs/guide.md"
git -C "$project" commit -qam 'docs: queued source'
queued_sha="$(git -C "$project" rev-parse HEAD)"
mkdir -p "$common_dir/llm-wiki/pending"
interrupted_queue="$common_dir/llm-wiki/pending/.${queued_sha}.4242"
printf '%s\tmain\ndocs/guide.md\n' "$queued_sha" \
  >"$interrupted_queue"
git -C "$project" update-ref "refs/llm-wiki/sources/$queued_sha" "$queued_sha"
printf '# relevant but unqueued scheduler head\n' >"$project/docs/head-only.md"
git -C "$project" add docs/head-only.md
git -C "$project" commit -qm 'docs: advance scheduler head without queueing it'
drain_head="$(git -C "$project" rev-parse HEAD)"
printf 'unrelated dirty bytes\n' >"$project/local.txt"
checkout_status_before="$(git -C "$project" status --porcelain=v1)"

PATH=/usr/bin:/bin \
PROVIDER_RUNS="$provider_runs" \
STALE_LOCAL_RAN="$tmp/stale-local-ran" \
LLM_WIKI_REFRESH_CMD="$provider" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$project/.llm-wiki/refresh-wiki.sh"

test "$(wc -l <"$provider_runs")" -eq 1
test ! -e "$tmp/stale-local-ran"
test "$(cat "$provider_runs")" = "$common_dir/llm-wiki/refresh-worktree"
test "$(git -C "$project" status --porcelain=v1)" = "$checkout_status_before"
test ! -e "$interrupted_queue"
test ! -e "$common_dir/llm-wiki/pending/$queued_sha"
test ! -e "$common_dir/llm-wiki/pending/$drain_head"
git -C "$project" show-ref --verify --quiet "refs/llm-wiki/receipts/$queued_sha"
if git -C "$project" show-ref --verify --quiet "refs/llm-wiki/receipts/$drain_head"; then
  echo 'scheduled drain receipted an unqueued HEAD' >&2
  exit 1
fi
git -C "$project" show llm-wiki/refresh:wiki/log.d/scheduled.md | \
  grep -Fxq 'scheduled drain'
test ! -e "$common_dir/llm-wiki/refresh-worktree"

# An open circuit recovers and pins an interrupted queue write, then retains it
# without preparing a worktree, cache, or provider invocation.
printf '%s\tmain\ndocs/guide.md\n' "$drain_head" \
  >"$common_dir/llm-wiki/pending/.${drain_head}.5151"
printf 'manual-backlog\n' >"$common_dir/llm-wiki/refresh-disabled"
PATH=/usr/bin:/bin \
PROVIDER_RUNS="$provider_runs" \
STALE_LOCAL_RAN="$tmp/stale-local-ran" \
XDG_CACHE_HOME="$tmp/open-breaker-cache" \
LLM_WIKI_REFRESH_CMD="$provider" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$project/.llm-wiki/refresh-wiki.sh"
test "$(wc -l <"$provider_runs")" -eq 1
test -e "$common_dir/llm-wiki/pending/$drain_head"
test ! -e "$common_dir/llm-wiki/pending/.${drain_head}.5151"
test ! -e "$common_dir/llm-wiki/refresh-worktree"
test ! -e "$tmp/open-breaker-cache"
test "$(cat "$common_dir/llm-wiki/refresh-disabled")" = manual-backlog
test "$(git -C "$project" rev-parse "refs/llm-wiki/sources/$drain_head")" = "$drain_head"

# A drain that observed work before blocking on a live owner must re-check the
# breaker under its acquired lock. If the breaker opens while it waits, it pins
# the visible queue record and exits without cache, worktree, or provider work.
rm -f "$common_dir/llm-wiki/refresh-disabled"
git -C "$project" update-ref -d "refs/llm-wiki/sources/$drain_head"
race_lock_ref="refs/llm-wiki/refresh-lock"
race_parent_identity="$(awk '{print $22}' "/proc/$$/stat")"
race_lock_oid="$(
  printf '%s\n' "$$|$(date +%s)|$race_parent_identity|race" | \
    git -C "$project" hash-object -w --stdin
)"
git -C "$project" update-ref "$race_lock_ref" "$race_lock_oid"
race_git="$(command -v git)"
race_bin="$tmp/race-bin"
race_lock_observed="$tmp/race-lock-observed"
race_output="$tmp/race-output"
mkdir -p "$race_bin"
cat >"$race_bin/git" <<'GIT_WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
if [ "$*" = 'rev-parse --verify --quiet refs/llm-wiki/refresh-lock' ]; then
  "${REAL_GIT:?}" "$@"
  : >"${RACE_LOCK_OBSERVED:?}"
  exit 0
fi
exec "${REAL_GIT:?}" "$@"
GIT_WRAPPER
chmod +x "$race_bin/git"

PATH="$race_bin:/usr/bin:/bin" \
REAL_GIT="$race_git" \
RACE_LOCK_OBSERVED="$race_lock_observed" \
PROVIDER_RUNS="$provider_runs" \
STALE_LOCAL_RAN="$tmp/stale-local-ran" \
XDG_CACHE_HOME="$tmp/race-cache" \
LLM_WIKI_REFRESH_CMD="$provider" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$project/.llm-wiki/refresh-wiki.sh" >"$race_output" 2>&1 &
race_pid=$!
if ! wait_for_file "$race_lock_observed"; then
  kill "$race_pid" 2>/dev/null || true
  wait "$race_pid" 2>/dev/null || true
  echo 'scheduled drain did not reach the live worker lock' >&2
  cat "$race_output" >&2
  exit 1
fi
test "$(wc -l <"$provider_runs")" -eq 1
test ! -e "$tmp/race-cache"
if git -C "$project" show-ref --verify --quiet "refs/llm-wiki/sources/$drain_head"; then
  echo 'scheduled drain pinned its source before acquiring the worker lock' >&2
  exit 1
fi
printf 'manual-race\n' >"$common_dir/llm-wiki/refresh-disabled"
git -C "$project" update-ref -d "$race_lock_ref" "$race_lock_oid"
if ! wait_for_process_exit "$race_pid"; then
  kill "$race_pid" 2>/dev/null || true
  wait "$race_pid" 2>/dev/null || true
  echo 'scheduled drain did not finish after the live worker lock released' >&2
  cat "$race_output" >&2
  exit 1
fi
if ! wait "$race_pid"; then
  cat "$race_output" >&2
  exit 1
fi
race_pid=""
test "$(wc -l <"$provider_runs")" -eq 1
test -e "$common_dir/llm-wiki/pending/$drain_head"
test ! -e "$common_dir/llm-wiki/refresh-worktree"
test ! -e "$tmp/race-cache"
test "$(cat "$common_dir/llm-wiki/refresh-disabled")" = manual-race
test "$(git -C "$project" rev-parse "refs/llm-wiki/sources/$drain_head")" = "$drain_head"
if git -C "$project" show-ref --verify --quiet "$race_lock_ref"; then
  echo 'scheduled drain left the worker lock behind' >&2
  exit 1
fi
grep -Fq 'automatic refresh circuit remains open; queued sources retained' \
  "$common_dir/llm-wiki/post-commit-refresh.log"

# With no drain-capable candidate, fail closed without executing a legacy local
# script that ignores arguments and would otherwise launch inside the checkout.
rm "$common_dir/llm-wiki/post-commit-refresh.sh"
set +e
unsafe_output="$(
  PATH=/usr/bin:/bin \
  PROVIDER_RUNS="$provider_runs" \
  STALE_LOCAL_RAN="$tmp/stale-local-ran" \
  LLM_WIKI_REFRESH_CMD="$provider" \
  bash "$project/.llm-wiki/refresh-wiki.sh" 2>&1
)"
unsafe_status=$?
set -e
test "$unsafe_status" -ne 0
printf '%s\n' "$unsafe_output" | grep -Fq 'run the llm-wiki upgrade command'
test ! -e "$tmp/stale-local-ran"
test "$(wc -l <"$provider_runs")" -eq 1

echo 'scheduled refresh test: ok'
