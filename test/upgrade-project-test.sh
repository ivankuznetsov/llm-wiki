#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
upgrade="$plugin_root/skills/upgrade/scripts/upgrade-project.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

project="$tmp/project"
git init -q -b main "$project"
git -C "$project" config user.email test@example.invalid
git -C "$project" config user.name test
mkdir -p "$project/.llm-wiki" "$project/wiki"

cat >"$project/.llm-wiki/config.json" <<'JSON'
{
  "headless_agent": "claude",
  "context_agents": ["claude", "codex", "pi"],
  "main_wiki_path": null,
  "created_by": "claude"
}
JSON
printf '#!/usr/bin/env bash\necho old refresh\n' >"$project/.llm-wiki/post-commit-refresh.sh"
printf '#!/usr/bin/env bash\necho old compiler\n' >"$project/.llm-wiki/compile-log.sh"
chmod +x "$project/.llm-wiki/post-commit-refresh.sh" "$project/.llm-wiki/compile-log.sh"
cat >"$project/wiki/log.md" <<'MARKDOWN'
# Wiki Changelog

Append-only log of all wiki operations.

Hand-written release context must survive even though it has no heading.

## 2026-01-01 legacy entry

This entry must survive migration.
MARKDOWN
printf '# wiki\n' >"$project/wiki/index.md"
printf 'user-owned bytes\n' >"$project/notes.txt"

hook="$project/.git/hooks/post-commit"
cat >"$hook" <<'HOOK'
#!/usr/bin/env bash
echo unrelated-before >/dev/null
# BEGIN LLM WIKI POST-COMMIT
old-llm-wiki-hook
# END LLM WIKI POST-COMMIT
echo unrelated-after >/dev/null
HOOK
chmod +x "$hook"

config_before="$(cksum "$project/.llm-wiki/config.json")"
notes_before="$(cksum "$project/notes.txt")"

set +e
check_output="$("$upgrade" --check --project "$project" 2>&1)"
check_status=$?
set -e
test "$check_status" -eq 10
printf '%s\n' "$check_output" | grep -Fq 'upgrade available'
grep -Fq 'old refresh' "$project/.llm-wiki/post-commit-refresh.sh"

apply_output="$("$upgrade" --project "$project")"
printf '%s\n' "$apply_output" | grep -Fq 'upgrade complete'
cmp -s "$plugin_root/templates/post-commit-refresh.sh" "$project/.llm-wiki/post-commit-refresh.sh"
cmp -s "$plugin_root/templates/compile-log.sh" "$project/.llm-wiki/compile-log.sh"
test -x "$project/.llm-wiki/post-commit-refresh.sh"
test -x "$project/.llm-wiki/compile-log.sh"
test -d "$project/wiki/log.d"
grep -Fq '<!-- BEGIN GENERATED WIKI LOG FRAGMENTS -->' "$project/wiki/log.md"
grep -Fq 'Hand-written release context must survive even though it has no heading.' "$project/wiki/log.md"
grep -Fq '## 2026-01-01 legacy entry' "$project/wiki/log.md"
test "$(grep -c '^# BEGIN LLM WIKI POST-COMMIT$' "$hook")" -eq 1
grep -Fq 'echo unrelated-before' "$hook"
grep -Fq 'echo unrelated-after' "$hook"
grep -Fq 'HIVE_SKIP_LLM_WIKI_POST_COMMIT' "$hook"
test "$(cksum "$project/.llm-wiki/config.json")" = "$config_before"
test "$(cksum "$project/notes.txt")" = "$notes_before"

# The installed script must dispatch through the preserved configured owner,
# while continuing to keep the triggering checkout read-only.
git -C "$project" add -A
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$project" commit -qm init
fake_bin="$tmp/fake-bin"
provider_log="$tmp/provider.log"
mkdir -p "$fake_bin" "$project/docs"
cat >"$fake_bin/claude" <<'FAKE'
#!/usr/bin/env bash
set -euo pipefail
printf 'claude\n' >"${PROVIDER_LOG:?}"
mkdir -p wiki/log.d
printf 'configured owner ran\n' >wiki/log.d/provider.md
FAKE
cat >"$fake_bin/codex" <<'FAKE'
#!/usr/bin/env bash
exit 91
FAKE
cat >"$fake_bin/pi" <<'FAKE'
#!/usr/bin/env bash
exit 92
FAKE
chmod +x "$fake_bin/claude" "$fake_bin/codex" "$fake_bin/pi"
printf '# guide\n' >"$project/docs/guide.md"
git -C "$project" add docs/guide.md
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$project" commit -qm 'docs: trigger refresh'
checkout_status_before="$(git -C "$project" status --porcelain=v1)"
PATH="$fake_bin:/usr/bin:/bin" \
PROVIDER_LOG="$provider_log" \
LLM_WIKI_CLAUDE_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
bash "$project/.llm-wiki/post-commit-refresh.sh"
grep -Fxq claude "$provider_log"
git -C "$project" show llm-wiki/refresh:wiki/log.d/provider.md | grep -Fq 'configured owner ran'
test "$(git -C "$project" status --porcelain=v1)" = "$checkout_status_before"

