"""Prometheus metrics labeled by deploy version and color."""

from __future__ import annotations

from prometheus_client import Counter, Histogram

REQUEST_COUNT = Counter(
    "deploy_lab_requests_total",
    "Total HTTP requests",
    labelnames=("version", "color", "method", "path", "status"),
)

REQUEST_LATENCY = Histogram(
    "deploy_lab_request_latency_seconds",
    "HTTP request latency in seconds",
    labelnames=("version", "color", "method", "path"),
    buckets=(0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1.0, 2.5, 5.0),
)

ERROR_COUNT = Counter(
    "deploy_lab_errors_total",
    "Total HTTP responses with status >= 500",
    labelnames=("version", "color", "method", "path"),
)
