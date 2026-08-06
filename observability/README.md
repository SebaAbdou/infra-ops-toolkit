# Observability

Turns `server_management/system_stats.sh` into a Prometheus data source and
ships a Grafana dashboard built on top of it.

## How the metrics get out

The toolkit deliberately does **not** run its own exporter daemon. There are
three sinks, in decreasing order of how much you should prefer them:

| Sink | Command | Use when |
|------|---------|----------|
| **node_exporter textfile** | `system_stats.sh --textfile` | The host already runs node_exporter. Metrics arrive on the existing scrape with the same `instance` labels — no new port, no new process to supervise, no new firewall rule. |
| **Pushgateway** | `PUSHGATEWAY_URL=… system_stats.sh --push` | The host is short-lived or unreachable from Prometheus (autoscaled instances, hosts behind NAT, CI runners). |
| **stdout** | `system_stats.sh -f prometheus` | Piping into something else, or debugging what the collector produces. |

The textfile write is atomic — the file is rendered to `.tmp` in the same
directory and renamed — so node_exporter never scrapes a half-written file.

## Quick start

```bash
# 1. Wire the collector into node_exporter's textfile directory
sudo install -d -m 0755 /var/lib/node_exporter/textfile_collector
sudo ./server_management/system_stats.sh --textfile
cat /var/lib/node_exporter/textfile_collector/iot_system_stats.prom

# 2. Collect every minute from a systemd timer
sudo install -d /opt/infra-ops-toolkit
sudo cp -a lib server_management /opt/infra-ops-toolkit/
sudo cp observability/systemd/infra-ops-metrics.* /etc/systemd/system/
sudo systemctl daemon-reload
sudo systemctl enable --now infra-ops-metrics.timer
systemctl list-timers infra-ops-metrics.timer

# 3. Bring up Prometheus + Grafana locally
docker compose -f observability/compose.yaml up -d
```

Grafana lands on <http://localhost:3000> with the **Infra Ops Toolkit — Linux
Fleet Overview** dashboard already provisioned. Prometheus is on
<http://localhost:9090>; both bind to loopback only.

## What the exporter publishes

All metrics are namespaced with `METRIC_PREFIX` (default `iot`).

| Metric | Type | Meaning |
|--------|------|---------|
| `iot_build_info` | gauge | Always `1`; carries `os_id`, `os_version`, `os_codename`, `kernel`, `arch`, `virtualization` as labels |
| `iot_scrape_timestamp_seconds` | gauge | When the collector last ran — the basis for the staleness alert |
| `iot_uptime_seconds` | gauge | Seconds since boot |
| `iot_load1` / `load5` / `load15` | gauge | Load averages |
| `iot_cpu_count`, `iot_cpu_online_count` | gauge | Logical CPUs, total and online |
| `iot_cpu_mhz`, `iot_cpu_utilization_percent` | gauge | Current clock and aggregate non-idle time |
| `iot_cpu_info` | gauge | CPU model and topology as labels |
| `iot_memory_*_bytes`, `iot_swap_*_bytes` | gauge | Memory and swap, in bytes |
| `iot_filesystem_*` | gauge | Size, used, available, use %, inode use % for `/` |
| `iot_selinux_enforcing` | gauge | `1` only in Enforcing mode — Permissive counts as `0` |
| `iot_apparmor_enabled` | gauge | `1` when AppArmor is enabled |
| `iot_firewall_active` | gauge | `1` when firewalld, ufw or nftables is active; `backend` label names which |
| `iot_fips_enabled` | gauge | `/proc/sys/crypto/fips_enabled` |
| `iot_pending_updates` | gauge | Upgradable packages; `-1` when the package manager could not be queried |
| `iot_reboot_required` | gauge | `1` when updates are installed but not running |
| `iot_services_running`, `iot_services_failed` | gauge | systemd unit counts |
| `iot_processes`, `iot_logged_in_users` | gauge | Process and session counts |
| `iot_container_runtime_info` | gauge | Docker / Podman / kubelet versions as labels |

Package-update counts are read from the **local metadata cache only**
(`apt-get -s upgrade`, `dnf -C check-update`). The collector never hits the
network, so a minute-by-minute timer will not turn your fleet into a
distribution mirror DDoS.

## Alerting rules

`prometheus/rules/infra-ops-toolkit.yml` ships rules in four groups:

- **recording** — memory ratio, swap ratio, load per CPU
- **availability** — stale collector, failed systemd units
- **capacity** — disk at 85% / 95%, inode exhaustion, memory pressure, load saturation
- **security** — SELinux not enforcing, no host firewall, updates pending >24h, reboot pending >72h

Thresholds are conservative starting points. Tune them against your own
baseline before wiring them to a pager: an alert that fires on a healthy fleet
teaches people to ignore it.

## The dashboard

`grafana/dashboards/infra-ops-toolkit.json` (uid `infra-ops-toolkit`) is
importable into any Grafana 11+ instance. It has a datasource variable and a
multi-select host variable, so it works unchanged against your own Prometheus.

Five sections: fleet overview stat row, saturation (CPU / load / memory /
swap), storage (bytes and inodes), a colour-coded **security posture** table
with one row per host, and a platform inventory table driven purely by
`iot_build_info` labels.

## Scraping the port scanner

`portcheck.py --format prometheus` emits `portcheck_port_open` and
`portcheck_latency_milliseconds`, so the same textfile mechanism turns it into
a synthetic reachability check:

```bash
python3 python-scripts/portcheck.py db.internal 5432,6379 -f prometheus \
  -o /var/lib/node_exporter/textfile_collector/portcheck.prom
```
