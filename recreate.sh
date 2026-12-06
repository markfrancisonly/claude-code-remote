#!/usr/bin/env bash
# recreate.sh — apply staged compose/.env changes to the claude stack.
#
# Recreating the claude container from INSIDE itself would kill compose
# mid-recreate, so when run in-container the `docker compose up -d` is handed
# to a short-lived detached sibling container. The current remote session
# is interrupted. History is preserved; eligible sessions can reconnect
# after startup.
#
# On the host it just runs compose directly.
set -euo pipefail

# Native session idleness and operator approval are separate prerequisites.
compose_args=()
if (( $# )); then
  if (( $# != 1 )) || [[ "$1" != --force-recreate ]]; then
    echo "Usage: ${0##*/} [--force-recreate]" >&2
    exit 2
  fi
  compose_args=(--force-recreate)
fi

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
# Use Claude's own Compose metadata, never a caller container's environment.
stack_dir="$(docker inspect claude --format '{{index .Config.Labels "com.docker.compose.project.working_dir"}}' 2>/dev/null || true)"
if [[ -z "${stack_dir}" || "${stack_dir}" == '<no value>' || "${stack_dir}" == '<nil>' ]]; then
  stack_dir="${SCRIPT_DIR}"
fi
if [[ "${stack_dir}" != /* || ! -r "${stack_dir}/compose.yaml" ]]; then
  echo "Cannot recreate Claude: no readable compose.yaml at host stack path ${stack_dir}" >&2
  exit 1
fi

in_self() { [[ -f /.dockerenv && "$(cat /etc/hostname 2>/dev/null)" == "$(docker inspect claude --format '{{.Config.Hostname}}' 2>/dev/null)" ]]; }

hub_image() {
  local img
  img="$(docker inspect claude --format '{{.Config.Image}}' 2>/dev/null || true)"
  img="${img//[$'\r\n']/}"
  printf '%s' "${img:-markfrancisonly/claude-code-remote:local}"
}

# Validate before removing a stale sibling or starting any container. Validate
# again in the sibling in case the config changes during the handoff delay.
( cd "${stack_dir}" && docker compose config -q )

sibling_status="$(docker inspect claude-recreate --format '{{.State.Status}}' 2>/dev/null || true)"
case "${sibling_status}" in
  ''|exited|dead) ;;
  *)
    echo "Cannot recreate Claude: claude-recreate is ${sibling_status}; let it finish and inspect docker logs claude-recreate." >&2
    exit 1
    ;;
esac

if in_self; then
  image="$(hub_image)"
  echo "Recreating Claude at ${stack_dir}; Claude sessions will be interrupted."
  echo "Saved history remains; eligible sessions can reconnect after startup."
  if [[ -n "${sibling_status}" ]]; then
    # Without --force Docker also protects a job that restarted after inspect.
    docker rm claude-recreate >/dev/null
  fi
  docker run -d \
    --name claude-recreate \
    -v /var/run/docker.sock:/var/run/docker.sock \
    -v "${stack_dir}:${stack_dir}" \
    -w "${stack_dir}" \
    --entrypoint bash \
    "${image}" \
    -c 'sleep 2 && docker compose config -q && docker compose up -d --remove-orphans "$@"' bash "${compose_args[@]}" >/dev/null
  echo "Sibling launched (claude-recreate). If the stack does not come back:"
  echo "  docker logs claude-recreate"
else
  ( cd "${stack_dir}" && docker compose up -d --remove-orphans "${compose_args[@]}" )
fi
