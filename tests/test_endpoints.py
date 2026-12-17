"""Behavior tests for public HTTP endpoints (Docker proxy mocked)."""

from __future__ import annotations

from typing import Any
from unittest.mock import AsyncMock, patch

import pytest
from app.config import Settings
from app.host import collect_host_metrics
from app.main import create_app
from app.models import ContainerInfo, HostMetrics
from fastapi.testclient import TestClient


@pytest.fixture
def host_metrics() -> HostMetrics:
    return HostMetrics(
        cpu_percent=12.5,
        mem_total_bytes=8_000_000_000,
        mem_used_bytes=2_000_000_000,
        mem_percent=25.0,
        disk_total_bytes=100_000_000_000,
        disk_used_bytes=40_000_000_000,
        disk_percent=40.0,
    )


@pytest.fixture
def sample_containers() -> list[ContainerInfo]:
    return [
        ContainerInfo(
            name="nginx",
            image="nginx:alpine",
            state="running",
            uptime="Up 3 hours",
        ),
        ContainerInfo(
            name="app_blue",
            image="ghcr.io/claim237/deploy-lab:abc",
            state="running",
            uptime="Up 10 minutes",
        ),
    ]


@pytest.fixture
def client(host_metrics: HostMetrics, sample_containers: list[ContainerInfo]):
    settings = Settings(
        app_version="deadbeef",
        color="green",
        docker_proxy_url="http://socket-proxy-test:2375",
    )
    app = create_app(settings)
    with (
        patch("app.main.collect_host_metrics", return_value=host_metrics),
        patch(
            "app.main.fetch_containers",
            new=AsyncMock(return_value=sample_containers),
        ),
    ):
        with TestClient(app) as test_client:
            yield test_client


def test_healthz_exposes_status_version_color(client: TestClient) -> None:
    response = client.get("/healthz")
    assert response.status_code == 200
    body = response.json()
    assert body == {
        "status": "ok",
        "version": "deadbeef",
        "color": "green",
    }
    assert response.headers["x-served-by"] == "green"
    assert response.headers["x-app-version"] == "deadbeef"


def test_healthz_fail_inject_returns_500(host_metrics: HostMetrics) -> None:
    settings = Settings(app_version="bad", color="blue", fail_healthz=True)
    app = create_app(settings)
    with patch("app.main.collect_host_metrics", return_value=host_metrics):
        with TestClient(app) as test_client:
            response = test_client.get("/healthz")
    assert response.status_code == 500
    assert response.json()["status"] == "fail"
    assert response.headers["x-served-by"] == "blue"


def test_api_status_lists_containers_and_host(
    client: TestClient, sample_containers: list[ContainerInfo]
) -> None:
    response = client.get("/api/status")
    assert response.status_code == 200
    body = response.json()
    assert body["version"] == "deadbeef"
    assert body["color"] == "green"
    assert body["docker_error"] is None
    assert body["containers"] == [c.model_dump() for c in sample_containers]
    assert body["host"]["cpu_percent"] == 12.5
    assert body["host"]["mem_percent"] == 25.0
    assert body["host"]["disk_percent"] == 40.0


def test_index_html_shows_version_and_color_prominently(client: TestClient) -> None:
    response = client.get("/")
    assert response.status_code == 200
    assert "text/html" in response.headers["content-type"]
    text = response.text
    assert "deadbeef" in text
    assert "green" in text
    assert "홈서버 상태" in text
    assert "nginx" in text


def test_metrics_prometheus_format_with_labels(client: TestClient) -> None:
    client.get("/healthz")
    response = client.get("/metrics")
    assert response.status_code == 200
    body = response.text
    assert "deploy_lab_requests_total" in body
    assert "deploy_lab_request_latency_seconds" in body
    assert 'version="deadbeef"' in body
    assert 'color="green"' in body


def test_api_status_surfaces_docker_proxy_failure(host_metrics: HostMetrics) -> None:
    settings = Settings(app_version="v1", color="blue")
    app = create_app(settings)
    with (
        patch("app.main.collect_host_metrics", return_value=host_metrics),
        patch(
            "app.main.fetch_containers",
            new=AsyncMock(side_effect=OSError("proxy down")),
        ),
    ):
        with TestClient(app) as test_client:
            response = test_client.get("/api/status")
    assert response.status_code == 200
    body = response.json()
    assert body["containers"] == []
    assert body["docker_error"] == "proxy down"


def test_parse_containers_from_docker_api_shape() -> None:
    from app.docker_client import parse_containers

    raw: list[dict[str, Any]] = [
        {
            "Names": ["/web"],
            "Image": "web:1",
            "State": "running",
            "Status": "Up 1 minute",
            "Id": "abc123",
        }
    ]
    parsed = parse_containers(raw)
    assert parsed[0].name == "web"
    assert parsed[0].image == "web:1"
    assert parsed[0].state == "running"
    assert parsed[0].uptime == "Up 1 minute"


def test_collect_host_metrics_returns_positive_totals() -> None:
    metrics = collect_host_metrics("/")
    assert metrics.mem_total_bytes > 0
    assert metrics.disk_total_bytes > 0
    assert 0.0 <= metrics.cpu_percent <= 100.0
