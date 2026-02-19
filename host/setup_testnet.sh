#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=common.sh
source "${SCRIPT_DIR}/common.sh"

require_root

if [[ "${EXTERNAL_DHCP_MODE}" == "1" ]]; then
  for cmd in ip; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
      log "ERROR: missing command: ${cmd}"
      log "Install (Ubuntu): sudo apt-get install -y iproute2"
      exit 2
    fi
  done
else
  for cmd in ip dnsmasq iperf3; do
    if ! command -v "${cmd}" >/dev/null 2>&1; then
      log "ERROR: missing command: ${cmd}"
      log "Install (Ubuntu): sudo apt-get install -y dnsmasq iperf3 iproute2"
      exit 2
    fi
  done
fi

TESTNET_ENABLE_NAT="${TESTNET_ENABLE_NAT:-1}"
NAT_STATE_FILE="${OUT_DIR}/nat.state"
NAT_VETH_HOST="veth-tn-host"
NAT_VETH_NS="veth-tn-ns"
NAT_HOST_CIDR="172.31.255.1/30"
NAT_NS_CIDR="172.31.255.2/30"
NAT_NS_GW="172.31.255.1"
NAT_NET_CIDR="172.31.255.0/30"

mkdir -p "${OUT_DIR}"
if [[ -n "${SUDO_USER:-}" ]]; then
  # Ensure the non-root user can write VM outputs later.
  sudo_user_group="$(id -gn "${SUDO_USER}" 2>/dev/null || true)"
  if [[ -n "${sudo_user_group}" ]]; then
    chown "${SUDO_USER}:${sudo_user_group}" "${OUT_DIR}" || true
  else
    chown "${SUDO_USER}" "${OUT_DIR}" || true
  fi
fi

if [[ "${EXTERNAL_DHCP_MODE}" == "1" ]]; then
  log "Setting up EXTERNAL DHCP mode: br=${EXTERNAL_BR_NAME} iface=${EXTERNAL_DHCP_IFACE}"
  log "WARNING: This will connect VMs to host network ${EXTERNAL_DHCP_IFACE}"
  log "WARNING: VMs will send DHCP requests to the network's existing DHCP server"
else
  log "Setting up testnet: ns=${NS_NAME} br=${BR_NAME} subnet=${SUBNET_CIDR}"
fi

if [[ "${TESTNET_ENABLE_NAT}" == "1" ]]; then
  if ! command -v iptables >/dev/null 2>&1; then
    log "ERROR: TESTNET_ENABLE_NAT=1 but iptables not found"
    log "Install (Ubuntu): sudo apt-get install -y iptables"
    log "Or re-run with: TESTNET_ENABLE_NAT=0 sudo ${SCRIPT_DIR}/setup_testnet.sh"
    exit 2
  fi
fi

