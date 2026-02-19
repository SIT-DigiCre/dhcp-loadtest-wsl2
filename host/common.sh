#!/usr/bin/env bash
set -euo pipefail

NS_NAME="ns_testnet"
BR_NAME="br0"

SUBNET_CIDR="10.10.0.0/22"
BR_IP_CIDR="10.10.0.1/22"
IPERF_IP_CIDR="10.10.0.2/22"
IPERF_SERVER_IP="10.10.0.2"

DHCP_RANGE_START="10.10.0.10"
DHCP_RANGE_END="10.10.3.250"

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${ROOT_DIR}/out"

# External DHCP mode: connect to host network instead of netns-isolated dnsmasq
EXTERNAL_DHCP_MODE="${EXTERNAL_DHCP_MODE:-0}"
EXTERNAL_DHCP_IFACE="${EXTERNAL_DHCP_IFACE:-eth0}"
EXTERNAL_IPERF_SERVER="${EXTERNAL_IPERF_SERVER:-}"
EXTERNAL_BR_NAME="br-dhcptest"
EXTERNAL_STATE_FILE="${OUT_DIR}/external_dhcp.state"

LOG_FILE="${OUT_DIR}/host.log"

log() {
  local msg="$*"
  mkdir -p "${OUT_DIR}"
  printf '%s %s\n' "$(date -Is)" "${msg}" | tee -a "${LOG_FILE}" >&2
}

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    log "ERROR: must run as root (use sudo)"
    exit 1
  fi
}

netns_exists() {
  ip netns list | awk '{print $1}' | grep -qx "${NS_NAME}"
}
