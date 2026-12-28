#!/usr/bin/env bash

set -Eeuo pipefail

WORKLOAD_NAMESPACE="${WORKLOAD_NAMESPACE:-upgrade-notebooks}"
SNAPSHOT_NAME="${SNAPSHOT_NAME:-snapshot}"
ARTIFACTS_DIR="${ARTIFACTS_DIR:-$(pwd)/artifacts}"
NOTEBOOKS_CSV="${NOTEBOOKS_CSV:-upgrade-running,upgrade-auth-running,upgrade-stopped}"
STOPPED_NOTEBOOK_NAME="${STOPPED_NOTEBOOK_NAME:-upgrade-stopped}"
CONTROLLER_NAMESPACE="${CONTROLLER_NAMESPACE:-opendatahub}"

controller_logs() {
  local namespace="$1" app="$2" selector="app=$2"
  if [[ -n "${UPGRADE_TARGET_ID:-}" ]]; then
    selector+=",upgrade-test-run=${UPGRADE_TARGET_ID}"
  fi
  kubectl -n "${namespace}" logs -l "${selector}" -c manager --tail=-1 --request-timeout=15s
}

capture_controller_logs() {
  local namespace="$1" app="$2" file="$3"
  if ! controller_logs "${namespace}" "${app}" > "${file}"; then
    # Do not let a partial capture pass strict validation.
    rm -f "${file}"
  fi
}

logs_show_notebooks_reconciled() {
  local namespace="$1" notebooks_csv="$2"
  jq -Ren --arg ns "${namespace}" --arg notebooks "${notebooks_csv}" '
    [inputs | fromjson? | objects |
      select(.msg == "Notebook reconciliation completed" and .namespace == $ns) |
      .name] as $seen |
    (($notebooks | split(",")) - $seen) == []'
}

wait_for_controller_reconciliation() {
  local namespace="$1" app="$2" notebooks_csv="$3"
  local deadline=$((SECONDS + 120)) logs
  while (( SECONDS < deadline )); do
    if logs="$(controller_logs "${namespace}" "${app}" 2>/dev/null)" &&
      logs_show_notebooks_reconciled "${WORKLOAD_NAMESPACE}" "${notebooks_csv}" <<< "${logs}" >/dev/null; then
      return 0
    fi
    sleep 2
  done
  echo "Timed out waiting for target ${app} to reconcile ${WORKLOAD_NAMESPACE}: ${notebooks_csv}" >&2
  return 1
}

snapshot_state() {
  local snapshot_dir="${ARTIFACTS_DIR}/${SNAPSHOT_NAME}"
  mkdir -p "${snapshot_dir}"

  kubectl -n "${WORKLOAD_NAMESPACE}" get notebooks -o json > "${snapshot_dir}/notebooks.json"
  kubectl -n "${WORKLOAD_NAMESPACE}" get statefulsets -o json > "${snapshot_dir}/statefulsets.json"
  kubectl -n "${WORKLOAD_NAMESPACE}" get pods -o json > "${snapshot_dir}/pods.json"
  kubectl -n "${WORKLOAD_NAMESPACE}" get networkpolicies -o json > "${snapshot_dir}/networkpolicies.json"
  kubectl -n "${CONTROLLER_NAMESPACE}" get httproutes.gateway.networking.k8s.io -o json > "${snapshot_dir}/httproutes.json" || true
  kubectl -n opendatahub get deploy -o json > "${snapshot_dir}/opendatahub-deployments.json"
  local kf_namespace=kubeflow
  if [[ "${MODE:-kind}" == "openshift" ]]; then
    kf_namespace=opendatahub
  fi
  capture_controller_logs opendatahub odh-notebook-controller "${snapshot_dir}/odh-controller.log"
  capture_controller_logs "${kf_namespace}" notebook-controller "${snapshot_dir}/kf-controller.log"
  kubectl get events -A --sort-by=.metadata.creationTimestamp > "${snapshot_dir}/events.txt" || true

  local pod_snapshot="${snapshot_dir}/pod-invariants.tsv"
  : > "${pod_snapshot}"

  IFS=',' read -r -a notebooks <<< "${NOTEBOOKS_CSV}"
  for nb in "${notebooks[@]}"; do
    local pod_name="${nb}-0"
    local line
    line="$(kubectl -n "${WORKLOAD_NAMESPACE}" get pod "${pod_name}" -o jsonpath="{.metadata.name}{'\t'}{.metadata.uid}{'\t'}{.status.startTime}{'\t'}{range .status.containerStatuses[*]}{.name}:{.restartCount};{end}" 2>/dev/null || true)"
    if [[ -z "${line}" ]]; then
      printf "%s\t%s\t%s\t%s\n" "${pod_name}" "MISSING" "MISSING" "MISSING" >> "${pod_snapshot}"
    else
      printf "%s\n" "${line}" >> "${pod_snapshot}"
    fi
  done

  kubectl -n "${WORKLOAD_NAMESPACE}" get notebook "${STOPPED_NOTEBOOK_NAME}" -o jsonpath='{.metadata.annotations.kubeflow-resource-stopped}' > "${snapshot_dir}/stopped-annotation.txt" || true
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  snapshot_state
fi
