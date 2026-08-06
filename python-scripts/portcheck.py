#!/usr/bin/env python3
"""Asynchronous TCP/UDP port scanner and connectivity checker.

Built on :mod:`asyncio`, so thousands of ports are probed from a single thread
with bounded concurrency instead of one OS thread per socket. A full 1-65535
sweep of a responsive host completes in seconds rather than minutes.

Features
--------
* Async TCP connect scanning with a semaphore-bounded worker pool.
* UDP probing with protocol-aware payloads (DNS, NTP, SNMP, ...) so common
  services answer instead of silently dropping an empty datagram.
* IPv4, IPv6 and dual-stack targets; hostnames, CIDR ranges and comma lists.
* Optional TLS-aware banner grabbing and service-name resolution.
* Output as human-readable text, JSON, CSV, or Prometheus exposition format.
* Deterministic exit codes suited to monitoring and CI gates.

Examples
--------
    portcheck.py example.com 443
    portcheck.py 10.0.0.5 1-65535 --workers 2000
    portcheck.py example.com 22,80,443 --banner --json
    portcheck.py 10.0.0.0/29 22 --format prometheus
    portcheck.py example.com --top-ports --timeout 1.5

Author:     Abdelwaheb Abderrahmene SEBA
Maintainer: Abdelwaheb Abderrahmene SEBA
Email:      abdelwaheb.seba@gmail.com
"""

from __future__ import annotations

import argparse
import asyncio
import csv
import ipaddress
import json
import socket
import ssl
import sys
import time
from collections.abc import Iterable, Sequence
from dataclasses import asdict, dataclass, field
from pathlib import Path

__version__ = "2.0.0"

# Runtime guard, not a static one: RHEL 9 still ships Python 3.9 as /usr/bin/python3
# and an operator running this on an older host deserves a clear message rather
# than a SyntaxError from the middle of the file.
if sys.version_info < (3, 9):  # noqa: UP036  # pragma: no cover
    sys.exit("portcheck.py requires Python 3.9 or newer")

#: Ports scanned by ``--top-ports``; the services most worth knowing about on a
#: freshly provisioned Linux host.
TOP_PORTS: tuple[int, ...] = (
    21,
    22,
    23,
    25,
    53,
    80,
    110,
    111,
    123,
    135,
    139,
    143,
    161,
    389,
    443,
    445,
    465,
    514,
    587,
    631,
    636,
    873,
    993,
    995,
    1080,
    1194,
    1433,
    1521,
    2049,
    2181,
    2375,
    2376,
    3000,
    3128,
    3306,
    3389,
    4505,
    4506,
    5000,
    5432,
    5601,
    5672,
    5900,
    5985,
    5986,
    6379,
    6443,
    8000,
    8080,
    8081,
    8086,
    8443,
    8500,
    8888,
    9000,
    9090,
    9091,
    9092,
    9100,
    9200,
    9300,
    10050,
    10051,
    11211,
    15672,
    25565,
    27017,
)

#: Payloads that make a UDP service answer. An empty datagram is discarded by
#: almost every real server, which is why naive UDP scanners report nothing.
UDP_PROBES: dict[int, bytes] = {
    # Standard DNS query for the root zone, type NS, class IN.
    53: bytes.fromhex("abcd010000010000000000000000020001"),
    # NTPv4 client mode packet.
    123: b"\x1b" + b"\0" * 47,
    # SNMPv2c get-request for sysDescr.0 with the "public" community.
    161: bytes.fromhex(
        "302602010104067075626c6963a019020411111111020100020100300b300906052b060102010500"
    ),
    # NetBIOS name service node status request.
    137: bytes.fromhex(
        "8100000100000000000020434b4141414141414141414141414141"
        "4141414141414141414141414141410000210001"
    ),
    # IKE/ISAKMP header with a zeroed responder cookie.
    500: b"\x00" * 8 + b"\x00" * 8 + b"\x01\x10\x02\x00" + b"\x00" * 12,
    # SIP OPTIONS request.
    5060: b"OPTIONS sip:nm SIP/2.0\r\nVia: SIP/2.0/UDP nm\r\n\r\n",
}

#: Ports where reading a banner requires speaking TLS first.
TLS_PORTS = frozenset({443, 465, 636, 989, 990, 993, 995, 8443, 9443, 6443})

