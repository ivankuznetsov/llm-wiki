#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
production_script="$plugin_root/templates/post-commit-refresh.sh"
compile_script="$plugin_root/templates/compile-log.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# Production dispatch is intentionally limited to the configured provider
# binaries. Inject the arbitrary-command seam only into this disposable test
# copy so failure and concurrency paths can remain deterministic.
script="$tmp/post-commit-refresh-test-runner.sh"
awk '
  { print }
  $0 == "  local prompt=\"$1\"" {
    print "  if [ -n \"${LLM_WIKI_REFRESH_CMD:-}\" ]; then"
    print "    run_with_timeout \"${LLM_WIKI_REFRESH_TIMEOUT:-1800}\" \"$LLM_WIKI_REFRESH_CMD\" \"$refresh_root\" \"$prompt\" >>\"$log_file\" 2>&1"
    print "    return $?"
    print "  fi"
  }
' "$production_script" >"$script"
chmod +x "$script"
test "$(grep -Fc 'if [ -n "${LLM_WIKI_REFRESH_CMD:-}" ]; then' "$script")" -eq 1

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
# second agent run or refresh commit, and an explicit recovery must close an
# already-open circuit when no quarantined records remain.
refresh_head="$(git -C "$main" rev-parse llm-wiki/refresh)"
printf '%s\t%s\n%s\n' "$feature_head_before" feature bin/tool.sh \
  >"$common/llm-wiki/pending/$feature_head_before"
replay_marker="$tmp/replay-agent-ran"
replay_stub="$tmp/replay-refresh.sh"
printf '#!/usr/bin/env bash\ntouch %q\nexit 19\n' "$replay_marker" >"$replay_stub"
chmod +x "$replay_stub"
printf '2\n' >"$common/llm-wiki/consecutive-failures"
printf '2\n' >"$common/llm-wiki/refresh-disabled"
PATH=/usr/bin:/bin \
LLM_WIKI_REFRESH_CMD="$replay_stub" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$feature/.llm-wiki/post-commit-refresh.sh" --retry-failed all
test ! -e "$replay_marker"
test ! -e "$common/llm-wiki/pending/$feature_head_before"
test ! -e "$common/llm-wiki/consecutive-failures"
test ! -e "$common/llm-wiki/refresh-disabled"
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
for provider in codex claude pi opencode; do
  cat >"$provider_bin/$provider" <<'PROVIDER'
#!/usr/bin/env bash
set -euo pipefail
provider="${0##*/}"
touch "${PROVIDER_RUN_DIR:?}/$provider.ran"
printf '%s\n' "$PWD" >"$PROVIDER_RUN_DIR/$provider.pwd"
printf '%s\n' "$@" >"$PROVIDER_RUN_DIR/$provider.args"
if [ -f "$PROVIDER_REFRESH_ROOT/wiki/index.md" ]; then
  cp "$PROVIDER_REFRESH_ROOT/wiki/index.md" "$PROVIDER_RUN_DIR/$provider.index-before"
fi
mkdir -p "${PROVIDER_REFRESH_ROOT:?}/wiki/log.d"
printf '%s owner ran\n' "$provider" >"$PROVIDER_REFRESH_ROOT/wiki/log.d/provider.md"
PROVIDER
  chmod +x "$provider_bin/$provider"
done

for owner in codex claude pi opencode; do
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
  if [ "$owner" = pi ]; then
    printf '.llm-wiki/config.json\n/wiki/\n' >"$provider_project/.gitignore"
  else
    printf '.llm-wiki/config.json\n' >"$provider_project/.gitignore"
  fi
  printf '# wiki\n' >"$provider_project/wiki/index.md"
  printf '# initial\n' >"$provider_project/docs/guide.md"
  git -C "$provider_project" add -A
  git -C "$provider_project" commit -qm init
  case "$owner" in
    codex)
      printf '{"headless_agent":"codex","headless_model":"gpt-5.6-luna","headless_model_effort":"max"}\n' >"$provider_project/.llm-wiki/config.json"
      ;;
    claude)
      printf '{"headless_agent":"claude","headless_model":"sonnet"}\n' >"$provider_project/.llm-wiki/config.json"
      ;;
    opencode)
      printf '{"headless_agent":"opencode","headless_model":"opencode-go/deepseek-v4.1-flash","headless_model_effort":"max"}\n' >"$provider_project/.llm-wiki/config.json"
      ;;
    *)
      printf '{"headless_agent":"%s"}\n' "$owner" >"$provider_project/.llm-wiki/config.json"
      ;;
  esac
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
  LLM_WIKI_OPENCODE_TIMEOUT=5 \
  LLM_WIKI_LOCK_WAIT_SECONDS=5 \
  bash "$provider_project/.llm-wiki/post-commit-refresh.sh"

  test -e "$provider_run_dir/$owner.ran"
  test "$(find "$provider_run_dir" -name '*.ran' -type f | wc -l)" -eq 1
  grep -Fxq '# wiki' "$provider_run_dir/$owner.index-before"
  git -C "$provider_project" show "llm-wiki/refresh:wiki/log.d/provider.md" | \
    grep -Fxq "$owner owner ran"
  if [ "$owner" = pi ]; then
    git -C "$provider_project" show 'llm-wiki/refresh:wiki/index.md' | \
      grep -Fxq '# wiki'
  fi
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
      test "$(arg_value "$provider_run_dir/codex.args" -m)" = 'gpt-5.6-luna'
      test "$(arg_value "$provider_run_dir/codex.args" -c)" = 'model_reasoning_effort=max'
      test "$(arg_value "$provider_run_dir/codex.args" -C)" = "$provider_refresh"
      test "$(cat "$provider_run_dir/codex.pwd")" = "$provider_project"
      ;;
    claude)
      test "$(sed -n '1p' "$provider_run_dir/claude.args")" = -p
      test "$(arg_value "$provider_run_dir/claude.args" --allowedTools)" = 'Bash,Read,Edit,Write'
      test "$(arg_value "$provider_run_dir/claude.args" --model)" = 'sonnet'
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
    opencode)
      test "$(sed -n '1p' "$provider_run_dir/opencode.args")" = run
      grep -Fxq -- --auto "$provider_run_dir/opencode.args"
      test "$(arg_value "$provider_run_dir/opencode.args" --model)" = 'opencode-go/deepseek-v4.1-flash'
      test "$(arg_value "$provider_run_dir/opencode.args" --variant)" = 'max'
      test "$(cat "$provider_run_dir/opencode.pwd")" = "$provider_refresh"
      ;;
  esac

  # Once the refresh branch has its own tracked wiki, a later local-only wiki
  # snapshot must not replace that established branch state.
  if [ "$owner" = pi ]; then
    printf '# changed only in local checkout\n' >"$provider_project/wiki/index.md"
    printf '# second trigger\n' >"$provider_project/docs/guide.md"
    git -C "$provider_project" commit -qam 'docs: trigger established wiki refresh'
    PATH="$provider_bin:/usr/bin:/bin" \
    HOME="$tmp/home" \
    PROVIDER_RUN_DIR="$provider_run_dir" \
    PROVIDER_REFRESH_ROOT="$provider_refresh" \
    LLM_WIKI_PI_TIMEOUT=5 \
    LLM_WIKI_LOCK_WAIT_SECONDS=5 \
    bash "$provider_project/.llm-wiki/post-commit-refresh.sh"
    git -C "$provider_project" show 'llm-wiki/refresh:wiki/index.md' | \
      grep -Fxq '# wiki'
  fi
