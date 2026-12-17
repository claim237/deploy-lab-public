"""Docker Engine API client via read-only socket proxy."""

from __future__ import annotations

from typing import Any

import httpx

from app.models import ContainerInfo


def _container_name(raw: dict[str, Any]) -> str:
    names = raw.get("Names") or []
    if names:
        return str(names[0]).lstrip("/")
    return str(raw.get("Id", "unknown"))[:12]


def parse_containers(payload: list[dict[str, Any]]) -> list[ContainerInfo]:
    containers: list[ContainerInfo] = []
    for item in payload:
        containers.append(
            ContainerInfo(
                name=_container_name(item),
                image=str(item.get("Image") or ""),
                state=str(item.get("State") or "unknown"),
                uptime=str(item.get("Status") or ""),
            )
        )
    return containers


async def fetch_containers(base_url: str, timeout: float = 5.0) -> list[ContainerInfo]:
    url = base_url.rstrip("/") + "/containers/json?all=true"
    async with httpx.AsyncClient(timeout=timeout) as client:
        response = await client.get(url)
        response.raise_for_status()
        data = response.json()
    if not isinstance(data, list):
        raise ValueError("unexpected docker containers payload")
    return parse_containers(data)