#: Ports where the server stays silent until the client speaks.
CLIENT_SPEAKS_FIRST = {
    80: b"HEAD / HTTP/1.0\r\nHost: localhost\r\n\r\n",
    443: b"HEAD / HTTP/1.0\r\nHost: localhost\r\n\r\n",
    8080: b"HEAD / HTTP/1.0\r\nHost: localhost\r\n\r\n",
    8443: b"HEAD / HTTP/1.0\r\nHost: localhost\r\n\r\n",
    6379: b"PING\r\n",
    11211: b"version\r\n",
}


@dataclass(frozen=True)
class Target:
    """A single host to probe, with the address family resolution already done."""

    host: str
    display: str

    @property
    def family(self) -> int:
        try:
            return (
                socket.AF_INET6 if ipaddress.ip_address(self.host).version == 6 else socket.AF_INET
            )
        except ValueError:
            return socket.AF_UNSPEC


@dataclass
class ScanResult:
    """Outcome of probing one host/port/protocol triple."""

    host: str
    port: int
    protocol: str
    state: str  # open | closed | filtered | open|filtered | error
    latency_ms: float | None = None
    service: str | None = None
    banner: str | None = None
    error: str | None = None
    tls: dict[str, str] | None = field(default=None)

    @property
    def is_open(self) -> bool:
        return self.state == "open"


# ---------------------------------------------------------------------------
# Argument parsing helpers
# ---------------------------------------------------------------------------
def parse_ports(spec: str) -> list[int]:
    """Expand a port specification into a sorted list of unique port numbers.

    Accepts single ports, inclusive ranges and comma-separated combinations of
    the two, e.g. ``"22"``, ``"1-1024"``, ``"22,80,443,8000-8100"``.
    """
    ports: set[int] = set()
    for chunk in (c.strip() for c in spec.split(",") if c.strip()):
        if "-" in chunk.lstrip("-"):
            start_s, _, end_s = chunk.partition("-")
            try:
                start, end = int(start_s), int(end_s)
            except ValueError as exc:
                raise ValueError(f"Invalid port range: {chunk!r}") from exc
            if start > end:
                raise ValueError(f"Range start must not exceed end: {chunk!r}")
            if not (1 <= start <= 65535 and 1 <= end <= 65535):
                raise ValueError(f"Ports must be within 1-65535: {chunk!r}")
            ports.update(range(start, end + 1))
        else:
            try:
                port = int(chunk)
            except ValueError as exc:
                raise ValueError(f"Invalid port: {chunk!r}") from exc
            if not 1 <= port <= 65535:
                raise ValueError(f"Ports must be within 1-65535: {chunk!r}")
            ports.add(port)
    if not ports:
        raise ValueError("No ports specified")
    return sorted(ports)


def parse_targets(spec: str) -> list[Target]:
    """Expand a target specification into individual hosts.

    Accepts hostnames, IPv4/IPv6 literals, CIDR networks and comma-separated
    combinations. CIDR networks expand to their usable host addresses.
    """
    targets: list[Target] = []
    for chunk in (c.strip() for c in spec.split(",") if c.strip()):
        try:
            network = ipaddress.ip_network(chunk, strict=False)
        except ValueError:
            targets.append(Target(host=chunk, display=chunk))
            continue

        if network.num_addresses == 1:
            targets.append(Target(host=str(network.network_address), display=chunk))
            continue
        if network.num_addresses > 4096:
            raise ValueError(
                f"Refusing to expand {chunk}: {network.num_addresses} addresses "
                "(limit 4096). Narrow the prefix."
            )
        targets.extend(Target(host=str(ip), display=str(ip)) for ip in network.hosts())

    if not targets:
        raise ValueError("No targets specified")
    return targets


# ---------------------------------------------------------------------------
# Scanning engine
# ---------------------------------------------------------------------------
def service_name(port: int, protocol: str) -> str | None:
    """Best-effort /etc/services lookup; ``None`` when the port is unnamed."""
    try:
        return socket.getservbyport(port, protocol)
    except (OSError, TypeError):
        return None