done

# A provider that writes an ignored file outside wiki/ must not receive a
# source receipt or discard the queued source. A repository-wide circuit opens
# after the second failed batch: later commits queue without invoking a
# provider, and the explicit recovery command retries preserved sources.
outside="$tmp/ignored-outside"
outside_stub="$tmp/ignored-outside-refresh.sh"
outside_runs="$tmp/ignored-outside-runs"
mkdir -p "$outside/.llm-wiki" "$outside/wiki" "$outside/docs"
git init -q -b main "$outside"
git -C "$outside" config user.email test@example.invalid
git -C "$outside" config user.name test
git -C "$outside" config commit.gpgsign false
cp "$script" "$outside/.llm-wiki/post-commit-refresh.sh"
printf '/wiki/\n/.provider-cache\n' >"$outside/.gitignore"
printf '# existing local wiki\n' >"$outside/wiki/index.md"
printf '# initial\n' >"$outside/docs/guide.md"
git -C "$outside" add -A
git -C "$outside" commit -qm init
printf '# trigger\n' >"$outside/docs/guide.md"
git -C "$outside" commit -qam 'docs: trigger rejected refresh'
cat >"$outside_stub" <<'OUTSIDE_PROVIDER'
#!/usr/bin/env bash
set -euo pipefail
root="$1"
printf 'run\n' >>"${OUTSIDE_RUNS:?}"
mkdir -p "$root/wiki/log.d"
printf 'generated\n' >"$root/wiki/log.d/generated.md"
if [ "${OUTSIDE_SUCCEED:-0}" != 1 ]; then
  printf 'ignored provider cache\n' >"$root/.provider-cache"
fi
OUTSIDE_PROVIDER
chmod +x "$outside_stub"

outside_common="$(git -C "$outside" rev-parse --path-format=absolute --git-common-dir)"
outside_refresh="$outside_common/llm-wiki/refresh-worktree"
outside_sha="$(git -C "$outside" rev-parse HEAD)"
for _ in 1 2; do
  PATH=/usr/bin:/bin \
  OUTSIDE_RUNS="$outside_runs" \
  LLM_WIKI_REFRESH_CMD="$outside_stub" \
  LLM_WIKI_REFRESH_TIMEOUT=5 \
  LLM_WIKI_LOCK_WAIT_SECONDS=5 \
  bash "$outside/.llm-wiki/post-commit-refresh.sh"
done
test "$(wc -l <"$outside_runs")" -eq 2
test ! -e "$outside_common/llm-wiki/pending/$outside_sha"
test -e "$outside_common/llm-wiki/failed/$outside_sha"
test -e "$outside_common/llm-wiki/refresh-disabled"
test "$(cat "$outside_common/llm-wiki/consecutive-failures")" -eq 2
if git -C "$outside" show-ref --verify --quiet "refs/llm-wiki/receipts/$outside_sha"; then
  echo 'rejected ignored output received a source receipt' >&2
  exit 1
fi
if git -C "$outside" cat-file -e \
  'llm-wiki/refresh:wiki/log.d/generated.md' 2>/dev/null; then
  echo 'rejected ignored output was committed' >&2
  exit 1
fi
if git -C "$outside" worktree list --porcelain | \
  grep -Fqx "worktree $outside_refresh"; then
  echo 'rejected-output refresh worktree was not cleaned up' >&2
  exit 1