state_before="$(
  cksum \
    "$project/.llm-wiki/post-commit-refresh.sh" \
    "$project/.llm-wiki/compile-log.sh" \
    "$project/wiki/log.md" \
    "$hook"
)"
second_output="$("$upgrade" --project "$project")"
printf '%s\n' "$second_output" | grep -Fq 'already current'
state_after="$(
  cksum \
    "$project/.llm-wiki/post-commit-refresh.sh" \
    "$project/.llm-wiki/compile-log.sh" \
    "$project/wiki/log.md" \
    "$hook"
)"
test "$state_after" = "$state_before"
"$upgrade" --check --project "$project" | grep -Fq 'project structure is current'

# A new fragment makes compiled content stale but does not make the managed
# project structure stale. Upgrade checks and repeat applies must leave it alone.
printf '## later entry\n' >"$project/wiki/log.d/later.md"
log_before_fragment_check="$(cksum "$project/wiki/log.md")"
"$upgrade" --check --project "$project" | grep -Fq 'project structure is current'
"$upgrade" --project "$project" | grep -Fq 'already current'
test "$(cksum "$project/wiki/log.md")" = "$log_before_fragment_check"

unbootstrapped="$tmp/unbootstrapped"
git init -q -b main "$unbootstrapped"
set +e
error_output="$("$upgrade" --project "$unbootstrapped" 2>&1)"
error_status=$?
set -e
test "$error_status" -ne 0
printf '%s\n' "$error_output" | grep -Fq 'not bootstrapped'

write_fixture_config() {
  local fixture="$1" owner="${2:-claude}"
  cat >"$fixture/.llm-wiki/config.json" <<JSON
{
  "headless_agent": "$owner",
  "context_agents": ["claude", "codex", "pi"],
  "main_wiki_path": null,
  "created_by": "$owner"
}
JSON
}

prepare_fixture() {
  local fixture="$1" config="${2:-yes}"
  git init -q -b main "$fixture"
  mkdir -p "$fixture/.llm-wiki" "$fixture/wiki"
  [ "$config" != yes ] || write_fixture_config "$fixture"
  printf '#!/usr/bin/env bash\necho old post-commit refresh\n' >"$fixture/.llm-wiki/post-commit-refresh.sh"
  printf '#!/usr/bin/env bash\necho old compiler\n' >"$fixture/.llm-wiki/compile-log.sh"
  chmod +x "$fixture/.llm-wiki/post-commit-refresh.sh" "$fixture/.llm-wiki/compile-log.sh"
  printf '# wiki\n' >"$fixture/wiki/index.md"
  cat >"$fixture/wiki/log.md" <<'MARKDOWN'
# Wiki Changelog

Append-only log of all wiki operations.

## legacy

Keep this entry.
MARKDOWN
  cat >"$fixture/.git/hooks/post-commit" <<'HOOK'
#!/usr/bin/env bash
echo user-hook >/dev/null
HOOK
  chmod +x "$fixture/.git/hooks/post-commit"
}

fixture_state() {
  local fixture="$1" path
  for path in \
    .llm-wiki/config.json \
    .llm-wiki/refresh-wiki.sh \
    .llm-wiki/post-commit-refresh.sh \
    .llm-wiki/compile-log.sh \
    wiki/log.md \
    .git/hooks/post-commit; do
    if [ -f "$fixture/$path" ]; then
      printf 'file %s ' "$path"
      cksum <"$fixture/$path"
    else
      printf 'absent %s\n' "$path"
    fi
  done
  [ ! -d "$fixture/wiki/log.d" ] || printf 'directory wiki/log.d\n'
}

# Malformed generated-log markers must abort before any managed file or
# directory changes, including balanced-but-reversed and nested sequences.
for shape in unmatched reversed nested; do
  malformed_log="$tmp/malformed-log-$shape"
  prepare_fixture "$malformed_log"
  case "$shape" in
    unmatched)
      cat >"$malformed_log/wiki/log.md" <<'MARKDOWN'
