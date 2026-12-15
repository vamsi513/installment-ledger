"""Opt-in checks that exercise the complete Compose event path."""

from __future__ import annotations

import subprocess
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parent.parent


@pytest.fixture(autouse=True)
def clear_tables() -> None:
    """Override the normal suite's host-Postgres fixture for this isolated stack."""


@pytest.mark.e2e
def test_payment_event_is_applied_once_across_a_publisher_restart() -> None:
    subprocess.run(
        [str(REPO_ROOT / "scripts" / "e2e_events.sh")],
        cwd=REPO_ROOT,
        check=True,
    )
