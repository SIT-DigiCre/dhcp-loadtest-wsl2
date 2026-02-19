#!/usr/bin/env python3
from __future__ import annotations

import argparse
import json
import math
import statistics
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Iterable


def percentile(values: list[float], pct: float) -> float | None:
    if not values:
        return None
    if pct <= 0:
        return min(values)
    if pct >= 100:
        return max(values)
    vs = sorted(values)
    k = (len(vs) - 1) * (pct / 100.0)
    f = math.floor(k)
    c = math.ceil(k)
    if f == c:
        return float(vs[int(k)])
    d0 = vs[f] * (c - k)
    d1 = vs[c] * (k - f)
    return float(d0 + d1)


def read_json(path: Path) -> Any:
    return json.loads(path.read_text(encoding="utf-8"))


def fmt_pct(n: float | None) -> str:
    if n is None:
        return "-"
    return f"{n:.1f}%"


def fmt_ms(n: float | None) -> str:
    if n is None:
        return "-"
    return f"{n:.1f} ms"


def fmt_mbps(bps: float | None) -> str:
    if bps is None:
        return "-"
    return f"{bps / 1_000_000:.2f} Mbps"


@dataclass
class VmAgg:
    vm: str
    requested: int
    ok: int
    dhcp_ms: list[float]
    iperf_bps: list[float]


def aggregate_vm(vm: str, obj: dict[str, Any]) -> VmAgg:
    dhcp = obj.get("dhcp") or []
    requested = int(obj.get("leases_requested") or len(dhcp))
    ok_entries = [e for e in dhcp if e.get("ok") is True]
    ok = len(ok_entries)
    dhcp_ms = []
    for e in ok_entries:
        ms = e.get("dhcp_ms")
        if ms is None:
            ms = e.get("duration_ms")
        if ms is not None:
            dhcp_ms.append(float(ms))

    iperf_raw = obj.get("iperf") or []
    iperf: list[dict[str, Any]] = []
    if isinstance(iperf_raw, list):
        iperf = iperf_raw

    iperf_bps = [
        float(e.get("bits_per_second"))
        for e in iperf
        if e.get("ok") is True and e.get("bits_per_second") is not None
    ]

    return VmAgg(
        vm=vm, requested=requested, ok=ok, dhcp_ms=dhcp_ms, iperf_bps=iperf_bps
    )


def generate_summary(out_dir: Path) -> tuple[dict[str, Any], str]:
    vm_dirs = sorted([p for p in out_dir.glob("vm*") if p.is_dir()])

    failures: dict[str, str] = {}
    vms: list[VmAgg] = []
    for vm_dir in vm_dirs:
        vm = vm_dir.name
        fail_txt = vm_dir / "fail.txt"
        result_json = vm_dir / "result.json"

        if fail_txt.exists():
            failures[vm] = fail_txt.read_text(
                encoding="utf-8", errors="replace"
            ).strip()

        if not result_json.exists():
            if vm not in failures:
                failures[vm] = "missing result.json"
            continue
        try:
            obj = read_json(result_json)
            vms.append(aggregate_vm(vm, obj))
        except Exception as e:  # noqa: BLE001
            failures[vm] = f"failed to parse result.json: {e}"

    total_requested = sum(v.requested for v in vms)
    total_ok = sum(v.ok for v in vms)
    total_fail = total_requested - total_ok

    all_dhcp_ms: list[float] = []
    all_iperf_bps: list[float] = []
    for v in vms:
        all_dhcp_ms.extend(v.dhcp_ms)
        all_iperf_bps.extend(v.iperf_bps)

    p50 = percentile(all_dhcp_ms, 50)
    p95 = percentile(all_dhcp_ms, 95)

    iperf_avg = statistics.mean(all_iperf_bps) if all_iperf_bps else None

    per_vm = {
        v.vm: {
            "requested": v.requested,
            "ok": v.ok,
            "ok_rate_pct": (100.0 * v.ok / v.requested) if v.requested else None,
            "dhcp_p50_ms": percentile(v.dhcp_ms, 50),
            "dhcp_p95_ms": percentile(v.dhcp_ms, 95),
            "iperf_avg_bps": (statistics.mean(v.iperf_bps) if v.iperf_bps else None),
        }
        for v in vms
    }

    summary = {
        "schema": 1,
        "vm_count": len(vms),
        "failures": failures,
        "dhcp": {
            "requested": total_requested,
            "ok": total_ok,
            "fail": total_fail,
            "ok_rate_pct": (100.0 * total_ok / total_requested)
            if total_requested
            else None,
            "p50_ms": p50,
            "p95_ms": p95,
        },
        "iperf": {
            "samples": len(all_iperf_bps),
            "avg_bps": iperf_avg,
        },
        "per_vm": per_vm,
    }

    lines: list[str] = []
    lines.append("# DHCP load test summary")
    lines.append("")

    if failures:
        lines.append("## Failed VMs")
        for vm, reason in sorted(failures.items()):
            lines.append(f"- {vm}: {reason}")
        lines.append("")

    lines.append("## Overall")
    ok_rate = summary["dhcp"]["ok_rate_pct"]
    lines.append(f"- DHCP: {total_ok}/{total_requested} ok ({fmt_pct(ok_rate)})")
    lines.append(f"- DHCP time: p50 {fmt_ms(p50)}, p95 {fmt_ms(p95)}")
    lines.append(f"- iperf3 avg (all samples): {fmt_mbps(iperf_avg)}")
    lines.append("")

    lines.append("## Per VM")
    for vm in sorted(per_vm.keys()):
        v = per_vm[vm]
        lines.append(
            f"- {vm}: DHCP {v['ok']}/{v['requested']} ok ({fmt_pct(v['ok_rate_pct'])}), "
            f"p50 {fmt_ms(v['dhcp_p50_ms'])}, p95 {fmt_ms(v['dhcp_p95_ms'])}, "
            f"iperf avg {fmt_mbps(v['iperf_avg_bps'])}"
        )
    lines.append("")

    md = "\n".join(lines)
    return summary, md


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", default=str(Path(__file__).resolve().parents[1] / "out"))
    args = ap.parse_args()

    out_dir = Path(args.out).resolve()
    out_dir.mkdir(parents=True, exist_ok=True)

    summary, md = generate_summary(out_dir)
    (out_dir / "summary.json").write_text(
        json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8"
    )
    (out_dir / "summary.md").write_text(md + "\n", encoding="utf-8")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
