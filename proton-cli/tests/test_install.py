import contextlib
import hashlib
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("installer", ROOT / "install.py")
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


def elf_header(machine=62, bits=2, byteorder="little"):
    header = bytearray(64)
    header[:7] = bytes([0x7f, 69, 76, 70, bits, 1 if byteorder == "little" else 2, 1])
    header[18:20] = machine.to_bytes(2, byteorder)
    return bytes(header)


class InstallTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.home = Path(self.temp.name)
        self.bin = self.home / ".local/bin"
        self.cli = self.home / "downloaded-cli"
        self.cli.write_bytes(elf_header())
        stack = self.enterContext(contextlib.ExitStack())
        stack.enter_context(patch.object(installer.Path, "home", return_value=self.home))
        stack.enter_context(patch.object(installer.platform, "machine", return_value="x86_64"))
        stack.enter_context(patch.object(installer, "cpu_avx2", return_value=True))
        stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.errors = stack.enter_context(contextlib.redirect_stderr(io.StringIO()))

    def test_install_existing_download(self):
        self.assertEqual(installer.main(["--cli", str(self.cli)]), 0)
        self.assertEqual((self.bin / "proton").read_bytes(), (ROOT / "bin/proton").read_bytes())
        self.assertEqual((self.bin / "proton-drive").read_bytes(), self.cli.read_bytes())
        self.assertEqual((self.bin / "proton").stat().st_mode & 0o777, 0o755)
        self.assertEqual((self.bin / "proton-drive").stat().st_mode & 0o777, 0o755)
        self.assertTrue((self.home / "proton").is_dir())

    def test_missing_dependency_leaves_installation_untouched(self):
        self.assertEqual(installer.main([]), 1)
        self.assertFalse(self.bin.exists())
        self.assertIn("--download", self.errors.getvalue())

    def test_reuse_existing_dependency(self):
        self.assertEqual(installer.main(["--cli", str(self.cli)]), 0)
        self.assertEqual(installer.main([]), 0)

    def test_different_wrapper_blocks_both_replacements(self):
        self.assertEqual(installer.main(["--cli", str(self.cli)]), 0)
        (self.bin / "proton").write_text("local edits")
        self.cli.write_bytes(elf_header() + b"updated dependency")
        self.assertEqual(installer.main(["--cli", str(self.cli)]), 1)
        self.assertEqual((self.bin / "proton").read_text(), "local edits")
        self.assertNotEqual((self.bin / "proton-drive").read_bytes(), self.cli.read_bytes())

    def test_force_replaces_reviewed_files(self):
        self.assertEqual(installer.main(["--cli", str(self.cli)]), 0)
        (self.bin / "proton").write_text("local edits")
        self.assertEqual(installer.main(["--force"]), 0)
        self.assertEqual((self.bin / "proton").read_bytes(), (ROOT / "bin/proton").read_bytes())

    def test_symbolic_link_is_not_replaced(self):
        self.bin.mkdir(parents=True)
        (self.bin / "proton").symlink_to(self.home / "missing-target")
        self.assertEqual(installer.main(["--cli", str(self.cli), "--force"]), 1)
        self.assertTrue((self.bin / "proton").is_symlink())
        self.assertFalse((self.bin / "proton-drive").exists())

    def test_verified_download(self):
        payload = self.cli.read_bytes()
        with patch.object(installer.platform, "machine", return_value="x86_64"), \
             patch.object(installer.urllib.request, "urlopen", return_value=io.BytesIO(payload)) as download, \
             patch.object(installer, "CLI_SHA512", hashlib.sha512(payload).hexdigest()):
            self.assertEqual(installer.main(["--download"]), 0)
        download.assert_called_once_with(installer.CLI_URL, timeout=120)
        self.assertEqual((self.bin / "proton-drive").read_bytes(), payload)

    def test_bad_checksum_installs_nothing(self):
        with patch.object(installer.platform, "machine", return_value="x86_64"), \
             patch.object(installer.urllib.request, "urlopen", return_value=io.BytesIO(b"bad download")):
            self.assertEqual(installer.main(["--download"]), 1)
        self.assertFalse(self.bin.exists())
        self.assertIn("checksum", self.errors.getvalue())

    def test_download_on_another_architecture_fails_before_network(self):
        with patch.object(installer.platform, "machine", return_value="aarch64"), \
             patch.object(installer.urllib.request, "urlopen") as download:
            self.assertEqual(installer.main(["--download"]), 1)
            download.assert_not_called()

    def test_old_x64_cpu_stops_before_download(self):
        with patch.object(installer, "cpu_avx2", return_value=False), \
             patch.object(installer.urllib.request, "urlopen") as download:
            self.assertEqual(installer.main(["--download"]), 1)
            download.assert_not_called()
        self.assertIn("baseline", self.errors.getvalue())
        self.assertFalse(self.bin.exists())

    def test_unknown_cpu_features_stop_before_download(self):
        with patch.object(installer, "cpu_avx2", return_value=None), \
             patch.object(installer.urllib.request, "urlopen") as download:
            self.assertEqual(installer.main(["--download"]), 1)
            download.assert_not_called()
        self.assertIn("could not be determined", self.errors.getvalue())

    def test_cpu_check_does_not_install_or_access_network(self):
        with patch.object(installer.urllib.request, "urlopen") as download:
            self.assertEqual(installer.main(["--check-cpu"]), 0)
            download.assert_not_called()
        self.assertFalse(self.bin.exists())
        self.assertFalse((self.home / "proton").exists())

    def test_arm64_cpu_check_explains_manual_binary(self):
        with patch.object(installer.platform, "machine", return_value="arm64"):
            self.assertEqual(installer.main(["--check-cpu"]), 1)

    def test_arm64_binary_can_be_installed_on_arm64(self):
        self.cli.write_bytes(elf_header(machine=183))
        with patch.object(installer.platform, "machine", return_value="arm64"):
            self.assertEqual(installer.main(["--cli", str(self.cli)]), 0)

    def test_wrong_architecture_does_not_replace_installation(self):
        self.assertEqual(installer.main(["--cli", str(self.cli)]), 0)
        before = (self.bin / "proton-drive").read_bytes()
        self.cli.write_bytes(elf_header(machine=183))
        self.assertEqual(installer.main(["--cli", str(self.cli), "--force"]), 1)
        self.assertEqual((self.bin / "proton-drive").read_bytes(), before)
        self.assertIn("targets aarch64", self.errors.getvalue())

    def test_existing_wrong_architecture_is_detected(self):
        self.assertEqual(installer.main(["--cli", str(self.cli)]), 0)
        (self.bin / "proton-drive").write_bytes(elf_header(machine=183))
        self.assertEqual(installer.main([]), 1)

    def test_wrong_bitness_and_byte_order_are_detected(self):
        other_byteorder = "big" if installer.sys.byteorder == "little" else "little"
        for binary in (elf_header(bits=1), elf_header(byteorder=other_byteorder)):
            with self.subTest(binary=binary):
                self.cli.write_bytes(binary)
                self.assertEqual(installer.main(["--cli", str(self.cli)]), 1)
                self.assertFalse(self.bin.exists())

    def test_non_elf_binary_is_rejected(self):
        self.cli.write_text("not a Linux executable")
        self.assertEqual(installer.main(["--cli", str(self.cli)]), 1)
        self.assertFalse(self.bin.exists())

    def test_known_standard_binary_requires_avx2_even_with_cli_option(self):
        with patch.object(installer, "cpu_avx2", return_value=False), \
             patch.object(installer, "CLI_SHA512", installer.digest(self.cli)):
            self.assertEqual(installer.main(["--cli", str(self.cli)]), 1)
        self.assertIn("baseline", self.errors.getvalue())

    def test_custom_x64_binary_is_allowed_without_avx2(self):
        with patch.object(installer, "cpu_avx2", return_value=False):
            self.assertEqual(installer.main(["--cli", str(self.cli)]), 0)


class CpuDetectionTests(unittest.TestCase):
    def test_architecture_aliases(self):
        for machine, expected in [("AMD64", "x86_64"), ("arm64", "aarch64"),
                                  ("armv7l", "arm"), ("riscv64", "riscv64"), ("", "unknown")]:
            with self.subTest(machine=machine), patch.object(installer.platform, "machine", return_value=machine):
                self.assertEqual(installer.cpu_architecture(), expected)

    def test_avx2_must_be_present_on_every_reported_cpu(self):
        for cpuinfo, expected in [("flags : sse avx2\nflags : avx2 sse\n", True),
                                  ("flags : avx2\nflags : sse\n", False),
                                  ("flags : sse avx\n", False), ("Features : asimd\n", None)]:
            with self.subTest(cpuinfo=cpuinfo), patch.object(installer.Path, "read_text", return_value=cpuinfo):
                self.assertIs(installer.cpu_avx2(), expected)

    def test_unreadable_cpuinfo_is_unknown(self):
        with patch.object(installer.Path, "read_text", side_effect=OSError):
            self.assertIsNone(installer.cpu_avx2())


if __name__ == "__main__":
    unittest.main()
