"""Ephemeral Tart VM lifecycle wrapper for standalone macOS E2E tests."""

from __future__ import annotations

import atexit
import os
import shlex
import shutil
import signal
import subprocess
import time
import uuid
from pathlib import Path

DEFAULT_BASE_IMAGE = "ghcr.io/cirruslabs/macos-golden-gate-base:latest"


def _running_macos_vms() -> list[str]:
    result = subprocess.run(
        ["tart", "list"], capture_output=True, text=True, check=True
    )
    running: list[str] = []
    for line in result.stdout.splitlines()[1:]:
        parts = line.split()
        if parts and parts[-1] == "running":
            running.append(parts[1])
    return running


class TartVM:
    """Manages a single ephemeral APFS-cloned Tart macOS VM."""

    def __init__(
        self,
        *,
        base_image: str = DEFAULT_BASE_IMAGE,
        cpu: int = 6,
        memory_mb: int = 16384,
        display: str = "1440x900",
        gui: bool = False,
        name_prefix: str = "casper-e2e",
    ) -> None:
        if not shutil.which("tart"):
            raise RuntimeError(
                "tart is not installed on PATH (brew install openai/tools/tart)"
            )
        self.base_image = base_image
        self.cpu = cpu
        self.memory_mb = memory_mb
        self.display = display
        self.gui = gui
        self.name = f"{name_prefix}-{uuid.uuid4().hex[:8]}"
        self._proc: subprocess.Popen[bytes] | None = None
        self._cloned = False
        self._atexit_registered = False

    def start(self, *, boot_timeout: float = 90.0) -> None:
        running = _running_macos_vms()
        if len(running) >= 2:
            raise RuntimeError(
                "Apple Virtualization.Framework allows at most 2 running macOS VMs; "
                f"already running: {', '.join(running)}"
            )

        subprocess.run(["tart", "clone", self.base_image, self.name], check=True)
        self._cloned = True
        if not self._atexit_registered:
            atexit.register(self.delete)
            self._atexit_registered = True

        subprocess.run(
            [
                "tart",
                "set",
                self.name,
                "--cpu",
                str(self.cpu),
                "--memory",
                str(self.memory_mb),
                "--display",
                self.display,
            ],
            check=True,
        )

        cmd = ["tart", "run"]
        if not self.gui:
            cmd.append("--no-graphics")
        cmd.append(self.name)

        log_path = Path(f"/tmp/{self.name}.log")
        with log_path.open("wb") as log_file:
            self._proc = subprocess.Popen(
                cmd,
                stdin=subprocess.DEVNULL,
                stdout=log_file,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )

        self._wait_for_desktop(timeout=boot_timeout)

    def _wait_for_desktop(self, *, timeout: float) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self._proc and self._proc.poll() is not None:
                log_text = Path(f"/tmp/{self.name}.log").read_text(errors="replace")
                raise RuntimeError(
                    f"tart run exited early ({self._proc.returncode}):\n{log_text}"
                )
            remaining = max(1.0, min(5.0, deadline - time.monotonic()))
            try:
                probe = self.exec(
                    "pgrep -u admin Dock >/dev/null", check=False, timeout=remaining
                )
                if probe.returncode == 0:
                    return
            except subprocess.TimeoutExpired:
                pass
            time.sleep(1.0)
        raise TimeoutError(
            f"VM {self.name} did not reach desktop within {timeout:.0f}s"
        )

    def exec(
        self,
        command: str,
        *,
        check: bool = True,
        timeout: float = 120.0,
        input_bytes: bytes | None = None,
    ) -> subprocess.CompletedProcess[bytes]:
        args = ["tart", "exec"]
        if input_bytes is not None:
            args.append("-i")
        args.extend([self.name, "bash", "-lc", command])
        res = subprocess.run(
            args,
            input=input_bytes,
            capture_output=True,
            check=False,
            timeout=timeout,
        )
        if check and res.returncode != 0:
            stdout = res.stdout.decode("utf-8", errors="replace").strip()
            stderr = res.stderr.decode("utf-8", errors="replace").strip()
            raise RuntimeError(
                f"VM command failed (exit {res.returncode}): {command.strip()}\n"
                f"stdout:\n{stdout}\nstderr:\n{stderr}"
            )
        return res

    def exec_text(
        self, command: str, *, check: bool = True, timeout: float = 120.0
    ) -> str:
        res = self.exec(command, check=check, timeout=timeout)
        return res.stdout.decode("utf-8", errors="replace").strip()

    def write_file(self, remote_path: str, content: bytes) -> None:
        parent = shlex.quote(str(Path(remote_path).parent))
        target = shlex.quote(remote_path)
        expected = len(content)
        self.exec(
            f"mkdir -p {parent} && cat > {target} && test $(wc -c < {target}) -eq {expected}",
            input_bytes=content,
        )

    def copy_app(
        self, local_app: Path, remote_app: str = "/Applications/Casper.app"
    ) -> None:
        """Stream a local .app bundle into the VM without AppleDouble sidecar files."""
        resolved = local_app.resolve()
        if not resolved.is_dir():
            raise FileNotFoundError(f"App bundle not found: {resolved}")

        stage_dir = f"/tmp/app-stage-{uuid.uuid4().hex[:8]}"
        remote_target = shlex.quote(remote_app)
        remote_stage = shlex.quote(stage_dir)
        remote_extracted = shlex.quote(f"{stage_dir}/{resolved.name}")

        tar_env = {**os.environ, "COPYFILE_DISABLE": "1"}
        tar_proc = subprocess.Popen(
            ["tar", "-cf", "-", "-C", str(resolved.parent), resolved.name],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=tar_env,
        )
        assert tar_proc.stdout is not None
        extract_cmd = (
            f"set -euo pipefail; mkdir -p {remote_stage}; "
            f"tar -xf - -C {remote_stage}; "
            f"rm -rf {remote_target}; "
            f"mv {remote_extracted} {remote_target}; "
            f"rm -rf {remote_stage}; "
            f"xattr -dr com.apple.quarantine {remote_target} 2>/dev/null || true"
        )
        guest_proc = subprocess.Popen(
            ["tart", "exec", "-i", self.name, "bash", "-lc", extract_cmd],
            stdin=tar_proc.stdout,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
        )
        tar_proc.stdout.close()

        guest_out, guest_err = guest_proc.communicate(timeout=120)
        tar_err = tar_proc.stderr.read() if tar_proc.stderr else b""
        tar_rc = tar_proc.wait(timeout=30)

        if tar_rc != 0 or guest_proc.returncode != 0:
            raise RuntimeError(
                f"Failed to copy {resolved} into VM {self.name} "
                f"(tar={tar_rc}, guest={guest_proc.returncode})\n"
                f"tar stderr: {tar_err.decode('utf-8', errors='replace').strip()}\n"
                f"guest stdout: {guest_out.decode('utf-8', errors='replace').strip()}\n"
                f"guest stderr: {guest_err.decode('utf-8', errors='replace').strip()}"
            )

    def format_diagnostics(self) -> str:
        """Return Casper logs and guest UI state as text for inline failure reporting."""
        res = self.exec(
            """
echo "=== CASPER LOGS ==="
log show --last 10m --predicate 'subsystem == "io.jeph.Casper"' --info --debug --style compact 2>&1 || true
echo "=== DEFAULTS ==="
defaults read io.jeph.Casper 2>&1 || true
echo "=== HISTORY ==="
sqlite3 "$HOME/Library/Application Support/Casper/History.sqlite" "SELECT * FROM dictation;" 2>&1 || true
echo "=== CASPER AX ==="
/tmp/casper-ax dump io.jeph.Casper 2>&1 || true
echo "=== TEXTEDIT AX ==="
/tmp/casper-ax dump com.apple.TextEdit 2>&1 || true
""",
            check=False,
            timeout=30,
        )
        return (res.stdout + res.stderr).decode("utf-8", errors="replace").strip()

    def collect_artifacts(self, dest_dir: Path) -> None:
        dest_dir.mkdir(parents=True, exist_ok=True)

        shot = self.exec(
            "screencapture -x /tmp/e2e_failure.png", check=False, timeout=15
        )
        if shot.returncode == 0:
            png = self.exec("cat /tmp/e2e_failure.png", check=False, timeout=15)
            if png.returncode == 0 and png.stdout:
                (dest_dir / "screen.png").write_bytes(png.stdout)

        (dest_dir / "diagnostics.txt").write_text(
            self.format_diagnostics(), encoding="utf-8"
        )

    def stop(self) -> None:
        if self._cloned:
            subprocess.run(
                ["tart", "stop", self.name],
                capture_output=True,
                check=False,
                timeout=30,
            )
        if self._proc is not None:
            try:
                self._proc.wait(timeout=15)
            except subprocess.TimeoutExpired:
                os.killpg(os.getpgid(self._proc.pid), signal.SIGKILL)
                self._proc.wait(timeout=5)
            self._proc = None

    def delete(self) -> None:
        self.stop()
        if self._cloned:
            subprocess.run(
                ["tart", "delete", self.name],
                capture_output=True,
                check=False,
                timeout=30,
            )
            self._cloned = False
        Path(f"/tmp/{self.name}.log").unlink(missing_ok=True)