fi
grep -Fq 'refresh attempted non-wiki change: .provider-cache' \
  "$outside_common/llm-wiki/post-commit-refresh.log"
grep -Fq 'automatic refresh disabled after 2 consecutive failed batch(es)' \
  "$outside_common/llm-wiki/post-commit-refresh.log"

# A new SHA must queue behind the open circuit without launching the provider.
printf '# queued behind circuit\n' >"$outside/docs/guide.md"
git -C "$outside" commit -qam 'docs: queue behind failed refresh circuit'
outside_queued_sha="$(git -C "$outside" rev-parse HEAD)"
PATH=/usr/bin:/bin \
OUTSIDE_RUNS="$outside_runs" \
LLM_WIKI_REFRESH_CMD="$outside_stub" \
LLM_WIKI_REFRESH_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$outside/.llm-wiki/post-commit-refresh.sh"
test "$(wc -l <"$outside_runs")" -eq 2
test -e "$outside_common/llm-wiki/pending/$outside_queued_sha"

# A successful single-SHA recovery must leave the circuit open while another
# quarantined record remains. Simulate a second previously quarantined source,
# then recover it with the documented all-sources command.
mv "$outside_common/llm-wiki/pending/$outside_queued_sha" \
  "$outside_common/llm-wiki/failed/$outside_queued_sha"
PATH=/usr/bin:/bin \
OUTSIDE_RUNS="$outside_runs" \
OUTSIDE_SUCCEED=1 \
LLM_WIKI_REFRESH_CMD="$outside_stub" \
LLM_WIKI_REFRESH_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$outside/.llm-wiki/post-commit-refresh.sh" --retry-failed "$outside_sha"
test "$(wc -l <"$outside_runs")" -eq 3
test -e "$outside_common/llm-wiki/failed/$outside_queued_sha"
test -e "$outside_common/llm-wiki/refresh-disabled"
git -C "$outside" show-ref --verify --quiet "refs/llm-wiki/receipts/$outside_sha"
if git -C "$outside" show-ref --verify --quiet \
  "refs/llm-wiki/receipts/$outside_queued_sha"; then
  echo 'unselected quarantined source received a receipt' >&2
  exit 1
fi

PATH=/usr/bin:/bin \
OUTSIDE_RUNS="$outside_runs" \
OUTSIDE_SUCCEED=1 \
LLM_WIKI_REFRESH_CMD="$outside_stub" \
LLM_WIKI_REFRESH_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$outside/.llm-wiki/post-commit-refresh.sh" --retry-failed all
test "$(wc -l <"$outside_runs")" -eq 4
test -z "$(find "$outside_common/llm-wiki/pending" -type f -print -quit)"
test -z "$(find "$outside_common/llm-wiki/failed" -type f -print -quit)"
test ! -e "$outside_common/llm-wiki/refresh-disabled"
test ! -e "$outside_common/llm-wiki/consecutive-failures"
git -C "$outside" show-ref --verify --quiet "refs/llm-wiki/receipts/$outside_queued_sha"
git -C "$outside" show 'llm-wiki/refresh:wiki/log.d/generated.md' | \
  grep -Fxq generated

# A worker already waiting on the lock must re-check the repository circuit
# after its predecessor opens it. This bounds concurrent hooks to the same
# subscription budget as sequential hooks.
concurrent="$tmp/concurrent-circuit"
concurrent_stub="$tmp/concurrent-refresh.sh"
concurrent_started="$tmp/concurrent-started"
concurrent_release="$tmp/concurrent-release"
concurrent_runs="$tmp/concurrent-runs"
mkdir -p "$concurrent/.llm-wiki" "$concurrent/wiki" "$concurrent/docs"
git init -q -b main "$concurrent"
git -C "$concurrent" config user.email test@example.invalid
git -C "$concurrent" config user.name test
git -C "$concurrent" config commit.gpgsign false
cp "$script" "$concurrent/.llm-wiki/post-commit-refresh.sh"
printf '/.provider-cache\n' >"$concurrent/.gitignore"
printf '# wiki\n' >"$concurrent/wiki/index.md"
printf '# initial\n' >"$concurrent/docs/guide.md"
git -C "$concurrent" add -A
git -C "$concurrent" commit -qm init
printf '# first trigger\n' >"$concurrent/docs/guide.md"
git -C "$concurrent" commit -qam 'docs: first concurrent trigger'
cat >"$concurrent_stub" <<'CONCURRENT_PROVIDER'
#!/usr/bin/env bash
set -euo pipefail
root="$1"
printf 'run\n' >>"${CONCURRENT_RUNS:?}"
touch "${CONCURRENT_STARTED:?}"
while [ ! -e "${CONCURRENT_RELEASE:?}" ]; do sleep 0.05; done
mkdir -p "$root/wiki/log.d"
printf 'generated\n' >"$root/wiki/log.d/concurrent.md"
printf 'rejected\n' >"$root/.provider-cache"
CONCURRENT_PROVIDER
chmod +x "$concurrent_stub"

concurrent_common="$(git -C "$concurrent" rev-parse --path-format=absolute --git-common-dir)"
PATH=/usr/bin:/bin \
CONCURRENT_RUNS="$concurrent_runs" \
CONCURRENT_STARTED="$concurrent_started" \
CONCURRENT_RELEASE="$concurrent_release" \
LLM_WIKI_REFRESH_CMD="$concurrent_stub" \
LLM_WIKI_REFRESH_TIMEOUT=5 \
LLM_WIKI_MAX_REFRESH_ATTEMPTS=1 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$concurrent/.llm-wiki/post-commit-refresh.sh" &
concurrent_first_pid=$!
for _ in {1..100}; do
  [ -e "$concurrent_started" ] && break
  sleep 0.05
