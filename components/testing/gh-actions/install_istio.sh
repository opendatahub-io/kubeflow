#!/bin/bash

set -euo pipefail

ISTIO_VERSION="1.27.1"
case "$(uname -s)/$(uname -m)" in
  Linux/x86_64)  platform=linux-amd64; sha256=554bff365fda222280bc02d89a59ffc6c9c9b560a75508789a093ed0a3c4931b ;;
  Linux/aarch64) platform=linux-arm64; sha256=966bdd32a216dfcc74d7634e75e69f0ac8ca744412261d41021ddcf1c7622799 ;;
  Linux/armv7l)  platform=linux-armv7; sha256=61f4f38fd160a8d198230fc11e00e52ae0fb7fb14568882880f1a9cea0892b63 ;;
  Darwin/x86_64) platform=osx-amd64;   sha256=eb353c4b381ca04337a68da2f7ca3702d4f6dce9d582f576b39b1cfa7a7c49df ;;
  Darwin/arm64)  platform=osx-arm64;   sha256=decd937baf43055f876a72b33a56d5ac1f366826f4023a8f4d97d023b1231937 ;;
  *) echo "Unsupported Istio platform: $(uname -s)/$(uname -m)" >&2; exit 1 ;;
esac
ISTIO_URL="https://github.com/istio/istio/releases/download/${ISTIO_VERSION}/istio-${ISTIO_VERSION}-${platform}.tar.gz"

echo "Installing Istio ${ISTIO_VERSION} ..."
# Prefer an ephemeral dir so local runs do not leave istio_tmp/ in the repo.
ISTIO_TMP="$(mktemp -d "${TMPDIR:-/tmp}/istio-install-XXXXXX")"
cleanup() {
  rm -rf "${ISTIO_TMP}"
}
trap cleanup EXIT

archive="${ISTIO_TMP}/istio.tar.gz"
curl -fsSL --retry 3 -o "${archive}" "${ISTIO_URL}"
if command -v sha256sum >/dev/null; then
  printf '%s  %s\n' "${sha256}" "${archive}" | sha256sum --check
else
  printf '%s  %s\n' "${sha256}" "${archive}" | shasum -a 256 --check
fi
tar -xzf "${archive}" -C "${ISTIO_TMP}"
"${ISTIO_TMP}/istio-${ISTIO_VERSION}/bin/istioctl" install -y