# Wiki Changelog

<!-- BEGIN GENERATED WIKI LOG FRAGMENTS -->
## legacy after unmatched marker
MARKDOWN
      ;;
    reversed)
      cat >"$malformed_log/wiki/log.md" <<'MARKDOWN'
# Wiki Changelog

<!-- END GENERATED WIKI LOG FRAGMENTS -->
## legacy between reversed markers
<!-- BEGIN GENERATED WIKI LOG FRAGMENTS -->
## legacy after reversed marker
MARKDOWN
      ;;
    nested)
      cat >"$malformed_log/wiki/log.md" <<'MARKDOWN'
# Wiki Changelog

<!-- BEGIN GENERATED WIKI LOG FRAGMENTS -->
<!-- BEGIN GENERATED WIKI LOG FRAGMENTS -->
## legacy inside nested markers
<!-- END GENERATED WIKI LOG FRAGMENTS -->
<!-- END GENERATED WIKI LOG FRAGMENTS -->
MARKDOWN
      ;;
  esac
  state_before="$(fixture_state "$malformed_log")"
  set +e
  malformed_output="$("$upgrade" --project "$malformed_log" 2>&1)"
  malformed_status=$?
  set -e
  test "$malformed_status" -ne 0
  printf '%s\n' "$malformed_output" | grep -Fq 'refusing to migrate malformed generated-log markers'
  test "$(fixture_state "$malformed_log")" = "$state_before"
done

# Hook markers are a sequence, not just counts. Reversed, nested, and unmatched
# layouts must preserve every project byte on refusal.
for shape in reversed nested unmatched; do
  malformed_hook="$tmp/malformed-hook-$shape"
  prepare_fixture "$malformed_hook"
  case "$shape" in
    reversed)
      cat >"$malformed_hook/.git/hooks/post-commit" <<'HOOK'
#!/usr/bin/env bash
# END LLM WIKI POST-COMMIT
echo keep-between
# BEGIN LLM WIKI POST-COMMIT
echo keep-after-begin
HOOK
      ;;
    nested)
      cat >"$malformed_hook/.git/hooks/post-commit" <<'HOOK'
#!/usr/bin/env bash
# BEGIN LLM WIKI POST-COMMIT
# BEGIN LLM WIKI POST-COMMIT
# END LLM WIKI POST-COMMIT
# END LLM WIKI POST-COMMIT
echo keep-after-nested
HOOK
      ;;
    unmatched)
      cat >"$malformed_hook/.git/hooks/post-commit" <<'HOOK'
#!/usr/bin/env bash
# BEGIN LLM WIKI POST-COMMIT
echo keep-after-unmatched
HOOK
      ;;
  esac
  chmod +x "$malformed_hook/.git/hooks/post-commit"
  state_before="$(fixture_state "$malformed_hook")"
  set +e
  malformed_output="$("$upgrade" --project "$malformed_hook" 2>&1)"
  malformed_status=$?
  set -e
  test "$malformed_status" -ne 0
  printf '%s\n' "$malformed_output" | grep -Eq 'refusing to rewrite (misordered|nested|unmatched) post-commit hook markers'
  test "$(fixture_state "$malformed_hook")" = "$state_before"
done

# Valid sequential managed blocks can be normalized to one block without
# losing the unmarked logic before, between, or after them.
duplicate_hook="$tmp/duplicate-hook"
prepare_fixture "$duplicate_hook"
cat >"$duplicate_hook/.git/hooks/post-commit" <<'HOOK'
#!/usr/bin/env bash
echo keep-before
# BEGIN LLM WIKI POST-COMMIT
old-first-block
# END LLM WIKI POST-COMMIT
echo keep-between
# BEGIN LLM WIKI POST-COMMIT
old-second-block
# END LLM WIKI POST-COMMIT
echo keep-after
HOOK
chmod +x "$duplicate_hook/.git/hooks/post-commit"
"$upgrade" --project "$duplicate_hook" >/dev/null
test "$(grep -c '^# BEGIN LLM WIKI POST-COMMIT$' "$duplicate_hook/.git/hooks/post-commit")" -eq 1
grep -Fq 'echo keep-before' "$duplicate_hook/.git/hooks/post-commit"
grep -Fq 'echo keep-between' "$duplicate_hook/.git/hooks/post-commit"
grep -Fq 'echo keep-after' "$duplicate_hook/.git/hooks/post-commit"

