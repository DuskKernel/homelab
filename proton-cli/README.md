# Proton CLI setup

A personal Linux command-line tool for manually transferring files between
`~/proton` and Proton Drive's **My files**, using the upstream Proton CLI.
It tracks transferred content, shows progress, and offers browser sign-in when
needed. The installer includes CPU compatibility checks to help reuse the setup
across Linux PCs.

## Contents

- `bin/proton`: the custom Python script, copied from `~/.local/bin/proton`.
- `install.py`: installs the script and optionally the Proton CLI to `~/.local/bin`.
- `tests/`: offline checks for installation and login recovery.

The upstream `proton-drive` executable is a separate dependency. This repository
does not track its 118 MB binary, credentials, transfer records, or Drive files.

## Install on another Linux PC

Requirements: Python 3.11 or newer, Git, a browser for sign-in, and an available
Linux Secret Service keyring (for example, GNOME Keyring or KWallet with
libsecret support). Proton also supports `pass` as an alternative credential
store; see the upstream CLI documentation below.

Clone the `home_it` repository on the other PC and enter this subfolder:

```bash
git clone git@gitlab.com:Duskernel/home_it.git
cd home_it/proton-cli
python3 install.py --download
export PATH="$HOME/.local/bin:$PATH"
proton login
proton download
```

The installer downloads **Proton Drive CLI 0.8.0 for Linux x86-64** from Proton's
official website and checks SHA-512 against the executable used by this setup.
It does not automatically select the latest upstream version. No system-wide
installation or sudo is needed. Keep `~/.local/bin` on your shell's PATH.

For another architecture or an existing download, obtain the appropriate
executable from the [official download page](https://proton.me/download/drive/cli/index.html)
and supply its path instead:

```bash
python3 install.py --cli /path/to/proton-drive
```

If `~/.local/bin/proton-drive` is already installed, just run `python3 install.py`.
The installer refuses to overwrite different executables unless `--force` is
supplied. Review local changes before using that option.

### CPU compatibility

Check a PC before installing or downloading anything:

```bash
python3 install.py --check-cpu
```

This reports the architecture and, on x64, AVX2 availability. Exit status `0`
means the CPU can use the pinned automatic download; `1` means a manually
selected binary is needed. It does not check the keyring, libc, or other system
requirements.

The automatic download requires x86-64 with AVX2 on every CPU reported by
Linux. Without AVX2, or when feature detection is unavailable, installation
stops before downloading and suggests a compatible x64 baseline build.
[Proton documents the baseline option for older CPUs](https://github.com/ProtonDriveApps/sdk/blob/main/cli/README.md#download-the-cli).

ARM64 and other architectures currently require `--cli` with a matching Linux
executable. The installer checks the ELF architecture, bitness, and byte order
of downloaded, supplied, and reused executables before installing files. It
does not execute the binary during these checks. Architecture detection alone
does not add upstream support for a processor, or prove that a custom binary's
instruction requirements are met; choose the appropriate upstream build.

Each PC signs in independently and keeps its own keyring session and transfer
records. Download before editing or uploading on a fresh PC so that it can
establish its baseline. Do not copy another PC's state record as a shortcut.

## Daily use

```bash
proton download                 # Get cloud changes before editing
proton upload --dry-run         # Review which local files would be sent
proton upload                   # Send locally new/changed files
proton upload --check-cloud     # Compare against current cloud hashes
proton login                    # Sign in explicitly
proton upload --no-login-prompt # Stop with instructions if sign-in is needed
proton --help
```

`pull` and `push` are aliases for `download` and `upload`. An interactive login
prompt accepts `y` or `yes`, opens Proton's browser sign-in, and retries once.
Scripts and redirected sessions receive login instructions without a prompt.

Downloads stop before overwriting unuploaded local changes. The explicit
`--overwrite-local` download option discards conflicting local edits. Uploads
send locally changed files since the recorded baseline unless `--check-cloud`
is supplied. This is manual transfer tooling; it does not mirror deletions,
run in the background, or create backups.

## Develop and verify

Edit `bin/proton` in this repository, then install reviewed changes with:

```bash
python3 -m unittest discover -s tests -v
python3 install.py --force
```

The installed script is a copy, so editing this checkout does not change the
live command until you reinstall it. The tests use temporary home directories
and simulated CLI processes; they do not contact Proton or upload your files.
The repository's root GitLab pipeline includes this subfolder's test job.

## Machine-local paths

| Path | Purpose |
| --- | --- |
| `~/.local/bin/proton` | Installed custom script |
| `~/.local/bin/proton-drive` | Upstream CLI executable |
| `~/proton` | Your local Drive files |
| `~/.local/state/proton/state.json` | Transfer hash baseline |
| `~/.local/state/proton/transfer.lock` | Concurrent-transfer lock |
| `~/.cache/proton-drive-cli` | Upstream CLI cache |
| `~/.local/share/proton-drive-cli` | Upstream CLI application data |
| `~/.local/state/proton-drive-cli` | Upstream CLI logs |

Authentication belongs in each PC's OS keyring. These paths and any credentials
must stay outside the Git repository.

## Provenance

The custom script was copied from Pontus's working installation on 2026-10-23.
The installed dependency reports `cli-drive@0.8.0+06e8c605` and
`js@0.21.0+06e8c605`. Its SHA-512 is pinned in `install.py`.

The upstream CLI lives in [ProtonDriveApps/sdk](https://github.com/ProtonDriveApps/sdk/tree/main/cli).
An older local SDK source checkout is at
`~/proton/Codex/2026-09-30/pro/work/sdk`; it is not the source revision reported
by the installed executable and is not copied into this project.

Upstream downloads and documentation may change independently. Review and test
compatibility before updating the pinned dependency or checksum.
