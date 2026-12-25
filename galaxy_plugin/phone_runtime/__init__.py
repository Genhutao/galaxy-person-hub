"""Galaxy Phone Runtime sidecar package."""
from .compat import (
    EXECUTED_BY,
    LIMITS,
    MAX_LINE_CHARS,
    MAX_PAGE_TEXT_CHARS,
    MAX_RESULTS_PER_PUSH,
    MAX_SCREEN_LINES,
)
from .server import PhoneRuntime, create_server

__all__ = [
    "PhoneRuntime",
    "create_server",
    "MAX_SCREEN_LINES",
    "MAX_LINE_CHARS",
    "MAX_PAGE_TEXT_CHARS",
    "MAX_RESULTS_PER_PUSH",
    "LIMITS",
    "EXECUTED_BY",
]

__version__ = "1.0.0"
