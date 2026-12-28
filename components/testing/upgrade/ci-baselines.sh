#!/usr/bin/env bash

# CI permits immutable overrides from the official repositories only. Local
# runs can still pass arbitrary images directly to run-upgrade-test.sh.
select_ci_baseline_images() {
  local ref="$1" kf_override="$2" odh_override="$3" tag
  local kf_repo=quay.io/opendatahub/kubeflow-notebook-controller
  local odh_repo=quay.io/opendatahub/odh-notebook-controller
  local digest_re='^sha256:[a-f0-9]{64}$'

  case "${ref}" in
    stable) tag=odh-stable ;;
    v1.10-branch) tag=1.10 ;;
    *) tag=main ;; # main and manual runs from other refs
  esac

  if [[ -n "${kf_override}" ]] &&
    [[ "${kf_override}" != "${kf_repo}@"* || ! "${kf_override#*@}" =~ ${digest_re} ]]; then
    echo "baseline_kf_image must be ${kf_repo}@sha256:<64 lowercase hex digits>" >&2
    return 1
  fi
  if [[ -n "${odh_override}" ]] &&
    [[ "${odh_override}" != "${odh_repo}@"* || ! "${odh_override#*@}" =~ ${digest_re} ]]; then
    echo "baseline_odh_image must be ${odh_repo}@sha256:<64 lowercase hex digits>" >&2
    return 1
  fi

  BASELINE_KF_IMAGE="${kf_override:-${kf_repo}:${tag}}"
  BASELINE_ODH_IMAGE="${odh_override:-${odh_repo}:${tag}}"
}
