#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any


ROOT_DIR = Path(__file__).resolve().parents[1]
OUT_DIR = ROOT_DIR / "out"
NS_NAME = "ns_testnet"
BR_NAME = "br0"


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


def sudo_ip_netns_exec(cmd: list[str]) -> list[str]:
    return sudo_prefix() + ["ip", "netns", "exec", NS_NAME] + cmd


def ensure_outdir(path: Path, *, clean: bool) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    if clean and path.exists():
        shutil.rmtree(path)
    path.mkdir(parents=True, exist_ok=True)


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


@dataclass
class ClientResult:
    ifname: str
    ok: bool
    dhcp_ms: int
    ip: str | None
    mac: str | None
    rc: int


def dhclient_one(ifname: str, state_dir: Path, timeout: int) -> ClientResult:
    lf = state_dir / f"dhclient-{ifname}.leases"
    pf = state_dir / f"dhclient-{ifname}.pid"

    start = time.time()
    cp = run(
        sudo_ip_netns_exec(
            [
                "timeout",
                str(timeout),
                "dhclient",
                "-v",
                "-1",
                "-pf",
                str(pf),
                "-lf",
                str(lf),
                ifname,
            ]
        ),
        check=False,
        capture=True,
    )
    end = time.time()

    dhcp_ms = int((end - start) * 1000)

    ip = None
    mac = None
    try:
        cp2 = run(
            sudo_ip_netns_exec(["cat", f"/sys/class/net/{ifname}/address"]),
            check=False,
            capture=True,
        )
        if cp2.returncode == 0:
            mac = cp2.stdout.strip() or None
    except Exception:
        pass
    try:
        cp3 = run(
            sudo_ip_netns_exec(["ip", "-j", "addr", "show", ifname]),
            check=False,
            capture=True,
        )
        if cp3.returncode == 0:
            obj = json.loads(cp3.stdout)
            for addr in obj[0].get("addr_info") or []:
                if addr.get("family") == "inet":
                    ip = addr.get("local")
                    break
    except Exception:
        pass

    ok = (cp.returncode == 0) and (ip is not None)
    return ClientResult(
        ifname=ifname, ok=ok, dhcp_ms=dhcp_ms, ip=ip, mac=mac, rc=cp.returncode
    )


def main() -> int:
    ap = argparse.ArgumentParser(
        description="Plan B: generate many DHCP clients inside netns"
    )
    ap.add_argument("--clients", type=int, default=300)
    ap.add_argument("--timeout-sec", type=int, default=300)
    ap.add_argument("--dhclient-timeout", type=int, default=15)
    ap.add_argument("--clean", action="store_true")
    args = ap.parse_args()

    require_cmd("ip", apt_hint="iproute2")
    require_cmd("timeout", apt_hint="coreutils")
    require_cmd("dhclient", apt_hint="isc-dhcp-client")

    if not netns_exists(NS_NAME):
        print(f"ERROR: netns not found: {NS_NAME}")
        print("Run setup first:")
        print(f"  sudo {ROOT_DIR / 'host' / 'setup_testnet.sh'}")
        return 2

    out_dir = OUT_DIR / "nsclients"
    ensure_outdir(out_dir, clean=args.clean)

    result_path = out_dir / "result.json"
    summary_path = out_dir / "summary.md"

    # Create veth pairs inside netns, with one end on the bridge.
    # Name limit is 15 chars.
    created: list[tuple[str, str]] = []
    for i in range(args.clients):
        a = f"vethc{i:03d}"
        b = f"vethc{i:03d}b"
        # Best-effort cleanup if exists
        run(sudo_ip_netns_exec(["ip", "link", "del", a]), check=False)
        run(sudo_ip_netns_exec(["ip", "link", "del", b]), check=False)

        run(
            sudo_ip_netns_exec(
                ["ip", "link", "add", a, "type", "veth", "peer", "name", b]
            )
        )
        run(sudo_ip_netns_exec(["ip", "link", "set", b, "master", BR_NAME]))
        run(sudo_ip_netns_exec(["ip", "link", "set", a, "up"]))
        run(sudo_ip_netns_exec(["ip", "link", "set", b, "up"]))
        created.append((a, b))

    state_dir = out_dir / "state"
    state_dir.mkdir(parents=True, exist_ok=True)

    # Sequential dhclient is simplest/most reliable; keep it predictable in WSL.
    results: list[dict[str, Any]] = []
    deadline = time.time() + args.timeout_sec
    for i, (a, _b) in enumerate(created):
        if time.time() > deadline:
            results.append(
                {"ifname": a, "ok": False, "dhcp_ms": None, "reason": "timeout"}
            )
            continue
        r = dhclient_one(a, state_dir, args.dhclient_timeout)
        results.append(
            {
                "ifname": r.ifname,
                "ok": r.ok,
                "dhcp_ms": r.dhcp_ms,
                "ip": r.ip,
                "mac": r.mac,
                "rc": r.rc,
            }
        )
        if (i + 1) % 25 == 0:
            # light progress marker
            print(f"{i + 1}/{args.clients} clients done")

    # Cleanup veths (leave lease file in dnsmasq).
    for a, _b in created:
        run(sudo_ip_netns_exec(["ip", "link", "del", a]), check=False)

    ok = [e for e in results if e.get("ok") is True]
    ok_count = len(ok)
    req = args.clients
    ok_rate = (100.0 * ok_count / req) if req else 0.0
    dhcp_ms = sorted([int(e["dhcp_ms"]) for e in ok if e.get("dhcp_ms") is not None])

    def pct(p: float) -> int | None:
        if not dhcp_ms:
            return None
        k = int(round((len(dhcp_ms) - 1) * p))
        return dhcp_ms[max(0, min(len(dhcp_ms) - 1, k))]

    p50 = pct(0.50)
    p95 = pct(0.95)

    payload = {
        "schema": 1,
        "ns": NS_NAME,
        "bridge": BR_NAME,
        "clients": args.clients,
        "ok": ok_count,
        "ok_rate_pct": ok_rate,
        "dhcp_p50_ms": p50,
        "dhcp_p95_ms": p95,
        "results": results,
    }
    result_path.write_text(
        json.dumps(payload, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )

    md_lines = [
        "# netns DHCP client summary",
        "",
        f"- clients: {args.clients}",
        f"- ok: {ok_count} ({ok_rate:.1f}%)",
        f"- dhcp time: p50 {p50 if p50 is not None else '-'} ms, p95 {p95 if p95 is not None else '-'} ms",
        "",
    ]
    summary_path.write_text("\n".join(md_lines), encoding="utf-8")
    print(f"Wrote: {result_path}")
    print(f"Wrote: {summary_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