if [[ "${EXTERNAL_DHCP_MODE}" == "1" ]]; then
  # External mode: create bridge on host and connect to physical interface
  if ip link show "${EXTERNAL_BR_NAME}" >/dev/null 2>&1; then
    log "ERROR: bridge ${EXTERNAL_BR_NAME} already exists. Run teardown first: sudo ${SCRIPT_DIR}/teardown_testnet.sh"
    exit 1
  fi

  # Verify host interface exists
  if ! ip link show "${EXTERNAL_DHCP_IFACE}" >/dev/null 2>&1; then
    log "ERROR: interface ${EXTERNAL_DHCP_IFACE} not found"
    log "Set EXTERNAL_DHCP_IFACE to your network interface (e.g., eth0, wlan0)"
    exit 2
  fi

  log "Creating bridge ${EXTERNAL_BR_NAME} for external DHCP mode"
  
  # Create bridge with optimal settings for L2 forwarding
  ip link add "${EXTERNAL_BR_NAME}" type bridge
  ip link set "${EXTERNAL_BR_NAME}" type bridge stp_state 0 forward_delay 0
  ip link set "${EXTERNAL_BR_NAME}" up
  
  # Add physical interface to bridge and enable promiscuous mode
  ip link set "${EXTERNAL_DHCP_IFACE}" master "${EXTERNAL_BR_NAME}"
  ip link set "${EXTERNAL_DHCP_IFACE}" promisc on
  ip link set "${EXTERNAL_DHCP_IFACE}" up
  
  log "Bridge ${EXTERNAL_BR_NAME} created, attached ${EXTERNAL_DHCP_IFACE} (promisc mode)"
  log "VMs will connect to this bridge and access host network"

  # Use user-specified iperf3 server IP if provided
  IPERF_SERVER_IP="${EXTERNAL_IPERF_SERVER}"
  if [[ -n "${IPERF_SERVER_IP}" ]]; then
    log "Using iperf3 server at ${IPERF_SERVER_IP}"
  else
    log "WARNING: EXTERNAL_IPERF_SERVER not set, VMs will skip iperf tests"
    log "Specify iperf3 server with: EXTERNAL_IPERF_SERVER=<ip>"
  fi

  # Save state for teardown
  {
    echo "EXTERNAL_BR_NAME=${EXTERNAL_BR_NAME}"
    echo "EXTERNAL_DHCP_IFACE=${EXTERNAL_DHCP_IFACE}"
    echo "IPERF_SERVER_IP=${IPERF_SERVER_IP}"
  } >"${EXTERNAL_STATE_FILE}"

  log "External DHCP mode setup complete (dnsmasq: none, iperf3: ${IPERF_SERVER_IP:-none})"
  exit 0
fi

if netns_exists; then
  log "ERROR: netns ${NS_NAME} already exists. Run teardown first: sudo ${SCRIPT_DIR}/teardown_testnet.sh"
  exit 1
fi

ip netns add "${NS_NAME}"

# Bridge inside netns
ip netns exec "${NS_NAME}" ip link add "${BR_NAME}" type bridge
ip netns exec "${NS_NAME}" ip addr add "${BR_IP_CIDR}" dev "${BR_NAME}"
ip netns exec "${NS_NAME}" ip link set "${BR_NAME}" up

# iperf3 server interface: veth pair inside netns.
# veth-host is attached to br0; veth-ns holds 10.10.0.2/22.
ip netns exec "${NS_NAME}" ip link add veth-host type veth peer name veth-ns
ip netns exec "${NS_NAME}" ip link set veth-host master "${BR_NAME}"
ip netns exec "${NS_NAME}" ip link set veth-host up
ip netns exec "${NS_NAME}" ip addr add "${IPERF_IP_CIDR}" dev veth-ns
ip netns exec "${NS_NAME}" ip link set veth-ns up

