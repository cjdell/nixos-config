#!/usr/bin/env python3
"""Small read-only metrics collector and web server for Colin's dashboard.

Host interfaces are read from sysfs. The media VPN's wg1 interface lives in
qBittorrent's network namespace, so its counters and addresses are read through
nsenter without changing that namespace or the tunnel configuration.
"""

import argparse
import functools
import json
import os
from pathlib import Path
import subprocess
import threading
import time
from http.server import SimpleHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


POLL_SECONDS = 5
INTERFACE_SPECS = (
    {"id": "lan", "label": "LAN", "interface": "eno1"},
    {"id": "tailscale", "label": "Tailscale", "interface": "tailscale0"},
    # Show only the tunnel that actually routes media traffic. Host wg0 remains
    # configured, but is not displayed: it shares the Proton profile with wg1
    # and has host routing/DNS suppressed.
    {
        "id": "media-vpn",
        "label": "Media VPN",
        "interface": "wg1",
        "namespace": "bittorrent",
    },
)
DISK_SPECS = (
    {"path": "/", "label": "System", "source": "ext4"},
    {"path": "/boot", "label": "Boot", "source": "vfat"},
    {
        "path": "/electronerds",
        "label": "ZFS pool",
        "source": "electronerds",
        "zpool": "electronerds",
    },
)


