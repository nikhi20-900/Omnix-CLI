"""Exercise install, PATH discovery, upgrade and removal from a local release bundle."""

from __future__ import annotations

import argparse
import hashlib
import os
import shutil
import subprocess
import sys
import tempfile
import tomllib
from pathlib import Path

BASELINE_VERSION = "0.0.0"


def run(*args: str, cwd: Path, env: dict[str, str], capture: bool = False) -> str:
    result = subprocess.run(
        args,
        check=True,
        cwd=cwd,
        env=env,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.STDOUT if capture else None,
    )
    return result.stdout.strip() if capture else ""


def build_baseline_wheel(engine: Path, temp: Path, version: str) -> Path:
    # Build a genuine wheel at an older fixture version with the same code and dependency lock.
    source = temp / "baseline-source"
    source.mkdir()
    for name in ("LICENSE", "README.md", "pyproject.toml"):
        shutil.copyfile(engine / name, source / name)
    shutil.copytree(
        engine / "omnix_cli", source / "omnix_cli", ignore=shutil.ignore_patterns("__pycache__")
    )
    version_files = (("pyproject.toml", "version"), ("omnix_cli/__init__.py", "__version__"))
    for relative, setting in version_files:
        path = source / relative
        original = path.read_text(encoding="utf-8")
        assignment = f'{setting} = "{version}"'
        if assignment not in original or version == BASELINE_VERSION:
            raise RuntimeError(f"Could not set a distinct fixture version in {relative}.")
        baseline = original.replace(assignment, f'{setting} = "{BASELINE_VERSION}"', 1)
        path.write_text(baseline, encoding="utf-8")

    wheels = temp / "baseline-wheels"
    subprocess.run(
        ["uv", "build", "--quiet", "--wheel", "--out-dir", str(wheels), str(source)],
        cwd=temp,
        check=True,
    )
    return wheels


def stage_release(
    release: Path, *, binary: Path, wheel_dir: Path, requirements: Path, target: str
) -> str:
    packaging = Path(__file__).resolve().parent
    archive = release / f"omnix-{target}.tar.gz"
    subprocess.run(
        [
            sys.executable,
            str(packaging / "create-bundle.py"),
            "--binary",
            str(binary),
            "--wheel-dir",
            str(wheel_dir),
            "--requirements",
            str(requirements),
            "--uninstaller",
            str(packaging / "uninstall.sh"),
            "--target",
            target,
            "--output",
            str(archive),
        ],
        check=True,
        env={**os.environ, "SOURCE_DATE_EPOCH": "0"},
    )
    digest = hashlib.sha256(archive.read_bytes()).hexdigest()
    (release / "SHA256SUMS").write_text(f"{digest}  {archive.name}\n")
    return release.as_uri()


def snapshot_workspace(project: Path) -> dict[Path, bytes]:
    return {
        path.relative_to(project): path.read_bytes()
        for path in project.rglob("*")
        if path.is_file()
    }


