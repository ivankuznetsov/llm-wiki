#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
runner="$repo_root/templates/post-commit-refresh.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
remote="$tmp/remote.git"
project="$tmp/project"
fake_bin="$tmp/bin"
provider_runs="$tmp/provider-runs"
forbidden_ruby_loader="$tmp/forbidden-ruby-loader.rb"

printf 'raise "inherited Ruby loader reached portable lock keeper"\n' \
  >"$forbidden_ruby_loader"

git init -q --bare "$remote"
git clone -q "$remote" "$project"
git -C "$project" checkout -qb main
git -C "$project" config user.email test@example.com
git -C "$project" config user.name "LLM Wiki Test"
mkdir -p "$project/.llm-wiki" "$project/wiki/log.d" "$project/docs" "$fake_bin"
install -m 0755 "$runner" "$project/.llm-wiki/post-commit-refresh.sh"
install -m 0755 "$repo_root/templates/compile-log.sh" "$project/.llm-wiki/compile-log.sh"
cat >"$project/.llm-wiki/config.json" <<'JSON'
{"headless_agent":"codex"}
JSON
cat >"$project/wiki/log.md" <<'MARKDOWN'
# Wiki Changelog

Append-only log of all wiki operations.

<!-- BEGIN GENERATED WIKI LOG FRAGMENTS -->
<!-- END GENERATED WIKI LOG FRAGMENTS -->
MARKDOWN
printf '# Wiki\n' >"$project/wiki/index.md"
printf '# Agent instructions\n' >"$project/AGENTS.md"
printf '# initial\n' >"$project/docs/guide.md"
git -C "$project" add .
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$project" commit -qm init
git -C "$project" push -qu origin main
git -C "$remote" symbolic-ref HEAD refs/heads/main

common_dir="$(git -C "$project" rev-parse --path-format=absolute --git-common-dir)"
mkdir -p "$common_dir/llm-wiki"
install -m 0755 "$runner" "$common_dir/llm-wiki/post-commit-refresh.sh"
install -m 0755 "$repo_root/templates/compile-log.sh" "$common_dir/llm-wiki/compile-log.sh"
install -m 0644 "$project/.llm-wiki/config.json" "$common_dir/llm-wiki/config.json"

cat >"$fake_bin/codex" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
target=""
while [ "$#" -gt 0 ]; do
  if [ "$1" = -C ]; then target="$2"; shift 2; else shift; fi
done
printf 'run\n' >>"${PROVIDER_RUNS:?}"
[ "${NOOP_REFRESH:-}" = 1 ] && exit 0
mkdir -p "$target/wiki/log.d"
printf '## published refresh\n' >"$target/wiki/log.d/published.md"
FAKE
chmod +x "$fake_bin/codex"

run_worker() {
  PATH="$fake_bin:/usr/bin:/bin" \
  PROVIDER_RUNS="$provider_runs" \
  NOOP_REFRESH="${NOOP_REFRESH:-}" \
  LLM_WIKI_SKIP_SYSTEMCTL=1 \
  LLM_WIKI_CODEX_TIMEOUT=10 \
  LLM_WIKI_LOCK_WAIT_SECONDS=5 \
  LLM_WIKI_DISABLE_FLOCK=1 \
  BUNDLER_SETUP="$forbidden_ruby_loader" \
  RUBYOPT="-r$forbidden_ruby_loader" \
  XDG_RUNTIME_DIR="$tmp" \
    bash "$runner" --project "$project" "$@"
}

printf '# first\n' >>"$project/docs/guide.md"
git -C "$project" add docs/guide.md
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$project" commit -qm 'docs: first source'
first_sha="$(git -C "$project" rev-parse HEAD)"
main_before="$(git -C "$remote" rev-parse refs/heads/main)"
run_worker
test "$(git -C "$remote" rev-parse refs/heads/main)" = "$main_before"
git -C "$remote" show-ref --verify --quiet refs/heads/llm-wiki/refresh
git -C "$remote" log -1 --format=%B refs/heads/llm-wiki/refresh | \
  grep -Fqx "LLM-Wiki-Source: $first_sha"
test "$(wc -l <"$provider_runs")" -eq 1

# A rejected push keeps the generated commit and queue. The next drain
# publishes that retained commit without spending another provider run.
cat >"$remote/hooks/pre-receive" <<'HOOK'
#!/usr/bin/env bash
while read -r _old _new ref; do
  if [ "$ref" = refs/heads/llm-wiki/refresh ] && [ -f "$(dirname "$0")/../deny-refresh" ]; then
    exit 1
  fi
done
HOOK
chmod +x "$remote/hooks/pre-receive"
touch "$remote/deny-refresh"
printf '# second\n' >>"$project/docs/guide.md"
git -C "$project" add docs/guide.md
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$project" commit -qm 'docs: second source'
second_sha="$(git -C "$project" rev-parse HEAD)"
run_worker
test -f "$common_dir/llm-wiki/pending/$second_sha"
test "$(wc -l <"$provider_runs")" -eq 2
rm -f "$remote/deny-refresh"
run_worker --drain
test ! -e "$common_dir/llm-wiki/pending/$second_sha"
test "$(wc -l <"$provider_runs")" -eq 2
git -C "$remote" log -1 --format=%B refs/heads/llm-wiki/refresh | \
  grep -Fqx "LLM-Wiki-Source: $second_sha"

# No-diff generations still publish an acknowledgement trailer, so the source
# remains replay-safe even after receipt refs are lost.
printf '# third\n' >>"$project/docs/guide.md"
git -C "$project" add docs/guide.md
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$project" commit -qm 'docs: no-op source'
third_sha="$(git -C "$project" rev-parse HEAD)"
NOOP_REFRESH=1 run_worker
git -C "$remote" log -1 --format=%B refs/heads/llm-wiki/refresh | \
  grep -Fqx "LLM-Wiki-Source: $third_sha"