async def _grab_banner(
    reader: asyncio.StreamReader,
    writer: asyncio.StreamWriter,
    port: int,
    timeout: float,
) -> str | None:
    """Read a service banner from an already-open connection.

    Two families of protocol need opposite handling: SSH, SMTP and FTP greet
    the client immediately, while HTTP and Redis stay silent until asked. The
    connection is given a short listening window first, and only if it stays
    quiet is a protocol probe sent — so a server-speaks-first banner is never
    corrupted by an unsolicited request.
    """
    listen_window = min(timeout, 1.0)
    try:
        data = await asyncio.wait_for(reader.read(512), timeout=listen_window)
    except (asyncio.TimeoutError, OSError, ssl.SSLError):
        data = b""

    if not data:
        probe = CLIENT_SPEAKS_FIRST.get(port, CLIENT_SPEAKS_FIRST[80])
        try:
            writer.write(probe)
            await asyncio.wait_for(writer.drain(), timeout=timeout)
            data = await asyncio.wait_for(reader.read(512), timeout=timeout)
        except (asyncio.TimeoutError, OSError, ssl.SSLError):
            return None

    if not data:
        return None
    return data.decode("utf-8", errors="replace").strip() or None


async def scan_tcp(
    target: Target,
    port: int,
    timeout: float,
    grab_banner: bool,
    verify_tls: bool,
) -> ScanResult:
    """Probe a single TCP port with a full connect() handshake.

    A refused connection proves the port is closed; a timeout proves only that
    nothing answered, which is reported as ``filtered`` rather than ``closed``
    so a firewall drop is never mistaken for a genuinely closed port.
    """
    result = ScanResult(
        host=target.display,
        port=port,
        protocol="tcp",
        state="closed",
        service=service_name(port, "tcp"),
    )
    started = time.perf_counter()
    writer: asyncio.StreamWriter | None = None

    try:
        ssl_context: ssl.SSLContext | None = None
        if grab_banner and port in TLS_PORTS:
            ssl_context = ssl.create_default_context()
            if not verify_tls:
                ssl_context.check_hostname = False
                ssl_context.verify_mode = ssl.CERT_NONE

        stream_reader: asyncio.StreamReader
        stream_writer: asyncio.StreamWriter
        stream_reader, stream_writer = await asyncio.wait_for(
            asyncio.open_connection(
                target.host,
                port,
                ssl=ssl_context,
                server_hostname=target.host if ssl_context else None,
            ),
            timeout=timeout,
        )
        writer = stream_writer
        result.state = "open"
        result.latency_ms = round((time.perf_counter() - started) * 1000, 2)

        if ssl_context is not None:
            peer_cert = writer.get_extra_info("peercert")
            cipher = writer.get_extra_info("cipher")
            result.tls = {
                "version": (cipher or ("", "", ""))[1] or "unknown",
                "cipher": (cipher or ("", "", ""))[0] or "unknown",
                "subject": _cert_subject(peer_cert),
            }
        if grab_banner:
            result.banner = await _grab_banner(stream_reader, stream_writer, port, timeout)

    except asyncio.TimeoutError:
        result.state = "filtered"
        result.error = "timed out"
    except ConnectionRefusedError:
        result.state = "closed"
    except socket.gaierror as exc:
        result.state = "error"
        result.error = f"DNS resolution failed: {exc}"
    except ssl.SSLError as exc:
        # The TCP handshake succeeded, so the port is unambiguously open even
        # though the TLS layer rejected us.
        result.state = "open"
        result.latency_ms = round((time.perf_counter() - started) * 1000, 2)
        result.error = f"TLS error: {exc.reason if hasattr(exc, 'reason') else exc}"
    except OSError as exc:
        result.state = "filtered" if exc.errno in (65, 101, 113) else "error"
        result.error = f"{exc.__class__.__name__}: {exc}"
    finally:
        if writer is not None:
            writer.close()
            try:
                await writer.wait_closed()
            except (OSError, ssl.SSLError):
                pass

    if result.latency_ms is None and result.state != "error":
        result.latency_ms = round((time.perf_counter() - started) * 1000, 2)
    return result


def _cert_subject(peer_cert: object) -> str:
    """Flatten the commonName out of a parsed peer certificate."""
    if not isinstance(peer_cert, dict):
        return "unknown"
    for rdn in peer_cert.get("subject", ()):
        for key, value in rdn:
            if key == "commonName":
                return str(value)
    return "unknown"


class _UdpProbeProtocol(asyncio.DatagramProtocol):
    """Collects the first datagram (or ICMP error) that comes back."""

    def __init__(self, future: asyncio.Future[bytes]) -> None:
        self.future = future

    def datagram_received(self, data: bytes, addr: object) -> None:
        if not self.future.done():
            self.future.set_result(data)

    def error_received(self, exc: Exception) -> None:
        # An ICMP port-unreachable surfaces here and proves the port is closed.
        if not self.future.done():
            self.future.set_exception(exc)


