#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

require_root

mkdir -p "${OUT_DIR}"
if [[ -n "${SUDO_USER:-}" ]]; then
  sudo_user_group="$(id -gn "${SUDO_USER}" 2>/dev/null || true)"
  if [[ -n "${sudo_user_group}" ]]; then
    chown "${SUDO_USER}:${sudo_user_group}" "${OUT_DIR}" || true
  else
    chown "${SUDO_USER}" "${OUT_DIR}" || true
  fi
fi
log "Tearing down testnet: ns=${NS_NAME}"

kill_pidfile() {
  local pidfile="$1"
  local name="$2"
  if [[ -f "${pidfile}" ]]; then
    local pid
    pid="$(cat "${pidfile}" || true)"
    if [[ -n "${pid}" ]] && kill -0 "${pid}" 2>/dev/null; then
      log "Killing ${name} pid=${pid}"
      kill "${pid}" || true
      sleep 0.2
      kill -9 "${pid}" 2>/dev/null || true
    fi
    rm -f "${pidfile}"
  fi
}

kill_pidfile "${OUT_DIR}/iperf3.pid" "iperf3"
kill_pidfile "${OUT_DIR}/dnsmasq.pid" "dnsmasq"

NAT_STATE_FILE="${OUT_DIR}/nat.state"
NAT_VETH_HOST="veth-tn-host"
NAT_NET_CIDR="172.31.255.0/30"

teardown_nat() {
  local out_if old_ipf line
  out_if=""
  old_ipf=""

  while IFS= read -r line; do
    case "${line}" in
      OUT_IF=*) out_if="${line#OUT_IF=}" ;;
      OLD_ROOT_IP_FORWARD=*) old_ipf="${line#OLD_ROOT_IP_FORWARD=}" ;;
    esac
  done <"${NAT_STATE_FILE}"

  if [[ -n "${out_if}" ]] && command -v iptables >/dev/null 2>&1; then
    iptables -w -t nat -D POSTROUTING -s 10.10.0.0/22 -o "${out_if}" -j MASQUERADE 2>/dev/null || true
    iptables -w -t nat -D POSTROUTING -s "${NAT_NET_CIDR}" -o "${out_if}" -j MASQUERADE 2>/dev/null || true
    iptables -w -D FORWARD -i "${out_if}" -o "${NAT_VETH_HOST}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
    iptables -w -D FORWARD -i "${NAT_VETH_HOST}" -o "${out_if}" -j ACCEPT 2>/dev/null || true
  fi

  # Remove route only if it points to our veth.
  if ip route show 10.10.0.0/22 2>/dev/null | grep -q "dev ${NAT_VETH_HOST}"; then
    ip route del 10.10.0.0/22 2>/dev/null || true
  fi
  ip link del "${NAT_VETH_HOST}" >/dev/null 2>&1 || true

  if [[ -n "${old_ipf}" ]]; then
    echo "${old_ipf}" > /proc/sys/net/ipv4/ip_forward || true
  fi

  rm -f "${NAT_STATE_FILE}"
  log "NAT teardown done"
}

if [[ -f "${NAT_STATE_FILE}" ]]; then
  log "Tearing down NAT (found nat.state)"
  teardown_nat
fi

# External DHCP mode teardown
EXTERNAL_STATE_FILE="${OUT_DIR}/external_dhcp.state"
if [[ -f "${EXTERNAL_STATE_FILE}" ]]; then
  log "Tearing down EXTERNAL DHCP mode"
  
  EXTERNAL_BR_NAME=""
  EXTERNAL_DHCP_IFACE=""
  while IFS= read -r line; do
    case "${line}" in
      EXTERNAL_BR_NAME=*) EXTERNAL_BR_NAME="${line#EXTERNAL_BR_NAME=}" ;;
      EXTERNAL_DHCP_IFACE=*) EXTERNAL_DHCP_IFACE="${line#EXTERNAL_DHCP_IFACE=}" ;;
    esac
  done <"${EXTERNAL_STATE_FILE}"

  if [[ -n "${EXTERNAL_DHCP_IFACE}" ]] && ip link show "${EXTERNAL_DHCP_IFACE}" >/dev/null 2>&1; then
    # Disable promiscuous mode and remove from bridge
    ip link set "${EXTERNAL_DHCP_IFACE}" promisc off 2>/dev/null || true
    if [[ -n "${EXTERNAL_BR_NAME}" ]]; then
      ip link set "${EXTERNAL_DHCP_IFACE}" nomaster 2>/dev/null || true
    fi
  fi

  if [[ -n "${EXTERNAL_BR_NAME}" ]] && ip link show "${EXTERNAL_BR_NAME}" >/dev/null 2>&1; then
    ip link set "${EXTERNAL_BR_NAME}" down || true
    ip link del "${EXTERNAL_BR_NAME}" || true
    log "Bridge ${EXTERNAL_BR_NAME} deleted"
  fi

  rm -f "${EXTERNAL_STATE_FILE}"
  log "External DHCP mode teardown done"
  exit 0
fi

if netns_exists; then
  # Best-effort: kill anything still in the netns.
  for pid in $(ip netns pids "${NS_NAME}" 2>/dev/null || true); do
    if kill -0 "${pid}" 2>/dev/null; then
      log "Killing leftover netns pid=${pid}"
      kill "${pid}" 2>/dev/null || true
    fi
  done
  sleep 0.2
  for pid in $(ip netns pids "${NS_NAME}" 2>/dev/null || true); do
    if kill -0 "${pid}" 2>/dev/null; then
      kill -9 "${pid}" 2>/dev/null || true
    fi
  done

  ip netns del "${NS_NAME}" || true
  log "Deleted netns ${NS_NAME}"
else
  log "netns ${NS_NAME} not found (nothing to delete)"
fi

# If veth-host exists in the root netns, remove it.
if ip link show veth-host >/dev/null 2>&1; then
  log "Deleting leftover root veth-host"
  ip link del veth-host || true
fi

log "teardown_testnet.sh done"
