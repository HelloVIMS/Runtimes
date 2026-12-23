"""Install the pinned NVIDIA operator CLI without provisioning a gateway or VM."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import subprocess
import tarfile
import tempfile
import urllib.request


VERSION = "0.0.2"
SHA256 = {
    "darwin_amd64": "89b1b19a1484e812b833444983aa469becf9576ee87cedad56168e3a3b7ba318",
    "darwin_arm64": "b859d5ee13f4884f24509b2ffcaf57f669210eb8aca8f8739dd5f028cb279a63",
    "linux_amd64": "593e9d3dfa4c9d3c1f976e3b3a9a36d9a1ef6e3cfcab230bf9c1de643f5cbe1a",
    "linux_arm64": "d507606cff7dffd4f946d352367e3601ecb70ae1fca7e0a510a566c887e0f83d",
}


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--dest", type=Path, default=Path.home() / ".vims/runtimes/noca")
    parser.add_argument("--archive", type=Path, help="Use an offline NVIDIA release archive")
    args = parser.parse_args()
    arch = {"x86_64": "amd64", "aarch64": "arm64"}.get(platform.machine(), platform.machine())
    target = f"{platform.system().lower()}_{arch}"
    if target not in SHA256:
        parser.error("Run the operator CLI on Linux or macOS. Windows requires a Linux daemon in WSL2.")
    dest = args.dest.absolute()
    if dest.exists():
        parser.error(f"{dest} already exists; refusing to replace an installed runtime")
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as tmp:
        name = f"noca_{VERSION}_{target}.tar.gz"
        archive = args.archive or Path(tmp) / name
        if not args.archive:
            url = f"https://github.com/NVIDIA/NOCA/releases/download/v{VERSION}/{name}"
            with urllib.request.urlopen(url, timeout=90) as response, archive.open("xb") as out:
                shutil.copyfileobj(response, out)
        digest = hashlib.sha256()
        with archive.open("rb") as source:
            for block in iter(lambda: source.read(1024 * 1024), b""):
                digest.update(block)
            if digest.hexdigest() != SHA256[target]:
                parser.error("NVIDIA NOCA archive checksum mismatch")
            source.seek(0)
            stage = Path(tmp) / "runtime"
            stage.mkdir(mode=0o700)
            with tarfile.open(fileobj=source, mode="r:gz") as package:
                for entry in ("noca", "LICENSE", "NOTICE", "THIRD-PARTY.txt", "THIRD_PARTY_NOTICES.md"):
                    member = package.getmember(entry)
                    if not member.isfile():
                        parser.error(f"Unexpected archive member: {entry}")
                    with package.extractfile(member) as src, (stage / entry).open("xb") as out:
                        shutil.copyfileobj(src, out)
        binary = stage / "noca"
        binary.chmod(0o700)
        subprocess.run([binary, "version"], check=True, timeout=15, env={**os.environ, "HOME": tmp})
        stage.rename(dest)
    print(f"Installed {dest / 'noca'}. Configure OpenShell and a separate target VM in NOCA.")


if __name__ == "__main__":
    main()
