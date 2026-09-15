#!/usr/bin/env bash
set -euo pipefail

plugin_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
upgrade="$plugin_root/skills/upgrade/scripts/upgrade-project.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
export HOME="$tmp/home"
export LLM_WIKI_SKIP_SYSTEMCTL=1
mkdir -p "$HOME"

# Every bundled script path documented by bootstrap must resolve from the
# skill directory. This catches references that accidentally omit ../../.
bootstrap_skill="$plugin_root/skills/bootstrap/SKILL.md"
mapfile -t bootstrap_template_refs < <(
  grep -oE '(\.\./)+templates/[[:alnum:]_.-]+\.sh|templates/[[:alnum:]_.-]+\.sh' \
    "$bootstrap_skill"
)
test "${#bootstrap_template_refs[@]}" -gt 0
for canonical_template in refresh-wiki post-commit-refresh compile-log install-systemd-scheduler; do
  grep -Fq "\`../../templates/$canonical_template.sh\`" "$bootstrap_skill"
done
for template_ref in "${bootstrap_template_refs[@]}"; do
  test -f "$(dirname "$bootstrap_skill")/$template_ref"
done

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
cat >"$project/.llm-wiki/refresh-wiki.sh" <<'LEGACY_REFRESH'
#!/usr/bin/env bash
project_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
codex exec -C "$project_root" 'write directly into this checkout'
LEGACY_REFRESH
printf '#!/usr/bin/env bash\necho old compiler\n' >"$project/.llm-wiki/compile-log.sh"
chmod +x "$project/.llm-wiki/refresh-wiki.sh" \
  "$project/.llm-wiki/post-commit-refresh.sh" "$project/.llm-wiki/compile-log.sh"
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
printf '%s\n' "$check_output" | grep -Fq '.llm-wiki/refresh-wiki.sh'
grep -Fq 'codex exec -C' "$project/.llm-wiki/refresh-wiki.sh"
grep -Fq 'old refresh' "$project/.llm-wiki/post-commit-refresh.sh"

apply_output="$("$upgrade" --project "$project")"
printf '%s\n' "$apply_output" | grep -Fq 'upgrade complete'
common_dir="$(git -C "$project" rev-parse --path-format=absolute --git-common-dir)"
cmp -s "$plugin_root/templates/refresh-wiki.sh" "$project/.llm-wiki/refresh-wiki.sh"
cmp -s "$plugin_root/templates/post-commit-refresh.sh" "$project/.llm-wiki/post-commit-refresh.sh"
cmp -s "$plugin_root/templates/compile-log.sh" "$project/.llm-wiki/compile-log.sh"
cmp -s "$plugin_root/templates/install-systemd-scheduler.sh" "$project/.llm-wiki/install-systemd-scheduler.sh"
cmp -s "$plugin_root/templates/post-commit-refresh.sh" "$common_dir/llm-wiki/post-commit-refresh.sh"
cmp -s "$plugin_root/templates/compile-log.sh" "$common_dir/llm-wiki/compile-log.sh"
cmp -s "$project/.llm-wiki/config.json" "$common_dir/llm-wiki/config.json"
test -x "$project/.llm-wiki/post-commit-refresh.sh"
test -x "$project/.llm-wiki/refresh-wiki.sh"
test -x "$project/.llm-wiki/compile-log.sh"
test -x "$project/.llm-wiki/install-systemd-scheduler.sh"
test -x "$common_dir/llm-wiki/post-commit-refresh.sh"
test -x "$common_dir/llm-wiki/compile-log.sh"
test -f "$common_dir/llm-wiki/config.json"
test -d "$project/wiki/log.d"
grep -Fq '<!-- BEGIN GENERATED WIKI LOG FRAGMENTS -->' "$project/wiki/log.md"
grep -Fq 'Hand-written release context must survive even though it has no heading.' "$project/wiki/log.md"
grep -Fq '## 2026-01-01 legacy entry' "$project/wiki/log.md"
test "$(grep -c '^# BEGIN LLM WIKI POST-COMMIT$' "$hook")" -eq 1
grep -Fq 'echo unrelated-before' "$hook"
grep -Fq 'echo unrelated-after' "$hook"
grep -Fq 'HIVE_SKIP_LLM_WIKI_POST_COMMIT' "$hook"
grep -Fq 'llm_wiki_shared_runner' "$hook"
grep -Fq -- '--project "$llm_wiki_project_root"' "$hook"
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

