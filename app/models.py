"""Domain types for status payloads."""

from __future__ import annotations

from pydantic import BaseModel, Field

from app.config import Color


class ContainerInfo(BaseModel):
    name: str
    image: str
    state: str
    uptime: str


class HostMetrics(BaseModel):
    cpu_percent: float
    mem_total_bytes: int
    mem_used_bytes: int
    mem_percent: float
    disk_total_bytes: int
    disk_used_bytes: int
    disk_percent: float


class StatusPayload(BaseModel):
    version: str
    color: Color
    containers: list[ContainerInfo] = Field(default_factory=list)
    host: HostMetrics
    docker_error: str | None = None


class HealthPayload(BaseModel):
    status: str
    version: str
    color: Color
