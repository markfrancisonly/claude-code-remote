#!/usr/bin/env bash
# Mock Docker completely; test both call sites without container operations.
set -euo pipefail
stack_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
hub=claude
work="$(mktemp -d)"
trap 'rm -rf "${work}"' EXIT
mkdir -p "${work}/fallback" "${work}/labelled"
: > "${work}/fallback/compose.yaml"
: > "${work}/labelled/compose.yaml"

# Alter only self/container detection so both branches run on any test host.
python3 - "${stack_dir}/recreate.sh" "${work}/fallback" "${hub}" <<'PYTEST'
from pathlib import Path
import sys
source = Path(sys.argv[1]).read_text()
function = 'in_self'
probes = [line for line in source.splitlines() if line.startswith(function + '()')]
assert len(probes) == 1
for mode, status in [('container', 0), ('host', 1)]:
    Path(sys.argv[2], mode + '.sh').write_text(source.replace(
        probes[0], function + '() { return ' + str(status) + '; }'))
PYTEST

export TEST_RECREATE_HUB="${hub}"
export TEST_RECREATE_CAPTURE="${work}/docker-calls"
export TEST_RECREATE_LABEL="${work}/labelled"
export TEST_RECREATE_STATUS=''
export TEST_RECREATE_INVALID=0
export TEST_RECREATE_RM_FAIL=0
export HOST_STACK_DIR=/srv/other-stack
expected_stack="${work}/fallback"
[[ "${hub}" != claude ]] || expected_stack="${work}/labelled"
docker() {
  python3 - "${TEST_RECREATE_CAPTURE}" "$PWD" "$@" <<'PYTEST'
import json, sys
with open(sys.argv[1], 'a') as log:
    log.write(json.dumps({'cwd': sys.argv[2], 'args': sys.argv[3:]}) + '\n')
PYTEST
  case "$1" in
    inspect)
      if [[ "$2" == "${TEST_RECREATE_HUB}-recreate" ]]; then
        [[ -n "${TEST_RECREATE_STATUS}" ]] || return 1
        printf '%s' "${TEST_RECREATE_STATUS}"
      elif [[ "$2" == "${TEST_RECREATE_HUB}" ]]; then
        case "$4" in
          *com.docker.compose.project.working_dir*) printf '%s' "${TEST_RECREATE_LABEL}" ;;
          '{{.Config.Image}}') printf '%s-image:test' "${TEST_RECREATE_HUB}" ;;
          *) return 90 ;;
        esac
      else
        return 91
      fi
      ;;
    compose)
      if [[ "$2" == config ]]; then
        [[ "$*" == 'compose config -q' ]] || return 92
        [[ "${TEST_RECREATE_INVALID}" == 0 ]] || return 42
      fi
      ;;
    rm) [[ "${TEST_RECREATE_RM_FAIL}" == 0 ]] || return 43 ;;
    run) ;;
    *) return 94 ;;
  esac
}
sleep() { :; }
export -f docker sleep

run_case() {
  : > "${TEST_RECREATE_CAPTURE}"
  local mode="$1"
  shift
  bash "${work}/fallback/${mode}.sh" "$@" > "${work}/output" 2>&1
}
check_calls() {
  python3 - "${TEST_RECREATE_CAPTURE}" "${hub}" "$1" "${2:-${expected_stack}}" "${3:-}" <<'PYTEST'
from pathlib import Path
import json, sys
path, hub, mode, stack, force = sys.argv[1:]
expected_up = ['compose', 'up', '-d', '--remove-orphans', *([force] if force else [])]
calls = [json.loads(line) for line in Path(path).read_text().splitlines()]
mutations = [c for c in calls if c['args'][0] in ('run', 'rm') or c['args'][:2] == ['compose', 'up']]
if mode == 'blocked':
    assert not mutations, mutations
    sys.exit(0)
validation = next(i for i, c in enumerate(calls) if c['args'] == ['compose', 'config', '-q'])
assert calls[validation]['cwd'] == stack, calls
assert all(i > validation for i, c in enumerate(calls) if c in mutations), calls
if mode == 'host':
    assert [c['args'] for c in mutations] == [expected_up], mutations
    assert mutations[0]['cwd'] == stack, mutations
else:
    args = mutations[-1]['args']
    assert args[0] == 'run', args
    assert args[args.index('-w') + 1] == stack, args
    assert stack + ':' + stack in args, args
    assert '/srv/other-stack' not in repr(args), args
    assert hub + '-image:test' in args, args
    assert '--rm' not in args, args
    assert args[args.index('--name') + 1] == hub + '-recreate', args
    if mode == 'stale':
        assert [c['args'] for c in mutations[:-1]] == [['rm', hub + '-recreate']], mutations
    else:
        assert len(mutations) == 1, mutations
    Path(path + '.sibling').write_text(args[args.index('-c') + 1])
    Path(path + '.handoff').write_text(json.dumps({'cwd': stack, 'args': args[args.index('-c'):]}))
PYTEST
}