# The shared hook runner must protect linked worktrees that still contain an
# older checkout-local script. One project upgrade updates the common runtime;
# commits from stale branches must not execute their stale copy.
linked="$tmp/linked scheduler worktree"
old_runner_marker="$tmp/old-runner-ran"
git -C "$project" worktree add -q -b linked-runtime "$linked" main

# A repository-wide upgrade must replace legacy scheduler writers in every
# registered, bootstrapped worktree without disturbing its unrelated dirty
# tracked or untracked files. Invoke from the primary worktree to exercise the
# cross-worktree migration.
cat >"$linked/.llm-wiki/refresh-wiki.sh" <<'LEGACY_LINKED_REFRESH'
#!/usr/bin/env bash
codex exec -C . 'write directly into this linked checkout'
LEGACY_LINKED_REFRESH
chmod +x "$linked/.llm-wiki/refresh-wiki.sh"
printf 'linked dirty tracked bytes\n' >>"$linked/wiki/index.md"
printf 'linked dirty untracked bytes\n' >"$linked/local-notes.txt"
linked_index_before="$(cksum "$linked/wiki/index.md")"
linked_notes_before="$(cksum "$linked/local-notes.txt")"
linked_upgrade_output="$("$upgrade" --project "$project")"
printf '%s\n' "$linked_upgrade_output" | grep -Fq \
  "linked worktree scheduler wrapper: $linked/.llm-wiki/refresh-wiki.sh"
cmp -s "$plugin_root/templates/refresh-wiki.sh" \
  "$linked/.llm-wiki/refresh-wiki.sh"
test -x "$linked/.llm-wiki/refresh-wiki.sh"
test "$(cksum "$linked/wiki/index.md")" = "$linked_index_before"
test "$(cksum "$linked/local-notes.txt")" = "$linked_notes_before"
"$upgrade" --check --project "$project" | grep -Fq 'project structure is current'

# Registered worktrees without the managed directories are not bootstrapped;
# an upgrade must not create .llm-wiki or wiki in them.
unbootstrapped_linked="$tmp/unbootstrapped linked worktree"
git -C "$project" worktree add -q -b unbootstrapped-linked \
  "$unbootstrapped_linked" main
rm -rf "$unbootstrapped_linked/.llm-wiki" "$unbootstrapped_linked/wiki"
"$upgrade" --project "$project" | grep -Fq 'already current'
test ! -e "$unbootstrapped_linked/.llm-wiki"
test ! -e "$unbootstrapped_linked/wiki"
git -C "$project" worktree remove --force "$unbootstrapped_linked"

cat >"$linked/.llm-wiki/post-commit-refresh.sh" <<'OLD_RUNNER'
#!/usr/bin/env bash
touch "${OLD_RUNNER_MARKER:?}"
exit 99
OLD_RUNNER
chmod +x "$linked/.llm-wiki/post-commit-refresh.sh"
rm "$linked/.llm-wiki/config.json"
rm -f "$provider_log"
printf '# linked trigger\n' >"$linked/docs/guide.md"
git -C "$linked" add docs/guide.md
PATH="$fake_bin:/usr/bin:/bin" \
PROVIDER_LOG="$provider_log" \
OLD_RUNNER_MARKER="$old_runner_marker" \
LLM_WIKI_CLAUDE_TIMEOUT=5 \
LLM_WIKI_LOCK_WAIT_SECONDS=5 \
git -C "$linked" commit -qm 'docs: trigger shared refresh runner'
linked_sha="$(git -C "$linked" rev-parse HEAD)"
for _ in {1..100}; do
  git -C "$project" show-ref --verify --quiet \
    "refs/llm-wiki/receipts/$linked_sha" && break
  sleep 0.05
done
grep -Fxq claude "$provider_log"
test ! -e "$old_runner_marker"
git -C "$project" show-ref --verify --quiet "refs/llm-wiki/receipts/$linked_sha"
git -C "$linked" status --short | grep -Fq ' M .llm-wiki/post-commit-refresh.sh'
git -C "$project" worktree remove --force "$linked"