async def scan_udp(target: Target, port: int, timeout: float) -> ScanResult:
    """Probe a single UDP port.

    UDP has no handshake: silence is ambiguous between "open but not replying"
    and "dropped by a firewall", which is reported as ``open|filtered`` — the
    same convention nmap uses.
    """
    result = ScanResult(
        host=target.display,
        port=port,
        protocol="udp",
        state="open|filtered",
        service=service_name(port, "udp"),
    )
    started = time.perf_counter()
    loop = asyncio.get_running_loop()
    future: asyncio.Future[bytes] = loop.create_future()
    transport: asyncio.DatagramTransport | None = None

    try:
        datagram_transport: asyncio.DatagramTransport
        datagram_transport, _ = await asyncio.wait_for(
            loop.create_datagram_endpoint(
                lambda: _UdpProbeProtocol(future), remote_addr=(target.host, port)
            ),
            timeout=timeout,
        )
        transport = datagram_transport
        datagram_transport.sendto(UDP_PROBES.get(port, b"\x00"))
        data = await asyncio.wait_for(future, timeout=timeout)
        result.state = "open"
        result.latency_ms = round((time.perf_counter() - started) * 1000, 2)
        result.banner = data[:128].hex()
    except asyncio.TimeoutError:
        result.error = "no response (UDP silence is inconclusive)"
    except ConnectionRefusedError:
        result.state = "closed"
        result.error = "ICMP port unreachable"
    except socket.gaierror as exc:
        result.state = "error"
        result.error = f"DNS resolution failed: {exc}"
    except OSError as exc:
        result.state = "error"
        result.error = f"{exc.__class__.__name__}: {exc}"
    finally:
        if transport is not None:
            transport.close()

    return result


async def run_scan(
    targets: Sequence[Target],
    ports: Sequence[int],
    protocol: str,
    timeout: float,
    workers: int,
    grab_banner: bool,
    verify_tls: bool,
    progress: bool,
) -> list[ScanResult]:
    """Fan out every (target, port) probe under a bounded concurrency limit.

    The semaphore is what keeps a 65k-port sweep from exhausting the process
    file-descriptor limit; ``workers`` is therefore a hard ceiling on in-flight
    sockets, not merely a thread-pool hint.
    """
    semaphore = asyncio.Semaphore(max(1, workers))
    total = len(targets) * len(ports)
    completed = 0
    results: list[ScanResult] = []

    async def probe(target: Target, port: int) -> ScanResult:
        nonlocal completed
        async with semaphore:
            if protocol == "udp":
                outcome = await scan_udp(target, port, timeout)
            else:
                outcome = await scan_tcp(target, port, timeout, grab_banner, verify_tls)
        completed += 1
        if progress and (completed % 250 == 0 or completed == total):
            pct = 100 * completed / total
            print(
                f"\r  scanned {completed}/{total} ({pct:5.1f}%)",
                end="",
                file=sys.stderr,
                flush=True,
            )
        return outcome

    tasks = [asyncio.ensure_future(probe(target, port)) for target in targets for port in ports]
    try:
        results = list(await asyncio.gather(*tasks))
    except asyncio.CancelledError:  # pragma: no cover - interactive interrupt
        for task in tasks:
            task.cancel()
        raise
    finally:
        if progress and total:
            print(file=sys.stderr)

    results.sort(key=lambda r: (r.host, r.port))
    return results


# ---------------------------------------------------------------------------
# Output renderers
# ---------------------------------------------------------------------------
_STATE_MARK = {
    "open": "\u2713 OPEN",
    "closed": "\u2717 CLOSED",
    "filtered": "\u2298 FILTERED",
    "open|filtered": "? OPEN|FILT",
    "error": "! ERROR",
}


def render_text(results: Iterable[ScanResult], verbose: bool, use_color: bool) -> str:
    def colorize(state: str, text: str) -> str:
        if not use_color:
            return text
        code = {
            "open": "32",
            "closed": "31",
            "filtered": "33",
            "open|filtered": "33",
            "error": "35",
        }.get(state, "0")
        return f"\033[{code}m{text}\033[0m"

    lines: list[str] = []
    for result in results:
        if not verbose and result.state in ("closed", "filtered"):
            continue
        mark = _STATE_MARK.get(result.state, result.state)
        latency = f"{result.latency_ms:.1f}ms" if result.latency_ms is not None else "-"
        service = f" [{result.service}]" if result.service else ""
        line = (
            f"{colorize(result.state, mark):<22} "
            f"{result.host}:{result.port}/{result.protocol}{service}  {latency}"
        )
        if result.banner:
            banner = result.banner.splitlines()[0][:96]
            line += f"\n{'':<22} banner: {banner}"
        if result.tls:
            line += (
                f"\n{'':<22} tls: {result.tls['version']} "
                f"{result.tls['cipher']} cn={result.tls['subject']}"
            )
        if result.error and result.state not in ("closed",):
            line += f"\n{'':<22} note: {result.error}"
        lines.append(line)

    if not lines:
        lines.append("No open ports found (re-run with --verbose to see every probe).")
    return "\n".join(lines)


