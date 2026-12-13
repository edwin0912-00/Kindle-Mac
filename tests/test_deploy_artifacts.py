"""Offline regression tests for the files Kindle deployment scripts install."""

from __future__ import annotations

import importlib.machinery
import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch


ROOT = Path(__file__).resolve().parents[1]
TRACKPAD_PATH = ROOT / "bin" / "kindle-trackpad"
TRACKPAD_LOADER = importlib.machinery.SourceFileLoader("kindle_trackpad_test", str(TRACKPAD_PATH))
TRACKPAD_SPEC = importlib.util.spec_from_loader(TRACKPAD_LOADER.name, TRACKPAD_LOADER)
TRACKPAD = importlib.util.module_from_spec(TRACKPAD_SPEC)
TRACKPAD_LOADER.exec_module(TRACKPAD)


class DeploymentArtifactsTest(unittest.TestCase):
    def test_trackpad_upload_uses_the_installed_lua_filename(self):
        uploaded_lua = []

        def fake_run(command, **_kwargs):
            for value in command:
                path = Path(value)
                if path.suffix == ".lua" and path.is_file():
                    uploaded_lua.append((path.name, path.read_text(encoding="utf-8")))
            return subprocess.CompletedProcess(command, 0, stdout="", stderr="")

        with patch.object(TRACKPAD, "get_lan_ip", return_value="192.0.2.10"), patch.object(
            TRACKPAD, "subprocess", SimpleNamespace(run=fake_run)
        ):
            self.assertTrue(TRACKPAD.deploy_and_start_kindle("192.0.2.11", 2222))

        names = {name for name, _content in uploaded_lua}
        self.assertIn("kindle_trackpad.lua", names)
        configured = next(content for name, content in uploaded_lua if name == "kindle_trackpad.lua")
        self.assertIn("192.0.2.10", configured)
        self.assertNotIn("__MAC_IP__", configured)

    def test_native_deploy_includes_keyboard_images_and_layout(self):
        keyboard_files = {
            "kb_en_normal.png",
            "kb_en_shift.png",
            "kb_ua_normal.png",
            "kb_ua_shift.png",
            "kb_layout.lua",
        }

        with tempfile.TemporaryDirectory() as temp:
            root = Path(temp)
            fake_bin = root / "bin"
            fake_bin.mkdir()
            home = root / "home"
            state = home / ".kindle-screen"
            state.mkdir(parents=True)
            (state / "token").write_text("a" * 32, encoding="ascii")
            capture = root / "commands.log"
            stub = (
                "#!/bin/sh\n"
                "printf '%s\\n' \"${0##*/}\" >> \"$CAPTURE\"\n"
                "for arg do printf '%s\\n' \"$arg\" >> \"$CAPTURE\"; done\n"
                "printf '%s\\n' '--END--' >> \"$CAPTURE\"\n"
            )
            for name in ("ssh", "scp"):
                path = fake_bin / name
                path.write_text(stub, encoding="utf-8")
                path.chmod(0o755)

            env = dict(os.environ)
            env.update(
                HOME=str(home),
                PATH=f"{fake_bin}{os.pathsep}{env['PATH']}",
                CAPTURE=str(capture),
                KINDLE_MAC_IP="192.0.2.12",
            )
            subprocess.run(
                ["bash", str(ROOT / "bin" / "deploy_kindle.sh")],
                env=env,
                check=True,
                capture_output=True,
                text=True,
            )

            lines = capture.read_text(encoding="utf-8").splitlines()
            scp_start = lines.index("scp")
            scp_end = lines.index("--END--", scp_start)
            uploaded_names = {Path(value).name for value in lines[scp_start + 1 : scp_end]}

        self.assertTrue(keyboard_files.issubset(uploaded_names), keyboard_files - uploaded_names)


if __name__ == "__main__":
    unittest.main()
