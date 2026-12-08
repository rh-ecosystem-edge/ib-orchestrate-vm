#!/usr/bin/env bash
set -euo pipefail

# Wait until the node no longer needs its current network, so that `make ipc`
# can replace the libvirt network and the host DNS records.
#
# lca-cli ip-config pre-pivot starts by calling the cluster API by name. The
# node's dnsmasq answers that name for the primary IP family only and forwards
# the query for the other family to the libvirt gateway. If the gateway is
# already gone, the lookup waits for every nameserver in resolv.conf to time
# out. On dual-stack that takes as long as the API client's dial timeout, so
# pre-pivot fails and the node stays on its current address.
#
# Once pre-pivot has stopped the cluster services it only works on local files
# until it reboots the node, so the API going away is the signal used here.
#
# Only a request that gets no reply counts as "stopped answering". An error that
# the API itself returns (5xx, Forbidden, ...) means it is still serving, so the
# wait goes on.
#
# Exit 0: the API on the current address stopped answering, or the IPConfig is
#         already ConfigCompleted (spec matches status, no reboot will happen).
# Exit 1: the IPConfig reports a failed Config, or the timeout was reached.
#
# Required env:
#   IPC_KUBECONFIG   - kubeconfig of the cluster
#
# Optional env:
#   TIMEOUT_SECONDS  - give up after this long (default: 1800)
#   POLL_SECONDS     - delay between checks (default: 5)
#   DOWN_CHECKS      - consecutive failed checks that count as "down" (default: 3)

die() { echo "ERROR: $*" >&2; exit 1; }
log() { echo "ipc-wait-api-down: $*" >&2; }

IPC_KUBECONFIG="${IPC_KUBECONFIG:-}"
TIMEOUT_SECONDS="${TIMEOUT_SECONDS:-1800}"
POLL_SECONDS="${POLL_SECONDS:-5}"
DOWN_CHECKS="${DOWN_CHECKS:-3}"

[[ -n "${IPC_KUBECONFIG}" ]] || die "IPC_KUBECONFIG is required"

oc_cmd=(oc --kubeconfig "${IPC_KUBECONFIG}" --request-timeout=5s)
jsonpath='{range .status.conditions[?(@.type=="ConfigCompleted")]}{.status}{" "}{.reason}{end}'

dump_ipconfig() { "${oc_cmd[@]}" get ipc ipconfig -o yaml >&2 || true; }

# True when the error in the given file was returned by the API itself.
api_answered() {
  grep -q -E "Error from server|You must be logged in to the server|the server doesn't have a resource type" "$1"
}

err_file="$(mktemp)"
trap 'rm -f "${err_file}"' EXIT

log "Waiting for the API on the current address to stop answering (timeout: ${TIMEOUT_SECONDS}s)"

deadline=$(( $(date +%s) + TIMEOUT_SECONDS ))
misses=0
last_err=""
while true; do
  if completed="$("${oc_cmd[@]}" get ipc ipconfig -o jsonpath="${jsonpath}" 2>"${err_file}")"; then
    misses=0
    case "${completed}" in
      "True "*)
        log "IPConfig is already ConfigCompleted; not waiting"
        exit 0
        ;;
      "False Failed")
        dump_ipconfig
        die "IPConfig Config failed before the node left its current address"
        ;;
    esac
  else
    err="$(tail -n 1 "${err_file}")"
    if api_answered "${err_file}"; then
      misses=0
      if [[ "${err}" != "${last_err}" ]]; then
        log "API answered with an error, still waiting: ${err}"
      fi
    else
      misses=$(( misses + 1 ))
      log "API did not answer (${misses}/${DOWN_CHECKS}): ${err}"
      if (( misses >= DOWN_CHECKS )); then
        log "The node has stopped its cluster services"
        exit 0
      fi
    fi
    last_err="${err}"
  fi

  if (( $(date +%s) >= deadline )); then
    dump_ipconfig
    die "API on the current address is still answering after ${TIMEOUT_SECONDS}s"
  fi

  sleep "${POLL_SECONDS}"
done
