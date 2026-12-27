"""Run on Windows with python scripts/test_launcher.py. No Docker changes."""
import os
from pathlib import Path
import shutil
import socket
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


@unittest.skipUnless(os.name == "nt", "Windows only")
class LauncherTests(unittest.TestCase):
    def launch(self, root, **environment):
        self.assertTrue((ROOT / "Run_me.bat").is_file(), "Missing launcher")
        return subprocess.run(
            ["cmd.exe", "/d", "/c", "Run_me.bat", "-NoBrowser"],
            cwd=root, env={**os.environ, **environment}, input="\n\n", capture_output=True, text=True,
            errors="replace", timeout=30,
        )

    def setUp(self):
        folder = tempfile.TemporaryDirectory(prefix="Astral test ")
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        shutil.copy(ROOT / "Run_me.bat", self.root)
        shutil.copytree(ROOT / "scripts", self.root / "scripts")

    def test_missing_config_in_path_with_spaces(self):
        result = self.launch(self.root)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(".env.example", result.stdout)
        self.assertFalse((self.root / ".env").exists())

    def test_no_install_without_consent(self):
        (self.root / ".env").touch()
        result = self.launch(self.root)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Setup cancelled", result.stdout)
        self.assertFalse((self.root / "backend").exists())

    def test_refuse_remote_docker(self):
        (self.root / ".env").touch()
        result = self.launch(self.root, DOCKER_HOST="tcp://example.invalid:2375")
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("local Docker", result.stdout)

    def test_unrelated_listeners_are_preserved(self):
        for port in (8000, 5173):
            with self.subTest(port=port), socket.socket() as listener:
                listener.bind(("127.0.0.1", port))
                listener.listen()
                result = self.launch(self.root)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Port {port}", result.stdout)
                with socket.create_connection(listener.getsockname(), timeout=2):
                    pass


if __name__ == "__main__":
    unittest.main()
