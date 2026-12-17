"""Homeserver status dashboard HTTP service."""

from __future__ import annotations

import time
from pathlib import Path

import httpx
from fastapi import FastAPI, Request
from fastapi.responses import HTMLResponse, JSONResponse, Response
from fastapi.templating import Jinja2Templates
from prometheus_client import CONTENT_TYPE_LATEST, generate_latest
from starlette.middleware.base import BaseHTTPMiddleware

from app.config import Settings, get_settings
from app.docker_client import fetch_containers
from app.host import collect_host_metrics
from app.metrics_registry import ERROR_COUNT, REQUEST_COUNT, REQUEST_LATENCY
from app.models import HealthPayload, StatusPayload

TEMPLATES = Jinja2Templates(directory=str(Path(__file__).parent / "templates"))


def create_app(settings: Settings | None = None) -> FastAPI:
    cfg = settings or get_settings()
    app = FastAPI(title="deploy-lab", docs_url=None, redoc_url=None)
    app.state.settings = cfg
    app.add_middleware(MetricsMiddleware)

    @app.get("/healthz", response_model=HealthPayload)
    async def healthz() -> HealthPayload | JSONResponse:
        if cfg.fail_healthz:
            return JSONResponse(
                status_code=500,
                content={
                    "status": "fail",
                    "version": cfg.app_version,
                    "color": cfg.color,
                },
            )
        return HealthPayload(status="ok", version=cfg.app_version, color=cfg.color)

    @app.get("/api/status", response_model=StatusPayload)
    async def api_status() -> StatusPayload:
        return await build_status(cfg)

    @app.get("/", response_class=HTMLResponse)
    async def index(request: Request) -> HTMLResponse:
        payload = await build_status(cfg)
        return TEMPLATES.TemplateResponse(
            request,
            "index.html",
            {
                "status": payload,
                "version": payload.version,
                "color": payload.color,
            },
        )

    @app.get("/metrics")
    async def metrics() -> Response:
        return Response(content=generate_latest(), media_type=CONTENT_TYPE_LATEST)

    return app


async def build_status(cfg: Settings) -> StatusPayload:
    host = collect_host_metrics(cfg.host_root)
    docker_error: str | None = None
    containers = []
    try:
        containers = await fetch_containers(cfg.docker_proxy_url)
    except (httpx.HTTPError, ValueError, OSError) as exc:
        docker_error = str(exc)
    return StatusPayload(
        version=cfg.app_version,
        color=cfg.color,
        containers=containers,
        host=host,
        docker_error=docker_error,
    )


class MetricsMiddleware(BaseHTTPMiddleware):
    async def dispatch(self, request: Request, call_next):  # type: ignore[no-untyped-def]
        settings: Settings = request.app.state.settings
        if request.url.path == "/metrics":
            response = await call_next(request)
            response.headers["X-Served-By"] = settings.color
            response.headers["X-App-Version"] = settings.app_version
            return response

        path = request.url.path
        method = request.method
        started = time.perf_counter()
        status_code = 500
        try:
            response = await call_next(request)
            status_code = response.status_code
            response.headers["X-Served-By"] = settings.color
            response.headers["X-App-Version"] = settings.app_version
            return response
        finally:
            elapsed = time.perf_counter() - started
            labels = {
                "version": settings.app_version,
                "color": settings.color,
                "method": method,
                "path": path,
            }
            REQUEST_LATENCY.labels(**labels).observe(elapsed)
            REQUEST_COUNT.labels(**labels, status=str(status_code)).inc()
            if status_code >= 500:
                ERROR_COUNT.labels(**labels).inc()


app = create_app()
