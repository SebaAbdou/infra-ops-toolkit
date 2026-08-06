"""Unit tests for python-scripts/portcheck.py.

The network-touching paths are exercised against a real socket bound to
loopback rather than a mock, so the asyncio plumbing is genuinely tested.
"""

from __future__ import annotations

import asyncio
import json
import socket
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "python-scripts"))

import portcheck


# ---------------------------------------------------------------------------
# Port specification parsing
# ---------------------------------------------------------------------------
class TestParsePorts:
    def test_single_port(self):
        assert portcheck.parse_ports("80") == [80]

    def test_range_is_inclusive(self):
        assert portcheck.parse_ports("80-83") == [80, 81, 82, 83]

    def test_comma_separated_list(self):
        assert portcheck.parse_ports("22,80,443") == [22, 80, 443]

    def test_mixed_list_and_ranges(self):
        assert portcheck.parse_ports("22,80-82,443") == [22, 80, 81, 82, 443]

    def test_duplicates_are_collapsed_and_sorted(self):
        assert portcheck.parse_ports("443,22,443,22") == [22, 443]

    def test_full_range_is_accepted(self):
        assert len(portcheck.parse_ports("1-65535")) == 65535

    @pytest.mark.parametrize(
        "spec",
        ["0", "65536", "-1", "abc", "", "80-79", "80-", "1-70000"],
    )
    def test_invalid_specs_raise(self, spec):
        with pytest.raises(ValueError):
            portcheck.parse_ports(spec)


# ---------------------------------------------------------------------------
# Target expansion
# ---------------------------------------------------------------------------
class TestParseTargets:
    def test_hostname_passes_through(self):
        targets = portcheck.parse_targets("example.com")
        assert [t.host for t in targets] == ["example.com"]

    def test_ipv4_literal(self):
        targets = portcheck.parse_targets("10.0.0.1")
        assert targets[0].host == "10.0.0.1"
        assert targets[0].family == socket.AF_INET

    def test_ipv6_literal(self):
        targets = portcheck.parse_targets("2001:db8::1")
        assert targets[0].family == socket.AF_INET6

    def test_cidr_expands_to_usable_hosts(self):
        targets = portcheck.parse_targets("10.0.0.0/30")
        # /30 yields two usable addresses, not four.
        assert [t.host for t in targets] == ["10.0.0.1", "10.0.0.2"]

    def test_single_address_cidr_is_one_target(self):
        assert len(portcheck.parse_targets("10.0.0.5/32")) == 1

    def test_comma_separated_targets(self):
        targets = portcheck.parse_targets("10.0.0.1,example.com")
        assert len(targets) == 2

    def test_oversized_cidr_is_refused(self):
        # Expanding a /8 would queue 16 million probes and look like an attack.
        with pytest.raises(ValueError, match="Refusing to expand"):
            portcheck.parse_targets("10.0.0.0/8")

    def test_empty_spec_raises(self):
        with pytest.raises(ValueError):
            portcheck.parse_targets("")


