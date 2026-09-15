#!/usr/bin/env bash
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
installer="$repo_root/templates/install-systemd-scheduler.sh"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

project="$tmp/main repo"
linked="$tmp/linked repo"
unit_dir="$tmp/systemd user"
mkdir -p "$project/.llm-wiki" "$project/wiki" "$project/.git/llm-wiki"
git init -q -b main "$project"
git -C "$project" config user.email test@example.com
git -C "$project" config user.name "LLM Wiki Test"
printf '#!/usr/bin/env bash\nexit 0\n' >"$project/.llm-wiki/post-commit-refresh.sh"
printf '{}\n' >"$project/.llm-wiki/config.json"
printf '# wiki\n' >"$project/wiki/index.md"
chmod +x "$project/.llm-wiki/post-commit-refresh.sh"
git -C "$project" add .
git -C "$project" commit -qm init
git -C "$project" worktree add -q -b feature "$linked"
common_dir="$(git -C "$project" rev-parse --path-format=absolute --git-common-dir)"
mkdir -p "$common_dir/llm-wiki"
install -m 0755 "$repo_root/templates/post-commit-refresh.sh" \
  "$common_dir/llm-wiki/post-commit-refresh.sh"

run_installer() {
  LLM_WIKI_SYSTEMD_USER_DIR="$unit_dir" \
  LLM_WIKI_SKIP_SYSTEMCTL=1 \
  LLM_WIKI_FLOCK_PATH="$(command -v flock)" \
    "$installer" --project "$1"
}

run_installer "$project"
run_installer "$linked"
test "$(find "$unit_dir" -maxdepth 1 -name 'llm-wiki-*.service' | wc -l)" -eq 2
test "$(find "$unit_dir" -maxdepth 1 -name 'llm-wiki-*.timer' | wc -l)" -eq 2
service="$(find "$unit_dir" -maxdepth 1 -name 'llm-wiki-*.service' ! -name '*-sweep.service' -print -quit)"
timer="${service%.service}.timer"
sweep_service="$(find "$unit_dir" -maxdepth 1 -name 'llm-wiki-*-sweep.service' -print -quit)"
sweep_timer="${sweep_service%.service}.timer"
grep -Fqx 'X-LLMWikiManaged=yes' "$service"
grep -Fqx 'MemoryMax=4G' "$service"
grep -Fqx 'MemorySwapMax=0' "$service"
grep -Fqx 'TimeoutStartSec=4h' "$service"
grep -Fq '%t/llm-wiki-refresh.lock' "$service"
grep -Fq "${common_dir// /\\x20}/llm-wiki/post-commit-refresh.sh" "$service"
grep -Fq -- "--project ${project// /\\x20} --drain" "$service"
grep -Fqx 'RandomizedDelaySec=6h' "$timer"
if grep -Fq 'Persistent=' "$timer"; then
  printf 'generated timer unexpectedly enables persistent catch-up\n' >&2
  exit 1
fi
test -L "$unit_dir/timers.target.wants/$(basename "$timer")"
grep -Fqx 'X-LLMWikiManaged=yes' "$sweep_service"
grep -Fqx 'MemoryMax=4G' "$sweep_service"
grep -Fqx 'MemorySwapMax=0' "$sweep_service"
grep -Fqx 'TimeoutStartSec=2h' "$sweep_service"
grep -Fq -- "--project ${project// /\\x20} --sweep" "$sweep_service"
grep -Fqx 'RandomizedDelaySec=12h' "$sweep_timer"
if grep -Fq 'Persistent=' "$sweep_timer"; then
  printf 'generated sweep timer unexpectedly enables persistent catch-up\n' >&2
  exit 1
fi
test -L "$unit_dir/timers.target.wants/$(basename "$sweep_timer")"
if command -v systemd-analyze >/dev/null 2>&1; then
  systemd-analyze verify "$service" "$timer" "$sweep_service" "$sweep_timer"
