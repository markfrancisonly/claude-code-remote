#!/usr/bin/env bash
# Run the real supervisor loop with a fake CLI; never invoke Docker or Claude.
set -euo pipefail
stack_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
work="$(mktemp -d)"
supervisor_pid=""
cleanup() {
  if [[ -n "${supervisor_pid}" ]]; then
    kill -TERM "${supervisor_pid}" 2>/dev/null || true
    wait "${supervisor_pid}" 2>/dev/null || true
  fi
  rm -rf "${work}"
}
trap cleanup EXIT

# Exercise the real isolated first-boot helper under errexit. All inputs and
# outputs are fixtures; do not repurpose HOME or source the full entrypoint.
sed -n '/^include_persisted_ssh_config() {$/,/^}$/p' "${stack_dir}/entrypoint.sh" > "${work}/ssh-helper.sh"
[[ -s "${work}/ssh-helper.sh" ]]
if grep -q '\${HOME}' "${work}/ssh-helper.sh"; then
  echo 'Refusing test: SSH helper accesses native HOME instead of explicit fixture paths.' >&2
  exit 1
fi
source "${work}/ssh-helper.sh"
include_persisted_ssh_config "${work}/absent-source" "${work}/unused-ssh"
[[ ! -e "${work}/unused-ssh" ]]
mkdir -p "${work}/persisted-ssh"
printf 'Host fixture\n  HostName fixture.invalid\n' > "${work}/persisted-ssh/config"
cp "${work}/persisted-ssh/config" "${work}/persisted.before"
bash -Eeuo pipefail -c '
  source "$1"
  include_persisted_ssh_config "$2" "$3"
  printf reached > "$4"
' fixture "${work}/ssh-helper.sh" "${work}/persisted-ssh/config" "${work}/fresh-ssh" "${work}/startup-continued"
[[ "$(cat "${work}/startup-continued")" == reached ]]
printf 'Include %s\n' "${work}/persisted-ssh/config" > "${work}/expected-ssh"
cmp "${work}/expected-ssh" "${work}/fresh-ssh/config"
[[ "$(stat -c %a "${work}/fresh-ssh/config")" == 600 ]]
before_config="$(stat -c '%d:%i:%Y' "${work}/fresh-ssh/config")"
include_persisted_ssh_config "${work}/persisted-ssh/config" "${work}/fresh-ssh"
[[ "$(stat -c '%d:%i:%Y' "${work}/fresh-ssh/config")" == "${before_config}" ]]
cmp "${work}/expected-ssh" "${work}/fresh-ssh/config"
mkdir -p "${work}/existing-ssh"
printf '# Keep original bytes, including no final newline\nHost existing\n  User fixture' > "${work}/existing.before"
cp "${work}/existing.before" "${work}/existing-ssh/config"
{ printf 'Include %s\n' "${work}/persisted-ssh/config"; cat "${work}/existing.before"; } > "${work}/expected-existing"
include_persisted_ssh_config "${work}/persisted-ssh/config" "${work}/existing-ssh"
cmp "${work}/expected-existing" "${work}/existing-ssh/config"
include_persisted_ssh_config "${work}/persisted-ssh/config" "${work}/existing-ssh"
cmp "${work}/expected-existing" "${work}/existing-ssh/config"
cmp "${work}/persisted.before" "${work}/persisted-ssh/config"
# A real read failure must not be disguised as the missing-config first boot.
mkdir -p "${work}/invalid-ssh/config"
printf retained > "${work}/invalid-ssh/config/marker"
if include_persisted_ssh_config "${work}/persisted-ssh/config" "${work}/invalid-ssh" 2> "${work}/expected-read-error"; then
  echo 'SSH helper incorrectly accepted an unreadable existing config.' >&2
  exit 1
fi
[[ "$(cat "${work}/invalid-ssh/config/marker")" == retained ]]
[[ -z "$(find "${work}/invalid-ssh" -maxdepth 1 -name 'config.*' -print -quit)" ]]
printf 'PASS: SSH Include setup survives first boot, preserves existing bytes, and is idempotent\n'

# Extract only supervision; first-boot setup would access real state.
sed -n '/^CLAUDE_PID=""$/,$p' "${stack_dir}/entrypoint.sh" > "${work}/supervisor.sh"
[[ -s "${work}/supervisor.sh" ]]
if grep -q '\${HOME}' "${work}/supervisor.sh"; then
  echo 'Refusing test: supervisor still accesses real HOME; remove legacy transcript scanning first.' >&2
  exit 1
