"""Install NVIDIA's standalone Isaac Sim 6.3.0 on DGX Spark. Dry run by default."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import sys
import tempfile
import urllib.request
import zipfile


URL = "https://downloads.isaacsim.nvidia.com/isaac-sim-standalone-6.3.0-linux-aarch64.zip"
SHA256 = "c96a4e9d3ed7717e04d4f5a2bf55797a0a574ca8e1756418be4c0b9361b36764"
SIZE = 9736930052
EULA = "https://docs.omniverse.nvidia.com/eula"


def verify(source):
    if os.fstat(source.fileno()).st_size != SIZE or hashlib.file_digest(source, "sha256").hexdigest() != SHA256:
        raise ValueError("Isaac Sim archive size or SHA-256 mismatch")
    source.seek(0)


def extract(source, dest):
    # Only the exact pinned archive is accepted. Preserve executable bits and
    # UTF-8 filenames (Info-ZIP mangles a Unicode test fixture on some hosts).
    verify(source)
    with zipfile.ZipFile(source) as archive:
        dest.mkdir(mode=0o700)
        for member in archive.infolist():
            path = Path(archive.extract(member, dest))
            if not member.is_dir() and member.external_attr >> 16 & 0o111:
                path.chmod(0o755)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path, help="Use a local NVIDIA ARM64 ZIP instead of downloading")
    parser.add_argument("--verify-only", action="store_true", help="Check --archive without installing")
    parser.add_argument("--accept-eula", action="store_true", help=f"Accept NVIDIA's terms at {EULA}")
    parser.add_argument("--execute", action="store_true", help="Install, check compatibility and warm caches")
    args = parser.parse_args()
    dest = Path.home() / "isaacsim"
    if args.verify_only:
        if not args.archive or args.execute:
            parser.error("--verify-only requires --archive and cannot install")
        with args.archive.open("rb") as source:
            verify(source)
        print("Verified:", SHA256)
        return
    print(f"Source: {args.archive or URL}\nSHA-256: {SHA256}\nLicense: {EULA}")
    print(f"Install in {dest}, check compatibility, install desktop icon and examples, warm shader caches.")
    if not args.execute:
        print("Dry run. Review the license and use --accept-eula --execute to proceed.")
        return
    if not args.accept_eula:
        parser.error(f"Review {EULA} and explicitly accept with --accept-eula")
    if sys.version_info < (3, 11) or platform.system() != "Linux" or platform.machine() != "aarch64":
        parser.error("This installer requires Linux ARM64 and Python 3.11+")
    release = Path("/etc/dgx-release")
    if not release.is_file() or 'DGX_NAME="DGX Spark"' not in release.read_text().splitlines() or not any(
        line.startswith('DGX_SWBUILD_VERSION="7.') for line in release.read_text().splitlines()
    ):
        parser.error("Expected DGX Spark with DGX OS 7")
    if os.geteuid() == 0 or any(c.isspace() for c in str(dest)):
        parser.error("Use a non-root account with no spaces in the home path")
    if os.path.lexists(dest) or os.path.lexists(Path.home() / ".local/share/applications/IsaacSim.desktop"):
        parser.error("Existing installation or launcher found; refusing to replace it")
    if shutil.disk_usage(dest.parent).free < 50 * 1024**3:
        parser.error("At least 50 GiB free required")
    subprocess.run(["nvidia-smi", "-L"], check=True, timeout=15)
    if args.archive:
        with args.archive.open("rb") as source:
            extract(source, dest)
    else:
        with tempfile.TemporaryFile(dir=dest.parent) as source:
            with urllib.request.urlopen(URL, timeout=120) as response:
                if int(response.headers.get("Content-Length", SIZE)) != SIZE:
                    parser.error("Unexpected NVIDIA download size")
                shutil.copyfileobj(response, source, 1024 * 1024)
            source.seek(0)
            extract(source, dest)

    # Reuse the verified release's own semantic checker and fatal-log detection.
    tools = dest / "skills/isaac-sim-installation/scripts"
    env = {**os.environ, "OMNI_KIT_ACCEPT_EULA": "YES"}
    subprocess.run([sys.executable, str(tools / "validate_install.py"), "workstation-compatibility",
                    "--install-dir", str(dest), "--execute"], cwd=dest, env=env, check=True)
    subprocess.run(["bash", str(dest / "post_install.sh")], cwd=dest, env=env, check=True)
    subprocess.run([sys.executable, str(tools / "install_binary.py"), "--platform", "linux-aarch64",
                    "--install-dir", str(dest), "--warmup-only", "--execute"], cwd=dest, env=env, check=True)
    if not (dest / ".isaac-sim-warmup-complete").is_file():
        raise RuntimeError("No warmup completion marker; inspect ~/isaacsim/install-warmup.log")
    print(f"Installed and warmed: {dest}")


if __name__ == "__main__":
    main()
