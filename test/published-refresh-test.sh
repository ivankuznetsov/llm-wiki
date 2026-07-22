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

printf 'published refresh tests passed\n'
