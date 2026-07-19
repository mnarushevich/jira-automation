from __future__ import annotations

from pydantic import Field, HttpUrl, SecretStr, field_validator
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    """Configuration loaded from environment variables or a local .env file."""

    model_config = SettingsConfigDict(
        env_file=".env",
        env_file_encoding="utf-8",
        extra="ignore",
        case_sensitive=False,
    )

    jira_base_url: HttpUrl
    jira_email: str = Field(min_length=1)
    jira_api_token: SecretStr
    jira_jql: str = "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC"

    database_url: SecretStr
    poll_interval_seconds: float = Field(default=30, gt=0)
    jira_page_size: int = Field(default=100, ge=1, le=100)
    http_timeout_seconds: float = Field(default=20, gt=0)
    notify_on_initial_sync: bool = False
    log_level: str = "INFO"

    @field_validator("jira_email", "jira_jql")
    @classmethod
    def must_not_be_blank(cls, value: str) -> str:
        value = value.strip()
        if not value:
            raise ValueError("must not be blank")
        return value

    @field_validator("log_level")
    @classmethod
    def normalize_log_level(cls, value: str) -> str:
        normalized = value.strip().upper()
        allowed = {"CRITICAL", "ERROR", "WARNING", "INFO", "DEBUG"}
        if normalized not in allowed:
            raise ValueError(f"must be one of: {', '.join(sorted(allowed))}")
        return normalized

    @property
    def jira_base_url_string(self) -> str:
        return str(self.jira_base_url).rstrip("/")
