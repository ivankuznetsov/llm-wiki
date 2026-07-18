#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$plugin_root/templates/post-commit-refresh.sh"
compile_script="$plugin_root/templates/compile-log.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

arg_value() {
  local file="$1" key="$2"
  awk -v key="$key" 'previous == key { print; exit } { previous = $0 }' "$file"
}

main="$tmp/main"
feature="$tmp/feature"
stub="$tmp/stub-refresh.sh"

git init -q -b main "$main"
git -C "$main" config user.email test@example.invalid
git -C "$main" config user.name test
git -C "$main" config commit.gpgsign false
mkdir -p "$main/.llm-wiki" "$main/wiki/log.d" "$main/bin"
cp "$script" "$main/.llm-wiki/post-commit-refresh.sh"
printf '# wiki\n' >"$main/wiki/index.md"
printf 'echo initial\n' >"$main/bin/tool.sh"
git -C "$main" add -A
git -C "$main" commit -qm init
git -C "$main" worktree add -q -b feature "$feature"

cat >"$stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
root="$1"
mkdir -p "$root/wiki/log.d"
printf 'transactional refresh\n' >"$root/wiki/log.d/test.md"
STUB
chmod +x "$stub"

printf '# pending user wiki edit\n' >"$main/wiki/index.md"
printf 'echo pending-user-code\n' >"$main/bin/tool.sh"
main_status_before="$(git -C "$main" status --porcelain=v1)"
main_head_before="$(git -C "$main" rev-parse HEAD)"

printf 'echo committed-feature\n' >"$feature/bin/tool.sh"
git -C "$feature" add bin/tool.sh
git -C "$feature" commit -qm 'feat: trigger refresh'
feature_head_before="$(git -C "$feature" rev-parse HEAD)"

PATH=/usr/bin:/bin \
LLM_WIKI_REFRESH_CMD="$stub" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$feature/.llm-wiki/post-commit-refresh.sh"

test "$(git -C "$main" rev-parse HEAD)" = "$main_head_before"
test "$(git -C "$main" status --porcelain=v1)" = "$main_status_before"
test "$(git -C "$feature" rev-parse HEAD)" = "$feature_head_before"
test -z "$(git -C "$feature" status --porcelain=v1)"
git -C "$main" show llm-wiki/refresh:wiki/log.d/test.md | grep -Fq 'transactional refresh'
git -C "$main" log -1 --pretty=%B llm-wiki/refresh | \
  grep -Fxq "LLM-Wiki-Source: $feature_head_before"
git -C "$main" show-ref --verify --quiet "refs/llm-wiki/receipts/$feature_head_before"

common="$(git -C "$main" rev-parse --path-format=absolute --git-common-dir)"
if git -C "$main" worktree list --porcelain | grep -Fqx "worktree $common/llm-wiki/refresh-worktree"; then
  echo "managed refresh worktree was not cleaned up" >&2
  exit 1
fi

# A crash after the refresh commit but before queue acknowledgement can leave
# the source file behind. The commit receipt must drain that replay without a
# second agent run or refresh commit.
refresh_head="$(git -C "$main" rev-parse llm-wiki/refresh)"
printf '%s\t%s\n%s\n' "$feature_head_before" feature bin/tool.sh \
  >"$common/llm-wiki/pending/$feature_head_before"
replay_marker="$tmp/replay-agent-ran"
replay_stub="$tmp/replay-refresh.sh"
printf '#!/usr/bin/env bash\ntouch %q\nexit 19\n' "$replay_marker" >"$replay_stub"
chmod +x "$replay_stub"
PATH=/usr/bin:/bin \
LLM_WIKI_REFRESH_CMD="$replay_stub" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$feature/.llm-wiki/post-commit-refresh.sh"
test ! -e "$replay_marker"
test ! -e "$common/llm-wiki/pending/$feature_head_before"
test "$(git -C "$main" rev-parse llm-wiki/refresh)" = "$refresh_head"

