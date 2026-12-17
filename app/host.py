"""Host resource metrics via psutil."""

from __future__ import annotations

import psutil

from app.models import HostMetrics


def collect_host_metrics(root: str = "/") -> HostMetrics:
    cpu = float(psutil.cpu_percent(interval=0.1))
    mem = psutil.virtual_memory()
    disk = psutil.disk_usage(root)
    return HostMetrics(
        cpu_percent=cpu,
        mem_total_bytes=int(mem.total),
        mem_used_bytes=int(mem.used),
        mem_percent=float(mem.percent),
        disk_total_bytes=int(disk.total),
        disk_used_bytes=int(disk.used),
        disk_percent=float(disk.percent),
    )
