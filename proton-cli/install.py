#!/usr/bin/env python3
"""Install the wrapper and optionally the pinned Proton CLI for the current user."""

import argparse
import hashlib
import os
from pathlib import Path
import platform
import shutil
import sys
import tempfile
import urllib.request

ROOT = Path(__file__).resolve().parent
CLI_VERSION = "0.8.0"
CLI_URL = f"https://proton.me/download/drive/cli/{CLI_VERSION}/linux-x64/proton-drive"
CLI_SHA512 = "cf61c2688c45e1055d8add6221d9471a5a5b64bf3bcdb86460f5cb18414596cc4df3cdb6627c9097c94bec32a3c9915ada3211ef2ae5be33c46ebbc996ccaa28"
ELF_CPUS = {
    (2, 62): "x86_64", (2, 183): "aarch64", (1, 3): "x86",
    (1, 40): "arm", (2, 243): "riscv64", (2, 21): "ppc64", (2, 22): "s390x",
}


def cpu_architecture():
    machine = platform.machine().strip().lower()
    aliases = {"amd64": "x86_64", "x64": "x86_64", "arm64": "aarch64",
               "i386": "x86", "i486": "x86", "i586": "x86", "i686": "x86",
               "ppc64le": "ppc64"}
    if machine.startswith(("armv6", "armv7", "armv8l")):
        return "arm"
    return aliases.get(machine, machine or "unknown")


def cpu_avx2():
    """Return whether every CPU exposed by Linux reports AVX2, or None if unknown."""
    try:
        cpuinfo = Path("/proc/cpuinfo").read_text()
    except OSError:
        return None
    flags = [value.split() for line in cpuinfo.splitlines()
             for key, separator, value in [line.partition(":")]
             if separator and key.strip().lower() == "flags"]
    return all("avx2" in features for features in flags) if flags else None


def download_cpu_error(architecture, avx2):
    if architecture != "x86_64":
        return (f"CPU architecture is {architecture}; the pinned download is x86_64. "
                "Use --cli /path/to/proton-drive with a Linux binary for this CPU.")
    if avx2 is not True:
        reason = "AVX2 is unavailable" if avx2 is False else "AVX2 support could not be determined"
        return (f"{reason}; the pinned standard x64 download requires AVX2. "
                "Use --cli /path/to/proton-drive with a compatible x64 baseline build.")
    return None


def validate_cli_cpu(path, architecture, avx2):
    """Read ELF metadata without running the supplied executable."""
    with path.open("rb") as executable:
        header = executable.read(20)
    if len(header) < 20 or header[:4] != b"\x7fELF" or header[4] not in (1, 2) or header[5] not in (1, 2):
        raise ValueError(f"{path} is not a recognizable Linux ELF executable")
    byteorder = "little" if header[5] == 1 else "big"
    machine = int.from_bytes(header[18:20], byteorder)
    binary_cpu = ELF_CPUS.get((header[4], machine))
    if binary_cpu != architecture or byteorder != sys.byteorder:
        description = binary_cpu or f"ELF machine {machine}"
        raise ValueError(f"CLI binary targets {description} ({byteorder}-endian), but this PC is "
                         f"{architecture} ({sys.byteorder}-endian). Supply a matching binary with --cli.")
    # ELF headers do not describe every instruction used by a program. Enforce
    # AVX2 for the known standard build while allowing supplied baseline builds.
    if architecture == "x86_64" and avx2 is not True and digest(path) == CLI_SHA512:
        raise ValueError(download_cpu_error(architecture, avx2))


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha512").hexdigest()


def install_file(source, destination):
    # Replace atomically: never leave a half-written executable on failure.
    with tempfile.NamedTemporaryFile(dir=destination.parent, prefix=".proton-install-", delete=False) as output:
        temporary = Path(output.name)
        try:
            with source.open("rb") as input_file:
                shutil.copyfileobj(input_file, output)
            output.flush()
            os.fchmod(output.fileno(), 0o755)
            os.replace(temporary, destination)
        finally:
            temporary.unlink(missing_ok=True)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    source = parser.add_mutually_exclusive_group()
    source.add_argument("--cli", type=Path, help="install an existing Proton Drive CLI executable")
    source.add_argument("--download", action="store_true", help="download the pinned Linux x86-64 CLI and verify SHA-512")
    source.add_argument("--check-cpu", action="store_true",
                        help="report CPU compatibility for the pinned download without installing anything")
    parser.add_argument("--force", action="store_true", help="replace installed executables when their contents differ")
    args = parser.parse_args(argv)
    if sys.platform != "linux":
        parser.error("this setup requires Linux")
    architecture = cpu_architecture()
    avx2 = cpu_avx2() if architecture == "x86_64" else None
    avx2_label = {True: "yes", False: "no", None: "unknown"}[avx2]
    features = f"; AVX2: {avx2_label}" if architecture == "x86_64" else ""
    print(f"CPU: {architecture}{features}")
    if args.check_cpu:
        problem = download_cpu_error(architecture, avx2)
        print(problem or "CPU is compatible with the pinned automatic download.")
        return 1 if problem else 0
    destination = Path.home() / ".local" / "bin"
    wrapper_target = destination / "proton"
    cli_target = destination / "proton-drive"
    try:
        with tempfile.TemporaryDirectory(prefix="proton-cli-install-") as temporary:
            cli_source = args.cli.expanduser().resolve() if args.cli else None
            if args.download:
                problem = download_cpu_error(architecture, avx2)
                if problem:
                    raise ValueError(problem)
                cli_source = Path(temporary) / "proton-drive"
                print(f"Downloading Proton Drive CLI {CLI_VERSION} from proton.me...", flush=True)
                with urllib.request.urlopen(CLI_URL, timeout=120) as response, cli_source.open("wb") as output:
                    shutil.copyfileobj(response, output)
                if digest(cli_source) != CLI_SHA512:
                    raise ValueError("download checksum did not match; nothing was installed")
                print("SHA-512 verified.", flush=True)
            if cli_source and not cli_source.is_file():
                raise ValueError(f"CLI executable not found: {cli_source}")
            if cli_source is None and not (cli_target.is_file() and os.access(cli_target, os.X_OK)):
                raise ValueError("Proton CLI is missing. Use --download, or --cli /path/to/proton-drive.")
            validate_cli_cpu(cli_source or cli_target, architecture, avx2)
            files = [(ROOT / "bin" / "proton", wrapper_target)]
            if cli_source:
                files.insert(0, (cli_source, cli_target))
            # Check every destination before writing either executable.
            for input_file, target in files:
                if target.is_symlink():
                    raise ValueError(f"refusing to replace symbolic link: {target}")
                if target.exists() and not args.force and digest(input_file) != digest(target):
                    raise ValueError(f"{target} differs; review it, then use --force to replace it")
            destination.mkdir(parents=True, exist_ok=True)
            for input_file, target in files:
                if target.exists() and digest(input_file) == digest(target) and os.access(target, os.X_OK):
                    print(f"Already installed: {target}")
                    continue
                install_file(input_file, target)
                print(f"Installed: {target}")
            (Path.home() / "proton").mkdir(exist_ok=True)
    except (OSError, ValueError) as error:
        print(f"install: {error}", file=sys.stderr)
        return 1
    print("Next: ensure ~/.local/bin is on PATH, then run 'proton login'.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
