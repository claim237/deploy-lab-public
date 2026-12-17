"""Runtime config parsed once at the process boundary."""

from __future__ import annotations

from functools import lru_cache
from typing import Literal

from pydantic import Field, field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict

Color = Literal["blue", "green"]


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=None,
        extra="ignore",
        populate_by_name=True,
    )

    app_version: str = Field(default="dev", validation_alias="APP_VERSION")
    color: Color = Field(default="blue", validation_alias="COLOR")
    docker_proxy_url: str = Field(
        default="http://socket-proxy:2375",
        validation_alias="DOCKER_PROXY_URL",
    )
    host_root: str = Field(default="/", validation_alias="HOST_ROOT")
    fail_healthz: bool = Field(default=False, validation_alias="FAIL_HEALTHZ")

    @field_validator("color", mode="before")
    @classmethod
    def normalize_color(cls, value: object) -> object:
        if isinstance(value, str):
            return value.strip().lower()
        return value

    @field_validator("fail_healthz", mode="before")
    @classmethod
    def parse_fail_healthz(cls, value: object) -> object:
        if isinstance(value, str):
            return value.strip().lower() in {"1", "true", "yes", "on"}
        return value


@lru_cache
def get_settings() -> Settings:
    return Settings()
