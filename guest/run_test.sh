#!/usr/bin/env bash
set -euo pipefail

LEASES_PER_VM="${LEASES_PER_VM:-30}"
IPERF_SAMPLES="${IPERF_SAMPLES:-5}"
IPERF_SERVER="${IPERF_SERVER:-10.10.0.2}"
IPERF_TIME_SEC="${IPERF_TIME_SEC:-5}"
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

  # Pick first non-loopback, non-virtual-ish interface.
  # NOTE: Avoid pipe-to-while here because it runs in a subshell in bash,
  # causing the function to continue and potentially echo multiple lines.
  while read -r ifname; do
    case "${ifname}" in
      lo|mv*|tap*|veth*|br*|docker*|virbr* ) continue ;;
    esac
    # Strip possible "@" suffix like "eth0@if5".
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

IPERF_HAS_BIND_DEV=0
if iperf3 --help 2>&1 | grep -q -- '--bind-dev'; then
  IPERF_HAS_BIND_DEV=1
fi

# Ensure base interface is up.
ip link set "${BASE_IF}" up || true

results_json="${OUT_DIR}/result.json"
tmp_json="${OUT_DIR}/result.tmp.json"

dhcp_entries="[]"

mac_for_if() {
  cat "/sys/class/net/$1/address" 2>/dev/null || echo ""
}

ip_for_if() {
  ip -j addr show "$1" 2>/dev/null | jq -r '.[0].addr_info[]? | select(.family=="inet") | .local' | head -n1 || true
}

create_macvlans() {
  local i
  for ((i=0; i<LEASES_PER_VM; i++)); do
    local mv="mv${i}"
    if ip link show "${mv}" >/dev/null 2>&1; then
      continue
    fi
    ip link add link "${BASE_IF}" "${mv}" type macvlan mode bridge
    ip link set "${mv}" up
  done
}

dhcp_one() {
  local ifname="$1"
  local start end dur_ms

  start="$(now_ms)"

  # dhclient per-interface state files to avoid lock contention.
  # Use paths that dhclient's AppArmor profile allows on Debian.
  local lf pf of
  lf="${DHCLIENT_LEASE_DIR}/dhclient-${ifname}.leases"
  pf="${DHCLIENT_PID_DIR}/dhclient-${ifname}.pid"
  of="${OUT_DIR}/dhclient-${ifname}.out"

  set +e
  timeout "${DHCLIENT_TIMEOUT_SEC}" dhclient -v -1 -pf "${pf}" -lf "${lf}" "${ifname}" >"${of}" 2>&1
  rc=$?
  set -e

  end="$(now_ms)"
  dur_ms=$((end - start))

  local mac ip
  mac="$(mac_for_if "${ifname}")"
  ip="$(ip_for_if "${ifname}")"

  local tail_txt
  tail_txt=""
  if [[ -s "${of}" ]]; then
    tail_txt="$(tail -n 3 "${of}" | tr -d '\r' | sed -e 's/[[:cntrl:]]/ /g' | sed -e 's/[[:space:]]\+$//' || true)"
  fi

  local ok
  ok=false
  if [[ "${rc}" -eq 0 ]] && [[ -n "${ip}" ]]; then
    ok=true
  fi

  log "dhclient ${ifname}: rc=${rc} ok=${ok} ip=${ip}"

  jq -n \
    --arg ifname "${ifname}" \
    --arg mac "${mac}" \
    --arg ip "${ip}" \
    --argjson ok "${ok}" \
    --argjson dur_ms "${dur_ms}" \
    --argjson rc "${rc}" \
    --arg dhclient_tail "${tail_txt}" \
    '{ifname:$ifname, mac:$mac, ip:$ip, ok:$ok, dhcp_ms:$dur_ms, rc:$rc, dhclient_tail:$dhclient_tail}'
}