done
test -e "$concurrent_started"

printf '# second trigger\n' >"$concurrent/docs/guide.md"
git -C "$concurrent" commit -qam 'docs: second concurrent trigger'
concurrent_second_sha="$(git -C "$concurrent" rev-parse HEAD)"
PATH=/usr/bin:/bin \
CONCURRENT_RUNS="$concurrent_runs" \
CONCURRENT_STARTED="$concurrent_started" \
CONCURRENT_RELEASE="$concurrent_release" \
LLM_WIKI_REFRESH_CMD="$concurrent_stub" \
LLM_WIKI_REFRESH_TIMEOUT=5 \
LLM_WIKI_MAX_REFRESH_ATTEMPTS=1 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$concurrent/.llm-wiki/post-commit-refresh.sh" &
concurrent_second_pid=$!
for _ in {1..100}; do
  [ -e "$concurrent_common/llm-wiki/pending/$concurrent_second_sha" ] && break
  sleep 0.05
done
test -e "$concurrent_common/llm-wiki/pending/$concurrent_second_sha"
sleep 0.1
touch "$concurrent_release"
wait "$concurrent_first_pid"
wait "$concurrent_second_pid"
test "$(wc -l <"$concurrent_runs")" -eq 1
test -e "$concurrent_common/llm-wiki/refresh-disabled"
test -e "$concurrent_common/llm-wiki/pending/$concurrent_second_sha"

# Successful post-provider QMD maintenance can outlive another hook's lock wait.
# When that later hook exits, the first worker must perform its final handoff
# afterward and leave a visible deferred-work circuit.
handoff="$tmp/concurrent-success-handoff"
handoff_stub="$tmp/concurrent-success-refresh.sh"
handoff_bin="$tmp/concurrent-success-bin"
handoff_started="$tmp/concurrent-success-started"
handoff_release="$tmp/concurrent-success-release"
handoff_runs="$tmp/concurrent-success-runs"
mkdir -p "$handoff/.llm-wiki" "$handoff/wiki/log.d" "$handoff/docs" "$handoff_bin"
git init -q -b main "$handoff"
git -C "$handoff" config user.email test@example.invalid
git -C "$handoff" config user.name test
git -C "$handoff" config commit.gpgsign false
cp "$script" "$handoff/.llm-wiki/post-commit-refresh.sh"
cp "$compile_script" "$handoff/.llm-wiki/compile-log.sh"
chmod +x "$handoff/.llm-wiki/"*.sh
printf '# wiki\n' >"$handoff/wiki/index.md"
printf '# initial\n' >"$handoff/docs/guide.md"
git -C "$handoff" add -A
git -C "$handoff" commit -qm init
printf '# first trigger\n' >"$handoff/docs/guide.md"
git -C "$handoff" commit -qam 'docs: first successful concurrent trigger'
cat >"$handoff_stub" <<'HANDOFF_PROVIDER'
#!/usr/bin/env bash
set -euo pipefail
root="$1"
printf 'run\n' >>"${HANDOFF_RUNS:?}"
mkdir -p "$root/wiki/log.d"
printf 'generated\n' >"$root/wiki/log.d/handoff.md"
HANDOFF_PROVIDER
chmod +x "$handoff_stub"
cat >"$handoff_bin/qmd" <<'HANDOFF_QMD'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = update ]; then
  touch "${HANDOFF_STARTED:?}"
  while [ ! -e "${HANDOFF_RELEASE:?}" ]; do sleep 0.05; done
fi
HANDOFF_QMD
chmod +x "$handoff_bin/qmd"
handoff_common="$(git -C "$handoff" rev-parse --path-format=absolute --git-common-dir)"
PATH="$handoff_bin:/usr/bin:/bin" \
HANDOFF_RUNS="$handoff_runs" \
HANDOFF_STARTED="$handoff_started" \
HANDOFF_RELEASE="$handoff_release" \
LLM_WIKI_REFRESH_CMD="$handoff_stub" \
LLM_WIKI_REFRESH_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$handoff/.llm-wiki/post-commit-refresh.sh" &
handoff_first_pid=$!
for _ in {1..100}; do
  [ -e "$handoff_started" ] && break
  sleep 0.05
done
test -e "$handoff_started"

printf '# second trigger\n' >"$handoff/docs/guide.md"
git -C "$handoff" commit -qam 'docs: second successful concurrent trigger'
handoff_second_sha="$(git -C "$handoff" rev-parse HEAD)"
PATH="$handoff_bin:/usr/bin:/bin" \
HANDOFF_RUNS="$handoff_runs" \
HANDOFF_STARTED="$handoff_started" \
HANDOFF_RELEASE="$handoff_release" \
LLM_WIKI_REFRESH_CMD="$handoff_stub" \
LLM_WIKI_REFRESH_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=1 \
bash "$handoff/.llm-wiki/post-commit-refresh.sh"
test -e "$handoff_common/llm-wiki/pending/$handoff_second_sha"
touch "$handoff_release"
wait "$handoff_first_pid"
test "$(wc -l <"$handoff_runs")" -eq 1
grep -Fxq 'deferred:1' "$handoff_common/llm-wiki/refresh-disabled"
test -e "$handoff_common/llm-wiki/pending/$handoff_second_sha"
git -C "$handoff" show-ref --verify --quiet \
  "refs/llm-wiki/sources/$handoff_second_sha"

