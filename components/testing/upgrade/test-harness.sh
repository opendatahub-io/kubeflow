#!/usr/bin/env bash

set -Eeuo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")"

# Run each assertion in a separate shell. Testing a function directly in an
# if condition would disable errexit inside the function under test.
expect_failure() {
  local expected_message="$1" output
  shift
  if output="$("$@" 2>&1)"; then
    echo "Expected failure: ${expected_message}" >&2
    return 1
  fi
  if [[ "${output}" != *"${expected_message}"* ]]; then
    printf 'Expected %s, got:\n%s\n' "${expected_message}" "${output}" >&2
    return 1
  fi
}

source ./ci-baselines.sh
source ./deploy_controllers.sh
for pair in main:main stable:odh-stable v1.10-branch:1.10 feature:main; do
  select_ci_baseline_images "${pair%:*}" '' ''
  [[ "${BASELINE_KF_IMAGE}" == "quay.io/opendatahub/kubeflow-notebook-controller:${pair#*:}" ]]
  [[ "${BASELINE_ODH_IMAGE}" == "quay.io/opendatahub/odh-notebook-controller:${pair#*:}" ]]
done
printf -v digest '%064d' 0
kf_override="quay.io/opendatahub/kubeflow-notebook-controller@sha256:${digest}"
odh_override="quay.io/opendatahub/odh-notebook-controller@sha256:${digest}"
select_ci_baseline_images stable "${kf_override}" "${odh_override}"
[[ "${BASELINE_KF_IMAGE}" == "${kf_override}" && "${BASELINE_ODH_IMAGE}" == "${odh_override}" ]]
expect_failure 'baseline_kf_image must be' select_ci_baseline_images main "${odh_override}" ''
expect_failure 'baseline_kf_image must be' select_ci_baseline_images main "example.org/kf@sha256:${digest}" ''
expect_failure 'baseline_odh_image must be' select_ci_baseline_images main '' quay.io/opendatahub/odh-notebook-controller:main

[[ "$(controller_image_pull_policy kind localhost/kf:test)" == IfNotPresent ]]
[[ "$(controller_image_pull_policy openshift localhost/kf:test)" == Always ]]
[[ "$(controller_image_pull_policy kind "${kf_override}")" == IfNotPresent ]]
[[ "$(controller_image_pull_policy kind quay.io/opendatahub/odh-notebook-controller:main)" == Always ]]
expect_failure '' target_image_requires_push kind localhost/kf:test
target_image_requires_push kind quay.io/example/odh:test
target_image_requires_push openshift quay.io/example/kf:test

ready_fixture() {
  bash -c '
    source ./seed-workbenches.sh
    kubectl() {
      case "$*" in
        *"get statefulset"*) echo 1 ;;
        *"get notebook"*)
          [[ "${annotation}" != missing ]] || return 1
          printf "%s" "${annotation}"
          ;;
      esac
    }
    sleep() { :; }
    annotation="$1"
    wait_for_notebook_statefulset_ready upgrade-running 5
  ' _ "$1"
}

ready_fixture ''
for stop_value in odh-notebook-controller-lock true 2026-01-01T00:00:00Z missing; do
  expect_failure 'Timed out waiting for statefulset/upgrade-running to become ready' ready_fixture "${stop_value}"
done

fixture_dir="$(mktemp -d)"
trap 'rm -rf "${fixture_dir}"' EXIT
printf 'test CRD manifest\n' > "${fixture_dir}/manifest"
manifest_sum="$(sha256sum < "${fixture_dir}/manifest")"
verify_fixture_manifest() {
  bash -c '
    source ./cluster_kind.sh
    curl() { cp "${fixture}" "$5"; }
    kubectl() { : > "${fixture}.applied"; }
    fixture="$1"
    apply_verified_manifest "https://example.org/manifest" "$2"
  ' _ "${fixture_dir}/manifest" "$1"
}
verify_fixture_manifest "${manifest_sum%% *}"
[[ -f "${fixture_dir}/manifest.applied" ]]
rm "${fixture_dir}/manifest.applied"
expect_failure 'Manifest checksum mismatch' verify_fixture_manifest "${digest}"
[[ ! -e "${fixture_dir}/manifest.applied" ]]

export ARTIFACTS_DIR="${fixture_dir}"
mkdir -p "${ARTIFACTS_DIR}/before" "${ARTIFACTS_DIR}/after"
write_pod() {
  printf 'upgrade-running-0\t%s\t%s\tnotebook:%s;\n' "$2" "$3" "$4" > "${ARTIFACTS_DIR}/$1/pod-invariants.tsv"
}
assert_pod=(bash -c 'source ./assert-invariants.sh; assert_pod_not_restarted upgrade-running-0')
start=2026-01-01T00:00:00Z
write_pod before pod-uid "${start}" 0
write_pod after pod-uid "${start}" 0
"${assert_pod[@]}"
write_pod after replaced-uid "${start}" 0
expect_failure 'pod UID changed' "${assert_pod[@]}"
write_pod after pod-uid 2026-01-01T00:01:00Z 0
expect_failure 'pod startTime changed' "${assert_pod[@]}"
write_pod after pod-uid "${start}" 1
expect_failure 'pod restart count increased' "${assert_pod[@]}"

