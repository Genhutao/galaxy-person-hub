"""Structured errors shared by the standalone backend."""

from __future__ import annotations

from typing import Any, Optional


class StandaloneError(Exception):
    """Structured, user-readable error.

    Attributes:
        code: stable machine-readable error code (e.g. ``hub_unavailable``).
        status: suggested HTTP status (None for CLI-only errors).
        detail: optional non-secret diagnostic detail (never includes API keys).
        extra: optional extra JSON-safe fields for the error envelope.
    """

    def __init__(
        self,
        message: str,
        code: str = "standalone_error",
        status: Optional[int] = None,
        detail: Any = None,
        extra: Optional[dict] = None,
    ) -> None:
        super().__init__(message)
        self.message = str(message or code)
        self.code = str(code or "standalone_error")
        self.status = int(status) if status is not None else None
        self.detail = detail
        self.extra = dict(extra or {})

    def to_dict(self) -> dict:
        out: dict = {"ok": False, "code": self.code, "error": self.message}
        if self.detail not in (None, "", {}, []):
            out["detail"] = self.detail
        out.update(self.extra)
        return out

    def __repr__(self) -> str:  # pragma: no cover - debug helper
        return f"StandaloneError(code={self.code!r}, status={self.status!r}, message={self.message!r})"


class ConfigError(StandaloneError):
    def __init__(self, message: str, code: str = "config_invalid", detail: Any = None) -> None:
        super().__init__(message, code=code, status=400, detail=detail)


class ProviderError(StandaloneError):
    """All configured main-model candidates failed."""

    def __init__(self, message: str, detail: Any = None, code: str = "provider_failed") -> None:
        super().__init__(message, code=code, status=502, detail=detail)


class HubError(StandaloneError):
    """The C++ Hub was unreachable or returned an error."""


class InvalidRequest(StandaloneError):
    def __init__(self, message: str, code: str = "bad_request", detail: Any = None) -> None:
        super().__init__(message, code=code, status=400, detail=detail)
