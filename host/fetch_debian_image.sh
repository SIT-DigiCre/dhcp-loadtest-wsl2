#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

IMAGES_DIR="${ROOT_DIR}/images"
OUT_IMAGE="${IMAGES_DIR}/debian-base.qcow2"

URL_DEFAULT="https://cloud.debian.org/images/cloud/bookworm/latest/debian-12-genericcloud-amd64.qcow2"
URL="${1:-${URL_DEFAULT}}"

mkdir -p "${IMAGES_DIR}"

if [[ -f "${OUT_IMAGE}" ]]; then
  echo "Already exists: ${OUT_IMAGE}" >&2
  echo "Remove it first if you want to re-download." >&2
  exit 0
fi

echo "Downloading Debian cloud image" >&2
echo "- url: ${URL}" >&2
echo "- out: ${OUT_IMAGE}" >&2

if command -v curl >/dev/null 2>&1; then
  curl -fL --retry 3 --retry-delay 1 -o "${OUT_IMAGE}" "${URL}"
elif command -v wget >/dev/null 2>&1; then
  wget -O "${OUT_IMAGE}" "${URL}"
else
  echo "ERROR: need curl or wget" >&2
  exit 2
fi

echo "Done" >&2