fi
mkdir -p "${work}/state" "${work}/data/projects/-docker"
printf 'legacy-primary\n' > "${work}/data/.hub-primary-sid"
: > "${work}/data/.resume-next"
printf '{"environmentId":"test-env","source":"standalone","sessionId":"test-session"}\n' > "${work}/data/projects/-docker/bridge-pointer.json"
printf '{"type":"test-history"}\n' > "${work}/data/projects/-docker/test-session.jsonl"
sha256sum "${work}/data/.hub-primary-sid" "${work}/data/.resume-next" "${work}/data/projects/-docker/"* > "${work}/before.sha256"

cat > "${work}/cli-stub.sh" <<'STUB'
set -euo pipefail
n=$(cat "${TEST_RECONNECT_WORK}/launch-count" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s\n' "$@" > "${TEST_RECONNECT_WORK}/args-${n}"
printf '%s' "${n}" > "${TEST_RECONNECT_WORK}/launch-count"
if (( n == 1 )); then
  exit 17
fi
trap 'printf TERM > "${TEST_RECONNECT_WORK}/cli-signal"; exit 0' TERM
printf ready > "${TEST_RECONNECT_WORK}/cli-ready"
while true; do
  sleep 0.05 &
  wait $! || true
done
STUB

run_supervisor() {
  export TEST_RECONNECT_WORK="${work}"
  STATE_DIR="${work}/state"
  PID_FILE="${STATE_DIR}/claude.pid"
  RUNNING_VERSION_FILE="${STATE_DIR}/running-version"
  RESTART_REQUEST_MARKER="${STATE_DIR}/restart-request"
  FORCE_LOGIN_MARKER="${STATE_DIR}/force-login"
  FAIL_STREAK_FILE="${STATE_DIR}/fail-streak"
  LAST_STDERR_FILE="${STATE_DIR}/last-stderr"
  # Legacy files deliberately exist: updated supervision must ignore them.
  RESUME_MARKER="${work}/data/.resume-next"
  HUB_SID_FILE="${work}/data/.hub-primary-sid"
  CLAUDE_PERMISSION_MODE=acceptEdits
  CLAUDE_SESSION_NAME=docker-host
  CLAUDE_EXTRA_ARGS='--spawn=same-dir --capacity 99'
  RECONNECT_BACKOFF_MIN=1
  RECONNECT_BACKOFF_MAX=2
  log() { printf '%s\n' "$*"; }
  warn() { log "$@"; }
  error() { log "$@"; }
  notify() { :; }
  ensure_auth() { :; }
  wait_for_network() { :; }
  updater_loop() { :; }
  recycler_loop() { :; }
  expiry_warn_loop() { :; }
  claude_version() { printf 'test-cli\n'; }
  mktemp() { command mktemp "${work}/stderr.XXXXXX"; }
  set_state() { printf '%s' "$1" > "${STATE_DIR}/state"; }
  zzz() { sleep 0.02 & wait $! || true; }
  console_filter() { cat; }
  stderr_tag() { cat; }
  claude() { exec bash "${work}/cli-stub.sh" "$@"; }
  exec 9>&1
  source "${work}/supervisor.sh"
}
run_supervisor > "${work}/supervisor.log" 2>&1 &
supervisor_pid=$!
for _ in {1..200}; do
  [[ -f "${work}/cli-ready" ]] && break
  if ! kill -0 "${supervisor_pid}" 2>/dev/null; then
    cat "${work}/supervisor.log" >&2
    exit 1
  fi
  sleep 0.02
done
[[ -f "${work}/cli-ready" ]] || { cat "${work}/supervisor.log" >&2; exit 1; }
kill -TERM "${supervisor_pid}"
set +e
wait "${supervisor_pid}"
status=$?
set -e
supervisor_pid=""
[[ "${status}" == 143 ]]
[[ "$(cat "${work}/cli-signal")" == TERM ]]
[[ "$(cat "${work}/launch-count")" == 2 ]]
printf '%s\n' remote-control --permission-mode acceptEdits --name docker-host --spawn=same-dir --capacity 99 > "${work}/expected-args"
diff -u "${work}/expected-args" "${work}/args-1"
diff -u "${work}/expected-args" "${work}/args-2"
sha256sum -c "${work}/before.sha256" > /dev/null
printf 'PASS: initial and retried launches retain full server arguments\n'
printf 'PASS: native pointer, history, and legacy markers remain unchanged\n'
printf 'PASS: SIGTERM reaches the CLI and supervisor exits cleanly\n'