# A compare-and-swap loser must observe the lock deadline even when every lock
# ref read looks absent. The old loop continued before its deadline check and
# left one spinning shell per concurrent commit indefinitely.
cas_project="$tmp/cas-deadline"
cas_bin="$tmp/cas-bin"
cas_provider_marker="$tmp/cas-provider-ran"
mkdir -p "$cas_project/.llm-wiki" "$cas_project/docs" "$cas_bin"
git init -q -b main "$cas_project"
git -C "$cas_project" config user.email test@example.invalid
git -C "$cas_project" config user.name test
git -C "$cas_project" config commit.gpgsign false
cp "$script" "$cas_project/.llm-wiki/post-commit-refresh.sh"
printf '# initial\n' >"$cas_project/docs/guide.md"
git -C "$cas_project" add -A
git -C "$cas_project" commit -qm init
printf '# trigger\n' >"$cas_project/docs/guide.md"
git -C "$cas_project" commit -qam 'docs: trigger failed lock races'
cat >"$cas_bin/git" <<'CAS_GIT'
#!/usr/bin/env bash
if [ "${1:-}" = update-ref ] && \
   [ "${2:-}" = refs/llm-wiki/refresh-lock ]; then
  exit 1
fi
exec /usr/bin/git "$@"
CAS_GIT
cat >"$cas_bin/provider" <<'CAS_PROVIDER'
#!/usr/bin/env bash
touch "${CAS_PROVIDER_MARKER:?}"
CAS_PROVIDER
chmod +x "$cas_bin/git" "$cas_bin/provider"
cas_common="$(git -C "$cas_project" rev-parse --path-format=absolute --git-common-dir)"
cas_sha="$(git -C "$cas_project" rev-parse HEAD)"
cas_started="$(date +%s)"
cas_env=(
  PATH="$cas_bin:/usr/bin:/bin"
  CAS_PROVIDER_MARKER="$cas_provider_marker"
  LLM_WIKI_REFRESH_CMD="$cas_bin/provider"
  LLM_WIKI_LOCK_WAIT_SECONDS=1
)
cas_outer_timeout="$(command -v timeout 2>/dev/null || command -v gtimeout 2>/dev/null || true)"
if [ -n "$cas_outer_timeout" ]; then
  "$cas_outer_timeout" 6 env "${cas_env[@]}" \
    bash "$cas_project/.llm-wiki/post-commit-refresh.sh"
else
  env "${cas_env[@]}" bash "$cas_project/.llm-wiki/post-commit-refresh.sh"
fi
cas_elapsed="$(( $(date +%s) - cas_started ))"
test "$cas_elapsed" -lt 5
test ! -e "$cas_provider_marker"
test -e "$cas_common/llm-wiki/pending/$cas_sha"
grep -Fq 'refresh remains queued; worker lock was busy' \
  "$cas_common/llm-wiki/post-commit-refresh.log"

# Automatic runs must stop before a large historical queue reaches a provider.
# An explicit retry processes only one source- and prompt-bounded batch, leaves
# the remaining queue intact, and keeps the circuit open for operator control.
backlog="$tmp/backlog-budget"
backlog_stub="$tmp/backlog-refresh.sh"
backlog_runs="$tmp/backlog-runs"
backlog_prompt="$tmp/backlog-prompt"
backlog_git_bin="$tmp/backlog-git-bin"
backlog_pin_transactions="$tmp/backlog-pin-transactions"
mkdir -p "$backlog/.llm-wiki" "$backlog/wiki/log.d" "$backlog/docs"
git init -q -b main "$backlog"
git -C "$backlog" config user.email test@example.invalid
git -C "$backlog" config user.name test
git -C "$backlog" config commit.gpgsign false
cp "$script" "$backlog/.llm-wiki/post-commit-refresh.sh"
cp "$compile_script" "$backlog/.llm-wiki/compile-log.sh"
chmod +x "$backlog/.llm-wiki/"*.sh
printf '# wiki\n' >"$backlog/wiki/index.md"
printf '# initial\n' >"$backlog/docs/guide.md"
git -C "$backlog" add -A
git -C "$backlog" commit -qm init
printf '# trigger\n' >"$backlog/docs/guide.md"
git -C "$backlog" commit -qam 'docs: trigger backlog guard'
backlog_common="$(git -C "$backlog" rev-parse --path-format=absolute --git-common-dir)"
backlog_pending="$backlog_common/llm-wiki/pending"
mkdir -p "$backlog_pending"
backlog_tree="$(git -C "$backlog" rev-parse 'HEAD^{tree}')"
for number in $(seq 1 24); do
  queued_sha="$(printf 'fixture source %s\n' "$number" | git -C "$backlog" commit-tree "$backlog_tree")"
  {
    printf '%s\tfixture\n' "$queued_sha"
    printf 'docs/abcdefghijklmnop-%s\n' "$number"
    printf 'docs/second-%s\n' "$number"
    printf 'docs/third-%s\n' "$number"
  } >"$backlog_pending/$queued_sha"