fi

# A legacy unit for the linked checkout is folded into the canonical primary
# unit, without re-enabling an intentionally disabled repository timer.
rm -f "$unit_dir/timers.target.wants/$(basename "$timer")"
rm -f "$unit_dir/timers.target.wants/$(basename "$sweep_timer")"
legacy_service="$unit_dir/llm-wiki-linked-legacy.service"
legacy_timer="${legacy_service%.service}.timer"
cat >"$legacy_service" <<UNIT
[Unit]
Description=Refresh LLM wiki for llm-wiki-linked-legacy
[Service]
WorkingDirectory=${linked// /\\x20}
ExecStart=$linked/.llm-wiki/refresh-wiki.sh
UNIT
printf '[Timer]\nPersistent=true\n' >"$legacy_timer"
run_installer "$linked"
test ! -e "$legacy_service"
test ! -e "$legacy_timer"
test ! -L "$unit_dir/timers.target.wants/$(basename "$timer")"
test ! -L "$unit_dir/timers.target.wants/$(basename "$sweep_timer")"
if grep -Fq 'Persistent=' "$timer"; then
  printf 'migrated timer unexpectedly retains persistent catch-up\n' >&2
  exit 1
fi

LLM_WIKI_SYSTEMD_USER_DIR="$unit_dir" \
LLM_WIKI_SKIP_SYSTEMCTL=1 \
LLM_WIKI_FLOCK_PATH="$(command -v flock)" \
  "$installer" --check --project "$linked"

set +e
LLM_WIKI_SYSTEMD_USER_DIR="$unit_dir" \
LLM_WIKI_SKIP_SYSTEMCTL=1 \
LLM_WIKI_FLOCK_PATH="$tmp/missing-flock" \
  "$installer" --check --project "$linked" >/dev/null 2>&1
missing_flock_status=$?
set -e
test "$missing_flock_status" -eq 20

# Headless upgrades may not inherit DBUS_SESSION_BUS_ADDRESS. When the user bus
# socket exists, the installer reconstructs the environment before reloading
# and starting its units.
systemctl_bin="$tmp/systemctl-bin"
runtime_dir="$tmp/runtime"
systemctl_log="$tmp/systemctl.log"
mkdir -p "$systemctl_bin" "$runtime_dir"
cat >"$systemctl_bin/systemctl" <<'SYSTEMCTL'
#!/usr/bin/env bash
printf '%s|%s|%s\n' "${XDG_RUNTIME_DIR:-}" "${DBUS_SESSION_BUS_ADDRESS:-}" "$*" \
  >>"${SYSTEMCTL_TEST_LOG:?}"
SYSTEMCTL
chmod +x "$systemctl_bin/systemctl"
python3 - "$runtime_dir/bus" <<'PYTHON' &
import socket
import sys
import time

server = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
server.bind(sys.argv[1])
time.sleep(30)
PYTHON
socket_pid=$!
for _ in $(seq 1 50); do
  [ -S "$runtime_dir/bus" ] && break
  sleep 0.02
done
test -S "$runtime_dir/bus"
rm -f "$service"
env -u DBUS_SESSION_BUS_ADDRESS \
  PATH="$systemctl_bin:/usr/bin:/bin" \
  XDG_RUNTIME_DIR="$runtime_dir" \
  SYSTEMCTL_TEST_LOG="$systemctl_log" \
  LLM_WIKI_SYSTEMD_USER_DIR="$unit_dir" \
  LLM_WIKI_FLOCK_PATH="$(command -v flock)" \
  "$installer" --project "$linked"
kill "$socket_pid" 2>/dev/null || true
wait "$socket_pid" 2>/dev/null || true
grep -Fxq "$runtime_dir|unix:path=$runtime_dir/bus|--user daemon-reload" "$systemctl_log"
grep -Fq '|--user stop llm-wiki-' "$systemctl_log"

printf 'systemd scheduler tests passed\n'
