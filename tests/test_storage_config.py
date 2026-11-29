"""Exercise storage resolution through the real installers' configuration menus."""

import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parents[1]


class StorageConfigTests(unittest.TestCase):
    def check_installer(self, windows):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            directory = root / "installer files"
            directory.mkdir()
            name = "install_comfy_env_win.ps1" if windows else "install_comfy_env.sh"
            script = directory / name
            shutil.copyfile(ROOT / name, script)
            config = directory / "config"
            settings = (ROOT / "config").read_text(encoding="utf-8")
            if windows:
                command = [shutil.which("pwsh") or "powershell", "-NoProfile", "-File"]
                base = str(root / "AI root") if os.name == "nt" else r"D:\AI root"
                models = r"\\storage\AI share\models"
                settings = settings.replace(r"BASE_PATH=D:\AI", "BASE_PATH=" + base)
                settings = settings.replace(r"USER_MODELS_PATH=BASE_PATH\models", f'USER_MODELS_PATH="{models}"')
                settings = settings.replace(r"USER_USERDATA_PATH=BASE_PATH\user", r"USER_USERDATA_PATH=BASE_PATH\profiles")
                # PowerShell on Unix can preview a Windows drive through its filesystem provider.
                if os.name != "nt":
                    wrapper = root / "preview.ps1"
                    wrapper.write_text(
                        "New-PSDrive D FileSystem $PSScriptRoot | Out-Null\n"
                        "& (Join-Path $PSScriptRoot 'installer files/install_comfy_env_win.ps1')\n"
                        "exit $LASTEXITCODE\n", encoding="utf-8"
                    )
                    script = wrapper
                sep = "\\"
            else:
                command = ["bash"]
                base, models = str(root / "AI root"), str(root / "external models")
                settings = settings.replace("BASE_PATH=/mnt/data/AI", "BASE_PATH=" + base)
                settings = settings.replace("USER_MODELS_PATH=BASE_PATH/models", f'USER_MODELS_PATH="{models}"')
                settings = settings.replace("USER_USERDATA_PATH=BASE_PATH/user", "USER_USERDATA_PATH=BASE_PATH/profiles")
                sep = "/"

            env = dict(os.environ, COMFY_INSTALLER_TEST_MODE="1")
            for enabled in ("true", "false", "invalid"):
                with self.subTest(windows=windows, overrides=enabled):
                    contents = settings.replace("USE_CUSTOM_SHARED_PATHS=true", "USE_CUSTOM_SHARED_PATHS=" + enabled)
                    contents = contents.replace("SYMLINK_INPUT=true", "SYMLINK_INPUT=false")
                    config.write_bytes(contents.replace("\n", "\r\n").encode("utf-8-sig"))
                    before = set((directory / "logs").glob("*.log"))
                    result = subprocess.run(
                        [*command, str(script)], input="s\n1\ny\n", cwd=root,
                        capture_output=True, text=True, errors="replace", env=env, timeout=30,
                    )
                    created = set((directory / "logs").glob("*.log")) - before
                    self.assertEqual(len(created), 1)
                    log = created.pop().read_text(encoding="utf-8-sig")
                    if enabled == "invalid":
                        self.assertNotEqual(result.returncode, 0)
                        self.assertIn("USE_CUSTOM_SHARED_PATHS must be true or false", log)
                        self.assertIn("Run failed during configuration", log)
                    else:
                        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                        target = models if enabled == "true" else base + sep + "models"
                        user = "profiles" if enabled == "true" else "user"
                        self.assertIn(f"Shared ({target})", log)
                        self.assertIn(f"Shared ({base}{sep}{user})", log)
                        self.assertRegex(log, r"Input:\s+Local")
                        self.assertIn("Run completed", log)

    @unittest.skipUnless(sys.platform.startswith("linux") and shutil.which("bash"), "Linux Bash required")
    def test_linux(self):
        self.check_installer(False)

    @unittest.skipUnless(shutil.which("pwsh") or shutil.which("powershell"), "PowerShell required")
    def test_windows(self):
        self.check_installer(True)


if __name__ == "__main__":
    unittest.main()
