"""Exercise MCP selection, constrained installation and imports in comfy_env."""

import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import venv
import zipfile
from pathlib import Path, PurePosixPath, PureWindowsPath

from installer_support import read_mcp_settings, venv_program, write_mcp_client_files

ROOT = Path(__file__).resolve().parents[1]
POWERSHELL = shutil.which("pwsh") or shutil.which("powershell")

# Offline client and server fixtures exercise the console entry point and its
# startup response independently of the import and --version probes.
SDK_FIXTURE = """\
import os
import subprocess
from contextlib import asynccontextmanager
from types import SimpleNamespace
from pydantic import BaseModel

StdioServerParameters = SimpleNamespace

@asynccontextmanager
async def stdio_client(server):
    yield server.command, server.env

@asynccontextmanager
async def ClientSession(command, env):
    async def initialize():
        result = subprocess.run([command], input="initialize", text=True, capture_output=True,
                                env={**os.environ, **env}, check=True, timeout=5)
        if result.stdout.strip() != "ready":
            raise RuntimeError("Invalid initialization response")
    yield SimpleNamespace(initialize=initialize)
"""

SERVER_FIXTURE = """\
import os
import sys
from pathlib import Path
import mcp

def main():
    if "--version" in sys.argv:
        print("comfy-mcp 0.11")
    elif (Path(os.environ["COMFY_PROJECT"]) / "broken-startup").exists():
        sys.exit("Test startup failure")
    elif sys.stdin.read() == "initialize":
        print("ready")
"""

CLI_FIXTURE = """\
import json
import sys
from pathlib import Path

def main():
    if sys.argv[1:] == ["--version"]:
        print("1.14")
    elif sys.argv[1:] == ["--json", "--where", "local", "which"]:
        root = Path.cwd()
        workspace = root if (root / "nodes.py").is_file() else root.parent / "other-checkout"
        print(json.dumps({"data": {"workspace_path": str(workspace)}}))
    else:
        sys.exit(1)
"""