assert_stopped=(bash -c '
  source ./assert-invariants.sh
  kubectl() {
    [[ "$*" == *"--ignore-not-found -o name"* ]] || return 2
    case "${POD_RESULT:-absent}" in
      error) return 1 ;;
      present) echo pod/upgrade-stopped-0 ;;
    esac
  }
  assert_stopped_notebook_stayed_stopped
')
printf 'true' > "${ARTIFACTS_DIR}/before/stopped-annotation.txt"
printf '%s' "${start}" > "${ARTIFACTS_DIR}/after/stopped-annotation.txt"
"${assert_stopped[@]}"
expect_failure 'unable to check stopped notebook pod' env POD_RESULT=error "${assert_stopped[@]}"
expect_failure 'exists after upgrade' env POD_RESULT=present "${assert_stopped[@]}"
printf 'odh-notebook-controller-lock' > "${ARTIFACTS_DIR}/after/stopped-annotation.txt"
expect_failure 'annotation is transient or missing after upgrade' "${assert_stopped[@]}"

bash -c '
  source ./seed-workbenches.sh
  state_file="${ARTIFACTS_DIR}/stop-reads"
  patches_file="${ARTIFACTS_DIR}/stop-patches"
  echo 0 > "${state_file}"
  : > "${patches_file}"
  kubectl() {
    case "$*" in
      *"get notebook"*)
        read -r reads < "${state_file}"
        echo "$((reads + 1))" > "${state_file}"
        case "${reads}" in
          0) echo "${RECONCILIATION_LOCK_ANNOTATION}" ;;
          1|2) : ;; # The first patch is cleared by reconciliation.
          *) echo true ;;
        esac
        ;;
      *"patch notebook"*) echo patch >> "${patches_file}" ;;
      *"get statefulset"*) echo 0 ;;
      *"get pod"*) [[ "$*" == *"--ignore-not-found -o name"* ]] ;;
    esac
  }
  sleep() { :; }
  wait_for_notebook_statefulset_stopped upgrade-stopped 20 seed
  [[ $(wc -l < "${patches_file}") == 2 ]]
'

strict_logs=(env STRICT_LOGS=true bash -c 'source ./assert-invariants.sh; assert_logs')
expect_failure 'ODH controller log missing or empty' "${strict_logs[@]}"
printf 'controller started\n' > "${ARTIFACTS_DIR}/after/odh-controller.log"
: > "${ARTIFACTS_DIR}/after/kf-controller.log"
expect_failure 'KF controller log missing or empty' "${strict_logs[@]}"
printf 'controller started\n' > "${ARTIFACTS_DIR}/after/kf-controller.log"
"${strict_logs[@]}"
printf 'reconcile error\n' >> "${ARTIFACTS_DIR}/after/kf-controller.log"
expect_failure 'matched failure pattern in KF controller log' "${strict_logs[@]}"

source ./snapshot-state.sh
(
  controller_logs() { echo 'partial controller log'; return 1; }
  capture_controller_logs kubeflow notebook-controller "${ARTIFACTS_DIR}/partial.log"
  [[ ! -e "${ARTIFACTS_DIR}/partial.log" ]]
)
ns=upgrade-notebooks
reconciled() {
  logs_show_notebooks_reconciled "$ns" 'plain,auth,stopped' <<EOF
{"msg":"Notebook reconciliation completed","namespace":"$ns","name":"plain"}
{"msg":"Notebook reconciliation completed","namespace":"$ns","name":"auth"}
not JSON
{"msg":"$1","namespace":"$2","name":"stopped"}
EOF
}
reconciled 'Notebook reconciliation completed' "$ns" >/dev/null
expect_failure '' reconciled 'Reconciliation loop started' "$ns"
expect_failure '' reconciled 'Notebook reconciliation completed' other-namespace

for fixture_mode in create reuse; do
  (
    source ./cluster_kind.sh
    export KUBECONFIG="${ARTIFACTS_DIR}/unrelated"
    configure_kind_provider() { :; }
    require_kind_dependencies() { :; }
    kind() {
      if [[ "$*" == 'get clusters' ]]; then
        if [[ "${fixture_mode}" == reuse ]]; then
          echo "${KIND_CLUSTER_NAME}"
        fi
        return 0
      fi
      [[ "${KUBECONFIG}" != "${ARTIFACTS_DIR}/unrelated" && "$*" == *"--kubeconfig ${KUBECONFIG}" ]]
      printf '%s\n' "$*" >> "${ARTIFACTS_DIR}/kind-${fixture_mode}.txt"
    }
    ensure_kind_cluster
    grep -q "^export kubeconfig --name ${KIND_CLUSTER_NAME} " "${ARTIFACTS_DIR}/kind-${fixture_mode}.txt"
    rm -rf "${KIND_KUBECONFIG_DIR}"
  )
done

expect_failure 'cannot enumerate clusters' bash -c '
  source ./cluster_kind.sh
  trap '\''rm -rf "${KIND_KUBECONFIG_DIR:-}"'\'' EXIT
  configure_kind_provider() { :; }
  require_kind_dependencies() { :; }
  kind() {
    if [[ "$*" == "get clusters" ]]; then
      echo "cannot enumerate clusters" >&2
      return 1
    fi
    echo "attempted to create or export a cluster after a failed listing" >&2
    return 0
  }
  ensure_kind_cluster
'

echo 'Upgrade harness checks passed'