# A malformed lock owner must not wedge the queue permanently. The compare-and-
# swap Git ref makes owner publication atomic and stale replacement single-winner.
printf 'echo ownerless-lock\n' >"$feature/bin/tool.sh"
git -C "$feature" commit -qam 'feat: ownerless lock recovery'
ownerless_sha="$(git -C "$feature" rev-parse HEAD)"
malformed_lock="$(printf 'malformed\n' | git -C "$feature" hash-object -w --stdin)"
git -C "$feature" update-ref refs/llm-wiki/refresh-lock "$malformed_lock"
PATH=/usr/bin:/bin \
LLM_WIKI_REFRESH_CMD="$stub" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$feature/.llm-wiki/post-commit-refresh.sh"
test ! -e "$common/llm-wiki/pending/$ownerless_sha"

# A no-op agent in a freshly bootstrapped repository may have no wiki path to
# stage. That is still a successful batch: drain the queue and maintain QMD.
empty="$tmp/empty"
fake_bin="$tmp/fake-bin"
qmd_log="$tmp/qmd.log"
noop="$tmp/noop-refresh.sh"
git init -q -b main "$empty"
git -C "$empty" config user.email test@example.invalid
git -C "$empty" config user.name test
git -C "$empty" config commit.gpgsign false
mkdir -p "$empty/.llm-wiki" "$empty/docs" "$fake_bin"
cp "$script" "$empty/.llm-wiki/post-commit-refresh.sh"
printf '# first\n' >"$empty/docs/guide.md"
git -C "$empty" add -A
git -C "$empty" commit -qm init
printf '# second\n' >"$empty/docs/guide.md"
git -C "$empty" commit -qam 'docs: trigger no-op refresh'
printf '#!/usr/bin/env bash\nexit 0\n' >"$noop"
printf '#!/usr/bin/env bash\nprintf \"%%s\\n\" \"$*\" >>\"${QMD_TEST_LOG:?}\"\n' >"$fake_bin/qmd"
chmod +x "$noop" "$fake_bin/qmd"

PATH="$fake_bin:/usr/bin:/bin" \
QMD_TEST_LOG="$qmd_log" \
LLM_WIKI_REFRESH_CMD="$noop" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$empty/.llm-wiki/post-commit-refresh.sh"

empty_common="$(git -C "$empty" rev-parse --path-format=absolute --git-common-dir)"
empty_sha="$(git -C "$empty" rev-parse HEAD)"
test -z "$(find "$empty_common/llm-wiki/pending" -type f -print -quit)"
git -C "$empty" show-ref --verify --quiet "refs/llm-wiki/receipts/$empty_sha"
grep -Fxq 'update' "$qmd_log"
grep -Fxq 'embed --max-docs-per-batch 64 --max-batch-mb 64' "$qmd_log"

# Every configured owner must dispatch exactly one matching provider with the
# documented CLI shape. Keep config ignored to prove selection comes from the
# committing checkout rather than the default-branch refresh worktree.
provider_bin="$tmp/provider-bin"
mkdir -p "$provider_bin" "$tmp/home"
for provider in codex claude pi; do
  cat >"$provider_bin/$provider" <<'PROVIDER'
#!/usr/bin/env bash
set -euo pipefail
provider="${0##*/}"
touch "${PROVIDER_RUN_DIR:?}/$provider.ran"
printf '%s\n' "$PWD" >"$PROVIDER_RUN_DIR/$provider.pwd"
printf '%s\n' "$@" >"$PROVIDER_RUN_DIR/$provider.args"
mkdir -p "${PROVIDER_REFRESH_ROOT:?}/wiki/log.d"
printf '%s owner ran\n' "$provider" >"$PROVIDER_REFRESH_ROOT/wiki/log.d/provider.md"
PROVIDER
  chmod +x "$provider_bin/$provider"
done