state_before="$(
  cksum \
    "$project/.llm-wiki/refresh-wiki.sh" \
    "$project/.llm-wiki/post-commit-refresh.sh" \
    "$project/.llm-wiki/compile-log.sh" \
    "$project/.llm-wiki/install-systemd-scheduler.sh" \
    "$common_dir/llm-wiki/post-commit-refresh.sh" \
    "$common_dir/llm-wiki/compile-log.sh" \
    "$common_dir/llm-wiki/config.json" \
    "$project/wiki/log.md" \
    "$hook"
)"
second_output="$("$upgrade" --project "$project")"
printf '%s\n' "$second_output" | grep -Fq 'already current'
state_after="$(
  cksum \
    "$project/.llm-wiki/refresh-wiki.sh" \
    "$project/.llm-wiki/post-commit-refresh.sh" \
    "$project/.llm-wiki/compile-log.sh" \
    "$project/.llm-wiki/install-systemd-scheduler.sh" \
    "$common_dir/llm-wiki/post-commit-refresh.sh" \
    "$common_dir/llm-wiki/compile-log.sh" \
    "$common_dir/llm-wiki/config.json" \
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
    .llm-wiki/install-systemd-scheduler.sh \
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

# Upgrade must pin pre-existing queue records before their short-lived source
# commits can be pruned.
pin_upgrade="$tmp/pin-upgrade"
prepare_fixture "$pin_upgrade"
git -C "$pin_upgrade" config user.email test@example.invalid
git -C "$pin_upgrade" config user.name test
git -C "$pin_upgrade" add -A
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$pin_upgrade" commit -qm init
pin_tree="$(git -C "$pin_upgrade" rev-parse 'HEAD^{tree}')"
pin_sha="$(printf 'pre-upgrade queued source\n' | git -C "$pin_upgrade" commit-tree "$pin_tree")"
interrupted_pin_sha="$(printf 'pre-upgrade interrupted source\n' | git -C "$pin_upgrade" commit-tree "$pin_tree")"
incomplete_pin_sha="$(printf 'pre-upgrade incomplete source\n' | git -C "$pin_upgrade" commit-tree "$pin_tree")"
extra_pin_shas=()
for number in 1 2 3; do
  extra_pin_shas+=("$(printf 'pre-upgrade extra source %s\n' "$number" | \
    git -C "$pin_upgrade" commit-tree "$pin_tree")")
done
pin_common="$(git -C "$pin_upgrade" rev-parse --path-format=absolute --git-common-dir)"
mkdir -p "$pin_common/llm-wiki/pending"
printf '%s\told-branch\ndocs/guide.md\n' "$pin_sha" \
  >"$pin_common/llm-wiki/pending/$pin_sha"
printf '%s\told-branch\ndocs/interrupted.md\n' "$interrupted_pin_sha" \
  >"$pin_common/llm-wiki/pending/.$interrupted_pin_sha.1234"
printf '%s\told-branch\ndocs/duplicate-visible.md\n' "$pin_sha" \
  >"$pin_common/llm-wiki/pending/.$pin_sha.2345"
printf '%s\told-branch\ndocs/duplicate-interrupted.md\n' "$interrupted_pin_sha" \
  >"$pin_common/llm-wiki/pending/.$interrupted_pin_sha.3456"
: >"$pin_common/llm-wiki/pending/.$incomplete_pin_sha.5678"
for extra_pin_sha in "${extra_pin_shas[@]}"; do
  printf '%s\told-branch\ndocs/extra.md\n' "$extra_pin_sha" \
    >"$pin_common/llm-wiki/pending/$extra_pin_sha"
done
pin_git_bin="$tmp/pin-git-bin"
pin_transactions="$tmp/upgrade-pin-transactions"
mkdir -p "$pin_git_bin"
cat >"$pin_git_bin/git" <<'BOUNDED_UPGRADE_GIT'
#!/usr/bin/env bash
set -euo pipefail
argc="$#"
if [ "$argc" -ge 2 ] && \
   [ "${!argc}" = --stdin ] && \
   [ "${@: -2:1}" = update-ref ]; then
  payload="$(mktemp)"
  trap 'rm -f "$payload"' EXIT
  cat >"$payload"
  count="$(grep -c '^update refs/llm-wiki/sources/' "$payload" || true)"
  if [ "$count" -gt 0 ]; then
    printf '%s\n' "$count" >>"${UPGRADE_PIN_TRANSACTIONS:?}"
  fi
  [ "$count" -le 2 ] || exit 81
  /usr/bin/git "$@" <"$payload"
  exit $?
