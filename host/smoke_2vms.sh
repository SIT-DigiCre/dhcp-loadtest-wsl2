#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"

COUNT=2
LEASES_PER_VM=30
IPERF_SAMPLES=3
TIMEOUT_SEC=600
KEEP_NETNS=0
FORCE_TEARDOWN=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --leases-per-vm)
      LEASES_PER_VM="$2"; shift 2 ;;
    --iperf-samples)
      IPERF_SAMPLES="$2"; shift 2 ;;
    --timeout-sec)
      TIMEOUT_SEC="$2"; shift 2 ;;
    --keep-netns)
      KEEP_NETNS=1; shift 1 ;;
    --force-teardown)
      FORCE_TEARDOWN=1; shift 1 ;;
    *)
      echo "Unknown arg: $1" >&2
      exit 2
      ;;
  esac
done

if ! command -v uv >/dev/null 2>&1; then
  echo "ERROR: uv not found" >&2
  exit 2
fi

ns_exists() {
  ip netns list | awk '{print $1}' | grep -qx ns_testnet
}

SETUP_DONE=0

cleanup() {
  if [[ "${SETUP_DONE}" != "1" ]]; then
    return
  fi
  if [[ "${KEEP_NETNS}" == "1" ]]; then
    echo "Keeping netns (no teardown)." >&2
    echo "Teardown later: sudo ${ROOT_DIR}/host/teardown_testnet.sh" >&2
    return
  fi

  set +e
  sudo "${ROOT_DIR}/host/teardown_testnet.sh" >/dev/null 2>&1
  set -e
}
trap cleanup EXIT

if ns_exists; then
  if [[ "${FORCE_TEARDOWN}" == "1" ]]; then
    echo "netns ns_testnet already exists; tearing down (--force-teardown)" >&2
    sudo "${ROOT_DIR}/host/teardown_testnet.sh"
  else
    echo "ERROR: netns ns_testnet already exists" >&2
    echo "Run teardown first: sudo ${ROOT_DIR}/host/teardown_testnet.sh" >&2
    echo "Or re-run with: ${ROOT_DIR}/host/smoke_2vms.sh --force-teardown" >&2
    exit 1
  fi
fi

if [[ ! -f "${ROOT_DIR}/images/debian-base.qcow2" ]]; then
  echo "Base image not found, downloading..." >&2
  "${ROOT_DIR}/host/fetch_debian_image.sh"
fi

sudo "${ROOT_DIR}/host/setup_testnet.sh"
SETUP_DONE=1

cd "${ROOT_DIR}"

uv run python "${ROOT_DIR}/host/run_vms.py" \
  --count "${COUNT}" \
  --leases-per-vm "${LEASES_PER_VM}" \
  --iperf-samples "${IPERF_SAMPLES}" \
  --timeout-sec "${TIMEOUT_SEC}" \
  --clean

echo "Summary: ${ROOT_DIR}/out/summary.md" >&2
if [[ "${KEEP_NETNS}" == "1" ]]; then
  echo "Teardown: sudo ${ROOT_DIR}/host/teardown_testnet.sh" >&2
fi