def verify_version(expected: str, *, cwd: Path, env: dict[str, str]) -> None:
    actual = run("omnix", "--version", cwd=cwd, env=env, capture=True)
    if actual != expected:
        raise RuntimeError(f"Expected installed Omnix {expected}, got {actual!r}.")
    print(f"Verified installed Omnix {actual}.", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--wheel", type=Path, required=True)
    parser.add_argument("--requirements", type=Path, required=True)
    parser.add_argument("--target", required=True)
    args = parser.parse_args()

    root = Path(__file__).resolve().parents[1]
    engine = root / "cli/engine"
    version = tomllib.loads((engine / "pyproject.toml").read_text())["project"]["version"]
    with tempfile.TemporaryDirectory(prefix="omnix-install-check-") as temporary:
        temp = Path(temporary)
        binary = args.binary.resolve()
        requirements = args.requirements.resolve()
        baseline_release = stage_release(
            temp / "baseline",
            binary=binary,
            wheel_dir=build_baseline_wheel(engine, temp, version),
            requirements=requirements,
            target=args.target,
        )
        candidate_release = stage_release(
            temp / "candidate",
            binary=binary,
            wheel_dir=args.wheel.parent.resolve(),
            requirements=requirements,
            target=args.target,
        )

        data_home = temp / "data"
        bin_dir = temp / "bin"
        env = os.environ.copy()
        env.pop("OMNIX_HOME", None)
        env.pop("PYTHONPATH", None)
        home = temp / "home"
        home.mkdir()
        env.update(
            {
                "HOME": str(home),
                "OMNIX_INSTALL_PYTHON": sys.executable,
                "OMNIX_DATA_HOME": str(data_home),
                "OMNIX_BIN_DIR": str(bin_dir),
                "OMNIX_RELEASE_BASE_URL": baseline_release,
                "PATH": f"{bin_dir}{os.pathsep}{env.get('PATH', '')}",
            }
        )
        installer = root / "packaging/install.sh"
        run("sh", str(installer), cwd=temp, env=env)
        installed = bin_dir / "omnix"
        if run("sh", "-c", "command -v omnix", cwd=temp, env=env, capture=True) != str(installed):
            raise RuntimeError("The installed omnix command is not discoverable through PATH.")
        verify_version(BASELINE_VERSION, cwd=temp, env=env)

        project = temp / "project"
        run(
            "omnix",
            "init",
            "--project-name",
            "Installer check",
            "--workspace",
            str(project),
            cwd=temp,
            env=env,
        )
        memory = project / ".project/project.memory.json"
        if not memory.is_file():
            raise RuntimeError("The installed engine did not initialize project state.")
        (project / "notes.txt").write_text("Workspace content for the installer check.\n")
        before = snapshot_workspace(project)

        startup = subprocess.run(
            ["omnix"],
            input="",
            cwd=temp,
            env={**env, "TERM": "dumb"},
            text=True,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            check=True,
        ).stdout
        if "Omnix CLI" not in startup:
            raise RuntimeError("The installed TUI could not start the Python bridge.")

        env["OMNIX_RELEASE_BASE_URL"] = candidate_release
        run("sh", str(installer), cwd=temp, env=env)
        verify_version(version, cwd=temp, env=env)
        if snapshot_workspace(project) != before:
            raise RuntimeError("The upgrade changed workspace files.")

        failed_python = temp / "failed-python"
        failed_python.write_text(
            "#!/bin/sh\n"
            'test "$1" = "-m" && test "$2" = "venv" || exit 1\n'
            "printf 'Injected venv setup failure.\\n' >&2\n"
            "exit 73\n"
        )
        failed_python.chmod(0o755)
        failed = subprocess.run(
            ["sh", str(installer)],
            cwd=temp,
            env={**env, "OMNIX_INSTALL_PYTHON": str(failed_python)},
            capture_output=True,
            text=True,
        )
        if failed.returncode != 73 or "Injected venv setup failure." not in failed.stderr:
            raise RuntimeError(
                f"Expected the upgrade to fail during venv setup.\n{failed.stdout}{failed.stderr}"
            )
        verify_version(version, cwd=temp, env=env)
        if snapshot_workspace(project) != before or any(data_home.glob("omnix-install-*")):
            raise RuntimeError("The failed upgrade changed workspace files or left staging data.")
        print("Verified runtime and workspace after a failed venv setup.", flush=True)

        runtime = data_home / "omnix"
        run("sh", str(runtime / "uninstall.sh"), cwd=temp, env=env)
        if installed.exists() or (bin_dir / "omnix.home").exists() or runtime.exists():
            raise RuntimeError("Uninstall did not remove the launcher and runtime.")
        if snapshot_workspace(project) != before:
            raise RuntimeError("Uninstall changed workspace files.")

    print(f"Install, PATH, engine, upgrade and uninstall checks passed for {args.target}.")


if __name__ == "__main__":
    main()
