import contextlib
import importlib.machinery
import importlib.util
import io
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
loader = importlib.machinery.SourceFileLoader("proton_wrapper", str(ROOT / "bin/proton"))
spec = importlib.util.spec_from_loader(loader.name, loader)
proton = importlib.util.module_from_spec(spec)
loader.exec_module(proton)

FAKE_CLI = '''#!/usr/bin/env python3
import json, pathlib, sys
root = pathlib.Path(__file__).parent
if sys.argv[1:3] == ['auth', 'login']:
    with (root / 'logins').open('a') as log:
        log.write('login\\n')
    if (root / 'failed-login').exists():
        sys.exit(7)
    if not (root / 'ineffective-login').exists():
        (root / 'authenticated').touch()
    sys.exit(0)
def command():
    if not (root / 'authenticated').exists():
        print('You need to login first', file=sys.stderr, flush=True)
        return False
    if (root / 'generic-error').exists():
        print('Network unavailable', file=sys.stderr, flush=True)
        return False
    if (root / 'warning').exists():
        print('An unrelated warning', file=sys.stderr, flush=True)
    print(json.dumps({'uid': 'test-root'}), flush=True)
    return True
if len(sys.argv) > 1:
    sys.exit(0 if command() else 1)
print('proton-drive> ', end='', flush=True)
for line in sys.stdin:
    if line.strip() == 'exit':
        break
    command()
    print('proton-drive> ', end='', flush=True)
'''


class LoginTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.cli = self.root / "cli"
        self.cli.write_text(FAKE_CLI)
        self.cli.chmod(0o700)
        self.local = self.root / "files"
        self.local.mkdir()
        (self.local / "example.txt").write_text("sample")
        self.state = self.root / "state/state.json"
        self.stack = self.enterContext(contextlib.ExitStack())
        for name, value in [("CLI", self.cli), ("LOCAL", self.local), ("STATE", self.state)]:
            self.stack.enter_context(patch.object(proton, name, value))
        self.output = self.stack.enter_context(contextlib.redirect_stdout(io.StringIO()))
        self.errors = self.stack.enter_context(contextlib.redirect_stderr(io.StringIO()))

    def interactive(self, answer="yes"):
        self.stack.enter_context(patch.object(proton.sys.stdin, "isatty", return_value=True))
        self.stack.enter_context(patch.object(self.output, "isatty", return_value=True))
        self.input = self.stack.enter_context(patch("builtins.input", return_value=answer))

    def login_count(self):
        file = self.root / "logins"
        return len(file.read_text().splitlines()) if file.exists() else 0

    def test_accept_login_and_retry_dry_run(self):
        self.interactive()
        self.assertEqual(proton.main(["upload", "--dry-run"]), 0)
        self.assertEqual(self.login_count(), 1)
        self.input.assert_called_once()
        self.assertIn("Dry run finished", self.output.getvalue())
        self.assertFalse(self.state.exists())

    def test_decline_login(self):
        self.interactive("no")
        self.assertEqual(proton.main(["upload", "--dry-run"]), 1)
        self.assertEqual(self.login_count(), 0)
        self.assertIn("Run 'proton login'", self.errors.getvalue())

    def test_noninteractive_does_not_prompt(self):
        with patch("builtins.input") as prompt:
            self.assertEqual(proton.main(["upload", "--dry-run"]), 1)
            prompt.assert_not_called()
        self.assertEqual(self.login_count(), 0)

    def test_disable_prompt(self):
        self.interactive()
        self.assertEqual(proton.main(["upload", "--dry-run", "--no-login-prompt"]), 1)
        self.input.assert_not_called()

    def test_retry_limit(self):
        self.interactive()
        (self.root / "ineffective-login").touch()
        self.assertEqual(proton.main(["upload", "--dry-run"]), 1)
        self.assertEqual(self.login_count(), 1)
        self.input.assert_called_once()

    def test_failed_login(self):
        self.interactive()
        (self.root / "failed-login").touch()
        self.assertEqual(proton.main(["upload", "--dry-run"]), 7)
        self.assertEqual(self.login_count(), 1)
        self.assertIn("Proton sign-in failed", self.errors.getvalue())

    def test_login_without_local_folder(self):
        with patch.object(proton, "LOCAL", self.root / "missing"):
            self.assertEqual(proton.main(["login"]), 0)
        self.assertEqual(self.login_count(), 1)

    def test_network_error_does_not_offer_login(self):
        self.interactive()
        (self.root / "authenticated").touch()
        (self.root / "generic-error").touch()
        self.assertEqual(proton.main(["upload", "--dry-run"]), 1)
        self.input.assert_not_called()
        self.assertEqual(self.login_count(), 0)

    def test_already_logged_in(self):
        self.interactive()
        (self.root / "authenticated").touch()
        self.assertEqual(proton.main(["upload", "--dry-run"]), 0)
        self.input.assert_not_called()

    def test_eof_at_prompt(self):
        self.interactive()
        self.input.side_effect = EOFError
        self.assertEqual(proton.main(["upload", "--dry-run"]), 1)
        self.assertEqual(self.login_count(), 0)

    def test_interrupt_at_prompt(self):
        self.interactive()
        self.input.side_effect = KeyboardInterrupt
        self.assertEqual(proton.main(["upload", "--dry-run"]), 130)
        self.assertEqual(self.login_count(), 0)

    def test_one_shot_login_detection(self):
        with proton.Drive() as drive:
            with self.assertRaises(proton.LoginRequired):
                drive.command("filesystem", "info", "/name\nwith-newline")

    def test_warnings_preserve_json(self):
        (self.root / "authenticated").touch()
        (self.root / "warning").touch()
        with proton.Drive() as drive:
            for _ in range(2):
                self.assertEqual(drive.command("filesystem", "info", "/my-files")["uid"], "test-root")
        self.assertEqual(self.errors.getvalue().count("An unrelated warning"), 2)

    def test_download_retry_preserves_arguments_and_saved_progress(self):
        self.interactive()
        calls = []
        def transfer(overwrite, workers):
            calls.append((overwrite, workers))
            if len(calls) == 1:
                self.state.write_text("saved progress")
                raise proton.LoginRequired()
            self.assertEqual(self.state.read_text(), "saved progress")
        with patch.object(proton, "download", side_effect=transfer):
            self.assertEqual(proton.main(["pull", "--overwrite-local", "--workers", "4"]), 0)
        self.assertEqual(calls, [(True, 4), (True, 4)])
        self.assertEqual(self.login_count(), 1)


if __name__ == "__main__":
    unittest.main()
