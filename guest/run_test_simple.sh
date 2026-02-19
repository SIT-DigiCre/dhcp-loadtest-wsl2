#!/usr/bin/env bash
# Simplified test script for external DHCP mode (no iperf3, no jq required)
set -euo pipefail

LEASES_PER_VM="${LEASES_PER_VM:-5}"
DHCLIENT_TIMEOUT_SEC="${DHCLIENT_TIMEOUT_SEC:-15}"
POWER_OFF="${POWER_OFF:-1}"

OUT_DIR="/var/log/dhcpbench"
mkdir -p "${OUT_DIR}"

DHCLIENT_LEASE_DIR="/var/lib/dhcp"
DHCLIENT_PID_DIR="/run"

log() {
  printf '%s %s\n' "$(date -Is)" "$*" | tee -a "${OUT_DIR}/run.log" >&2
}

detect_base_if() {
  if ip link show eth0 >/dev/null 2>&1; then
    echo "eth0"
    return
  fi
  while read -r ifname; do
    case "${ifname}" in
      lo|mv*|tap*|veth*|br*|docker*|virbr* ) continue ;;
    esac
    echo "${ifname%%@*}"
    return
  done < <(ip -o link show | awk -F': ' '{print $2}')
  echo "eth0"
}

now_ms() {
  date +%s%3N
}

BASE_IF="$(detect_base_if)"
log "Base interface: ${BASE_IF}"

BASE_MAC="$(ip link show "${BASE_IF}" | awk '/ether/ {print $2}')"
log "Base MAC: ${BASE_MAC}"

log "Requesting DHCP leases: ${LEASES_PER_VM}"

dhcp_results=""
for i in $(seq 1 "${LEASES_PER_VM}"); do
  if [[ ${i} -eq 1 ]]; then
    iface="${BASE_IF}"
  else
    iface="mv$((i - 1))"
    ip link add link "${BASE_IF}" name "${iface}" type macvlan mode bridge
    ip link set "${iface}" up
  fi

  mac="$(ip link show "${iface}" | awk '/ether/ {print $2}')"
  log "dhclient ${iface}: mac=${mac}"

  lease_file="${DHCLIENT_LEASE_DIR}/dhclient.${iface}.leases"
  pid_file="${DHCLIENT_PID_DIR}/dhclient.${iface}.pid"
  rm -f "${lease_file}" "${pid_file}"

  start_ms="$(now_ms)"
  if timeout "${DHCLIENT_TIMEOUT_SEC}" dhclient -4 -1 -v -lf "${lease_file}" -pf "${pid_file}" "${iface}" >/dev/null 2>&1; then
    end_ms="$(now_ms)"
    duration_ms=$((end_ms - start_ms))
    ip_addr="$(ip -4 addr show "${iface}" | awk '/inet / {print $2}' | cut -d/ -f1 | head -1)"
    log "dhclient ${iface}: rc=0 ok=true ip=${ip_addr} duration_ms=${duration_ms}"
    dhcp_results="${dhcp_results}    {\"iface\":\"${iface}\",\"ok\":true,\"ip\":\"${ip_addr}\",\"duration_ms\":${duration_ms}},"$'\n'
  else
    rc=$?
    end_ms="$(now_ms)"
    duration_ms=$((end_ms - start_ms))
    log "dhclient ${iface}: rc=${rc} ok=false duration_ms=${duration_ms}"
    dhcp_results="${dhcp_results}    {\"iface\":\"${iface}\",\"ok\":false,\"ip\":\"\",\"duration_ms\":${duration_ms}},"$'\n'
  fi
done

# Remove trailing comma and newline
dhcp_results="${dhcp_results%,*}"

# Build JSON manually (no jq required)
results_json="${OUT_DIR}/result.json"
cat >"${results_json}" <<EOF
{
  "base_if": "${BASE_IF}",
  "base_mac": "${BASE_MAC}",
  "leases_requested": ${LEASES_PER_VM},
  "dhcp": [
${dhcp_results}
  ],
  "iperf": "skipped_external_mode"
}
EOF

emit_marked_json() {
  echo "RESULT_JSON_BEGIN"
  cat "${results_json}"
  echo "RESULT_JSON_END"
}

# Emit to stdout (for serial capture via console) and best-effort to serial devices.
emit_marked_json
for dev in /dev/ttyS0 /dev/console; do
  if [[ -w "${dev}" ]]; then
    emit_marked_json >"${dev}" 2>/dev/null || true
  fi
done

log "Done. Result written: ${results_json}"

if [[ "${POWER_OFF}" == "1" ]]; then
  log "Powering off"
  poweroff || true
fi
