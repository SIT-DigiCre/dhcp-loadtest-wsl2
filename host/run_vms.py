#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import re
import os
import pwd
import shutil
import subprocess
import sys
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any


ROOT_DIR = Path(__file__).resolve().parents[1]
HOST_DIR = ROOT_DIR / "host"
GUEST_DIR = ROOT_DIR / "guest"
IMAGES_DIR = ROOT_DIR / "images"
OUT_DIR = ROOT_DIR / "out"

NS_NAME = "ns_testnet"
BR_NAME = "br0"
IPERF_SERVER = "10.10.0.2"
IPERF_TIME_SEC = 5

# External DHCP mode
EXTERNAL_DHCP_MODE = os.environ.get("EXTERNAL_DHCP_MODE", "0") == "1"
EXTERNAL_BR_NAME = "br-dhcptest"


def run(
    cmd: list[str], *, check: bool = True, capture: bool = False
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        cmd,
        check=check,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def sudo_prefix() -> list[str]:
    return [] if os.geteuid() == 0 else ["sudo"]


def sudo_ip(cmd: list[str]) -> list[str]:
    return sudo_prefix() + ["ip"] + cmd


def sudo_ip_netns_exec(cmd: list[str]) -> list[str]:
    return sudo_prefix() + ["ip", "netns", "exec", NS_NAME] + cmd


def current_user() -> str:
    return pwd.getpwuid(os.getuid()).pw_name


def can_open_kvm() -> bool:
    if not Path("/dev/kvm").exists():
        return False
    try:
        with open("/dev/kvm", "rb"):
            return True
    except PermissionError:
        return False
    except Exception:
        # If open fails for some other reason, treat as "maybe".
        return True


def kvm_device_present() -> bool:
    return Path("/dev/kvm").exists()


def which(cmd: str) -> str | None:
    return shutil.which(cmd)


def require_cmd(cmd: str, *, apt_hint: str | None = None) -> None:
    if which(cmd) is not None:
        return
    print(f"ERROR: missing command: {cmd}")
    if apt_hint:
        print(f"Install (Ubuntu): sudo apt-get install -y {apt_hint}")
    raise SystemExit(2)


def netns_exists(name: str) -> bool:
    cp = run(["ip", "netns", "list"], check=False, capture=True)
    if cp.returncode != 0:
        return False
    for line in (cp.stdout or "").splitlines():
        if not line.strip():
            continue
        if line.split()[0] == name:
            return True
    return False


def write_env(out_dir: Path) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    lines: list[str] = []
    lines.append(f"ts={time.strftime('%Y-%m-%dT%H:%M:%S%z')}")
    lines.append(f"python={sys.version.split()[0]}")
    lines.append(f"kvm_device={'yes' if Path('/dev/kvm').exists() else 'no'}")
    lines.append(f"kvm_access={'yes' if can_open_kvm() else 'no'}")
    try:
        cp = run(["bash", "-lc", "ls -l /dev/kvm"], check=False, capture=True)
        if cp.stdout:
            lines.append(f"kvm_ls={cp.stdout.strip()}")
    except Exception:
        pass
    try:
        cp = run(["bash", "-lc", "id -nG"], check=False, capture=True)
        if cp.stdout:
            lines.append(f"groups={cp.stdout.strip()}")
    except Exception:
        pass
    try:
        cp = run(
            ["bash", "-lc", "egrep -c '(vmx|svm)' /proc/cpuinfo"],
            check=False,
            capture=True,
        )
        if cp.stdout:
            lines.append(f"cpu_vt_flags_count={cp.stdout.strip()}")
    except Exception:
        pass
    (out_dir / "env.txt").write_text("\n".join(lines) + "\n", encoding="utf-8")


def archive_previous_vm_outputs(out_dir: Path) -> None:
    vm_dirs = sorted([p for p in out_dir.glob("vm*") if p.is_dir()])
    summary_files = [out_dir / "summary.md", out_dir / "summary.json"]
    if not vm_dirs and not any(p.exists() for p in summary_files):
        return

    ts = time.strftime("%Y%m%d_%H%M%S")
    archive_dir = out_dir / "archive" / ts
    archive_dir.mkdir(parents=True, exist_ok=True)

    for p in vm_dirs:
        shutil.move(str(p), str(archive_dir / p.name))
    for p in summary_files:
        if p.exists():
            shutil.move(str(p), str(archive_dir / p.name))


def render_user_data(
    *, leases_per_vm: int, iperf_samples: int, iperf_server: str
) -> str:
    # Always use full template with iperf support
    tpl = (GUEST_DIR / "user-data.tpl.yaml").read_text(encoding="utf-8")
    run_test = (GUEST_DIR / "run_test.sh").read_text(encoding="utf-8")
    
    # Indent run_test under YAML block scalar.
    indent = "      "
    run_test_indented = "\n".join(
        [indent + line.rstrip("\n") for line in run_test.splitlines()]
    )
    marker = indent + "{{RUN_TEST_SH}}"
    if marker not in tpl:
        raise RuntimeError("user-data template missing RUN_TEST_SH marker")
    s = tpl
    s = s.replace(marker, run_test_indented)
    s = s.replace("{{LEASES_PER_VM}}", str(leases_per_vm))
    s = s.replace("{{IPERF_SAMPLES}}", str(iperf_samples))
    s = s.replace("{{IPERF_SERVER}}", str(iperf_server))
    s = s.replace("{{IPERF_TIME_SEC}}", str(IPERF_TIME_SEC))
    return s


def create_seed_iso(vm_dir: Path, *, vm_name: str, user_data: str) -> None:
    user_data_path = vm_dir / "user-data.yaml"
    meta_data_path = vm_dir / "meta-data.yaml"
    seed_iso_path = vm_dir / "seed.iso"

    user_data_path.write_text(user_data, encoding="utf-8")
    meta_data_path.write_text(
        "\n".join(
            [
                f"instance-id: {vm_name}",
                f"local-hostname: {vm_name}",
                "",
            ]
        ),
        encoding="utf-8",
    )

    run(
        [
            "cloud-localds",
            "-v",
            str(seed_iso_path),
            str(user_data_path),
            str(meta_data_path),
        ]
    )


def create_overlay(vm_dir: Path, base_image: Path) -> Path:
    overlay = vm_dir / "overlay.qcow2"
    if overlay.exists():
        overlay.unlink()
    run(
        [
            "qemu-img",
            "create",
            "-f",
            "qcow2",
            "-F",
            "qcow2",
            "-b",
            str(base_image),
            str(overlay),
        ]
    )
    return overlay


def ensure_tap(tap: str) -> None:
    """Create tap interface and attach to bridge.
    
    In external DHCP mode, create tap on host and attach to br-dhcptest.
    In normal mode, create tap in netns and attach to br0.
    """
    if EXTERNAL_DHCP_MODE:
        # External mode: create tap on host
        br_name = EXTERNAL_BR_NAME
        run(sudo_ip(["link", "del", tap]), check=False, capture=True)
        run(sudo_ip(["tuntap", "add", "dev", tap, "mode", "tap", "user", current_user()]))
        run(sudo_ip(["link", "set", tap, "master", br_name]))
        run(sudo_ip(["link", "set", tap, "up"]))
    else:
        # Normal mode: create tap in netns
        br_name = BR_NAME
        run(sudo_ip_netns_exec(["ip", "link", "del", tap]), check=False, capture=True)
        run(
            sudo_ip_netns_exec(
                ["ip", "tuntap", "add", "dev", tap, "mode", "tap", "user", current_user()]
            )
        )
        run(sudo_ip_netns_exec(["ip", "link", "set", tap, "master", br_name]))
        run(sudo_ip_netns_exec(["ip", "link", "set", tap, "up"]))


def delete_tap(tap: str) -> None:
    """Delete tap interface (from host or netns depending on mode)."""
    if EXTERNAL_DHCP_MODE:
        run(sudo_ip(["link", "del", tap]), check=False)
    else:
        run(sudo_ip_netns_exec(["ip", "link", "del", tap]), check=False)


def qemu_accel() -> str:
    return "kvm" if kvm_device_present() else "tcg"


def should_run_qemu_as_root(accel: str) -> bool:
    if os.geteuid() == 0:
        return False
    if accel != "kvm":
        return False
    # If /dev/kvm exists but current user cannot open it, run qemu as root.
    return kvm_device_present() and (not can_open_kvm())


def qemu_command(
    *,
    vm_dir: Path,
    vm_name: str,
    tap: str,
    overlay: Path,
    seed_iso: Path,
    accel: str,
    mac: str,
) -> list[str]:
    serial_log = vm_dir / "serial.log"
    pidfile = vm_dir / "qemu.pid"

    cmd: list[str] = [
        "qemu-system-x86_64",
        "-m",
        "512",
        "-smp",
        "1",
        "-name",
        vm_name,
        "-accel",
        accel,
        "-display",
        "none",
        "-drive",
        f"file={overlay},if=virtio,cache=writeback",
        "-drive",
        f"file={seed_iso},if=virtio,media=cdrom,readonly=on",
        "-netdev",
        f"tap,id=net0,ifname={tap},script=no,downscript=no",
        "-device",
        f"virtio-net-pci,netdev=net0,mac={mac}",
        "-serial",
        f"file:{serial_log}",
        "-pidfile",
        str(pidfile),
        "-daemonize",
    ]
    return cmd


def vm_mac(vm_index: int) -> str:
    # Deterministic per-VM MAC to avoid L2 conflicts on the bridge.
    # QEMU's locally administered OUI is 52:54:00.
    if not (1 <= vm_index <= 254):
        raise ValueError(f"vm_index out of range: {vm_index}")
    return f"52:54:00:10:10:{vm_index:02x}"


@dataclass
class VmState:
    name: str
    dir: Path
    tap: str
    pidfile: Path
    serial_log: Path
    result_path: Path
    started_ts: float
    kill_with_sudo: bool
    done: bool = False
    failed: bool = False
    fail_reason: str | None = None


def read_pid(pidfile: Path) -> int | None:
    try:
        s = pidfile.read_text(encoding="utf-8").strip()
        if not s:
            return None
        return int(s)
    except Exception:
        return None


def pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def kill_pid(pid: int) -> None:
    try:
        os.kill(pid, 15)
    except Exception:
        return


def kill_pid_hard(pid: int) -> None:
    try:
        os.kill(pid, 9)
    except Exception:
        return


def kill_pid_sudo(pid: int, sig: str) -> None:
    # Best-effort; ignore failures.
    run(sudo_prefix() + ["kill", sig, str(pid)], check=False)


def looks_like_kvm_error(msg: str) -> bool:
    m = (msg or "").lower()
    if "kvm" not in m:
        return False
    keywords = [
        "failed to initialize kvm",
        "could not access kvm",
        "kvm acceleration not supported",
        "permission denied",
        "no such file or directory",
    ]
    return any(k in m for k in keywords)


def extract_result_from_serial(serial_path: Path) -> dict[str, Any] | None:
    if not serial_path.exists():
        return None
    text = serial_path.read_text(encoding="utf-8", errors="replace")

    ansi_csi = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
    ansi_single = re.compile(r"\x1b[@-Z\\-_]")
    run_test_prefix = re.compile(r"^\[[^\]]+\]\s+run_test\.sh\[\d+\]:\s*")

    def strip_ansi(s: str) -> str:
        # Remove common ANSI sequences seen in serial logs.
        s = ansi_csi.sub("", s)
        s = ansi_single.sub("", s)
        return s

    def extract_from_lines(
        lines: list[str], *, strip_run_test: bool
    ) -> dict[str, Any] | None:
        norm: list[str] = []
        for line in lines:
            l = strip_ansi(line.rstrip("\r\n"))
            if strip_run_test:
                l = run_test_prefix.sub("", l)
            norm.append(l)

        # Collect candidate segments between markers. Use a stack to handle duplicates.
        begins: list[int] = []
        segments: list[list[str]] = []
        for i, l in enumerate(norm):
            if l.strip() == "RESULT_JSON_BEGIN":
                begins.append(i)
                continue
            if l.strip() == "RESULT_JSON_END" and begins:
                start = begins.pop()
                segments.append(norm[start + 1 : i])

        decoder = json.JSONDecoder()

        def try_parse(seg_lines: list[str]) -> dict[str, Any] | None:
            # If we didn't strip prefixes, drop obvious kernel/syslog-prefixed lines.
            cleaned_lines: list[str] = []
            for sl in seg_lines:
                if not strip_run_test and (sl.startswith("[") or sl.startswith("<")):
                    continue
                cleaned_lines.append(sl)

            blob = "\n".join(cleaned_lines).strip()
            if not blob:
                return None
            brace = blob.find("{")
            if brace < 0:
                return None
            try:
                obj, _idx = decoder.raw_decode(blob[brace:])
            except Exception:
                return None
            if isinstance(obj, dict):
                return obj
            return None

        # Try latest segments first.
        for seg in reversed(segments):
            obj = try_parse(seg)
            if obj is not None:
                return obj
        return None

    lines = text.splitlines()

    # Prefer the raw marker block we write directly to tty (no prefix stripping).
    obj = extract_from_lines(lines, strip_run_test=False)
    if obj is not None:
        return obj

    # Fallback: strip run_test.sh prefix and retry.
    return extract_from_lines(lines, strip_run_test=True)


def write_fail(vm: VmState, reason: str) -> None:
    vm.failed = True
    vm.fail_reason = reason
    one_line = " ".join((reason or "").splitlines()).strip()
    (vm.dir / "fail.txt").write_text(one_line + "\n", encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Boot Debian VMs and collect DHCP/iperf results"
    )
    ap.add_argument("--count", type=int, default=10)
    ap.add_argument("--leases-per-vm", type=int, default=30)
    ap.add_argument("--iperf-samples", type=int, default=5)
    ap.add_argument("--timeout-sec", type=int, default=600)
    ap.add_argument("--clean", action="store_true")
    ap.add_argument("--collect", action="store_true")
    ap.add_argument("--fallback-netns", action="store_true")
    args = ap.parse_args()

    OUT_DIR.mkdir(parents=True, exist_ok=True)
    write_env(OUT_DIR)

    if os.geteuid() != 0:
        require_cmd("sudo", apt_hint="sudo")
    require_cmd("ip", apt_hint="iproute2")
    require_cmd("qemu-system-x86_64", apt_hint="qemu-system-x86")
    require_cmd("qemu-img", apt_hint="qemu-utils")
    require_cmd("cloud-localds", apt_hint="cloud-image-utils")

    if EXTERNAL_DHCP_MODE:
        # External mode: check for host bridge
        cp = run(
            sudo_ip(["link", "show", EXTERNAL_BR_NAME]), check=False, capture=True
        )
        if cp.returncode != 0:
            print(f"ERROR: bridge not found on host: {EXTERNAL_BR_NAME}")
            print("Run setup first:")
            print(f"  sudo env EXTERNAL_DHCP_MODE=1 EXTERNAL_DHCP_IFACE=<iface> {HOST_DIR / 'setup_testnet.sh'}")
            return 2
        print(f"External DHCP mode: using host bridge {EXTERNAL_BR_NAME}")
        
        # Read iperf server IP from state file
        external_state_file = OUT_DIR / "external_dhcp.state"
        iperf_server_ip = IPERF_SERVER  # default
        if external_state_file.exists():
            state_content = external_state_file.read_text(encoding="utf-8")
            for line in state_content.splitlines():
                if line.startswith("IPERF_SERVER_IP="):
                    discovered_ip = line.split("=", 1)[1].strip()
                    if discovered_ip:
                        iperf_server_ip = discovered_ip
                        print(f"Using discovered iperf3 server: {iperf_server_ip}")
                    else:
                        print("WARNING: iperf3 server not found, VMs will skip iperf tests")
                    break
        else:
            print(f"WARNING: state file not found: {external_state_file}")
    else:
        # Normal mode: use default internal iperf server
        iperf_server_ip = IPERF_SERVER
        # Normal mode: check for netns and bridge inside it
        if not netns_exists(NS_NAME):
            print(f"ERROR: netns not found: {NS_NAME}")
            print("Run setup first:")
            print(f"  sudo {HOST_DIR / 'setup_testnet.sh'}")
            return 2

        # Verify bridge exists inside the netns.
        cp = run(
            sudo_ip_netns_exec(["ip", "link", "show", BR_NAME]), check=False, capture=True
        )
        if cp.returncode != 0:
            print(f"ERROR: bridge not found in netns: {BR_NAME}")
            print("Run setup first:")
            print(f"  sudo {HOST_DIR / 'setup_testnet.sh'}")
            return 2

        dns_pid = OUT_DIR / "dnsmasq.pid"
        iperf_pid = OUT_DIR / "iperf3.pid"
        if not dns_pid.exists():
            print(f"WARNING: {dns_pid} not found (did you run setup_testnet.sh?)")
        if not iperf_pid.exists():
            print(f"WARNING: {iperf_pid} not found (did you run setup_testnet.sh?)")

    if args.clean:
        # Only clean VM outputs/summaries. Keep dnsmasq/iperf logs/pids.
        for p in OUT_DIR.glob("vm*"):
            if p.is_dir():
                shutil.rmtree(p)
        for p in [OUT_DIR / "summary.md", OUT_DIR / "summary.json"]:
            if p.exists():
                p.unlink()
    else:
        archive_previous_vm_outputs(OUT_DIR)

    base_image = IMAGES_DIR / "debian-base.qcow2"
    if not base_image.exists():
        print(f"ERROR: missing base image: {base_image}")
        print("Place Debian genericcloud qcow2 at that path.")
        return 2

    accel = qemu_accel()
    if accel != "kvm":
        print(
            "WARNING: /dev/kvm is not available or not accessible; QEMU will use TCG."
        )
        if args.fallback_netns:
            total_clients = args.count * args.leases_per_vm
            print(f"Running Plan B (netns clients): {total_clients} clients")
            run(
                [
                    sys.executable,
                    str(HOST_DIR / "run_netns_clients.py"),
                    "--clients",
                    str(total_clients),
                    "--timeout-sec",
                    str(min(args.timeout_sec, 300)),
                ]
            )
            return 0
        if args.count > 2:
            print(f"WARNING: shrinking VM count {args.count} -> 2 for TCG")
            args.count = 2
        print("Tip: use --fallback-netns to run Plan B automatically.")
    else:
        if not can_open_kvm() and os.geteuid() != 0:
            print("NOTE: /dev/kvm exists but current user cannot open it.")
            print("      run_vms.py will start qemu as root to use KVM.")
            print("      (Alternative: sudo usermod -aG kvm $USER && newgrp kvm)")

    user_data = render_user_data(
        leases_per_vm=args.leases_per_vm,
        iperf_samples=args.iperf_samples,
        iperf_server=iperf_server_ip,
    )

    vms: list[VmState] = []
    qemu_as_root = (os.geteuid() == 0) or should_run_qemu_as_root(accel)
    count_to_run = args.count

    idx = 1
    while idx <= count_to_run:
        vm_name = f"vm{idx:02d}"
        vm_dir = OUT_DIR / vm_name
        vm_dir.mkdir(parents=True, exist_ok=True)

        # Cleanup previous markers
        for p in [
            vm_dir / "fail.txt",
            vm_dir / "result.json",
            vm_dir / "serial.log",
            vm_dir / "qemu.pid",
            vm_dir / "qemu.cmd",
            vm_dir / "qemu.err.txt",
            vm_dir / "qemu.err.kvm.txt",
        ]:
            if p.exists():
                p.unlink()

        overlay = create_overlay(vm_dir, base_image)
        create_seed_iso(vm_dir, vm_name=vm_name, user_data=user_data)

        tap = f"tap-{vm_name}"
        ensure_tap(tap)

        # Pre-create files as the invoking user so they remain readable even if qemu runs as root.
        (vm_dir / "serial.log").write_text("", encoding="utf-8")
        (vm_dir / "qemu.pid").write_text("", encoding="utf-8")

        def build_qemu_full(qcmd: list[str]) -> list[str]:
            if EXTERNAL_DHCP_MODE:
                # External mode: run QEMU on host (no netns)
                if qemu_as_root:
                    return sudo_prefix() + qcmd
                return qcmd
            else:
                # Normal mode: run QEMU inside netns
                if qemu_as_root:
                    return sudo_prefix() + ["ip", "netns", "exec", NS_NAME] + qcmd
                return (
                    sudo_prefix()
                    + ["ip", "netns", "exec", NS_NAME, "sudo", "-u", current_user()]
                    + qcmd
                )

        start_ok = False
        start_err: str | None = None

        mac = vm_mac(idx)
        cmd = qemu_command(
            vm_dir=vm_dir,
            vm_name=vm_name,
            tap=tap,
            overlay=overlay,
            seed_iso=vm_dir / "seed.iso",
            accel=accel,
            mac=mac,
        )
        (vm_dir / "qemu.cmd").write_text(" ".join(cmd) + "\n", encoding="utf-8")
        qemu_full = build_qemu_full(cmd)
        print(" ".join(qemu_full))
        cp = run(qemu_full, check=False, capture=True)
        if cp.returncode == 0:
            start_ok = True
        else:
            err = (
                (cp.stderr or "").strip() or (cp.stdout or "").strip() or "qemu failed"
            )
            if accel == "kvm" and looks_like_kvm_error(err):
                (vm_dir / "qemu.err.kvm.txt").write_text(err + "\n", encoding="utf-8")
                print("WARNING: qemu KVM start failed; falling back to TCG")
                accel = "tcg"
                if count_to_run > 2:
                    print(f"WARNING: shrinking VM count {count_to_run} -> 2 for TCG")
                    count_to_run = 2
                qemu_as_root = os.geteuid() == 0

                cmd = qemu_command(
                    vm_dir=vm_dir,
                    vm_name=vm_name,
                    tap=tap,
                    overlay=overlay,
                    seed_iso=vm_dir / "seed.iso",
                    accel=accel,
                    mac=mac,
                )
                (vm_dir / "qemu.cmd").write_text(" ".join(cmd) + "\n", encoding="utf-8")
                qemu_full = build_qemu_full(cmd)
                print(" ".join(qemu_full))
                cp2 = run(qemu_full, check=False, capture=True)
                if cp2.returncode == 0:
                    start_ok = True
                else:
                    err2 = (
                        (cp2.stderr or "").strip()
                        or (cp2.stdout or "").strip()
                        or "qemu failed"
                    )
                    start_err = "KVM:\n" + err + "\n\nTCG:\n" + err2
            else:
                start_err = err

        if not start_ok:
            # Cleanup tap so retries work.
            delete_tap(tap)
            if start_err is None:
                start_err = "qemu failed"
            (vm_dir / "qemu.err.txt").write_text(start_err + "\n", encoding="utf-8")
            write_fail(
                vm=VmState(
                    name=vm_name,
                    dir=vm_dir,
                    tap=tap,
                    pidfile=vm_dir / "qemu.pid",
                    serial_log=vm_dir / "serial.log",
                    result_path=vm_dir / "result.json",
                    started_ts=time.time(),
                    kill_with_sudo=qemu_as_root,
                ),
                reason=f"qemu start failed: {start_err}",
            )
        else:
            vms.append(
                VmState(
                    name=vm_name,
                    dir=vm_dir,
                    tap=tap,
                    pidfile=vm_dir / "qemu.pid",
                    serial_log=vm_dir / "serial.log",
                    result_path=vm_dir / "result.json",
                    started_ts=time.time(),
                    kill_with_sudo=qemu_as_root,
                )
            )

        idx += 1

    deadline = time.time() + args.timeout_sec
    pending = set(v.name for v in vms)

    if pending:
        print(f"Started {len(vms)} VM(s). Waiting for RESULT_JSON...")
        print("Pending: " + ", ".join(sorted(pending)))

    last_progress = time.time()
    progress_interval = 15.0

    while pending and time.time() < deadline:
        for vm in vms:
            if vm.name not in pending:
                continue

            obj = extract_result_from_serial(vm.serial_log)
            if obj is not None:
                vm.result_path.write_text(
                    json.dumps(obj, indent=2, sort_keys=True) + "\n", encoding="utf-8"
                )
                vm.done = True
                pending.remove(vm.name)
                print(f"{vm.name}: captured result.json")
                continue

            pid = read_pid(vm.pidfile)
            if pid is not None and not pid_alive(pid):
                write_fail(vm, "qemu exited before RESULT_JSON markers")
                pending.remove(vm.name)
                continue

        time.sleep(1.0)

        now = time.time()
        if pending and (now - last_progress) >= progress_interval:
            elapsed = int(now - (deadline - args.timeout_sec))
            print(f"Waiting... elapsed={elapsed}s pending={','.join(sorted(pending))}")
            last_progress = now

    # Handle timeouts
    for vm in vms:
        if vm.done or vm.failed:
            continue
        if vm.name in pending:
            pid = read_pid(vm.pidfile)
            if pid is not None and pid_alive(pid):
                if vm.kill_with_sudo and os.geteuid() != 0:
                    kill_pid_sudo(pid, "-TERM")
                else:
                    kill_pid(pid)
                time.sleep(0.2)
                if pid_alive(pid):
                    if vm.kill_with_sudo and os.geteuid() != 0:
                        kill_pid_sudo(pid, "-KILL")
                    else:
                        kill_pid_hard(pid)
            write_fail(vm, f"timeout after {args.timeout_sec} sec")
            pending.discard(vm.name)

    # Cleanup taps
    for vm in vms:
        delete_tap(vm.tap)

    if args.collect:
        run(
            [
                sys.executable,
                str(HOST_DIR / "collect_results.py"),
                "--out",
                str(OUT_DIR),
            ]
        )
    else:
        # Always generate summary for convenience
        run(
            [
                sys.executable,
                str(HOST_DIR / "collect_results.py"),
                "--out",
                str(OUT_DIR),
            ]
        )

    print(f"Wrote: {OUT_DIR / 'summary.md'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
