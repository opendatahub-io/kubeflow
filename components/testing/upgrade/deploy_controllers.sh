#!/usr/bin/env bash

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../../.." && pwd)"

create_culler_configmap() {
  local namespace="$1"
  kubectl apply -f - <<EOF
---
apiVersion: v1
kind: ConfigMap
metadata:
  name: notebook-controller-culler-config
  namespace: ${namespace}
data:
  ENABLE_CULLING: "true"
  CULL_IDLE_TIME: "60"
  IDLENESS_CHECK_PERIOD: "5"
EOF
}

create_webhook_cert_secrets() {
  local namespace="$1"
  local cert_dir="$2"
  mkdir -p "${cert_dir}"

  # SANs cover webhook service and HTTPS metrics service (odh overlay).
  openssl req -nodes -x509 -newkey rsa:4096 -sha256 -days 3650 \
    -keyout "${cert_dir}/ca-key.pem" \
    -out "${cert_dir}/ca-cert.pem" \
    -subj "/CN=UpgradeTestCA" >/dev/null 2>&1
  openssl req -nodes -newkey rsa:4096 \
    -keyout "${cert_dir}/server-key.pem" \
    -out "${cert_dir}/server-csr.pem" \
    -subj "/CN=UpgradeTestServer" \
    -addext "subjectAltName = DNS:odh-notebook-controller-webhook-service.${namespace}.svc,DNS:odh-notebook-controller-webhook-service.${namespace}.svc.cluster.local,DNS:odh-notebook-controller-service.${namespace}.svc,DNS:odh-notebook-controller-service.${namespace}.svc.cluster.local" >/dev/null 2>&1
  openssl x509 -req \
    -in "${cert_dir}/server-csr.pem" \
    -CA "${cert_dir}/ca-cert.pem" \
    -CAkey "${cert_dir}/ca-key.pem" \
    -out "${cert_dir}/server-cert.pem" \
    -days 365 \
    -copy_extensions copyall \
    -extfile <(printf 'subjectAltName=DNS:odh-notebook-controller-webhook-service.%s.svc,DNS:odh-notebook-controller-webhook-service.%s.svc.cluster.local,DNS:odh-notebook-controller-service.%s.svc,DNS:odh-notebook-controller-service.%s.svc.cluster.local' \
      "${namespace}" "${namespace}" "${namespace}" "${namespace}") >/dev/null 2>&1

  kubectl -n "${namespace}" delete secret odh-notebook-controller-webhook-cert --ignore-not-found=true
  kubectl -n "${namespace}" create secret tls odh-notebook-controller-webhook-cert \
    --cert="${cert_dir}/server-cert.pem" \
    --key="${cert_dir}/server-key.pem"

  kubectl -n "${namespace}" delete secret odh-notebook-controller-metrics-tls --ignore-not-found=true
  kubectl -n "${namespace}" create secret tls odh-notebook-controller-metrics-tls \
    --cert="${cert_dir}/server-cert.pem" \
    --key="${cert_dir}/server-key.pem"

  # Prefer restrictive perms on local private keys (often under /tmp, never uploaded).
  chmod 600 "${cert_dir}/ca-key.pem" "${cert_dir}/server-key.pem" 2>/dev/null || true
}

patch_odh_webhook_cabundle() {
  local cert_dir="$1"
  local ca_bundle
  # Match integration CI encoding (portable base64, no line wraps).
  ca_bundle="$(base64 < "${cert_dir}/ca-cert.pem" | tr -d '\n')"

  # ODH controller uses both mutating and validating webhooks. Patch both
  # CA bundles so kube-apiserver can trust the generated serving certificate.
  kubectl patch mutatingwebhookconfiguration odh-notebook-controller-mutating-webhook-configuration \
    --type=json \
    -p "[{\"op\": \"replace\", \"path\": \"/webhooks/0/clientConfig/caBundle\", \"value\": \"${ca_bundle}\"}]"
  kubectl patch validatingwebhookconfiguration odh-notebook-controller-validating-webhook-configuration \
    --type=json \
    -p "[{\"op\": \"replace\", \"path\": \"/webhooks/0/clientConfig/caBundle\", \"value\": \"${ca_bundle}\"}]"
}

restart_odh_manager_for_webhook_certs() {
  # Secret rotation alone does not reload the webhook server or align serving certs
  # with a freshly patched caBundle on an existing cluster.
  kubectl -n opendatahub rollout restart deployment/odh-notebook-controller-manager
}

