"""Create a normalized, checksummed platform bundle from release inputs."""

from __future__ import annotations

import argparse
import gzip
import hashlib
import os
import shutil
import tarfile
import tempfile
import time
import zipfile
from pathlib import Path

WINDOWS_TARGET = "windows-x86_64"
ZIP_EPOCH = 315532800  # 1980-01-01 UTC, the earliest ZIP timestamp.


def write_tarball(output: Path, paths: list[Path], epoch: int) -> None:
    with (
        output.open("wb") as raw,
        gzip.GzipFile(fileobj=raw, mode="wb", filename="", mtime=epoch) as compressed,
        tarfile.open(fileobj=compressed, mode="w", format=tarfile.USTAR_FORMAT) as archive,
    ):
        for path in paths:
            info = archive.gettarinfo(str(path), arcname=path.name)
            info.uid = info.gid = 0
            info.uname = info.gname = ""
            info.mtime = epoch
            info.mode = 0o755 if path.name in {"omnix", "uninstall.sh"} else 0o644
            with path.open("rb") as contents:
                archive.addfile(info, contents)


def write_zip(output: Path, paths: list[Path], epoch: int) -> None:
    timestamp = time.gmtime(max(epoch, ZIP_EPOCH))[:6]
    with zipfile.ZipFile(output, "w") as archive:
        for path in paths:
            info = zipfile.ZipInfo(path.name, timestamp)
            info.create_system = 3
            mode = 0o100755 if path.name == "omnix.exe" else 0o100644
            info.external_attr = mode << 16
            archive.writestr(info, path.read_bytes(), compress_type=zipfile.ZIP_DEFLATED)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--binary", type=Path, required=True)
    parser.add_argument("--wheel-dir", type=Path, required=True)
    parser.add_argument("--requirements", type=Path, required=True)
    parser.add_argument("--uninstaller", type=Path, help="Uninstall script for POSIX bundles.")
    parser.add_argument("--target", required=True)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    windows = args.target == WINDOWS_TARGET
    if windows and args.uninstaller is not None:
        parser.error("Omit --uninstaller when building a Windows ZIP.")
    if not windows and args.uninstaller is None:
        parser.error("--uninstaller is required for POSIX bundles.")

    wheels = sorted(args.wheel_dir.glob("*.whl"))
    if len(wheels) != 1:
        parser.error("Expected exactly one Python engine wheel in --wheel-dir.")

    epoch = int(os.environ.get("SOURCE_DATE_EPOCH", "0"))
    with tempfile.TemporaryDirectory(prefix="omnix-bundle-") as temporary:
        bundle = Path(temporary)
        shutil.copy2(Path(__file__).resolve().parents[1] / "LICENSE", bundle / "LICENSE")
        launcher = bundle / ("omnix.exe" if windows else "omnix")
        shutil.copy2(args.binary, launcher)
        launcher.chmod(0o755)
        shutil.copy2(wheels[0], bundle / wheels[0].name)
        shutil.copy2(args.requirements, bundle / "requirements.txt")
        if args.uninstaller is not None:
            uninstaller = bundle / "uninstall.sh"
            shutil.copy2(args.uninstaller, uninstaller)
            uninstaller.chmod(0o755)

        checksummed = sorted(bundle.iterdir())
        (bundle / "SHA256SUMS").write_text(
            "".join(
                f"{hashlib.sha256(path.read_bytes()).hexdigest()}  {path.name}\n"
                for path in checksummed
            ),
            encoding="utf-8",
            newline="\n",
        )

        args.output.parent.mkdir(parents=True, exist_ok=True)
        paths = sorted(bundle.iterdir())
        if windows:
            write_zip(args.output, paths, epoch)
        else:
            write_tarball(args.output, paths, epoch)

    print(f"Created normalized bundle for {args.target}: {args.output}")


if __name__ == "__main__":
    main()