done
interrupted_sha="$(printf 'fixture source interrupted\n' | git -C "$backlog" commit-tree "$backlog_tree")"
{
  printf '%s\tfixture\n' "$interrupted_sha"
  printf 'docs/interrupted\n'
} >"$backlog_pending/.$interrupted_sha.4242"
incomplete_sha="$(printf '%040x' 26)"
: >"$backlog_pending/.$incomplete_sha.4343"
cat >"$backlog_stub" <<'BACKLOG_PROVIDER'
#!/usr/bin/env bash
set -euo pipefail
root="$1"
prompt="$2"
printf 'run\n' >>"${BACKLOG_RUNS:?}"
printf '%s\n' "$prompt" >"${BACKLOG_PROMPT:?}"
mkdir -p "$root/wiki/log.d"
printf 'generated\n' >"$root/wiki/log.d/backlog.md"
BACKLOG_PROVIDER
chmod +x "$backlog_stub"
mkdir -p "$backlog_git_bin"
cat >"$backlog_git_bin/git" <<'BOUNDED_GIT'
#!/usr/bin/env bash
set -euo pipefail
if [ "$1" = update-ref ] && [ "${2:-}" = --stdin ]; then
  payload="$(mktemp)"
  trap 'rm -f "$payload"' EXIT
  cat >"$payload"
  count="$(grep -c '^update refs/llm-wiki/sources/' "$payload" || true)"
  if [ "$count" -gt 0 ]; then
    printf '%s\n' "$count" >>"${BACKLOG_PIN_TRANSACTIONS:?}"
  fi
  [ "$count" -le 7 ] || exit 81
  /usr/bin/git "$@" <"$payload"
  exit $?
fi
exec /usr/bin/git "$@"
BOUNDED_GIT
chmod +x "$backlog_git_bin/git"

PATH="$backlog_git_bin:/usr/bin:/bin" \
BACKLOG_RUNS="$backlog_runs" \
BACKLOG_PROMPT="$backlog_prompt" \
BACKLOG_PIN_TRANSACTIONS="$backlog_pin_transactions" \
LLM_WIKI_REFRESH_CMD="$backlog_stub" \
LLM_WIKI_REFRESH_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
LLM_WIKI_MAX_SOURCE_PIN_BATCH=7 \
bash "$backlog/.llm-wiki/post-commit-refresh.sh"
test ! -e "$backlog_runs"
test "$(find "$backlog_pending" -maxdepth 1 -type f ! -name '.*' | wc -l)" -eq 26
test ! -e "$backlog_pending/.$interrupted_sha.4242"
test -e "$backlog_pending/.$incomplete_sha.4343"
grep -Fxq 'backlog:26' "$backlog_common/llm-wiki/refresh-disabled"
test "$(git -C "$backlog" for-each-ref --format='%(refname)' refs/llm-wiki/sources/ | wc -l)" -eq 26
test "$(tr '\n' ' ' <"$backlog_pin_transactions")" = "7 7 7 5 "
git -C "$backlog" reflog expire --expire=now --all
git -C "$backlog" gc --prune=now --quiet
while IFS= read -r source_ref; do
  git -C "$backlog" cat-file -e "${source_ref}^{commit}"
done < <(git -C "$backlog" for-each-ref --format='%(objectname)' refs/llm-wiki/sources/)

retry_output="$({
  PATH=/usr/bin:/bin \
  BACKLOG_RUNS="$backlog_runs" \
  BACKLOG_PROMPT="$backlog_prompt" \
  LLM_WIKI_REFRESH_CMD="$backlog_stub" \
  LLM_WIKI_REFRESH_TIMEOUT=5 \
  LLM_WIKI_LOCK_WAIT_SECONDS=5 \
  LLM_WIKI_MAX_BATCH_SOURCES=5 \
  LLM_WIKI_MAX_PATHS_PER_SOURCE=2 \
  LLM_WIKI_MAX_PATH_BYTES=12 \
  bash "$backlog/.llm-wiki/post-commit-refresh.sh" --retry-failed all
} 2>&1)"
test "$(wc -l <"$backlog_runs")" -eq 1
test "$(find "$backlog_pending" -maxdepth 1 -type f ! -name '.*' | wc -l)" -eq 21
test "$(git -C "$backlog" for-each-ref --format='%(refname)' refs/llm-wiki/receipts/ | wc -l)" -eq 5
test "$(git -C "$backlog" for-each-ref --format='%(refname)' refs/llm-wiki/sources/ | wc -l)" -eq 21
test -e "$backlog_common/llm-wiki/refresh-disabled"
printf '%s\n' "$retry_output" | grep -Fq '21 queued and 0 quarantined source(s) remain'
grep -Fq 'docs/abcdefg' "$backlog_prompt"
if grep -Fq 'docs/abcdefghijklmnop' "$backlog_prompt" || \
   grep -Fq 'docs/third-' "$backlog_prompt"; then
  echo 'bounded backlog prompt included an uncapped path' >&2
  exit 1
fi
grep -Fq '1 additional changed path(s)' "$backlog_prompt"

