"""Assemble the complete Debian glibc package pair for the Distroless root."""

import hashlib
import json
from pathlib import Path
import subprocess
import sys
from tempfile import TemporaryDirectory
from urllib.request import urlopen


DEBIAN_SECURITY = "https://deb.debian.org/debian-security/pool/updates/main/g/glibc"
STATUS = Path("var/lib/dpkg/status.d")
PACKAGES = ("libc6", "libc-bin")


def field(control, name):
    return next(line.split(": ", 1)[1] for line in control.splitlines() if line.startswith(name + ": "))


def file_list(data):
    return {line.split(maxsplit=1)[1] for line in data.splitlines() if line}


def main(lock_path, base, output):
    lock = json.loads(lock_path.read_text())
    arch = subprocess.check_output(["dpkg", "--print-architecture"], text=True).strip()
    hashes = lock["sha256"][arch]
    version = lock["version"]
    status = output / STATUS
    status.mkdir(parents=True)
    with TemporaryDirectory() as tmp:
        for name in PACKAGES:
            old_control = (base / STATUS / name).read_text()
            if field(old_control, "Version") != lock["base_version"] or field(old_control, "Architecture") != arch:
                raise ValueError(f"Unexpected Distroless package baseline for {name}/{arch}")
            archive = Path(tmp) / f"{name}_{version}_{arch}.deb"
            with urlopen(f"{DEBIAN_SECURITY}/{archive.name}", timeout=30) as response:
                archive.write_bytes(response.read())
            with archive.open("rb") as stream:
                actual_hash = hashlib.file_digest(stream, "sha256").hexdigest()
            if actual_hash != hashes[name]:
                raise ValueError(f"Debian archive checksum mismatch for {archive.name}")
            control_dir = Path(tmp) / name
            subprocess.run(["dpkg-deb", "--control", archive, control_dir], check=True)
            control = (control_dir / "control").read_text()
            if [field(control, key) for key in ("Package", "Source", "Version", "Architecture")] != [
                name, "glibc", version, arch
            ]:
                raise ValueError(f"Unexpected Debian package identity for {archive.name}")
            md5sums = (control_dir / "md5sums").read_text()
            if file_list(md5sums) != file_list((base / STATUS / f"{name}.md5sums").read_text()):
                raise ValueError(f"{name} package paths changed. Review the Distroless overlay before rebuilding.")
            subprocess.run(["dpkg-deb", "--extract", archive, output], check=True)
            (status / name).write_text(control.rstrip() + "\nStatus: install ok installed\n")
            (status / f"{name}.md5sums").write_text(md5sums)


if __name__ == "__main__":
    main(*(Path(value) for value in sys.argv[1:]))