def render_json(results: Sequence[ScanResult], elapsed: float) -> str:
    payload = {
        "tool": "portcheck",
        "version": __version__,
        "scanned_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "duration_seconds": round(elapsed, 3),
        "summary": summarize(results),
        "results": [asdict(r) for r in results],
    }
    return json.dumps(payload, indent=2)


def render_csv(results: Sequence[ScanResult]) -> str:
    import io

    buffer = io.StringIO()
    writer = csv.writer(buffer, lineterminator="\n")
    writer.writerow(
        ["host", "port", "protocol", "state", "latency_ms", "service", "banner", "error"]
    )
    for r in results:
        writer.writerow(
            [
                r.host,
                r.port,
                r.protocol,
                r.state,
                "" if r.latency_ms is None else r.latency_ms,
                r.service or "",
                (r.banner or "").replace("\n", " ")[:200],
                r.error or "",
            ]
        )
    return buffer.getvalue().rstrip("\n")


def render_prometheus(results: Sequence[ScanResult], elapsed: float) -> str:
    """Prometheus exposition output, ready for a blackbox-style textfile job."""

    def escape(value: str) -> str:
        return value.replace("\\", "\\\\").replace('"', '\\"').replace("\n", " ")

    lines = [
        "# HELP portcheck_port_open 1 when the port accepted a connection.",
        "# TYPE portcheck_port_open gauge",
    ]
    for r in results:
        labels = (
            f'host="{escape(r.host)}",port="{r.port}",'
            f'protocol="{r.protocol}",service="{escape(r.service or "")}"'
        )
        lines.append(f"portcheck_port_open{{{labels}}} {1 if r.is_open else 0}")

    lines += [
        "# HELP portcheck_latency_milliseconds Connect latency of the probe.",
        "# TYPE portcheck_latency_milliseconds gauge",
    ]
    for r in results:
        if r.latency_ms is None:
            continue
        labels = f'host="{escape(r.host)}",port="{r.port}",protocol="{r.protocol}"'
        lines.append(f"portcheck_latency_milliseconds{{{labels}}} {r.latency_ms}")

    summary = summarize(results)
    lines += [
        "# HELP portcheck_scan_duration_seconds Wall-clock duration of the scan.",
        "# TYPE portcheck_scan_duration_seconds gauge",
        f"portcheck_scan_duration_seconds {elapsed:.3f}",
        "# HELP portcheck_ports_scanned Total probes issued.",
        "# TYPE portcheck_ports_scanned gauge",
        f"portcheck_ports_scanned {summary['total']}",
        "# HELP portcheck_ports_open Probes that found an open port.",
        "# TYPE portcheck_ports_open gauge",
        f"portcheck_ports_open {summary['open']}",
    ]
    return "\n".join(lines)