# Missing config is recoverable when legacy managed scripts or the latest valid
# historical config identify one unambiguous owner. Check mode reports the
# migration without creating config.
for owner in codex claude pi; do
  legacy="$tmp/legacy-$owner"
  prepare_fixture "$legacy" no
  case "$owner" in
    codex) printf '#!/usr/bin/env bash\ncodex exec -C . refresh\n' >"$legacy/.llm-wiki/refresh-wiki.sh" ;;
    claude) printf '#!/usr/bin/env bash\nclaude -p refresh\n' >"$legacy/.llm-wiki/refresh-wiki.sh" ;;
    pi) printf '#!/usr/bin/env bash\npi --print refresh\n' >"$legacy/.llm-wiki/refresh-wiki.sh" ;;
  esac
  chmod +x "$legacy/.llm-wiki/refresh-wiki.sh"
  state_before="$(fixture_state "$legacy")"
  set +e
  legacy_check_output="$("$upgrade" --check --project "$legacy" 2>&1)"
  legacy_check_status=$?
  set -e
  test "$legacy_check_status" -eq 10
  printf '%s\n' "$legacy_check_output" | grep -Fq ".llm-wiki/config.json (inferred owner: $owner)"
  test "$(fixture_state "$legacy")" = "$state_before"
  "$upgrade" --project "$legacy" >/dev/null
  grep -Fq "\"headless_agent\": \"$owner\"" "$legacy/.llm-wiki/config.json"
  grep -Fq '"context_agents": ["claude", "codex", "pi"]' "$legacy/.llm-wiki/config.json"
  grep -Fq '"main_wiki_path": null' "$legacy/.llm-wiki/config.json"
  grep -Fq "\"created_by\": \"$owner\"" "$legacy/.llm-wiki/config.json"
done

historical="$tmp/historical-config"
prepare_fixture "$historical" no
git -C "$historical" config user.email test@example.invalid
git -C "$historical" config user.name test
write_fixture_config "$historical" codex
git -C "$historical" add -A
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$historical" commit -qm 'chore: bootstrap wiki' >/dev/null
git -C "$historical" rm -q .llm-wiki/config.json
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$historical" commit -qm 'chore: make wiki config local' >/dev/null
write_fixture_config "$historical" unsupported
git -C "$historical" add .llm-wiki/config.json
GIT_AUTHOR_DATE='2030-01-01T00:00:00Z' GIT_COMMITTER_DATE='2030-01-01T00:00:00Z' \
  HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$historical" commit -qm 'test: newer invalid owner' >/dev/null
git -C "$historical" rm -q .llm-wiki/config.json
GIT_AUTHOR_DATE='2030-01-02T00:00:00Z' GIT_COMMITTER_DATE='2030-01-02T00:00:00Z' \
  HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$historical" commit -qm 'test: remove invalid owner' >/dev/null
git -C "$historical" checkout -qb unrelated-owner
write_fixture_config "$historical" claude
git -C "$historical" add .llm-wiki/config.json
GIT_AUTHOR_DATE='2031-01-01T00:00:00Z' GIT_COMMITTER_DATE='2031-01-01T00:00:00Z' \
  HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$historical" commit -qm 'test: unrelated branch owner' >/dev/null
git -C "$historical" checkout -q main
cp "$plugin_root/templates/post-commit-refresh.sh" \
  "$historical/.llm-wiki/post-commit-refresh.sh"
set +e
historical_output="$($upgrade --check --project "$historical" 2>&1)"
historical_status=$?
set -e
test "$historical_status" -eq 10
printf '%s\n' "$historical_output" | \
  grep -Fq '.llm-wiki/config.json (inferred owner: codex)'
test ! -e "$historical/.llm-wiki/config.json"
"$upgrade" --project "$historical" >/dev/null
grep -Fq '"headless_agent": "codex"' "$historical/.llm-wiki/config.json"

for ambiguity in zero multiple; do
  legacy="$tmp/legacy-$ambiguity"
  prepare_fixture "$legacy" no
  if [ "$ambiguity" = multiple ]; then
    printf '#!/usr/bin/env bash\ncodex exec -C . refresh\nclaude -p refresh\n' >"$legacy/.llm-wiki/refresh-wiki.sh"
    chmod +x "$legacy/.llm-wiki/refresh-wiki.sh"
  fi
  state_before="$(fixture_state "$legacy")"
  set +e
  ambiguity_output="$("$upgrade" --project "$legacy" 2>&1)"
  ambiguity_status=$?
  set -e
  test "$ambiguity_status" -ne 0
  printf '%s\n' "$ambiguity_output" | grep -Eq '(no headless owner|multiple headless owners)'
  test "$(fixture_state "$legacy")" = "$state_before"
done

echo "project upgrade test: ok"