for owner in codex claude pi; do
  provider_project="$tmp/provider-$owner"
  provider_run_dir="$tmp/provider-run-$owner"
  mkdir -p "$provider_run_dir"
  git init -q -b main "$provider_project"
  git -C "$provider_project" config user.email test@example.invalid
  git -C "$provider_project" config user.name test
  git -C "$provider_project" config commit.gpgsign false
  mkdir -p "$provider_project/.llm-wiki" "$provider_project/wiki/log.d" "$provider_project/docs"
  cp "$script" "$provider_project/.llm-wiki/post-commit-refresh.sh"
  cp "$compile_script" "$provider_project/.llm-wiki/compile-log.sh"
  chmod +x "$provider_project/.llm-wiki/"*.sh
  printf '.llm-wiki/config.json\n' >"$provider_project/.gitignore"
  printf '# wiki\n' >"$provider_project/wiki/index.md"
  printf '# initial\n' >"$provider_project/docs/guide.md"
  git -C "$provider_project" add -A
  git -C "$provider_project" commit -qm init
  printf '{"headless_agent":"%s"}\n' "$owner" >"$provider_project/.llm-wiki/config.json"
  git -C "$provider_project" check-ignore -q .llm-wiki/config.json
  printf '# trigger\n' >"$provider_project/docs/guide.md"
  git -C "$provider_project" commit -qam "docs: trigger $owner refresh"

  provider_common="$(git -C "$provider_project" rev-parse --path-format=absolute --git-common-dir)"
  provider_refresh="$provider_common/llm-wiki/refresh-worktree"
  PATH="$provider_bin:/usr/bin:/bin" \
  HOME="$tmp/home" \
  PROVIDER_RUN_DIR="$provider_run_dir" \
  PROVIDER_REFRESH_ROOT="$provider_refresh" \
  LLM_WIKI_CODEX_TIMEOUT=5 \
  LLM_WIKI_CLAUDE_TIMEOUT=5 \
  LLM_WIKI_PI_TIMEOUT=5 \
  LLM_WIKI_LOCK_WAIT_SECONDS=5 \
  bash "$provider_project/.llm-wiki/post-commit-refresh.sh"

  test -e "$provider_run_dir/$owner.ran"
  test "$(find "$provider_run_dir" -name '*.ran' -type f | wc -l)" -eq 1
  git -C "$provider_project" show "llm-wiki/refresh:wiki/log.d/provider.md" | \
    grep -Fxq "$owner owner ran"
  if git -C "$provider_project" cat-file -e \
    'llm-wiki/refresh:.llm-wiki/config.json' 2>/dev/null; then
    echo "ignored config leaked into refresh worktree for $owner" >&2
    exit 1
  fi
  test -z "$(find "$provider_common/llm-wiki/pending" -type f -print -quit)"
  if git -C "$provider_project" worktree list --porcelain | \
    grep -Fqx "worktree $provider_refresh"; then
    echo "provider refresh worktree was not cleaned up for $owner" >&2
    exit 1
  fi

  case "$owner" in
    codex)
      test "$(sed -n '1p' "$provider_run_dir/codex.args")" = exec
      test -n "$(arg_value "$provider_run_dir/codex.args" --add-dir)"
      test "$(arg_value "$provider_run_dir/codex.args" -C)" = "$provider_refresh"
      test "$(cat "$provider_run_dir/codex.pwd")" = "$provider_project"
      ;;
    claude)
      test "$(sed -n '1p' "$provider_run_dir/claude.args")" = -p
      test "$(arg_value "$provider_run_dir/claude.args" --allowedTools)" = 'Bash,Read,Edit,Write'
      test "$(arg_value "$provider_run_dir/claude.args" --add-dir)" = "$provider_refresh"
      test "$(arg_value "$provider_run_dir/claude.args" --max-budget-usd)" = 0.50
      test "$(cat "$provider_run_dir/claude.pwd")" = "$provider_refresh"
      ;;
    pi)
      test "$(sed -n '1p' "$provider_run_dir/pi.args")" = -p
      grep -Fxq -- --no-session "$provider_run_dir/pi.args"
      test "$(arg_value "$provider_run_dir/pi.args" --tools)" = 'read,bash,edit,write,grep,find,ls'
      test "$(cat "$provider_run_dir/pi.pwd")" = "$provider_refresh"
      ;;
  esac