target_image_requires_push() {
  local mode="$1" image="$2"
  [[ "${mode}" == "openshift" || "${image}" != localhost/* ]]
}

controller_image_pull_policy() {
  local mode="$1" image="$2"
  if [[ "${image}" == *@sha256:* || ( "${mode}" == "kind" && "${image}" == localhost/* ) ]]; then
    echo IfNotPresent
  else
    echo Always
  fi
}

configure_controller_deployment() {
  local mode="$1" image="$2" policy
  policy="$(controller_image_pull_policy "${mode}" "${image}")"
  kustomize edit add patch --kind Deployment --patch "$(printf '%s\n' \
    'apiVersion: apps/v1' 'kind: Deployment' 'metadata:' '  name: manager' \
    'spec:' '  template:' '    spec:' '      containers:' \
    '      - name: manager' "        imagePullPolicy: ${policy}")"
  if [[ -n "${UPGRADE_TARGET_ID:-}" ]]; then
    # Tag only the target Pods and enable structured completion logs. Keep the
    # overlay's existing args (including metrics and proxy settings).
    kustomize edit add patch --kind Deployment --patch "$(printf '%s\n' \
      'apiVersion: apps/v1' 'kind: Deployment' 'metadata:' '  name: manager' \
      'spec:' '  template:' '    metadata:' '      labels:' \
      "        upgrade-test-run: ${UPGRADE_TARGET_ID}" \
      '    spec:' '      containers:' '      - name: manager' '        command:' \
      '        - /manager' '        - --zap-encoder=json' '        - --zap-log-level=debug')"
  fi
}

render_and_apply_kf_kind() {
  local image="$1"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/kf-kind-config-XXXXXX")"
  cp -R "${REPO_ROOT}/components/notebook-controller/config" "${tmp}/config"
  (
    cd "${tmp}/config/overlays/kubeflow"
    kustomize edit set image "ghcr.io/kubeflow/kubeflow/notebook-controller=${image}"
    configure_controller_deployment kind "${image}"
    kustomize build . | kubectl apply -f -
  )
  rm -rf "${tmp}"
}

render_and_apply_kf_openshift() {
  local image="$1"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/kf-ocp-config-XXXXXX")"
  cp -R "${REPO_ROOT}/components/notebook-controller/config" "${tmp}/config"
  sed -i "s|^odh-kf-notebook-controller-image=.*|odh-kf-notebook-controller-image=${image}|" \
    "${tmp}/config/overlays/openshift/params.env"
  (
    cd "${tmp}/config/overlays/openshift"
    configure_controller_deployment openshift "${image}"
    kustomize build . | kubectl apply -f -
  )
  rm -rf "${tmp}"
}

render_and_apply_odh() {
  local mode="$1" image="$2"
  local tmp
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/odh-config-XXXXXX")"
  cp -R "${REPO_ROOT}/components/odh-notebook-controller/config" "${tmp}/config"
  # params.env lives in overlays/odh|rhoai (not config/base) after overlay consolidation.
  sed -i "s|^odh-notebook-controller-image=.*|odh-notebook-controller-image=${image}|" \
    "${tmp}/config/overlays/odh/params.env"
  # Use the overlay's pinned proxy by default, including support for the target's TLS flags.
  if [[ -n "${DEFAULT_KUBE_RBAC_PROXY_IMAGE:-}" ]]; then
    sed -i "s|^kube-rbac-proxy=.*|kube-rbac-proxy=${DEFAULT_KUBE_RBAC_PROXY_IMAGE}|" \
      "${tmp}/config/overlays/odh/params.env"
  fi
  (
    cd "${tmp}/config/overlays/odh"
    configure_controller_deployment "${mode}" "${image}"
    kustomize build . | kubectl apply -f -
  )
  rm -rf "${tmp}"
}

wait_for_controller_image() {
  local namespace="$1"
  local deployment="$2"
  local expected_image="$3"
  local actual_image
  actual_image="$(kubectl -n "${namespace}" get "deployment/${deployment}" \
    -o jsonpath='{.spec.template.spec.containers[?(@.name=="manager")].image}')"
  if [[ "${actual_image}" != "${expected_image}" ]]; then
    echo "deployment/${deployment} in ${namespace}: expected ${expected_image}, got ${actual_image:-<empty>}" >&2
    return 1
  fi
  kubectl -n "${namespace}" rollout status "deployment/${deployment}" --timeout=180s
}

wait_for_controllers() {
  local mode="$1"
  local kf_image="$2"
  local odh_image="$3"
  if [[ "${mode}" == "kind" ]]; then
    wait_for_controller_image kubeflow notebook-controller-deployment "${kf_image}"
  else
    wait_for_controller_image opendatahub notebook-controller-deployment "${kf_image}"
  fi
  wait_for_controller_image opendatahub odh-notebook-controller-manager "${odh_image}"
}

deploy_controllers_with_images() {
  local mode="$1"
  local kf_image="$2"
  local odh_image="$3"
  local cert_dir="$4"

  kubectl get namespace opendatahub >/dev/null 2>&1 || kubectl create namespace opendatahub
  create_culler_configmap "opendatahub"

  if [[ "${mode}" == "kind" ]]; then
    kubectl get namespace kubeflow >/dev/null 2>&1 || kubectl create namespace kubeflow
    create_culler_configmap "kubeflow"
    # ODH builds probe the OpenShift TLS API at startup. Give the KinD
    # service account the same read access as the OpenShift overlay so a
    # missing API is reported as NotFound rather than Forbidden.
    kubectl apply -f "${REPO_ROOT}/components/notebook-controller/config/overlays/openshift/rbac/tls_clusterrole.yaml"
    kubectl create clusterrolebinding upgrade-test-kf-tls-reader \
      --clusterrole=notebook-controller-openshift-config-reader \
      --serviceaccount=kubeflow:notebook-controller-service-account \
      --dry-run=client -o yaml | kubectl apply -f -
    render_and_apply_kf_kind "${kf_image}"
  else
    render_and_apply_kf_openshift "${kf_image}"
  fi

  create_webhook_cert_secrets "opendatahub" "${cert_dir}"
  render_and_apply_odh "${mode}" "${odh_image}"
  patch_odh_webhook_cabundle "${cert_dir}"
  restart_odh_manager_for_webhook_certs
  wait_for_controllers "${mode}" "${kf_image}" "${odh_image}"
}
