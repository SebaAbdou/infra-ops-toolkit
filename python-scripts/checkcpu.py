#!/usr/bin/env python3
"""CPU inventory, topology, cgroup limits and vulnerability-mitigation report.

Reports what a modern Linux host — or, just as often, a container scheduled on
one — actually has available: physical topology, per-core scaling frequencies,
cgroup v2 CPU quota, NUMA layout and the kernel's speculative-execution
mitigation status.

The distinction between *installed* and *usable* CPU matters: inside a
container, ``nproc`` still reports every host core while the cgroup quota caps
the process at a fraction of one. Both numbers are reported side by side.

Examples
--------
    checkcpu.py
    checkcpu.py --verbose
    checkcpu.py --json
    checkcpu.py --format prometheus
    checkcpu.py --sample 2.0

Author:     Abdelwaheb Abderrahmene SEBA
Maintainer: Abdelwaheb Abderrahmene SEBA
Email:      abdelwaheb.seba@gmail.com
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

__version__ = "2.0.0"

SYSFS_CPU = Path("/sys/devices/system/cpu")
CGROUP_V2_ROOT = Path("/sys/fs/cgroup")


# ---------------------------------------------------------------------------
# Low-level readers
# ---------------------------------------------------------------------------
def _read(path: Path | str) -> str | None:
    """Read a sysfs/procfs file, returning None when it is absent or unreadable."""
    try:
        return Path(path).read_text(encoding="utf-8", errors="replace").strip()
    except (OSError, ValueError):
        return None


def _read_int(path: Path | str) -> int | None:
    value = _read(path)
    if value is None:
        return None
    try:
        return int(value.split()[0])
    except (ValueError, IndexError):
        return None


def _parse_cpu_list(spec: str) -> list[int]:
    """Expand a kernel CPU list such as ``0-3,8,10-11`` into individual IDs."""
    cpus: list[int] = []
    for chunk in spec.split(","):
        chunk = chunk.strip()
        if not chunk:
            continue
        if "-" in chunk:
            start, _, end = chunk.partition("-")
            try:
                cpus.extend(range(int(start), int(end) + 1))
            except ValueError:
                continue
        else:
            try:
                cpus.append(int(chunk))
            except ValueError:
                continue
    return cpus


# ---------------------------------------------------------------------------
# Collection
# ---------------------------------------------------------------------------
def get_cpu_counts() -> dict[str, Any]:
    """Logical, online and physical core counts, plus the process affinity mask.

    ``sched_getaffinity`` is what actually bounds a process, and it can be far
    narrower than the host core count under taskset, systemd CPUAffinity or a
    container runtime.
    """
    logical = os.cpu_count() or 1

    online_spec = _read(SYSFS_CPU / "online")
    online = len(_parse_cpu_list(online_spec)) if online_spec else logical

    try:
        affinity = len(os.sched_getaffinity(0))
    except (AttributeError, OSError):
        affinity = logical

    # Physical cores = unique (package, core) pairs across the topology tree.
    physical_ids: set[tuple[str, str]] = set()
    for cpu_dir in sorted(SYSFS_CPU.glob("cpu[0-9]*")):
        package = _read(cpu_dir / "topology/physical_package_id")
        core = _read(cpu_dir / "topology/core_id")
        if package is not None and core is not None:
            physical_ids.add((package, core))

    return {
        "logical": logical,
        "online": online,
        "physical": len(physical_ids) or logical,
        "affinity": affinity,
        "sockets": len({pkg for pkg, _ in physical_ids}) or 1,
    }


def get_cpu_identity() -> dict[str, Any]:
    """Model, vendor, family and instruction-set flags from /proc/cpuinfo.

    Handles both the x86 field names (``model name``/``vendor_id``/``flags``)
    and the arm64 ones (``CPU implementer``/``Features``), which differ.
    """
    info: dict[str, Any] = {}
    cpuinfo = _read("/proc/cpuinfo")
    if not cpuinfo:
        return info

    fields: dict[str, str] = {}
    for line in cpuinfo.splitlines():
        if ":" not in line:
            continue
        key, _, value = line.partition(":")
        key = key.strip().lower()
        if key not in fields:  # keep the first processor's values only
            fields[key] = value.strip()

    info["model"] = fields.get("model name") or fields.get("cpu model") or "unknown"
    info["vendor"] = fields.get("vendor_id") or fields.get("cpu implementer") or "unknown"
    info["family"] = fields.get("cpu family") or fields.get("cpu architecture")
    info["stepping"] = fields.get("stepping")
    info["cache_size"] = fields.get("cache size")
    info["bogomips"] = fields.get("bogomips")

    flags_raw = fields.get("flags") or fields.get("features") or ""
    flags = flags_raw.split()
    info["flags"] = flags
    info["flag_count"] = len(flags)

    if info["model"] == "unknown":
        # aarch64 exposes the part number instead of a marketing name.
        part = fields.get("cpu part")
        if part:
            info["model"] = f"ARM part {part}"
    return info


def get_cache_topology() -> dict[str, str]:
    """L1/L2/L3 sizes read from the sysfs cache index tree of CPU 0."""
    caches: dict[str, str] = {}
    for index in sorted((SYSFS_CPU / "cpu0/cache").glob("index*")):
        level = _read(index / "level")
        cache_type = _read(index / "type")
        size = _read(index / "size")
        if not (level and size):
            continue
        suffix = ""
        if cache_type == "Instruction":
            suffix = "i"
        elif cache_type == "Data":
            suffix = "d"
        caches[f"L{level}{suffix}"] = size
    return caches


def get_frequencies() -> dict[str, Any]:
    """Per-core scaling frequencies and the active cpufreq governor/driver."""
    current: list[float] = []
    for cpu_dir in sorted(SYSFS_CPU.glob("cpu[0-9]*")):
        khz = _read_int(cpu_dir / "cpufreq/scaling_cur_freq")
        if khz:
            current.append(khz / 1000.0)

    result: dict[str, Any] = {
        "governor": _read(SYSFS_CPU / "cpu0/cpufreq/scaling_governor"),
        "driver": _read(SYSFS_CPU / "cpu0/cpufreq/scaling_driver"),
        "min_mhz": None,
        "max_mhz": None,
        "current_mhz": None,
        "per_core_mhz": [round(f, 1) for f in current],
    }

    min_khz = _read_int(SYSFS_CPU / "cpu0/cpufreq/cpuinfo_min_freq")
    max_khz = _read_int(SYSFS_CPU / "cpu0/cpufreq/cpuinfo_max_freq")
    if min_khz:
        result["min_mhz"] = round(min_khz / 1000.0, 1)
    if max_khz:
        result["max_mhz"] = round(max_khz / 1000.0, 1)

    if current:
        result["current_mhz"] = round(sum(current) / len(current), 1)
    else:
        # Virtualised guests usually expose no cpufreq tree at all.
        match = re.search(r"^cpu MHz\s*:\s*([\d.]+)", _read("/proc/cpuinfo") or "", re.M)
        if match:
            result["current_mhz"] = round(float(match.group(1)), 1)
    return result


def get_cgroup_limits() -> dict[str, Any]:
    """CPU quota imposed by cgroup v2 (or v1 as a fallback).

    Under Kubernetes or Docker this is the number that governs how much CPU the
    workload may actually consume — ``nproc`` is not.
    """
    limits: dict[str, Any] = {
        "version": None,
        "quota_cores": None,
        "period_us": None,
        "quota_us": None,
        "weight": None,
        "cpuset": None,
    }

    # cgroup v2: a single "cpu.max" file holding "<quota|max> <period>".
    cpu_max = _read(CGROUP_V2_ROOT / "cpu.max")
    if cpu_max is None:
        # Inside a container the controller files sit at the namespace root.
        for candidate in CGROUP_V2_ROOT.glob("**/cpu.max"):
            cpu_max = _read(candidate)
            if cpu_max:
                break

    if cpu_max:
        limits["version"] = 2
        parts = cpu_max.split()
        period = int(parts[1]) if len(parts) > 1 else 100000
        limits["period_us"] = period
        if parts[0] != "max":
            quota = int(parts[0])
            limits["quota_us"] = quota
            limits["quota_cores"] = round(quota / period, 3)
        limits["weight"] = _read_int(CGROUP_V2_ROOT / "cpu.weight")
        limits["cpuset"] = _read(CGROUP_V2_ROOT / "cpuset.cpus.effective") or None
        return limits

    # cgroup v1 fallback for RHEL 8-era hosts still booting with the legacy
    # hierarchy (systemd.unified_cgroup_hierarchy=0).
    v1_quota = _read_int("/sys/fs/cgroup/cpu/cpu.cfs_quota_us")
    v1_period = _read_int("/sys/fs/cgroup/cpu/cpu.cfs_period_us")
    if v1_quota is not None and v1_period:
        limits["version"] = 1
        limits["period_us"] = v1_period
        if v1_quota > 0:
            limits["quota_us"] = v1_quota
            limits["quota_cores"] = round(v1_quota / v1_period, 3)
        limits["cpuset"] = _read("/sys/fs/cgroup/cpuset/cpuset.cpus") or None
    return limits


def get_vulnerabilities() -> dict[str, str]:
    """Kernel-reported status of each speculative-execution mitigation.

    Every entry under ``/sys/devices/system/cpu/vulnerabilities`` is one CVE
    class; "Vulnerable" there means the running kernel is not mitigating it.
    """
    vulns: dict[str, str] = {}
    vuln_dir = SYSFS_CPU / "vulnerabilities"
    if not vuln_dir.is_dir():
        return vulns
    for entry in sorted(vuln_dir.iterdir()):
        value = _read(entry)
        if value:
            vulns[entry.name] = value
    return vulns


def get_numa_topology() -> dict[str, Any]:
    """NUMA node count and the CPU list belonging to each node."""
    node_dir = Path("/sys/devices/system/node")
    nodes: dict[str, list[int]] = {}
    if node_dir.is_dir():
        for node in sorted(node_dir.glob("node[0-9]*")):
            cpulist = _read(node / "cpulist")
            if cpulist:
                nodes[node.name] = _parse_cpu_list(cpulist)
    return {"node_count": len(nodes) or 1, "nodes": nodes}


def sample_cpu_usage(interval: float = 1.0) -> dict[str, float] | None:
    """Measure real CPU utilisation by differencing /proc/stat over ``interval``.

    Reading /proc/stat once yields averages since boot, which is almost never
    what an operator wants; two samples are required for a live figure.
    """

    def snapshot() -> list[int] | None:
        stat = _read("/proc/stat")
        if not stat:
            return None
        first = stat.splitlines()[0].split()
        if first[0] != "cpu":
            return None
        return [int(v) for v in first[1:]]

    before = snapshot()
    if before is None:
        return None
    time.sleep(max(0.05, interval))
    after = snapshot()
    if after is None:
        return None

    width = min(len(before), len(after))
    delta = [after[i] - before[i] for i in range(width)]
    total = sum(delta)
    if total <= 0:
        return None

    # /proc/stat column order: user nice system idle iowait irq softirq steal ...
    def pct(index: int) -> float:
        return round(100.0 * delta[index] / total, 2) if index < width else 0.0

    idle_total = pct(3) + pct(4)
    return {
        "user": pct(0),
        "nice": pct(1),
        "system": pct(2),
        "idle": pct(3),
        "iowait": pct(4),
        "irq": pct(5),
        "softirq": pct(6),
        "steal": pct(7),
        "busy": round(100.0 - idle_total, 2),
    }


def get_load_average() -> dict[str, float]:
    one, five, fifteen = os.getloadavg()
    return {"1m": round(one, 2), "5m": round(five, 2), "15m": round(fifteen, 2)}


def get_temperature() -> float | None:
    """Package temperature in °C from the hwmon tree, when a sensor exists."""
    for hwmon in sorted(Path("/sys/class/hwmon").glob("hwmon*")):
        name = _read(hwmon / "name") or ""
        if name not in ("coretemp", "k10temp", "cpu_thermal", "zenpower", "acpitz"):
            continue
        for temp_input in sorted(hwmon.glob("temp*_input")):
            millidegrees = _read_int(temp_input)
            if millidegrees:
                return round(millidegrees / 1000.0, 1)
    for zone in sorted(Path("/sys/class/thermal").glob("thermal_zone*")):
        if (_read(zone / "type") or "").startswith(("x86_pkg_temp", "cpu")):
            millidegrees = _read_int(zone / "temp")
            if millidegrees:
                return round(millidegrees / 1000.0, 1)
    return None


def detect_virtualization() -> str:
    """Hypervisor name via systemd-detect-virt, with a /proc/cpuinfo fallback."""
    try:
        result = subprocess.run(
            ["systemd-detect-virt"], capture_output=True, text=True, timeout=3, check=False
        )
        detected = result.stdout.strip()
        if detected:
            return detected
    except (OSError, subprocess.SubprocessError):
        pass

    cpuinfo = (_read("/proc/cpuinfo") or "").lower()
    if "hypervisor" in cpuinfo:
        for marker in ("kvm", "qemu", "vmware", "xen", "microsoft", "hyper-v"):
            if marker in cpuinfo:
                return marker
        return "hypervisor"
    return "none"


def collect(sample_interval: float) -> dict[str, Any]:
    identity = get_cpu_identity()
    counts = get_cpu_counts()
    return {
        "schema_version": "2",
        "tool": {"name": "checkcpu", "version": __version__},
        "collected_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "platform": {
            "system": platform.system(),
            "release": platform.release(),
            "architecture": platform.machine(),
            "python": platform.python_version(),
            "virtualization": detect_virtualization(),
        },
        "count": counts,
        "identity": identity,
        "cache": get_cache_topology(),
        "frequency": get_frequencies(),
        "cgroup": get_cgroup_limits(),
        "numa": get_numa_topology(),
        "vulnerabilities": get_vulnerabilities(),
        "usage": sample_cpu_usage(sample_interval),
        "load_average": get_load_average(),
        "temperature_celsius": get_temperature(),
    }


# ---------------------------------------------------------------------------
# Rendering
# ---------------------------------------------------------------------------
def render_text(data: dict[str, Any], verbose: bool) -> str:
    lines: list[str] = ["CPU Information", "=" * 62, ""]

    identity, counts = data["identity"], data["count"]
    lines.append(f"Model            : {identity.get('model', 'unknown')}")
    lines.append(f"Vendor           : {identity.get('vendor', 'unknown')}")
    lines.append(f"Architecture     : {data['platform']['architecture']}")
    lines.append(f"Virtualization   : {data['platform']['virtualization']}")
    lines.append("")
    lines.append(
        f"Logical CPUs     : {counts['logical']}  "
        f"(online {counts['online']}, physical cores {counts['physical']}, "
        f"sockets {counts['sockets']})"
    )
    lines.append(f"Usable by process: {counts['affinity']}  (sched_getaffinity mask)")

    cgroup = data["cgroup"]
    cgroup_label = f"cgroup v{cgroup['version']} quota"
    if cgroup["quota_cores"] is not None:
        lines.append(
            f"{cgroup_label:<17}: {cgroup['quota_cores']} core-equivalents "
            f"({cgroup['quota_us']}us / {cgroup['period_us']}us)"
        )
        if cgroup["quota_cores"] < counts["affinity"]:
            lines.append(
                "                   ^ throttled below the visible CPU count — "
                "size thread pools against the quota, not nproc"
            )
    elif cgroup["version"]:
        lines.append(f"{cgroup_label:<17}: unlimited")
    if cgroup.get("cpuset"):
        lines.append(f"cgroup cpuset    : {cgroup['cpuset']}")

    freq = data["frequency"]
    if freq.get("current_mhz"):
        bounds = ""
        if freq.get("min_mhz") and freq.get("max_mhz"):
            bounds = f"  (range {freq['min_mhz']}-{freq['max_mhz']} MHz)"
        lines.append(f"Frequency        : {freq['current_mhz']} MHz{bounds}")
    if freq.get("governor"):
        lines.append(f"Scaling governor : {freq['governor']} via {freq.get('driver') or 'unknown'}")

    if data["cache"]:
        cache_str = ", ".join(f"{k}={v}" for k, v in data["cache"].items())
        lines.append(f"Cache            : {cache_str}")
    elif identity.get("cache_size"):
        lines.append(f"Cache            : {identity['cache_size']}")

    numa = data["numa"]
    lines.append(f"NUMA nodes       : {numa['node_count']}")

    load = data["load_average"]
    lines.append(f"Load average     : {load['1m']} {load['5m']} {load['15m']}")

    usage = data["usage"]
    if usage:
        lines.append(
            f"Utilisation      : {usage['busy']}% busy "
            f"(user {usage['user']}%, sys {usage['system']}%, "
            f"iowait {usage['iowait']}%, steal {usage['steal']}%)"
        )
        if usage["steal"] > 5:
            lines.append(
                "                   ^ high steal time: the hypervisor is "
                "withholding CPU from this guest"
            )

    if data["temperature_celsius"] is not None:
        lines.append(f"Temperature      : {data['temperature_celsius']} °C")

    vulns = data["vulnerabilities"]
    if vulns:
        exposed = {k: v for k, v in vulns.items() if v.startswith("Vulnerable")}
        lines.append("")
        lines.append(f"Speculative-execution mitigations ({len(vulns)} classes checked)")
        lines.append("-" * 62)
        if exposed:
            for name, status in exposed.items():
                lines.append(f"  [VULNERABLE] {name:<24} {status}")
        else:
            lines.append("  All reported classes are mitigated by the running kernel.")
        if verbose:
            for name, status in vulns.items():
                if name not in exposed:
                    lines.append(f"  [ok]         {name:<24} {status}")

    if verbose and identity.get("flags"):
        lines.append("")
        lines.append(f"Instruction set flags ({identity['flag_count']})")
        lines.append("-" * 62)
        flags = sorted(identity["flags"])
        for i in range(0, len(flags), 6):
            lines.append("  " + "  ".join(f"{f:<14}" for f in flags[i : i + 6]).rstrip())
    elif identity.get("flag_count"):
        lines.append(f"CPU flags        : {identity['flag_count']} features (--verbose to list)")

    if verbose and freq.get("per_core_mhz"):
        lines.append("")
        lines.append("Per-core frequency (MHz)")
        lines.append("-" * 62)
        per_core = freq["per_core_mhz"]
        for i in range(0, len(per_core), 8):
            row = "  ".join(f"cpu{i + j}={v:<8}" for j, v in enumerate(per_core[i : i + 8]))
            lines.append(f"  {row}")

    return "\n".join(lines)


def render_prometheus(data: dict[str, Any]) -> str:
    def escape(value: str) -> str:
        return value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")

    counts, freq, cgroup = data["count"], data["frequency"], data["cgroup"]
    lines = [
        "# HELP checkcpu_info CPU model and platform metadata.",
        "# TYPE checkcpu_info gauge",
        'checkcpu_info{{model="{model}",vendor="{vendor}",arch="{arch}",virt="{virt}"}} 1'.format(
            model=escape(str(data["identity"].get("model", "unknown"))),
            vendor=escape(str(data["identity"].get("vendor", "unknown"))),
            arch=escape(data["platform"]["architecture"]),
            virt=escape(data["platform"]["virtualization"]),
        ),
        "# HELP checkcpu_logical_count Logical CPUs visible to the kernel.",
        "# TYPE checkcpu_logical_count gauge",
        f"checkcpu_logical_count {counts['logical']}",
        "# HELP checkcpu_physical_count Physical cores.",
        "# TYPE checkcpu_physical_count gauge",
        f"checkcpu_physical_count {counts['physical']}",
        "# HELP checkcpu_affinity_count CPUs this process may be scheduled on.",
        "# TYPE checkcpu_affinity_count gauge",
        f"checkcpu_affinity_count {counts['affinity']}",
    ]

    if cgroup["quota_cores"] is not None:
        lines += [
            "# HELP checkcpu_cgroup_quota_cores CPU quota in core-equivalents (cgroup).",
            "# TYPE checkcpu_cgroup_quota_cores gauge",
            f"checkcpu_cgroup_quota_cores {cgroup['quota_cores']}",
        ]

    if freq.get("current_mhz"):
        lines += [
            "# HELP checkcpu_frequency_mhz Mean current core frequency.",
            "# TYPE checkcpu_frequency_mhz gauge",
            f"checkcpu_frequency_mhz {freq['current_mhz']}",
        ]

    usage = data["usage"]
    if usage:
        lines += [
            "# HELP checkcpu_utilization_percent Sampled CPU time by mode.",
            "# TYPE checkcpu_utilization_percent gauge",
        ]
        for mode, value in usage.items():
            lines.append(f'checkcpu_utilization_percent{{mode="{mode}"}} {value}')

    load = data["load_average"]
    lines += [
        "# HELP checkcpu_load_average System load average.",
        "# TYPE checkcpu_load_average gauge",
        f'checkcpu_load_average{{window="1m"}} {load["1m"]}',
        f'checkcpu_load_average{{window="5m"}} {load["5m"]}',
        f'checkcpu_load_average{{window="15m"}} {load["15m"]}',
    ]

    if data["temperature_celsius"] is not None:
        lines += [
            "# HELP checkcpu_temperature_celsius CPU package temperature.",
            "# TYPE checkcpu_temperature_celsius gauge",
            f"checkcpu_temperature_celsius {data['temperature_celsius']}",
        ]

    vulns = data["vulnerabilities"]
    if vulns:
        lines += [
            "# HELP checkcpu_vulnerable 1 when the kernel reports the class as unmitigated.",
            "# TYPE checkcpu_vulnerable gauge",
        ]
        for name, status in vulns.items():
            flag = 1 if status.startswith("Vulnerable") else 0
            lines.append(
                f'checkcpu_vulnerable{{class="{escape(name)}",'
                f'status="{escape(status[:80])}"}} {flag}'
            )

    return "\n".join(lines)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="checkcpu.py",
        description="Report CPU topology, cgroup limits and mitigation status.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""\
Examples:
  %(prog)s                      # summary for humans
  %(prog)s --verbose            # add flags, per-core clocks, all mitigations
  %(prog)s --json               # machine-readable inventory
  %(prog)s --format prometheus  # node_exporter textfile collector
  %(prog)s --sample 0           # skip the utilisation sampling delay

Exit codes:
  0  collected successfully, no unmitigated CPU vulnerability
  1  the kernel reports at least one class as "Vulnerable"
""",
    )
    parser.add_argument(
        "-f",
        "--format",
        choices=("text", "json", "prometheus"),
        default="text",
        help="Output format (default: text)",
    )
    parser.add_argument("--json", action="store_true", help="Shorthand for --format json")
    parser.add_argument(
        "-v",
        "--verbose",
        action="store_true",
        help="Include CPU flags, per-core frequencies and every mitigation entry",
    )
    parser.add_argument(
        "-s",
        "--sample",
        type=float,
        default=1.0,
        metavar="SECONDS",
        help="Utilisation sampling window; 0 disables sampling (default: 1.0)",
    )
    parser.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    args = parser.parse_args(argv)

    if args.json:
        args.format = "json"

    if platform.system() != "Linux":
        print(
            f"warning: {platform.system()} is not Linux; sysfs and cgroup data "
            "will be unavailable.",
            file=sys.stderr,
        )

    data = collect(sample_interval=args.sample if args.sample > 0 else 0.0)
    if args.sample <= 0:
        data["usage"] = None

    if args.format == "json":
        payload = json.loads(json.dumps(data))  # deep copy before pruning
        if not args.verbose:
            payload["identity"].pop("flags", None)
            payload["frequency"].pop("per_core_mhz", None)
        print(json.dumps(payload, indent=2))
    elif args.format == "prometheus":
        print(render_prometheus(data))
    else:
        print(render_text(data, verbose=args.verbose))

    vulnerable = any(v.startswith("Vulnerable") for v in data["vulnerabilities"].values())
    return 1 if vulnerable else 0


if __name__ == "__main__":
    sys.exit(main())