def run_command(args):
    """Run a read-only local command and return stdout."""
    result = subprocess.run(
        args, capture_output=True, text=True, timeout=8, check=False
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or f"command exited {result.returncode}"
        raise RuntimeError(detail)
    return result.stdout


def interface_addresses(interface, pid=None):
    prefix = [] if pid is None else ["nsenter", "-t", pid, "-n"]
    output = run_command(
        prefix + ["ip", "-json", "address", "show", "dev", interface]
    )
    addresses = []
    for item in json.loads(output):
        for address in item.get("addr_info", []):
            if address.get("family") not in ("inet", "inet6"):
                continue
            local = address.get("local")
            if local:
                prefix_length = address.get("prefixlen", "?")
                addresses.append(f"{local}/{prefix_length}")
    return addresses


def namespace_pid(container):
    pid = run_command(
        ["podman", "inspect", container, "--format", "{{.State.Pid}}"]
    ).strip()
    if not pid.isdigit() or int(pid) <= 0:
        raise RuntimeError(f"{container} container is not running")
    return pid


def namespace_counters(interface, pid):
    output = run_command(
        ["nsenter", "-t", pid, "-n", "cat", "/proc/net/dev"]
    )
    for line in output.splitlines():
        if ":" not in line:
            continue
        name, values = line.split(":", 1)
        if name.strip() != interface:
            continue
        fields = values.split()
        if len(fields) < 9:
            break
        return int(fields[0]), int(fields[8])
    raise RuntimeError(f"{interface} is not present in the qBittorrent namespace")


def host_counters(interface):
    base = Path("/sys/class/net") / interface
    rx_bytes = int((base / "statistics" / "rx_bytes").read_text().strip())
    tx_bytes = int((base / "statistics" / "tx_bytes").read_text().strip())
    state = (base / "operstate").read_text().strip()
    return rx_bytes, tx_bytes, state


def read_interface(spec):
    pid = None
    if spec.get("namespace"):
        pid = namespace_pid(spec["namespace"])
        rx_bytes, tx_bytes = namespace_counters(spec["interface"], pid)
        state = "up"
    else:
        rx_bytes, tx_bytes, state = host_counters(spec["interface"])

    # Addresses are supplementary; a failure here must not hide valid counters.
    try:
        addresses = interface_addresses(spec["interface"], pid)
    except Exception:
        addresses = []

    return {
        "available": True,
        "state": state,
        "rx_bytes": rx_bytes,
        "tx_bytes": tx_bytes,
        "addresses": addresses,
        "error": None,
    }


def cpu_sample():
    with open("/proc/stat", encoding="utf-8") as stat_file:
        for line in stat_file:
            if line.startswith("cpu "):
                fields = [int(value) for value in line.split()[1:]]
                if len(fields) < 8:
                    break
                # Guest time is already included in user/nice; do not count it
                # twice when calculating the aggregate CPU total.
                return {
                    "total": sum(fields[:8]),
                    "idle": fields[3] + fields[4],
                }
    raise RuntimeError("aggregate CPU statistics are unavailable")


def memory_sample():
    values = {}
    with open("/proc/meminfo", encoding="utf-8") as meminfo:
        for line in meminfo:
            key, separator, rest = line.partition(":")
            if not separator:
                continue
            fields = rest.split()
            if len(fields) >= 2 and fields[1] == "kB":
                values[key] = int(fields[0]) * 1024

    total = values["MemTotal"]
    available = values.get("MemAvailable", values["MemFree"])
    swap_total = values.get("SwapTotal", 0)
    swap_free = values.get("SwapFree", swap_total)
    return {
        "total": total,
        "available": available,
        "used": total - available,
        "percent": (total - available) * 100 / total if total else None,
        "swap_total": swap_total,
        "swap_free": swap_free,
        "swap_used": swap_total - swap_free,
    }


def disk_sample():
    disks = []
    for spec in DISK_SPECS:
        result = {
            "path": spec["path"],
            "label": spec["label"],
            "source": spec["source"],
            "available": False,
            "error": None,
        }
        if not os.path.ismount(spec["path"]):
            result["error"] = "filesystem is not mounted"
            disks.append(result)
            continue
        try:
            if spec.get("zpool"):
                # ZFS statvfs can report free space differently from actual
                # allocation. Use zpool's parsable size/alloc/free values so
                # the dashboard reflects the pool's real capacity and usage.
                output = run_command(
                    [
                        "zpool",
                        "list",
                        "-H",
                        "-p",
                        "-o",
                        "name,size,alloc,free,capacity",
                        spec["zpool"],
                    ]
                )
                fields = output.strip().split()
                if len(fields) < 5:
                    raise RuntimeError("zpool returned an unexpected row")
                total = int(fields[1])
                used = int(fields[2])
                free = int(fields[3])
                result.update(
                    {
                        "available": True,
                        "total": total,
                        "free": free,
                        "used": used,
                        "percent": float(fields[4].rstrip("%")),
                    }
                )
            else:
                stat = os.statvfs(spec["path"])
                fragment_size = stat.f_frsize or stat.f_bsize
                total = stat.f_blocks * fragment_size
                free = stat.f_bavail * fragment_size
                result.update(
                    {
                        "available": True,
                        "total": total,
                        "free": free,
                        "used": total - free,
                        "percent": (total - free) * 100 / total if total else None,
                    }
                )
        except (OSError, RuntimeError, ValueError) as error:
            result["error"] = str(error)
        disks.append(result)
    return disks


def take_sample():
    interfaces = {}
    for spec in INTERFACE_SPECS:
        public_spec = {
            "id": spec["id"],
            "label": spec["label"],
            "interface": spec["interface"],
        }
        try:
            interfaces[spec["id"]] = {
                **public_spec,
                **read_interface(spec),
            }
        except Exception as error:
            interfaces[spec["id"]] = {
                **public_spec,
                "available": False,
                "state": "unavailable",
                "rx_bytes": None,
                "tx_bytes": None,
                "addresses": [],
                "error": str(error),
            }

    load_fields = Path("/proc/loadavg").read_text().split()
    uptime = float(Path("/proc/uptime").read_text().split()[0])
    return {
        "sampled_at": time.time(),
        "monotonic": time.monotonic(),
        "cpu_raw": cpu_sample(),
        "memory": memory_sample(),
        "disks": disk_sample(),
        "interfaces": interfaces,
        "load_average": [float(value) for value in load_fields[:3]],
        "uptime": uptime,
    }


def rate(previous, current, key, elapsed):
    if not previous or not current or elapsed <= 0:
        return None
    old_value = previous.get(key)
    new_value = current.get(key)
    if old_value is None or new_value is None:
        return None
    difference = new_value - old_value
    # A counter reset should be shown as unknown rather than a negative rate.
    return difference / elapsed if difference >= 0 else None


def make_snapshot(previous, current):
    elapsed = (
        current["monotonic"] - previous["monotonic"] if previous else 0
    )
    cpu_usage = None
    if previous:
        old_cpu = previous["cpu_raw"]
        new_cpu = current["cpu_raw"]
        total_delta = new_cpu["total"] - old_cpu["total"]
        idle_delta = new_cpu["idle"] - old_cpu["idle"]
        if total_delta > 0:
            cpu_usage = max(
                0.0,
                min(100.0, (1 - idle_delta / total_delta) * 100),
            )

    interfaces = []
    for spec in INTERFACE_SPECS:
        interface_id = spec["id"]
        current_interface = current["interfaces"][interface_id]
        previous_interface = (
            previous["interfaces"][interface_id] if previous else None
        )
        public_interface = dict(current_interface)
        public_interface["rx_rate"] = rate(
            previous_interface, current_interface, "rx_bytes", elapsed
        )
        public_interface["tx_rate"] = rate(
            previous_interface, current_interface, "tx_bytes", elapsed
        )
        interfaces.append(public_interface)

    return {
        "timestamp": current["sampled_at"],
        "poll_seconds": POLL_SECONDS,
        "cpu": {
            "usage": cpu_usage,
            "count": os.cpu_count() or 1,
        },
        "memory": current["memory"],
        "disks": current["disks"],
        "interfaces": interfaces,
        "load_average": current["load_average"],
        "uptime": current["uptime"],
    }


class Collector:
    def __init__(self):
        self.lock = threading.Lock()
        self.previous = None
        self.current_snapshot = {"error": "metrics collector is starting"}

    def refresh(self):
        current = take_sample()
        with self.lock:
            self.current_snapshot = make_snapshot(self.previous, current)
            self.previous = current

    def snapshot(self):
        with self.lock:
            return self.current_snapshot

    def run(self):
        while True:
            try:
                self.refresh()
            except Exception as error:
                with self.lock:
                    self.current_snapshot = {
                        "error": f"metrics collection failed: {error}"
                    }
            time.sleep(POLL_SECONDS)


class MetricsHandler(SimpleHTTPRequestHandler):
    def __init__(self, *args, collector, **kwargs):
        self.collector = collector
        super().__init__(*args, **kwargs)

    def do_GET(self):
        path = urlsplit(self.path).path
        if path == "/api/metrics":
            body = json.dumps(self.collector.snapshot()).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.send_header("Cache-Control", "no-store")
            self.end_headers()
            self.wfile.write(body)
            return
        if path not in ("/", "/index.html"):
            self.send_error(404)
            return
        self.path = "/index.html"
        super().do_GET()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--static-dir", required=True)
    args = parser.parse_args()

    collector = Collector()
    try:
        collector.refresh()
    except Exception:
        # The background collector will retry and report a useful API error.
        pass
    threading.Thread(target=collector.run, daemon=True).start()

    handler = functools.partial(
        MetricsHandler,
        directory=args.static_dir,
        collector=collector,
    )
    server = ThreadingHTTPServer((args.host, args.port), handler)
    server.daemon_threads = True
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