test "$(wc -l <"$provider_runs")" -eq 3

# The remote default branch is authoritative for generated wiki conflicts. A
# stale base-conflict fence from an older runner must not wedge the queue: the
# upgraded worker retries it, keeps the default-branch side of conflicting wiki
# hunks, and lets the provider reconcile the newly queued source.
refresh_writer="$tmp/refresh-writer"
base_writer="$tmp/base-writer"
git clone -q "$remote" "$refresh_writer"
git -C "$refresh_writer" checkout -q llm-wiki/refresh
git -C "$refresh_writer" config user.email test@example.com
git -C "$refresh_writer" config user.name "LLM Wiki Test"
printf '# stale generated wiki\n' >"$refresh_writer/wiki/index.md"
git -C "$refresh_writer" commit -qam 'docs: stale generated wiki'
git -C "$refresh_writer" push -qu origin llm-wiki/refresh

git clone -q "$remote" "$base_writer"
git -C "$base_writer" config user.email test@example.com
git -C "$base_writer" config user.name "LLM Wiki Test"
printf '# authoritative main wiki\n' >"$base_writer/wiki/index.md"
git -C "$base_writer" commit -qam 'docs: authoritative main wiki'
git -C "$base_writer" push -qu origin main

printf '# fourth\n' >>"$project/docs/guide.md"
git -C "$project" add docs/guide.md
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$project" commit -qm 'docs: reconcile base conflict'
fourth_sha="$(git -C "$project" rev-parse HEAD)"
cat >"$common_dir/llm-wiki/publication-blocked" <<'BLOCKED'
ref=refs/llm-wiki/remotes/base
description=refs/llm-wiki/remotes/base
recorded_at=2026-01-01T00:00:00Z
BLOCKED
run_worker
test "$(wc -l <"$provider_runs")" -eq 4
test ! -e "$common_dir/llm-wiki/pending/$fourth_sha"
test ! -e "$common_dir/llm-wiki/publication-blocked"
git -C "$remote" show refs/heads/llm-wiki/refresh:wiki/index.md | \
  grep -Fxq '# authoritative main wiki'
git -C "$remote" log -1 --format=%B \
  --fixed-strings --grep="LLM-Wiki-Source: $fourth_sha" \
  refs/heads/llm-wiki/refresh | \
  grep -Fqx "LLM-Wiki-Source: $fourth_sha"
grep -Fq 'resolved generated wiki conflict by preferring the current default branch' \
  "$common_dir/llm-wiki/post-commit-refresh.log"
test -z "$(git -C "$project" status --porcelain=v1)"
if git -C "$project" worktree list --porcelain | \
  grep -Fqx "worktree $common_dir/llm-wiki/refresh-worktree"; then
  echo 'base-conflict recovery left its managed worktree behind' >&2
  exit 1
fi

# Large historical logs become one bounded cold archive before the next worker
# run instead of growing forever in the shared Git directory.
head -c 4096 /dev/zero >"$common_dir/llm-wiki/post-commit-refresh.log"
printf '# fifth\n' >>"$project/docs/guide.md"
git -C "$project" add docs/guide.md
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$project" commit -qm 'docs: rotate refresh log'
fifth_sha="$(git -C "$project" rev-parse HEAD)"
LLM_WIKI_MAX_LOG_BYTES=1024 run_worker
test "$(wc -c <"$common_dir/llm-wiki/post-commit-refresh.log.1")" -le 1024
test ! -e "$common_dir/llm-wiki/pending/$fifth_sha"
test -z "$(git -C "$project" status --porcelain=v1)"

# A conflict outside wiki/ is not generated state and therefore remains
# operator-blocked rather than being resolved by the authoritative-base rule.
git -C "$refresh_writer" fetch -q origin llm-wiki/refresh
git -C "$refresh_writer" reset -q --hard origin/llm-wiki/refresh
printf 'refresh-side readme\n' >"$refresh_writer/README.md"
git -C "$refresh_writer" add README.md
git -C "$refresh_writer" commit -qm 'docs: refresh-side readme'
git -C "$refresh_writer" push -qu origin llm-wiki/refresh

git -C "$base_writer" pull -q --ff-only origin main
printf 'base-side readme\n' >"$base_writer/README.md"
git -C "$base_writer" add README.md
git -C "$base_writer" commit -qm 'docs: base-side readme'
git -C "$base_writer" push -qu origin main

printf '# sixth\n' >>"$project/docs/guide.md"
git -C "$project" add docs/guide.md
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$project" commit -qm 'docs: retain unsafe conflict'
sixth_sha="$(git -C "$project" rev-parse HEAD)"
run_worker
test "$(wc -l <"$provider_runs")" -eq 5
test -e "$common_dir/llm-wiki/pending/$sixth_sha"
grep -Fqx 'kind=operator' "$common_dir/llm-wiki/publication-blocked"
grep -Fqx 'policy=authoritative-base' "$common_dir/llm-wiki/publication-blocked"
run_worker --drain
test "$(wc -l <"$provider_runs")" -eq 5
test -e "$common_dir/llm-wiki/pending/$sixth_sha"
test -z "$(git -C "$project" status --porcelain=v1)"
if git -C "$project" worktree list --porcelain | \
  grep -Fqx "worktree $common_dir/llm-wiki/refresh-worktree"; then
  echo 'unsafe-conflict failure left its managed worktree behind' >&2
  exit 1
fi

printf 'published refresh tests passed\n'
