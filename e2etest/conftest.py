"""Pytest fixtures for ephemeral per-test Tart macOS VMs."""

from __future__ import annotations

import sys
from collections.abc import Generator
from pathlib import Path
from typing import Any

import pytest

from tart_vm import DEFAULT_BASE_IMAGE, TartVM

DEFAULT_APP_PATH = (
    Path(__file__).resolve().parent.parent
    / "build/Casper.xcarchive/Products/Applications/Casper.app"
)


def pytest_addoption(parser: pytest.Parser) -> None:
    parser.addoption(
        "--app",
        default=str(DEFAULT_APP_PATH),
        help=(
            "Path to the built Casper.app bundle to test "
            "(default: build/Casper.xcarchive/Products/Applications/Casper.app)."
        ),
    )
    parser.addoption(
        "--base-image",
        default=DEFAULT_BASE_IMAGE,
        help="Tart OCI image or local template VM to clone for each test.",
    )
    parser.addoption(
        "--headful",
        action="store_true",
        default=False,
        help="Show the Tart VM window instead of running headless (--no-graphics).",
    )
    parser.addoption(
        "--keep-vm",
        action="store_true",
        default=False,
        help="Keep the VM on disk if a test fails for interactive debugging.",
    )
    parser.addoption(
        "--artifacts-dir",
        default=None,
        help="Optional directory to save screenshots and logs on failure (disabled by default).",
    )


@pytest.hookimpl(hookwrapper=True, tryfirst=True)
def pytest_runtest_makereport(
    item: pytest.Item, call: pytest.CallInfo[object]
) -> Generator[None, Any, None]:
    del call
    outcome = yield
    rep = outcome.get_result()
    setattr(item, f"rep_{rep.when}", rep)


@pytest.fixture
def app_path(request: pytest.FixtureRequest) -> Path:
    """Resolve and validate the built Casper.app before spinning up a VM."""
    path = Path(request.config.getoption("--app")).expanduser().resolve()
    if not path.is_dir() or not (path / "Contents/MacOS/Casper").is_file():
        pytest.fail(
            f"Built Casper.app not found at {path}. "
            "Run 'make archive' first, or pass --app /path/to/Casper.app."
        )
    return path


@pytest.fixture
def vm(request: pytest.FixtureRequest) -> Generator[TartVM, None, None]:
    """Provide a brand-new ephemeral Tart VM and delete it completely on teardown."""
    instance = TartVM(
        base_image=request.config.getoption("--base-image"),
        gui=request.config.getoption("--headful"),
    )
    started = False
    try:
        instance.start()
        started = True
        yield instance
    finally:
        failed = bool(
            getattr(request.node, "rep_call", None) and request.node.rep_call.failed
        )
        if failed and started:
            print(
                f"\n--- Failure diagnostics ({instance.name}) ---\n"
                f"{instance.format_diagnostics()}\n",
                file=sys.stderr,
            )
            artifacts_opt = request.config.getoption("--artifacts-dir")
            if artifacts_opt:
                instance.collect_artifacts(
                    Path(artifacts_opt) / f"{request.node.name}-{instance.name}"
                )
        if failed and request.config.getoption("--keep-vm"):
            print(
                f"\nKeeping failed VM '{instance.name}' (--keep-vm). "
                f"Delete with: tart delete {instance.name}",
                file=sys.stderr,
            )
        else:
            instance.delete()