# A single-SHA retry must put the selected source in the bounded batch even
# when lexicographically earlier pending records already fill the queue.
selected_path="$(find "$backlog_pending" -maxdepth 1 -type f ! -name '.*' | sort | tail -n 1)"
selected_sha="$(basename "$selected_path")"
mv "$selected_path" "$backlog_common/llm-wiki/failed/$selected_sha"
single_retry_output="$({
  PATH=/usr/bin:/bin \
  BACKLOG_RUNS="$backlog_runs" \
  BACKLOG_PROMPT="$backlog_prompt" \
  LLM_WIKI_REFRESH_CMD="$backlog_stub" \
  LLM_WIKI_REFRESH_TIMEOUT=5 \
  LLM_WIKI_LOCK_WAIT_SECONDS=5 \
  LLM_WIKI_MAX_BATCH_SOURCES=1 \
  bash "$backlog/.llm-wiki/post-commit-refresh.sh" --retry-failed "$selected_sha"
} 2>&1)"
test "$(wc -l <"$backlog_runs")" -eq 2
test "$(find "$backlog_pending" -maxdepth 1 -type f ! -name '.*' | wc -l)" -eq 20
test -z "$(find "$backlog_common/llm-wiki/failed" -maxdepth 1 -type f -print -quit)"
test "$(git -C "$backlog" for-each-ref --format='%(refname)' refs/llm-wiki/receipts/ | wc -l)" -eq 6
git -C "$backlog" show-ref --verify --quiet "refs/llm-wiki/receipts/$selected_sha"
grep -Fq "commit $selected_sha" "$backlog_prompt"
printf '%s\n' "$single_retry_output" | grep -Fq '20 queued and 0 quarantined source(s) remain'

# Replaying an already receipted selected source must not clear a backlog
# circuit while other pending sources remain.
printf '%s\tfixture\ndocs/replayed\n' "$selected_sha" \
  >"$backlog_pending/$selected_sha"
receipt_retry_output="$({
  PATH=/usr/bin:/bin \
  BACKLOG_RUNS="$backlog_runs" \
  BACKLOG_PROMPT="$backlog_prompt" \
  LLM_WIKI_REFRESH_CMD="$backlog_stub" \
  LLM_WIKI_REFRESH_TIMEOUT=5 \
  LLM_WIKI_LOCK_WAIT_SECONDS=5 \
  LLM_WIKI_MAX_BATCH_SOURCES=1 \
  bash "$backlog/.llm-wiki/post-commit-refresh.sh" --retry-failed "$selected_sha"
} 2>&1)"
test "$(wc -l <"$backlog_runs")" -eq 2
test "$(find "$backlog_pending" -maxdepth 1 -type f ! -name '.*' | wc -l)" -eq 20
test -e "$backlog_common/llm-wiki/refresh-disabled"
printf '%s\n' "$receipt_retry_output" | grep -Fq '20 queued and 0 quarantined source(s) remain'

# A crash can leave an empty .<sha>.<pid> queue temp after the filename is
# durable but before its record body is written. Reconstruct that record from
# the still-available commit and process it without touching the user checkout.
interrupted="$tmp/interrupted-recovery"
interrupted_stub="$tmp/interrupted-refresh.sh"
interrupted_prompt="$tmp/interrupted-prompt"
mkdir -p "$interrupted/.llm-wiki" "$interrupted/wiki/log.d" "$interrupted/docs"
git init -q -b main "$interrupted"
git -C "$interrupted" config user.email test@example.invalid
git -C "$interrupted" config user.name test
git -C "$interrupted" config commit.gpgsign false
cp "$script" "$interrupted/.llm-wiki/post-commit-refresh.sh"
cp "$compile_script" "$interrupted/.llm-wiki/compile-log.sh"
chmod +x "$interrupted/.llm-wiki/"*.sh
printf '# wiki\n' >"$interrupted/wiki/index.md"
printf '# initial\n' >"$interrupted/docs/guide.md"
git -C "$interrupted" add -A
git -C "$interrupted" commit -qm init
printf '# interrupted source\n' >"$interrupted/docs/guide.md"
git -C "$interrupted" commit -qam 'docs: interrupted source'
interrupted_sha="$(git -C "$interrupted" rev-parse HEAD)"
interrupted_common="$(git -C "$interrupted" rev-parse --path-format=absolute --git-common-dir)"
mkdir -p "$interrupted_common/llm-wiki/pending"
: >"$interrupted_common/llm-wiki/pending/.$interrupted_sha.12345"
cat >"$interrupted_stub" <<'INTERRUPTED_PROVIDER'
#!/usr/bin/env bash
set -euo pipefail
root="$1"
printf '%s\n' "$2" >"${INTERRUPTED_PROMPT:?}"
mkdir -p "$root/wiki/log.d"
printf 'reconstructed queue record\n' >"$root/wiki/log.d/interrupted.md"
INTERRUPTED_PROVIDER
chmod +x "$interrupted_stub"
PATH=/usr/bin:/bin \
INTERRUPTED_PROMPT="$interrupted_prompt" \
LLM_WIKI_REFRESH_CMD="$interrupted_stub" \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$interrupted/.llm-wiki/post-commit-refresh.sh" --drain
test ! -e "$interrupted_common/llm-wiki/pending/.$interrupted_sha.12345"
test ! -e "$interrupted_common/llm-wiki/pending/$interrupted_sha"
git -C "$interrupted" show-ref --verify --quiet \
  "refs/llm-wiki/receipts/$interrupted_sha"
grep -Fq "commit $interrupted_sha" "$interrupted_prompt"
grep -Fq 'docs/guide.md' "$interrupted_prompt"
test -z "$(git -C "$interrupted" status --porcelain=v1)"