done

# On a host without timeout or gtimeout, fail closed before launching a provider
# that could hang. The fake provider has its own finite sleep and the whole
# invocation has an independent host timeout when available, so this regression
# cannot wedge the test suite if bounded execution regresses.
bounded="$tmp/bounded"
bounded_bin="$tmp/no-timeout-bin"
bounded_home="$tmp/bounded-home"
mkdir -p "$bounded/.llm-wiki" "$bounded/wiki/log.d" "$bounded/docs" \
  "$bounded_bin" "$bounded_home"
git init -q -b main "$bounded"
git -C "$bounded" config user.email test@example.invalid
git -C "$bounded" config user.name test
git -C "$bounded" config commit.gpgsign false
cp "$script" "$bounded/.llm-wiki/post-commit-refresh.sh"
cp "$compile_script" "$bounded/.llm-wiki/compile-log.sh"
chmod +x "$bounded/.llm-wiki/"*.sh
printf '.llm-wiki/config.json\n' >"$bounded/.gitignore"
printf '# wiki\n' >"$bounded/wiki/index.md"
printf '# initial\n' >"$bounded/docs/guide.md"
git -C "$bounded" add -A
git -C "$bounded" commit -qm init
printf '{"headless_agent":"claude"}\n' >"$bounded/.llm-wiki/config.json"
printf '# trigger\n' >"$bounded/docs/guide.md"
git -C "$bounded" commit -qam 'docs: trigger bounded refresh'

for tool in git dirname mkdir grep mv date awk head sed cat basename rm sleep ps sort env; do
  tool_path="$(command -v "$tool")"
  ln -s "$tool_path" "$bounded_bin/$tool"
done
bounded_provider_marker="$tmp/bounded-provider-ran"
cat >"$bounded_bin/claude" <<'HANGING_PROVIDER'
#!/bin/bash
set -euo pipefail
touch "${BOUNDED_PROVIDER_MARKER:?}"
/bin/sleep 6
HANGING_PROVIDER
chmod +x "$bounded_bin/claude"

bounded_common="$(git -C "$bounded" rev-parse --path-format=absolute --git-common-dir)"
bounded_refresh="$bounded_common/llm-wiki/refresh-worktree"
bounded_sha="$(git -C "$bounded" rev-parse HEAD)"
bounded_start="$(date +%s)"
outer_timeout="$(command -v timeout 2>/dev/null || command -v gtimeout 2>/dev/null || true)"
bounded_env=(
  PATH="$bounded_bin"
  HOME="$bounded_home"
  BOUNDED_PROVIDER_MARKER="$bounded_provider_marker"
  LLM_WIKI_CLAUDE_TIMEOUT=1
  LLM_WIKI_LOCK_WAIT_SECONDS=2
)
if [ -n "$outer_timeout" ]; then
  "$outer_timeout" 10 /usr/bin/env "${bounded_env[@]}" \
    /bin/bash "$bounded/.llm-wiki/post-commit-refresh.sh"
else
  /usr/bin/env "${bounded_env[@]}" \
    /bin/bash "$bounded/.llm-wiki/post-commit-refresh.sh"
fi
bounded_elapsed="$(( $(date +%s) - bounded_start ))"
test "$bounded_elapsed" -lt 5
test ! -e "$bounded_provider_marker"
test -e "$bounded_common/llm-wiki/pending/$bounded_sha"
git -C "$bounded" show-ref --verify --quiet refs/llm-wiki/refresh-lock && exit 1
if git -C "$bounded" worktree list --porcelain | \
  grep -Fqx "worktree $bounded_refresh"; then
  echo 'bounded refresh worktree was not cleaned up' >&2
  exit 1
fi
grep -Fq 'bounded execution unavailable' "$bounded_common/llm-wiki/post-commit-refresh.log"

echo "post-commit refresh transaction test: ok"