class ComfyMCPTests(unittest.TestCase):
    def test_client_settings(self):
        with tempfile.TemporaryDirectory() as temporary:
            path = Path(temporary) / "mcp-config"
            self.assertEqual(read_mcp_settings(path, windows=False), ("comfy-mcp", [], ""))
            path.write_bytes(b"\xef\xbb\xbf# Desktop and terminal share one config\r\nMCP_CLIENTS=chatgpt-desktop, CODEX ,cline\r\n"
                             b"MCP_SERVER_NAME=studio-2\r\nCOMFY_LOCAL_URL=http://[::1]:8190\r\n")
            self.assertEqual(read_mcp_settings(path, windows=False), ("studio-2", ["codex", "cline"], "http://[::1]:8190"))
            for invalid in ("MCP_CLIENTS=claude-cod", "MCP_CLIENTS=all,cursor", "MCP_SERVER_NAME=two names",
                            "MCP_CLIENTS=cursor\nMCP_CLIENTS=cline", "UNRECOGNIZED=value",
                            "COMFY_LOCAL_URL=https://example.org/mcp", "COMFY_LOCAL_URL=http://user:secret@localhost",
                            "COMFY_LOCAL_URL=localhost:65536"):
                with self.subTest(invalid=invalid):
                    path.write_text(invalid)
                    with self.assertRaisesRegex(ValueError, "mcp-config"):
                        read_mcp_settings(path, windows=True)

    def test_client_files_on_both_platforms(self):
        # Exercise actual Windows path strings even when the test suite runs on Linux.
        for windows, base in [(True, PureWindowsPath(r"\\storage\AI share\Ada's 🎨")),
                              (False, PurePosixPath('/data/AI "studio" 🎨'))]:
            with self.subTest(windows=windows), tempfile.TemporaryDirectory() as temporary:
                root = Path(temporary)
                settings = root / "mcp-config"
                settings.write_text("MCP_CLIENTS=all\nCOMFY_LOCAL_URL=localhost:8190\n")
                name, clients, url = read_mcp_settings(settings, windows=windows)
                venv = base / "comfy_env"
                binary = venv / ("Scripts" if windows else "bin")
                server = {
                    "command": str(binary / ("comfy-mcp.exe" if windows else "comfy-mcp")),
                    "env": {"COMFY_BIN": str(binary / ("comfy.exe" if windows else "comfy")),
                            "VIRTUAL_ENV": str(venv), "COMFY_PROJECT": str(base / "ComfyUI"), "COMFY_LOCAL_URL": url},
                }
                write_mcp_client_files(root / "run.log", clients, name, server)
                directory = root / "run-mcp"
                files = {"claude-code", "claude-desktop", "cline", "cursor", "vscode", "vscode-editor"}
                if windows:
                    files.add("visual-studio")
                expected = {f"{client}.json" for client in files} | {"codex.toml"}
                self.assertEqual({path.name for path in directory.iterdir()}, expected)
                for client in files:
                    config = json.loads((directory / f"{client}.json").read_text(encoding="utf-8"))
                    key = "servers" if client in {"vscode-editor", "visual-studio"} else "mcpServers"
                    entry = config[key][name]
                    self.assertEqual((entry["command"], entry["env"], entry["args"]), (server["command"], server["env"], []))
                    if client in {"claude-code", "cursor", "vscode", "vscode-editor", "visual-studio"}:
                        self.assertEqual(entry["type"], "stdio")
                    if client == "vscode":
                        self.assertEqual(entry["tools"], ["*"])
                if sys.version_info >= (3, 11):
                    import tomllib

                    config = tomllib.loads((directory / "codex.toml").read_text(encoding="utf-8"))
                    self.assertEqual(config["mcp_servers"][name], server)
                self.assertEqual(settings.read_text(), "MCP_CLIENTS=all\nCOMFY_LOCAL_URL=localhost:8190\n")

    def check_selection(self, windows):
        with tempfile.TemporaryDirectory() as temporary:
            directory = Path(temporary)
            name = "install_comfy_env_win.ps1" if windows else "install_comfy_env.sh"
            shutil.copy(ROOT / name, directory)
            shutil.copy(ROOT / "custom-nodes.txt", directory)
            settings = (ROOT / "config").read_text(encoding="utf-8")
            if windows:
                script = directory / "preview.ps1"
                drive = "" if os.name == "nt" else "New-PSDrive D FileSystem $PSScriptRoot | Out-Null\n"
                if os.name == "nt":
                    settings = settings.replace(r"BASE_PATH=D:\AI", f"BASE_PATH={directory}")
                script.write_text(drive + f"& (Join-Path $PSScriptRoot '{name}')\nexit $LASTEXITCODE\n")
                command = [POWERSHELL, "-NoProfile", "-File", str(script)]
            else:
                settings = settings.replace("BASE_PATH=/mnt/data/AI", f"BASE_PATH={directory}")
                command = ["bash", str(directory / name)]
            env = dict(os.environ, COMFY_INSTALLER_TEST_MODE="1", COMFY_INSTALLER_TEST_VENV_PRESENT="1",
                       COMFY_INSTALLER_TEST_COMFYUI_PRESENT="1")
            key = "INSTALL_COMFY_MCP=false\n"
            for setting, selection, expect_mcp in [
                ("", "a", False), (key, "a", False), ("INSTALL_COMFY_MCP=true\n", "a", True),
                (key, "6", True), ("INSTALL_COMFY_MCP=true\n", "7,12-13", False),
            ]:
                with self.subTest(setting=setting, selection=selection):
                    (directory / "config").write_text(settings.replace(key, setting), encoding="utf-8")
                    result = subprocess.run(command, input=f"s\n{selection}\ny\n", cwd=directory, env=env,
                                            capture_output=True, text=True, errors="replace", timeout=30, check=False)
                    self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                    selected = result.stdout.split("Selected steps:", 1)[1]
                    self.assertEqual("Local ComfyUI MCP server" in selected, expect_mcp)
                    self.assertEqual("Clone custom nodes" in selected, selection != "6")
                    self.assertEqual("Compatibility audit" in selected, selection != "6")

    @unittest.skipUnless(sys.platform.startswith("linux"), "Linux Bash required")
    def test_linux_selection(self):
        self.check_selection(False)

    @unittest.skipUnless(POWERSHELL, "PowerShell required")
    def test_windows_selection(self):
        self.check_selection(True)

    def check_failed_setup_and_audit(self, windows):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            base = root / "AI 🎨"
            main_env = base / "comfy_env"
            venv.EnvBuilder(with_pip=False).create(main_env)
            python = venv_program(main_env, "python")
            site = Path(subprocess.check_output(
                [python, "-X", "utf8", "-c", "import sysconfig; print(sysconfig.get_path('purelib'))"],
                encoding="utf-8",
            ).strip())
            for module in ("torch", "torchvision", "torchaudio", "kornia"):
                (site / f"{module}.py").touch()
            # An interrupted checkout is sufficient to exercise the deferred
            # failure without using the network or modifying a real installation.
            (base / "ComfyUI_0.46.0").mkdir()
            script = "install_comfy_env_win.ps1" if windows else "install_comfy_env.sh"
            for file in (script, "installer_support.py"):
                shutil.copy(ROOT / file, root)
            settings = (ROOT / "config").read_text(encoding="utf-8").split("\n[packages]\n", 1)[0]
            settings = settings.replace("INSTALL_COMFYUI_FRONTEND=true", "INSTALL_COMFYUI_FRONTEND=false")
            env = dict(os.environ, UV_CACHE_DIR=str(root / "cache"), UV_OFFLINE="1")
            if windows:
                drive = ""
                base_value = str(base)
                if os.name != "nt":
                    drive = "New-PSDrive D FileSystem $PSScriptRoot | Out-Null\n"
                    base_value = "D:\\" + base.name
                    scripts = main_env / "Scripts"
                    scripts.mkdir()
                    (scripts / "python.exe").symlink_to(python)
                    (scripts / "Activate.ps1").write_text(
                        "$env:PATH = (Join-Path $env:COMFY_TEST_VENV bin) + [IO.Path]::PathSeparator + $env:PATH\n"
                    )
                    # Native Linux uv needs the physical path behind the PowerShell test drive.
                    shim = main_env / "bin/uv"
                    shim.write_text('#!/bin/sh\n[ "$1 $2" = "pip check" ] || exit 2\n'
                                    'exec "$COMFY_TEST_UV" pip check --python "$COMFY_TEST_VENV/bin/python"\n')
                    shim.chmod(0o755)
                    env.update(COMFY_TEST_UV=shutil.which("uv"), COMFY_TEST_VENV=str(main_env))
                settings = settings.replace(r"BASE_PATH=D:\AI", "BASE_PATH=" + base_value)
                env["PYTHONIOENCODING"] = "cp1252"
                driver = root / "review.ps1"
                driver.write_text(drive + "[Console]::OutputEncoding = [Text.Encoding]::GetEncoding(1252)\n"
                                  + f"& (Join-Path $PSScriptRoot '{script}')\n"
                                  + "$status = $LASTEXITCODE\n"
                                  + "if ($env:PYTHONIOENCODING -ne 'cp1252' -or [Console]::OutputEncoding.CodePage -ne 1252) { exit 99 }\n"
                                  + "exit $status\n", encoding="utf-8-sig")
                command = [POWERSHELL, "-NoProfile", "-File", str(driver)]
            else:
                settings = settings.replace("BASE_PATH=/mnt/data/AI", f"BASE_PATH={base}")
                command = ["bash", str(root / script)]
            (root / "config").write_text(settings + "\n[packages]\n", encoding="utf-8")
            for steps, expected_code in (("6", 1), ("6,13", 1), ("13", 0)):
                with self.subTest(steps=steps):
                    before = set((root / "logs").glob("*.log"))
                    result = subprocess.run(command, cwd=root, input=f"s\n{steps}\ny\n", env=env,
                                            capture_output=True, text=True, errors="replace", timeout=45)
                    [log] = set((root / "logs").glob("*.log")) - before
                    run = log.read_text(encoding="utf-8-sig")
                    self.assertEqual(result.returncode, expected_code, run + result.stderr)
                    if "6" in steps:
                        self.assertIn("Missing ComfyUI main.py in " + str(base), run)
                        self.assertIn("Run failed during step 6", run)
                    if "13" in steps:
                        self.assertIn("Compatibility audit completed", run)
                        self.assertIn(str(main_env), run)
                    if steps == "13":
                        self.assertIn("skipped (not installed", run)
                    self.assertFalse(list((root / "logs").glob("*-mcp")))

    @unittest.skipUnless(sys.platform.startswith("linux") and shutil.which("uv"), "Linux and uv required")
    def test_linux_failed_setup_and_audit(self):
        self.check_failed_setup_and_audit(False)

    @unittest.skipUnless(POWERSHELL and shutil.which("uv"), "PowerShell and uv required")
    def test_windows_failed_setup_and_audit(self):
        self.check_failed_setup_and_audit(True)

    @unittest.skipUnless(shutil.which("uv"), "uv required for package resolution")
    def test_shared_install_rerun_and_import_audit(self):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            main_env = root / "comfy_env"
            venv.EnvBuilder(with_pip=True).create(main_env)
            python = venv_program(main_env, "python")
            env = dict(os.environ, UV_OFFLINE="1", UV_CACHE_DIR=str(root / "cache"))
            wheel_args = ["--no-index", "--find-links", str(root)]
            site = Path(subprocess.check_output(
                [python, "-c", "import sysconfig; print(sysconfig.get_path('purelib'))"], text=True
            ).strip())

            def helper(*args):
                return subprocess.run([python, ROOT / "installer_support.py", *args], env=env,
                                      capture_output=True, text=True, timeout=30, check=False)

            def wheel(name, version, modules, requires=(), entry=""):
                stem = f"{name.replace('-', '_')}-{version}"
                info = f"{stem}.dist-info"
                files = dict(modules)
                files[f"{info}/METADATA"] = (
                    f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n"
                    + "".join(f"Requires-Dist: {dep}\n" for dep in requires)
                )
                files[f"{info}/WHEEL"] = "Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n"
                if entry:
                    files[f"{info}/entry_points.txt"] = f"[console_scripts]\n{entry}\n"
                files[f"{info}/RECORD"] = "".join(f"{path},,\n" for path in [*files, f"{info}/RECORD"])
                with zipfile.ZipFile(root / f"{stem}-py3-none-any.whl", "w") as archive:
                    for path, contents in files.items():
                        archive.writestr(path, contents)

            for version in ("2.11.10", "2.12.0"):
                wheel("pydantic", version, {"pydantic/__init__.py": "class BaseModel: pass\n"})
            wheel("mcp", "2.0", {"mcp/__init__.py": SDK_FIXTURE}, ["pydantic>=2.12"])
            wheel("anyio", "4.9", {"anyio/__init__.py": ""})
            wheel("comfy-cli", "1.14", {"comfy_cli/__init__.py": "", "comfy_cli/__main__.py": CLI_FIXTURE},
                  entry="comfy = comfy_cli.__main__:main")
            wheel("comfy-mcp", "0.11", {"comfy_mcp/__init__.py": "",
                  "comfy_mcp/server.py": SERVER_FIXTURE}, ["mcp>=2", "anyio>=4.9"],
                  entry="comfy-mcp = comfy_mcp.server:main")

            pins = root / "configured pins.txt"
            settings_file = root / "mcp-config"
            checkout = root / "ComfyUI"
            checkout.mkdir()
            install = ["install-comfy-mcp", str(checkout), str(settings_file), str(root / "step 6.log"),
                       *wheel_args, "--constraint", str(pins)]
            pins.write_text("")
            preserved = root / "preserve.txt"
            preserved.write_text("pydantic\n")
            result = helper(*install)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Missing ComfyUI main.py", result.stderr)
            (checkout / "main.py").touch()
            (checkout / "nodes.py").touch()
            for existing in (False, True):
                if existing:
                    subprocess.run(["uv", "pip", "install", "--python", python, *wheel_args, "pydantic==2.11.10"],
                                   env=env, capture_output=True, check=True)
                result = helper(*install, "--preserve-file", str(preserved))
                self.assertNotEqual(result.returncode, 0)
                self.assertIn("pydantic", result.stderr)
                self.assertFalse((site / "comfy_mcp").exists())
                self.assertEqual((site / "pydantic-2.11.10.dist-info").is_dir(), existing)
                self.assertFalse((site / "pydantic-2.12.0.dist-info").exists())
            pins.write_text("pydantic<2.12\n")
            result = helper(*install)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("pydantic", result.stderr)
            self.assertTrue((site / "pydantic-2.11.10.dist-info").is_dir())
            self.assertIn("skipped (not installed", helper("check-comfy-mcp").stdout)
            self.assertNotEqual(helper("check-comfy-mcp", "--required").returncode, 0)
            self.assertFalse((root / "step 6-mcp").exists())

            pins.write_text("")
            result = helper(*install)
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("MCP stdio handshake passed", result.stdout)
            self.assertTrue((site / "pydantic-2.12.0.dist-info").is_dir())
            settings = json.loads(result.stdout.split("Local MCP server settings for your app (stdio):\n")[1])
            self.assertEqual(settings["command"], str(venv_program(main_env, "comfy-mcp")))
            self.assertEqual(settings["env"]["COMFY_BIN"], str(venv_program(main_env, "comfy")))
            self.assertEqual(settings["env"]["VIRTUAL_ENV"], str(main_env))
            self.assertNotIn("COMFY_LOCAL_URL", settings["env"])
            self.assertFalse((root / "step 6-mcp").exists())
            self.assertFalse((root / "comfy_mcp_env").exists())

            record = site / "comfy_mcp-0.11.dist-info" / "RECORD"
            timestamp = record.stat().st_mtime_ns
            settings_file.write_text("MCP_CLIENTS=cursor\nMCP_SERVER_NAME=studio\nCOMFY_LOCAL_URL=127.0.0.1:8190\n")
            (checkout / "nodes.py").unlink()
            result = helper(*install)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("other-checkout", result.stderr)
            self.assertFalse((root / "step 6-mcp").exists())
            (checkout / "nodes.py").touch()
            (checkout / "broken-startup").touch()
            result = helper(*install)
            self.assertNotEqual(result.returncode, 0)
            self.assertFalse((root / "step 6-mcp").exists())
            (checkout / "broken-startup").unlink()
            pins.write_text("pydantic==2.12.0\n")
            preserved.write_text("pydantic\nunrelated-absent-package\n")
            result = helper(*install, "--preserve-file", str(preserved))
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("Found comfy-mcp 0.11", result.stdout)
            self.assertEqual(record.stat().st_mtime_ns, timestamp)
            exported = json.loads((root / "step 6-mcp" / "cursor.json").read_text(encoding="utf-8"))
            self.assertEqual(exported["mcpServers"]["studio"]["env"]["COMFY_LOCAL_URL"], "127.0.0.1:8190")
            result = helper("check-comfy-mcp")
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
            self.assertIn("MCP imports (5 distributions) - 5 passed", result.stdout)

            (site / "pydantic/__init__.py").write_text("raise ImportError('test runtime mismatch')\n")
            result = helper("check-comfy-mcp")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("FAIL  comfy-mcp", result.stdout)
            self.assertIn("FAIL  pydantic 2.12.0", result.stdout)
            self.assertIn("ImportError: test runtime mismatch", result.stdout)