# A headless commit hook may not inherit the interactive user-bus variables.
# Recover them from the runtime bus socket, and never discard the installer's
# scheduler marker merely because one best-effort signal fails.
headless="$tmp/headless-signal"
headless_bin="$tmp/headless-bin"
headless_runtime="$tmp/headless-runtime"
headless_systemctl_log="$tmp/headless-systemctl.log"
headless_provider_log="$tmp/headless-provider.log"
headless_stub="$tmp/headless-refresh.sh"
mkdir -p "$headless/.llm-wiki" "$headless/wiki/log.d" "$headless/docs" \
  "$headless_bin" "$headless_runtime"
git init -q -b main "$headless"
git -C "$headless" config user.email test@example.invalid
git -C "$headless" config user.name test
git -C "$headless" config commit.gpgsign false
cp "$script" "$headless/.llm-wiki/post-commit-refresh.sh"
printf '# wiki\n' >"$headless/wiki/index.md"
printf '# initial\n' >"$headless/docs/guide.md"
git -C "$headless" add -A
git -C "$headless" commit -qm init
headless_common="$(git -C "$headless" rev-parse --path-format=absolute --git-common-dir)"
mkdir -p "$headless_common/llm-wiki"
printf 'llm-wiki-headless.service\n' >"$headless_common/llm-wiki/scheduler-service"
cat >"$headless_bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
printf '%s|%s|%s\n' "${XDG_RUNTIME_DIR:-}" "${DBUS_SESSION_BUS_ADDRESS:-}" "$*" \
  >>"${HEADLESS_SYSTEMCTL_LOG:?}"
exit "${HEADLESS_SYSTEMCTL_EXIT:-0}"
SYSTEMCTL
cat >"$headless_stub" <<'PROVIDER'
#!/usr/bin/env bash
printf 'ran\n' >>"${HEADLESS_PROVIDER_LOG:?}"
PROVIDER
chmod +x "$headless_bin/systemctl" "$headless_stub"

python3 - "$headless_runtime/bus" <<'PYTHON' &
import socket
import sys
import time

server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(sys.argv[1])
time.sleep(30)
PYTHON
headless_socket_pid=$!
for _ in $(seq 1 50); do
  [ -S "$headless_runtime/bus" ] && break
  sleep 0.02
done
test -S "$headless_runtime/bus"
printf '# signal\n' >"$headless/docs/guide.md"
git -C "$headless" commit -qam 'docs: signal bounded worker'
headless_first_sha="$(git -C "$headless" rev-parse HEAD)"
env -u DBUS_SESSION_BUS_ADDRESS \
  PATH="$headless_bin:/usr/bin:/bin" \
  XDG_RUNTIME_DIR="$headless_runtime" \
  HEADLESS_SYSTEMCTL_LOG="$headless_systemctl_log" \
  HEADLESS_PROVIDER_LOG="$headless_provider_log" \
  LLM_WIKI_REFRESH_CMD="$headless_stub" \
  bash "$headless/.llm-wiki/post-commit-refresh.sh"
kill "$headless_socket_pid" 2>/dev/null || true
wait "$headless_socket_pid" 2>/dev/null || true
grep -Fxq "$headless_runtime|unix:path=$headless_runtime/bus|--user start --no-block llm-wiki-headless.service" \
  "$headless_systemctl_log"
test ! -e "$headless_provider_log"
test -e "$headless_common/llm-wiki/pending/$headless_first_sha"
grep -Fxq 'llm-wiki-headless.service' "$headless_common/llm-wiki/scheduler-service"

printf '# fallback\n' >"$headless/docs/guide.md"
git -C "$headless" commit -qam 'docs: fall back after signal failure'
env -u DBUS_SESSION_BUS_ADDRESS -u XDG_RUNTIME_DIR \
  PATH="$headless_bin:/usr/bin:/bin" \
  HEADLESS_SYSTEMCTL_EXIT=1 \
  HEADLESS_SYSTEMCTL_LOG="$headless_systemctl_log" \
  HEADLESS_PROVIDER_LOG="$headless_provider_log" \
  LLM_WIKI_REFRESH_CMD="$headless_stub" \
  LLM_WIKI_LOCK_WAIT_SECONDS=5 \
  bash "$headless/.llm-wiki/post-commit-refresh.sh"
grep -Fxq 'llm-wiki-headless.service' "$headless_common/llm-wiki/scheduler-service"
grep -Fxq 'ran' "$headless_provider_log"
test -z "$(find "$headless_common/llm-wiki/pending" -maxdepth 1 -type f ! -name '.*' -print -quit)"

# wiki/log.md is a compiled projection. A commit that changes only that file
# must not enqueue work or launch a subscription-backed provider.
rm -f "$headless_provider_log"
printf '# compiled only\n' >"$headless/wiki/log.md"
git -C "$headless" add wiki/log.md
git -C "$headless" commit -qm 'docs(wiki): compile log projection'
compiled_sha="$(git -C "$headless" rev-parse HEAD)"
PATH=/usr/bin:/bin \
LLM_WIKI_SKIP_SYSTEMCTL=1 \
HEADLESS_PROVIDER_LOG="$headless_provider_log" \
LLM_WIKI_REFRESH_CMD="$headless_stub" \
bash "$headless/.llm-wiki/post-commit-refresh.sh"
test ! -e "$headless_provider_log"
test ! -e "$headless_common/llm-wiki/pending/$compiled_sha"
if git -C "$headless" show-ref --verify --quiet "refs/llm-wiki/sources/$compiled_sha"; then
  echo 'compiled log-only commit was pinned as a wiki source' >&2
  exit 1
fi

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