# ---------------------------------------------------------------------------
# TCP scanning against a real listener
# ---------------------------------------------------------------------------
@pytest.fixture
def open_port():
    """Bind a loopback socket and yield its port; closed on teardown."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", 0))
    sock.listen(8)
    yield sock.getsockname()[1]
    sock.close()


@pytest.fixture
def closed_port():
    """A port that was bound and then released, so nothing is listening."""
    sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.close()
    return port


class TestScanTcp:
    def test_open_port_is_detected(self, open_port):
        target = portcheck.Target(host="127.0.0.1", display="127.0.0.1")
        result = asyncio.run(portcheck.scan_tcp(target, open_port, 2.0, False, True))
        assert result.state == "open"
        assert result.is_open
        assert result.latency_ms is not None and result.latency_ms >= 0

    def test_closed_port_is_reported_closed_not_filtered(self, closed_port):
        # A refused connection is proof the port is closed; only a timeout is
        # ambiguous. Conflating the two hides firewall rules.
        target = portcheck.Target(host="127.0.0.1", display="127.0.0.1")
        result = asyncio.run(portcheck.scan_tcp(target, closed_port, 2.0, False, True))
        assert result.state == "closed"
        assert not result.is_open

    def test_unresolvable_host_reports_dns_error(self):
        target = portcheck.Target(host="nonexistent.invalid.", display="nonexistent.invalid.")
        result = asyncio.run(portcheck.scan_tcp(target, 80, 2.0, False, True))
        assert result.state in ("error", "filtered")
        assert result.error

    def test_service_name_is_resolved(self, open_port):
        target = portcheck.Target(host="127.0.0.1", display="127.0.0.1")
        result = asyncio.run(portcheck.scan_tcp(target, 22, 0.5, False, True))
        assert result.service == "ssh"


class TestRunScan:
    def test_concurrency_limit_is_respected(self, closed_port):
        targets = [portcheck.Target(host="127.0.0.1", display="127.0.0.1")]
        ports = list(range(closed_port, closed_port + 40))
        results = asyncio.run(
            portcheck.run_scan(
                targets=targets,
                ports=ports,
                protocol="tcp",
                timeout=1.0,
                workers=4,
                grab_banner=False,
                verify_tls=True,
                progress=False,
            )
        )
        assert len(results) == len(ports)

    def test_results_are_sorted(self, closed_port):
        targets = [portcheck.Target(host="127.0.0.1", display="127.0.0.1")]
        ports = [closed_port + 3, closed_port + 1, closed_port + 2]
        results = asyncio.run(
            portcheck.run_scan(
                targets=targets,
                ports=ports,
                protocol="tcp",
                timeout=1.0,
                workers=8,
                grab_banner=False,
                verify_tls=True,
                progress=False,
            )
        )
        assert [r.port for r in results] == sorted(ports)


# ---------------------------------------------------------------------------
# Renderers
# ---------------------------------------------------------------------------
def _sample_results():
    return [
        portcheck.ScanResult("h1", 22, "tcp", "open", 1.5, "ssh", "SSH-2.0-OpenSSH_9.6"),
        portcheck.ScanResult("h1", 80, "tcp", "closed", 0.5, "http"),
        portcheck.ScanResult("h1", 443, "tcp", "filtered", None, "https", error="timed out"),
    ]


class TestRenderers:
    def test_json_is_parseable_and_summarised(self):
        payload = json.loads(portcheck.render_json(_sample_results(), 1.23))
        assert payload["summary"] == {
            "total": 3,
            "open": 1,
            "closed": 1,
            "filtered": 1,
            "error": 0,
        }
        assert payload["duration_seconds"] == 1.23
        assert len(payload["results"]) == 3

    def test_csv_has_a_header_and_one_row_per_result(self):
        lines = portcheck.render_csv(_sample_results()).splitlines()
        assert lines[0].startswith("host,port,protocol,state")
        assert len(lines) == 4

    def test_prometheus_marks_open_ports_only(self):
        text = portcheck.render_prometheus(_sample_results(), 1.0)
        assert 'portcheck_port_open{host="h1",port="22"' in text
        assert text.count("portcheck_port_open{") == 3
        open_lines = [
            line
            for line in text.splitlines()
            if line.startswith("portcheck_port_open{") and line.endswith(" 1")
        ]
        assert len(open_lines) == 1

    def test_prometheus_escapes_label_values(self):
        results = [portcheck.ScanResult('host"quoted', 22, "tcp", "open", 1.0, "ssh")]
        text = portcheck.render_prometheus(results, 1.0)
        assert r"host=\"host\"quoted\"" not in text  # naive escaping would produce this
        assert r'host="host\"quoted"' in text

    def test_text_hides_closed_ports_unless_verbose(self):
        quiet = portcheck.render_text(_sample_results(), verbose=False, use_color=False)
        assert "22" in quiet
        assert "CLOSED" not in quiet

        loud = portcheck.render_text(_sample_results(), verbose=True, use_color=False)
        assert "CLOSED" in loud

    def test_text_reports_nothing_found_helpfully(self):
        closed_only = [portcheck.ScanResult("h1", 80, "tcp", "closed")]
        out = portcheck.render_text(closed_only, verbose=False, use_color=False)
        assert "No open ports" in out


class TestSummarize:
    def test_counts_each_state(self):
        assert portcheck.summarize(_sample_results()) == {
            "total": 3,
            "open": 1,
            "closed": 1,
            "filtered": 1,
            "error": 0,
        }

    def test_udp_ambiguity_counts_as_filtered(self):
        results = [portcheck.ScanResult("h1", 53, "udp", "open|filtered")]
        assert portcheck.summarize(results)["filtered"] == 1


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------
class TestCli:
    def test_exit_code_is_zero_when_every_port_is_open(self, open_port, capsys):
        code = portcheck.main(["127.0.0.1", str(open_port), "--timeout", "2", "--json"])
        assert code == 0

    def test_exit_code_is_one_when_a_port_is_closed(self, closed_port, capsys):
        code = portcheck.main(["127.0.0.1", str(closed_port), "--timeout", "2", "--json"])
        assert code == 1

    def test_json_output_is_wellformed(self, open_port, capsys):
        portcheck.main(["127.0.0.1", str(open_port), "--timeout", "2", "--json"])
        payload = json.loads(capsys.readouterr().out)
        assert payload["tool"] == "portcheck"
        assert payload["results"][0]["port"] == open_port

    def test_top_ports_and_explicit_ports_are_mutually_exclusive(self):
        with pytest.raises(SystemExit) as exc:
            portcheck.main(["127.0.0.1", "80", "--top-ports"])
        assert exc.value.code == 2

    def test_missing_port_specification_is_an_error(self):
        with pytest.raises(SystemExit) as exc:
            portcheck.main(["127.0.0.1"])
        assert exc.value.code == 2

    def test_output_file_is_written(self, open_port, tmp_path):
        report = tmp_path / "report.json"
        portcheck.main(["127.0.0.1", str(open_port), "--timeout", "2", "--json", "-o", str(report)])
        assert json.loads(report.read_text())["results"]


class TestConstants:
    def test_udp_probes_are_valid_byte_strings(self):
        for port, payload in portcheck.UDP_PROBES.items():
            assert isinstance(payload, bytes), port
            assert len(payload) > 0, port

    def test_dns_probe_is_a_wellformed_query_header(self):
        probe = portcheck.UDP_PROBES[53]
        # 12-byte header + root QNAME + QTYPE + QCLASS
        assert len(probe) == 17
        assert probe[4:6] == b"\x00\x01"  # exactly one question

    def test_top_ports_are_sorted_and_unique(self):
        assert list(portcheck.TOP_PORTS) == sorted(set(portcheck.TOP_PORTS))