fi
exec /usr/bin/git "$@"
BOUNDED_UPGRADE_GIT
chmod +x "$pin_git_bin/git"
PATH="$pin_git_bin:/usr/bin:/bin" \
UPGRADE_PIN_TRANSACTIONS="$pin_transactions" \
LLM_WIKI_MAX_SOURCE_PIN_BATCH=2 \
"$upgrade" --project "$pin_upgrade" >/dev/null
test "$(tr '\n' ' ' <"$pin_transactions")" = "2 2 1 "
git -C "$pin_upgrade" show-ref --verify --quiet "refs/llm-wiki/sources/$pin_sha"
git -C "$pin_upgrade" show-ref --verify --quiet "refs/llm-wiki/sources/$interrupted_pin_sha"
for extra_pin_sha in "${extra_pin_shas[@]}"; do
  git -C "$pin_upgrade" show-ref --verify --quiet \
    "refs/llm-wiki/sources/$extra_pin_sha"
done
test -f "$pin_common/llm-wiki/pending/.$interrupted_pin_sha.1234"
test -f "$pin_common/llm-wiki/pending/.$pin_sha.2345"
test -f "$pin_common/llm-wiki/pending/.$interrupted_pin_sha.3456"
test -f "$pin_common/llm-wiki/pending/.$incomplete_pin_sha.5678"
test ! -e "$pin_common/llm-wiki/pending/$interrupted_pin_sha"
test ! -e "$pin_common/llm-wiki/pending/$incomplete_pin_sha"
if git -C "$pin_upgrade" show-ref --verify --quiet \
  "refs/llm-wiki/sources/$incomplete_pin_sha"; then
  printf 'incomplete interrupted queue record was pinned\n' >&2
  exit 1
fi
git -C "$pin_upgrade" reflog expire --expire=now --all
git -C "$pin_upgrade" gc --prune=now --quiet
git -C "$pin_upgrade" cat-file -e "${pin_sha}^{commit}"
git -C "$pin_upgrade" cat-file -e "${interrupted_pin_sha}^{commit}"
git -C "$pin_upgrade" update-ref -d "refs/llm-wiki/sources/$pin_sha"
git -C "$pin_upgrade" update-ref -d "refs/llm-wiki/sources/$interrupted_pin_sha"
"$upgrade" --project "$pin_upgrade" | grep -Fq 'already current'
git -C "$pin_upgrade" show-ref --verify --quiet "refs/llm-wiki/sources/$pin_sha"
git -C "$pin_upgrade" show-ref --verify --quiet "refs/llm-wiki/sources/$interrupted_pin_sha"

# Backfill must share the runtime lock so it cannot recreate a source ref after
# a worker has atomically receipted that source and removed its queue record.
race_sha="$(printf 'pre-upgrade race source\n' | git -C "$pin_upgrade" commit-tree "$pin_tree")"
printf '%s\told-branch\ndocs/race.md\n' "$race_sha" \
  >"$pin_common/llm-wiki/pending/$race_sha"
git -C "$pin_upgrade" update-ref "refs/llm-wiki/sources/$race_sha" "$race_sha"
if [ -r "/proc/$$/stat" ]; then
  race_identity="$(awk '{print $22}' "/proc/$$/stat")"
else
  race_identity="$(ps -o lstart= -p "$$" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
fi
race_now="$(date +%s)"
race_owner_oid="$(printf '%s\n' "$$|$race_now|$race_identity|0" | \
  git -C "$pin_upgrade" hash-object -w --stdin)"
git -C "$pin_upgrade" update-ref refs/llm-wiki/refresh-lock "$race_owner_oid"
LLM_WIKI_LOCK_WAIT_SECONDS=5 "$upgrade" --project "$pin_upgrade" \
  >"$tmp/race-upgrade.out" 2>&1 &
