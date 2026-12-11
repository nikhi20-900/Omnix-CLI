"""Measure local CLI and native TUI latency using a disposable Calculator project."""

from __future__ import annotations

import argparse
import math
import os
import platform
import shlex
import statistics
import subprocess
import sys
import tempfile
import time
from collections.abc import Callable
from pathlib import Path

from test_tui_terminal import Terminal, launch_terminal

from omnix_cli.core.state_manager import StateManager

PYTHON_ENGINE = [sys.executable, "-m", "omnix_cli.cli.main"]
CLI_COMMANDS = ("--version", "models", "blueprint")
BLUEPRINT_COMMAND = "/blueprint"
COMPOSER_COMMAND = f"> {BLUEPRINT_COMMAND}"
CATALOG = "Commands ·"


def timed_screen(ui: Terminal, start: float, ready: Callable[[], bool], description: str) -> float:
    """Capture the first matching frame, before the PTY helper drains its buffer."""
    elapsed = 0.0

    def observe() -> bool:
        nonlocal elapsed
        if ready():
            elapsed = time.perf_counter() - start
            return True
        return False

    ui.wait(observe, description=description)
    return elapsed


def submit_blueprint(ui: Terminal) -> float:
    ui.send(b"/blueprint\r")
    ui.wait(
        lambda: COMPOSER_COMMAND in ui.text and CATALOG not in ui.text,
        description="Blueprint inserted into composer",
    )

    def current_output() -> str:
        screen = ui.text
        _, marker, output = screen.rpartition(f"Running {BLUEPRINT_COMMAND}")
        return output if marker and COMPOSER_COMMAND not in screen else ""

    def visible() -> bool:
        output = current_output()
        return "Project Blueprint" in output and "Calculator" in output

    start = time.perf_counter()
    ui.send(b"\r")
    elapsed = timed_screen(ui, start, visible, "First visible Calculator blueprint output")
    ui.wait(
        lambda: "Finished successfully." in current_output(), description="Blueprint completion"
    )
    return elapsed


def measure_tui(binary: str, workspace: Path, env: dict[str, str]) -> tuple[float, float, float]:
    start = time.perf_counter()
    with launch_terminal(workspace, 120, 48, [binary], env) as ui:
        requested = False

        def catalog_ready() -> bool:
            nonlocal requested
            screen = ui.text
            if not requested and "Omnix CLI" in screen:
                ui.send(b"/")
                requested = True
            return CATALOG in screen and "/blueprint" in screen

        catalog = timed_screen(ui, start, catalog_ready, "Slash catalog ready")
        ui.send(b"\x1b")
        ui.wait(lambda: CATALOG not in ui.text, description="Slash catalog dismissed")
        first = submit_blueprint(ui)
        repeated = submit_blueprint(ui)
        ui.send(b"\x04")
        if ui.wait_for_exit() != 0:
            raise RuntimeError("Native TUI exited unsuccessfully")
        ui.assert_mode_restored()
    return catalog, first, repeated


def collect(
    binary: str, workspace: Path, env: dict[str, str], trials: int
) -> tuple[str, dict[str, list[float]]]:
    def run(argv: list[str]) -> bytes:
        return subprocess.check_output(argv, cwd=workspace, env=env, timeout=10)

    run([binary, "init", "--project-name", "Calculator"])
    commands: dict[str, list[str]] = {}
    expected: dict[str, bytes] = {}
    for command in CLI_COMMANDS:
        native = f"omnix {command}"
        direct = f"direct engine {command}"
        commands[native] = [binary, command]
        commands[direct] = [*PYTHON_ENGINE, command]
        expected[native] = run(commands[native])
        expected[direct] = run(commands[direct])
        if expected[native] != expected[direct]:
            raise RuntimeError(f"Native and direct output differ for {command}")

    diagnostic_commands = {
        "Python process only": [sys.executable, "-c", "pass"],
        "Python process + CLI import": [sys.executable, "-c", "import omnix_cli.cli.main"],
        "Version-only Python prototype": [
            sys.executable,
            "-c",
            "from omnix_cli import __version__; print(__version__)",
        ],
    }
    for name, argv in diagnostic_commands.items():
        commands[name] = argv
        expected[name] = run(argv)
    if expected["Version-only Python prototype"] != expected["direct engine --version"]:
        raise RuntimeError("Version-only prototype output differs from the CLI")

    state = StateManager(workspace)
    loaders = {
        "Models read + validation in process": state.load_models,
        "Blueprint read + validation in process": state.load_blueprint,
    }
    tui_labels = (
        "Native TUI launch to slash catalog",
        "TUI /blueprint first submission to output",
        "TUI /blueprint repeated submission to output",
    )
    samples: dict[str, list[float]] = {name: [] for name in (*commands, *loaders, *tui_labels)}
    for trial in range(trials):
        order = commands if trial % 2 == 0 else reversed(commands)
        for name in order:
            start = time.perf_counter()
            output = run(commands[name])
            samples[name].append(time.perf_counter() - start)
            if output != expected[name]:
                raise RuntimeError(f"Output changed while timing {name}")
        for name, load in loaders.items():
            start = time.perf_counter()
            load()
            samples[name].append(time.perf_counter() - start)
        for name, elapsed in zip(tui_labels, measure_tui(binary, workspace, env), strict=True):
            samples[name].append(elapsed)
    return expected["omnix --version"].decode().strip(), samples


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--binary", type=Path, required=True, help="Path to the built native launcher"
    )
    parser.add_argument("--trials", type=int, default=20)
    parser.add_argument(
        "--build", required=True, help="Description of the native build and engine install"
    )
    args = parser.parse_args()
    if args.trials < 1:
        parser.error("--trials must be positive")
    if not args.binary.is_file() or not os.access(args.binary, os.X_OK):
        parser.error("--binary must point to an executable")

    with tempfile.TemporaryDirectory(prefix="omnix-latency-") as directory:
        root = Path(directory)
        home = root / "home"
        workspace = root / "calculator"
        home.mkdir()
        workspace.mkdir()
        env = {
            "HOME": str(home),
            "PATH": os.defpath,
            "NO_COLOR": "1",
            "OMNIX_PYTHON": sys.executable,
            "PYTHONUTF8": "1",
        }
        version, samples = collect(str(args.binary.resolve()), workspace, env, args.trials)

    repo = Path(__file__).resolve().parents[3]
    commit = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=repo, text=True).strip()
    print(f"Checkout: {commit}\nOmnix: {version}\nOS: {platform.platform()}")
    print(f"Architecture: {platform.machine()}")
    print(f"Python: {platform.python_implementation()} {platform.python_version()}")
    print(f"Build/install: {args.build}\nInvocation: {shlex.join([sys.executable, *sys.argv])}")
    print("\n| Scenario | Median (ms) | p95 (ms) | n |\n| --- | ---: | ---: | ---: |")
    for name, values in samples.items():
        median_ms = statistics.median(values) * 1000
        p95_ms = sorted(values)[math.ceil(0.95 * len(values)) - 1] * 1000
        print(f"| {name} | {median_ms:.2f} | {p95_ms:.2f} | {len(values)} |")


if __name__ == "__main__":
    main()
