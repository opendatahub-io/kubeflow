#!/bin/bash

set -euo pipefail

KIND_VERSION="0.30.0"
KIND_URL="https://kind.sigs.k8s.io/dl/v${KIND_VERSION}/kind-linux-amd64"
KIND_SHA256="517ab7fc89ddeed5fa65abf71530d90648d9638ef0c4cde22c2c11f8097b8889"
tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

echo "Downloading and verifying kind ${KIND_VERSION} ..."
curl -fsSL --retry 3 -o "${tmp}/kind" "${KIND_URL}"
printf '%s  %s\n' "${KIND_SHA256}" "${tmp}/kind" | sha256sum --check

echo "Setting up kind environment..."
sudo swapoff -a
sudo rm -f /swapfile
sudo mkdir -p /tmp/etcd
sudo mount -t tmpfs tmpfs /tmp/etcd

echo "Installing kind ${KIND_VERSION} ..."
sudo install -m 0755 "${tmp}/kind" /usr/local/bin/kind