def summarize(results: Sequence[ScanResult]) -> dict[str, int]:
    counts = {"total": len(results), "open": 0, "closed": 0, "filtered": 0, "error": 0}
    for r in results:
        if r.state == "open":
            counts["open"] += 1
        elif r.state == "closed":
            counts["closed"] += 1
        elif r.state in ("filtered", "open|filtered"):
            counts["filtered"] += 1
        else:
            counts["error"] += 1
    return counts


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="portcheck.py",
        description="Asynchronous TCP/UDP port scanner and connectivity checker.",
        formatter_class=argparse.RawDescriptionHelpFormatter,
        epilog="""\
Examples:
  %(prog)s example.com 443
  %(prog)s 10.0.0.5 1-65535 --workers 2000 --timeout 0.5
  %(prog)s example.com 22,80,443 --banner --json
  %(prog)s 10.0.0.0/29 22 --format prometheus
  %(prog)s example.com --top-ports --verbose

Exit codes:
  0  every probed port is open
  1  at least one port is closed, filtered or errored
  2  invalid arguments
130  interrupted by the user
""",
    )
    parser.add_argument("host", help="Target host, IP, CIDR block, or comma-separated list")
    parser.add_argument(
        "port",
        nargs="?",
        help="Port, range or list (e.g. 80, 1-1024, 22,80,443). Omit with --top-ports.",
    )
    parser.add_argument(
        "--top-ports",
        action="store_true",
        help=f"Scan the {len(TOP_PORTS)} most relevant infrastructure ports",
    )
    parser.add_argument(
        "-t",
        "--timeout",
        type=float,
        default=3.0,
        help="Per-probe timeout in seconds (default: 3.0)",
    )
    parser.add_argument(
        "-p",
        "--protocol",
        choices=("tcp", "udp"),
        default="tcp",
        help="Transport protocol to probe (default: tcp)",
    )
    parser.add_argument(
        "-w",
        "--workers",
        type=int,
        default=512,
        help="Maximum concurrent probes / in-flight sockets (default: 512)",
    )
    parser.add_argument(
        "-b",
        "--banner",
        action="store_true",
        help="Grab a service banner from every open port (TLS-aware)",
    )
    parser.add_argument(
        "--insecure",
        action="store_true",
        help="Skip TLS certificate verification while banner grabbing",
    )
    parser.add_argument(
        "-f",
        "--format",
        choices=("text", "json", "csv", "prometheus"),
        default="text",
        help="Output format (default: text)",
    )
    parser.add_argument(
        "-j",
        "--json",
        action="store_true",
        help="Shorthand for --format json",
    )
    parser.add_argument(
        "-v",
        "--verbose",
        action="store_true",
        help="Include closed and filtered ports in text output",
    )
    parser.add_argument(
        "-o",
        "--output",
        metavar="FILE",
        help="Write the report to FILE instead of stdout",
    )
    parser.add_argument(
        "--no-progress",
        action="store_true",
        help="Suppress the progress indicator on stderr",
    )
    parser.add_argument("--no-color", action="store_true", help="Disable ANSI colours")
    parser.add_argument("--version", action="version", version=f"%(prog)s {__version__}")
    return parser


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    if args.json:
        args.format = "json"

    if args.top_ports:
        ports: list[int] = list(TOP_PORTS)
        if args.port:
            parser.error("Pass either a port specification or --top-ports, not both")
    elif args.port:
        try:
            ports = parse_ports(args.port)
        except ValueError as exc:
            parser.error(str(exc))
            return 2
    else:
        parser.error("A port specification is required unless --top-ports is used")
        return 2

    try:
        targets = parse_targets(args.host)
    except ValueError as exc:
        parser.error(str(exc))
        return 2

    if args.workers < 1:
        parser.error("--workers must be at least 1")
    if args.timeout <= 0:
        parser.error("--timeout must be greater than 0")

    total = len(targets) * len(ports)
    show_progress = (
        not args.no_progress and args.format == "text" and total > 500 and sys.stderr.isatty()
    )
    use_color = not args.no_color and sys.stdout.isatty()

    if args.format == "text" and total > 1:
        print(
            f"Scanning {len(targets)} target(s) x {len(ports)} port(s) "
            f"= {total} probes over {args.protocol.upper()} "
            f"(concurrency {args.workers}, timeout {args.timeout}s)",
            file=sys.stderr,
        )

    started = time.perf_counter()
    try:
        results = asyncio.run(
            run_scan(
                targets=targets,
                ports=ports,
                protocol=args.protocol,
                timeout=args.timeout,
                workers=args.workers,
                grab_banner=args.banner,
                verify_tls=not args.insecure,
                progress=show_progress,
            )
        )
    except KeyboardInterrupt:
        print("\nScan interrupted by user", file=sys.stderr)
        return 130
    elapsed = time.perf_counter() - started

    if args.format == "json":
        report = render_json(results, elapsed)
    elif args.format == "csv":
        report = render_csv(results)
    elif args.format == "prometheus":
        report = render_prometheus(results, elapsed)
    else:
        report = render_text(results, args.verbose, use_color)

    if args.output:
        Path(args.output).write_text(report + "\n", encoding="utf-8")
        print(f"Report written to {args.output}", file=sys.stderr)
    else:
        print(report)

    summary = summarize(results)
    if args.format == "text":
        print(
            f"\n{summary['open']} open, {summary['closed']} closed, "
            f"{summary['filtered']} filtered, {summary['error']} errored "
            f"in {elapsed:.2f}s",
            file=sys.stderr,
        )

    return 0 if summary["open"] == summary["total"] else 1


if __name__ == "__main__":
    sys.exit(main())