run_iperf_one() {
  local ifname="$1"
  local tag="$2"
  local out_file="${OUT_DIR}/iperf3-${tag}.json"

  local bind_ip
  bind_ip="$(ip_for_if "${ifname}")"
  if [[ -z "${bind_ip}" ]]; then
    jq -n --arg ifname "${ifname}" --arg tag "${tag}" --argjson ok false '{ifname:$ifname, tag:$tag, ok:$ok, reason:"no_ip"}'
    return
  fi

  set +e
  if [[ "${IPERF_HAS_BIND_DEV}" == "1" ]]; then
    iperf3 -c "${IPERF_SERVER}" -t "${IPERF_TIME_SEC}" -P 1 -J --bind-dev "${ifname}" >"${out_file}" 2>"${OUT_DIR}/iperf3-${tag}.err"
  else
    iperf3 -c "${IPERF_SERVER}" -t "${IPERF_TIME_SEC}" -P 1 -J -B "${bind_ip}" >"${out_file}" 2>"${OUT_DIR}/iperf3-${tag}.err"
  fi
  rc=$?
  set -e

  if [[ "${rc}" -ne 0 ]]; then
    jq -n --arg ifname "${ifname}" --arg tag "${tag}" --arg bind_ip "${bind_ip}" --argjson ok false --argjson rc "${rc}" '{ifname:$ifname, tag:$tag, bind_ip:$bind_ip, ok:$ok, rc:$rc}'
    return
  fi

  local bps
  bps="$(jq -r '.end.sum_received.bits_per_second // .end.sum_sent.bits_per_second // .end.sum.bits_per_second // .end.streams[0].receiver.bits_per_second // .end.streams[0].sender.bits_per_second // empty' "${out_file}" 2>/dev/null || true)"

  if [[ -z "${bps}" ]]; then
    # Some iperf3 builds can emit non-JSON noise to stdout even with -J.
    # Retry by extracting from the first '{'.
    cleaned="$(awk 'BEGIN{found=0} { if(!found){ i=index($0,"{"); if(i>0){ found=1; print substr($0,i); } } else { print } }' "${out_file}" 2>/dev/null || true)"
    if [[ -n "${cleaned}" ]]; then
      bps="$(jq -r '.end.sum_received.bits_per_second // .end.sum_sent.bits_per_second // .end.sum.bits_per_second // .end.streams[0].receiver.bits_per_second // .end.streams[0].sender.bits_per_second // empty' <<<"${cleaned}" 2>/dev/null || true)"
    fi
  fi

  if [[ -z "${bps}" ]]; then
    local out_bytes err_tail
    out_bytes=0
    if [[ -f "${out_file}" ]]; then
      out_bytes="$(wc -c <"${out_file}" 2>/dev/null || echo 0)"
    fi
    err_tail=""
    if [[ -s "${OUT_DIR}/iperf3-${tag}.err" ]]; then
      err_tail="$(tail -n 3 "${OUT_DIR}/iperf3-${tag}.err" | tr -d '\r' | sed -e 's/[[:cntrl:]]/ /g' | sed -e 's/[[:space:]]\+$//' || true)"
    fi
    jq -n \
      --arg ifname "${ifname}" \
      --arg tag "${tag}" \
      --arg bind_ip "${bind_ip}" \
      --argjson ok false \
      --argjson rc "${rc}" \
      --argjson out_bytes "${out_bytes}" \
      --arg err_tail "${err_tail}" \
      '{ifname:$ifname, tag:$tag, bind_ip:$bind_ip, ok:$ok, rc:$rc, reason:"no_bps", out_bytes:$out_bytes, err_tail:$err_tail}'
    return
  fi
  jq -n --arg ifname "${ifname}" --arg tag "${tag}" --arg bind_ip "${bind_ip}" --argjson ok true --argjson rc "${rc}" --argjson bps "${bps}" '{ifname:$ifname, tag:$tag, bind_ip:$bind_ip, ok:$ok, rc:$rc, bits_per_second:$bps}'
}

create_macvlans

log "Requesting DHCP leases: ${LEASES_PER_VM}"

dhcp_list="[]"
for ((i=0; i<LEASES_PER_VM; i++)); do
  mv="mv${i}"
  entry="$(dhcp_one "${mv}")"
  dhcp_list="$(jq -c --argjson e "${entry}" '. + [$e]' <<<"${dhcp_list}")"
done

log "Running iperf3 on base interface (${BASE_IF})"
iperf_list="[]"
iperf_entry="$(run_iperf_one "${BASE_IF}" "base")"
iperf_list="$(jq -c --argjson e "${iperf_entry}" '. + [$e]' <<<"${iperf_list}")"

samples=$((IPERF_SAMPLES))
if (( samples > LEASES_PER_VM )); then
  samples="${LEASES_PER_VM}"
fi

if (( samples > 0 )); then
  log "Running iperf3 on ${samples} macvlan interfaces"
fi

for ((i=0; i<samples; i++)); do
  mv="mv${i}"
  iperf_entry="$(run_iperf_one "${mv}" "${mv}")"
  iperf_list="$(jq -c --argjson e "${iperf_entry}" '. + [$e]' <<<"${iperf_list}")"
done

base_ip="$(ip_for_if "${BASE_IF}")"
base_mac="$(mac_for_if "${BASE_IF}")"

jq -n \
  --arg base_if "${BASE_IF}" \
  --arg base_ip "${base_ip}" \
  --arg base_mac "${base_mac}" \
  --arg server_ip "${IPERF_SERVER}" \
  --argjson leases_requested "${LEASES_PER_VM}" \
  --argjson iperf_samples "${IPERF_SAMPLES}" \
  --argjson dhcp "${dhcp_list}" \
  --argjson iperf "${iperf_list}" \
  '{
    schema: 1,
    ts: (now | todateiso8601),
    base_if: $base_if,
    base_ip: $base_ip,
    base_mac: $base_mac,
    iperf_server: $server_ip,
    leases_requested: $leases_requested,
    iperf_samples: $iperf_samples,
    dhcp: $dhcp,
    iperf: $iperf
  }' >"${tmp_json}"

mv "${tmp_json}" "${results_json}"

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
