#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$plugin_root/templates/post-commit-refresh.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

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

echo "post-commit refresh transaction test: ok"