setup_nat() {
  local out_if old_ipf

  out_if="$(ip route show default | awk '/default/ {print $5; exit}')"
  if [[ -z "${out_if}" ]]; then
    log "ERROR: could not detect default route interface (for NAT)"
    return 1
  fi

  # Enable forwarding (root netns + test netns)
  old_ipf="$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null || echo 0)"
  echo 1 > /proc/sys/net/ipv4/ip_forward || true
  ip netns exec "${NS_NAME}" sh -c 'echo 1 > /proc/sys/net/ipv4/ip_forward' || true

  # Root <-> netns uplink veth
  ip link del "${NAT_VETH_HOST}" >/dev/null 2>&1 || true
  ip link add "${NAT_VETH_HOST}" type veth peer name "${NAT_VETH_NS}"
  ip link set "${NAT_VETH_NS}" netns "${NS_NAME}"
  ip addr add "${NAT_HOST_CIDR}" dev "${NAT_VETH_HOST}"
  ip link set "${NAT_VETH_HOST}" up

  ip netns exec "${NS_NAME}" ip addr add "${NAT_NS_CIDR}" dev "${NAT_VETH_NS}"
  ip netns exec "${NS_NAME}" ip link set "${NAT_VETH_NS}" up
  ip netns exec "${NS_NAME}" ip route replace default via "${NAT_NS_GW}" dev "${NAT_VETH_NS}"

  # Route guest subnet back to netns so conntrack can deliver replies
  ip route replace 10.10.0.0/22 via 172.31.255.2 dev "${NAT_VETH_HOST}"

  # NAT for guest subnet + netns uplink subnet (dnsmasq upstream queries)
  iptables -w -t nat -C POSTROUTING -s 10.10.0.0/22 -o "${out_if}" -j MASQUERADE 2>/dev/null \
    || iptables -w -t nat -A POSTROUTING -s 10.10.0.0/22 -o "${out_if}" -j MASQUERADE
  iptables -w -t nat -C POSTROUTING -s "${NAT_NET_CIDR}" -o "${out_if}" -j MASQUERADE 2>/dev/null \
    || iptables -w -t nat -A POSTROUTING -s "${NAT_NET_CIDR}" -o "${out_if}" -j MASQUERADE

  iptables -w -C FORWARD -i "${out_if}" -o "${NAT_VETH_HOST}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
    || iptables -w -A FORWARD -i "${out_if}" -o "${NAT_VETH_HOST}" -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT
  iptables -w -C FORWARD -i "${NAT_VETH_HOST}" -o "${out_if}" -j ACCEPT 2>/dev/null \
    || iptables -w -A FORWARD -i "${NAT_VETH_HOST}" -o "${out_if}" -j ACCEPT

  {
    echo "OUT_IF=${out_if}"
    echo "OLD_ROOT_IP_FORWARD=${old_ipf}"
  } >"${NAT_STATE_FILE}"

  log "NAT enabled: out_if=${out_if} uplink=${NAT_VETH_HOST}<->${NAT_VETH_NS}"
}

if [[ "${TESTNET_ENABLE_NAT}" == "1" ]]; then
  log "Configuring NAT uplink (TESTNET_ENABLE_NAT=1)"
  setup_nat
else
  log "NAT disabled (TESTNET_ENABLE_NAT=0)"
fi

# dnsmasq
DNSMASQ_LEASES="${OUT_DIR}/dnsmasq.leases"
DNSMASQ_LOG="${OUT_DIR}/dnsmasq.log"
DNSMASQ_PID="${OUT_DIR}/dnsmasq.pid"

rm -f "${DNSMASQ_PID}"
touch "${DNSMASQ_LOG}" "${DNSMASQ_LEASES}"

log "Starting dnsmasq (leasefile=${DNSMASQ_LEASES})"
ip netns exec "${NS_NAME}" dnsmasq \
  --interface="${BR_NAME}" \
  --bind-interfaces \
  --except-interface=lo \
  --user=root \
  --dhcp-authoritative \
  --dhcp-leasefile="${DNSMASQ_LEASES}" \
  --dhcp-lease-max=600 \
  --dhcp-range="${DHCP_RANGE_START}","${DHCP_RANGE_END}",255.255.252.0,12h \
  --dhcp-option=3,10.10.0.1 \
  --dhcp-option=6,10.10.0.1 \
  --log-dhcp \
  --log-facility="${DNSMASQ_LOG}" \
  --pid-file="${DNSMASQ_PID}"

# iperf3
IPERF_LOG="${OUT_DIR}/iperf3.log"
IPERF_PID="${OUT_DIR}/iperf3.pid"
rm -f "${IPERF_PID}"
touch "${IPERF_LOG}"

log "Starting iperf3 server (${IPERF_SERVER_IP})"
ip netns exec "${NS_NAME}" sh -c "
  nohup iperf3 -s -B ${IPERF_SERVER_IP} >>'${IPERF_LOG}' 2>&1 &
  echo \$! >'${IPERF_PID}'
"

log "setup_testnet.sh done"