race_upgrade_pid=$!
sleep 1
kill -0 "$race_upgrade_pid"
git -C "$pin_upgrade" update-ref -d "refs/llm-wiki/sources/$race_sha" "$race_sha"
rm -f "$pin_common/llm-wiki/pending/$race_sha"
git -C "$pin_upgrade" update-ref -d refs/llm-wiki/refresh-lock "$race_owner_oid"
wait "$race_upgrade_pid"
grep -Fq 'already current' "$tmp/race-upgrade.out"
if git -C "$pin_upgrade" show-ref --verify --quiet \
  "refs/llm-wiki/sources/$race_sha"; then
  printf 'upgrade recreated a source ref after queue cleanup\n' >&2
  exit 1
fi

# A stale branch-local owner must never replace an established canonical shared
# owner implicitly.
owner_mismatch="$tmp/owner-mismatch"
prepare_fixture "$owner_mismatch"
owner_mismatch_common="$(git -C "$owner_mismatch" rev-parse --path-format=absolute --git-common-dir)"
mkdir -p "$owner_mismatch_common/llm-wiki"
write_fixture_config "$owner_mismatch" claude
cat >"$owner_mismatch_common/llm-wiki/config.json" <<'JSON'
{"headless_agent":"codex"}
JSON
set +e
owner_mismatch_output="$("$upgrade" --project "$owner_mismatch" 2>&1)"
owner_mismatch_status=$?
set -e
test "$owner_mismatch_status" -ne 0
printf '%s\n' "$owner_mismatch_output" | grep -Fq \
  'refusing to replace canonical shared owner codex with branch-local owner claude'
grep -Fq 'old post-commit refresh' "$owner_mismatch/.llm-wiki/post-commit-refresh.sh"
test ! -e "$owner_mismatch_common/llm-wiki/post-commit-refresh.sh"
grep -Fq '"headless_agent":"codex"' "$owner_mismatch_common/llm-wiki/config.json"

# A canonical shared config must repair an older linked worktree when the
# checkout-local config was intentionally ignored and never existed in history.
canonical_repair="$tmp/canonical-config-repair"
prepare_fixture "$canonical_repair"
git -C "$canonical_repair" config user.email test@example.invalid
git -C "$canonical_repair" config user.name test
printf '.llm-wiki/config.json\n' >"$canonical_repair/.gitignore"
git -C "$canonical_repair" add -A
HIVE_SKIP_LLM_WIKI_POST_COMMIT=1 git -C "$canonical_repair" commit -qm init
if git -C "$canonical_repair" log --all --format=%H -- .llm-wiki/config.json | grep -q .; then
  echo 'ignored config unexpectedly entered history' >&2
  exit 1
fi
"$upgrade" --project "$canonical_repair" >/dev/null
canonical_repair_common="$(git -C "$canonical_repair" rev-parse --path-format=absolute --git-common-dir)"
canonical_repair_linked="$tmp/canonical-config-linked"
git -C "$canonical_repair" worktree add -q -b canonical-config-linked \
  "$canonical_repair_linked" main
test ! -e "$canonical_repair_linked/.llm-wiki/config.json"
"$upgrade" --project "$canonical_repair_linked" >/dev/null
cmp -s "$canonical_repair_common/llm-wiki/config.json" \
  "$canonical_repair_linked/.llm-wiki/config.json"
grep -Fq '"headless_agent": "claude"' \
  "$canonical_repair_linked/.llm-wiki/config.json"
git -C "$canonical_repair" worktree remove --force "$canonical_repair_linked"

# Missing config is recoverable when legacy managed scripts or the latest valid
# historical config identify one unambiguous owner. Check mode reports the
# migration without creating config.
for owner in codex claude pi opencode; do
  legacy="$tmp/legacy-$owner"
  prepare_fixture "$legacy" no
  case "$owner" in
    codex) printf '#!/usr/bin/env bash\ncodex exec -C . refresh\n' >"$legacy/.llm-wiki/refresh-wiki.sh" ;;
    claude) printf '#!/usr/bin/env bash\nclaude -p refresh\n' >"$legacy/.llm-wiki/refresh-wiki.sh" ;;
    pi) printf '#!/usr/bin/env bash\npi --print refresh\n' >"$legacy/.llm-wiki/refresh-wiki.sh" ;;
    opencode) printf '#!/usr/bin/env bash\nopencode run --auto refresh\n' >"$legacy/.llm-wiki/refresh-wiki.sh" ;;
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