run_case container
check_calls container
printf 'PASS: handoff validates first and ignores caller HOST_STACK_DIR\n'
run_case host
check_calls host
printf 'PASS: direct host execution validates the authoritative stack first\n'


for force in '' --force-recreate; do
  flags=()
  if [[ -n "$force" ]]; then flags=("$force"); fi
  for mode in host container; do
  run_case "$mode" "${flags[@]}"
  check_calls "$mode" "${expected_stack}" "$force"
  if [[ "$mode" == container ]]; then
    : > "${TEST_RECREATE_CAPTURE}"
    python3 - "${TEST_RECREATE_CAPTURE}.handoff" <<'PYTEST'
import json, subprocess, sys
saved = json.load(open(sys.argv[1]))
raise SystemExit(subprocess.run(['bash', *saved['args']], cwd=saved['cwd']).returncode)
PYTEST
    check_calls host "${expected_stack}" "$force"
  fi
  done
done
printf 'PASS: default and force modes reach direct Compose and the executed sibling command\n'

for mode in host container; do
  for args in '--unknown' '--help' '--force-recreate extra' '--force-recreate --force-recreate'; do
    read -r -a bad_args <<< "$args"
    if run_case "$mode" "${bad_args[@]}"; then echo 'Expected unknown arguments to fail' >&2; exit 1; fi
    [[ ! -s "${TEST_RECREATE_CAPTURE}" ]]
    grep -q 'Usage:' "${work}/output"
  done
done
printf 'PASS: unknown or repeated arguments fail before Docker is called\n'

TEST_RECREATE_STATUS=exited TEST_RECREATE_INVALID=1
if run_case container; then echo 'Expected invalid Compose to fail' >&2; exit 1; fi
check_calls blocked
if run_case container --force-recreate; then echo 'Expected invalid Compose to block forced recreation' >&2; exit 1; fi
check_calls blocked
TEST_RECREATE_INVALID=0
printf 'PASS: invalid Compose cannot remove a sibling or deploy\n'

for TEST_RECREATE_STATUS in created running paused restarting removing; do
  for mode in host container; do
    if run_case "${mode}"; then echo 'Expected active sibling to block recreation' >&2; exit 1; fi
    check_calls blocked
    if run_case "${mode}" --force-recreate; then echo 'Expected active sibling to block forced recreation' >&2; exit 1; fi
    check_calls blocked
    grep -q "${hub}-recreate is ${TEST_RECREATE_STATUS}" "${work}/output"
  done
done
printf 'PASS: active siblings are never interrupted from either call site\n'

for TEST_RECREATE_STATUS in exited dead; do
  run_case container
  check_calls stale
done
printf 'PASS: only stopped siblings are removed, without force\n'

TEST_RECREATE_RM_FAIL=1
if run_case container; then echo 'Expected failed removal to stop handoff' >&2; exit 1; fi
python3 - "${TEST_RECREATE_CAPTURE}" <<'PYTEST'
import json, sys
calls = [json.loads(line)['args'] for line in open(sys.argv[1])]
assert not any(c[0] == 'run' or c[:2] == ['compose', 'up'] for c in calls), calls
PYTEST
TEST_RECREATE_RM_FAIL=0
TEST_RECREATE_STATUS=''
printf 'PASS: a removal race cannot launch a replacement sibling\n'

TEST_RECREATE_INVALID=1
: > "${TEST_RECREATE_CAPTURE}"
if bash -c "$(cat "${TEST_RECREATE_CAPTURE}.sibling")"; then
  echo 'Expected sibling validation to fail' >&2; exit 1
fi
check_calls blocked
TEST_RECREATE_INVALID=0
printf 'PASS: sibling revalidates changed configuration before deployment\n'

if [[ "${hub}" == claude ]]; then
  TEST_RECREATE_LABEL='<no value>'
  run_case container
  check_calls container "${work}/fallback"
  printf 'PASS: absent Compose label falls back to the script directory\n'
  TEST_RECREATE_LABEL="${work}/missing-stack"
  if run_case container; then echo 'Expected invalid stack path to fail' >&2; exit 1; fi
  check_calls blocked
  grep -q 'no readable compose.yaml' "${work}/output"
  printf 'PASS: invalid stack path fails before any Docker mutation\n'
fi
