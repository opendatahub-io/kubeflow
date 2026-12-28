#!/bin/bash

set -euo pipefail

KUSTOMIZE_VERSION="5.4.1"
KUSTOMIZE_URL="https://github.com/kubernetes-sigs/kustomize/releases/download/kustomize/v${KUSTOMIZE_VERSION}/kustomize_v${KUSTOMIZE_VERSION}_linux_amd64.tar.gz"

KUSTOMIZE_SHA256="3d659a80398658d4fec4ec4ca184b432afa1d86451a60be63ca6e14311fc1c42"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

echo "Installing kustomize ${KUSTOMIZE_VERSION} ..."
curl -fsSL --retry 3 -o "${tmp}/kustomize.tar.gz" "${KUSTOMIZE_URL}"
printf '%s  %s\n' "${KUSTOMIZE_SHA256}" "${tmp}/kustomize.tar.gz" | sha256sum --check
tar -xzf "${tmp}/kustomize.tar.gz" -C "${tmp}" kustomize
sudo install -m 0755 "${tmp}/kustomize" /usr/local/bin/kustomize
