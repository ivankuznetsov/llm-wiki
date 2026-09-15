#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
script="$repo_root/templates/post-commit-refresh.sh"
compile_script="$repo_root/templates/compile-log.sh"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

if bash "$script" --sweep --drain >/dev/null 2>&1; then
  printf 'expected --sweep and --drain to be mutually exclusive\n' >&2
  exit 1
fi

project="$tmp/project"
provider_bin="$tmp/provider-bin"
run_dir="$tmp/run"
mkdir -p "$provider_bin" "$run_dir" "$tmp/home"
cat >"$provider_bin/codex" <<'PROVIDER'
#!/usr/bin/env bash
set -euo pipefail
touch "${PROVIDER_RUN_DIR:?}/codex.ran"
printf '%s\n' "$@" >"$PROVIDER_RUN_DIR/codex.args"
mkdir -p "${PROVIDER_REFRESH_ROOT:?}/wiki/log.d"
printf 'sweep ran\n' >"$PROVIDER_REFRESH_ROOT/wiki/log.d/sweep.md"
PROVIDER
chmod +x "$provider_bin/codex"

git init -q -b main "$project"
git -C "$project" config user.email test@example.invalid
git -C "$project" config user.name test
git -C "$project" config commit.gpgsign false
mkdir -p "$project/.llm-wiki" "$project/wiki/log.d" "$project/docs"
cp "$script" "$project/.llm-wiki/post-commit-refresh.sh"
cp "$compile_script" "$project/.llm-wiki/compile-log.sh"
chmod +x "$project/.llm-wiki/"*.sh
printf '.llm-wiki/config.json\n' >"$project/.gitignore"
printf '# Wiki Changelog\n\nAppend-only log of all wiki operations.\n\n<!-- BEGIN GENERATED WIKI LOG FRAGMENTS -->\n<!-- END GENERATED WIKI LOG FRAGMENTS -->\n' >"$project/wiki/log.md"
printf '# wiki\n' >"$project/wiki/index.md"
printf '# guide\n' >"$project/docs/guide.md"
git -C "$project" add -A
git -C "$project" commit -qm init
printf '{"headless_agent":"codex"}\n' >"$project/.llm-wiki/config.json"

common_dir="$(git -C "$project" rev-parse --path-format=absolute --git-common-dir)"
refresh_root="$common_dir/llm-wiki/refresh-worktree"

# A sweep runs with an empty queue, asks the provider for wiki maintenance, and
# publishes only wiki changes.
PATH="$provider_bin:/usr/bin:/bin" \
HOME="$tmp/home" \
PROVIDER_RUN_DIR="$run_dir" \
PROVIDER_REFRESH_ROOT="$refresh_root" \
LLM_WIKI_CODEX_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$project/.llm-wiki/post-commit-refresh.sh" --project "$project" --sweep

test -e "$run_dir/codex.ran"
test -z "$(find "$common_dir/llm-wiki/pending" -type f -print -quit 2>/dev/null || true)"
git -C "$project" show 'llm-wiki/refresh:wiki/log.d/sweep.md' | grep -Fxq 'sweep ran'
git -C "$project" rev-parse --verify --quiet "refs/llm-wiki/sweeps/$(date -u +%Y-%m-%d)^{commit}" >/dev/null
if git -C "$project" worktree list --porcelain | grep -Fqx "worktree $refresh_root"; then
  printf 'sweep refresh worktree was not cleaned up\n' >&2
  exit 1
fi

# A second sweep on the same day is deduplicated without another provider run.
rm -f "$run_dir/codex.ran"
PATH="$provider_bin:/usr/bin:/bin" \
HOME="$tmp/home" \
PROVIDER_RUN_DIR="$run_dir" \
PROVIDER_REFRESH_ROOT="$refresh_root" \
LLM_WIKI_CODEX_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$project/.llm-wiki/post-commit-refresh.sh" --project "$project" --sweep

test ! -e "$run_dir/codex.ran"

# Forcing a repeat sweep runs the provider again on the same day.
rm -f "$run_dir/codex.ran"
PATH="$provider_bin:/usr/bin:/bin" \
HOME="$tmp/home" \
PROVIDER_RUN_DIR="$run_dir" \
PROVIDER_REFRESH_ROOT="$refresh_root" \
LLM_WIKI_SWEEP_FORCE=1 \
LLM_WIKI_CODEX_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$project/.llm-wiki/post-commit-refresh.sh" --project "$project" --sweep

test -e "$run_dir/codex.ran"

echo "wiki sweep test: ok"
