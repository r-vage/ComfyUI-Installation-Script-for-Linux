"""Run the installers against an offline wheelhouse to exercise PyAV selection."""

import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import venv
import zipfile
from pathlib import Path

from installer_support import venv_program

ROOT = Path(__file__).resolve().parents[1]
UV = shutil.which("uv")
POWERSHELL = shutil.which("pwsh") or shutil.which("powershell")


def make_wheel(directory, name, version, requirements=()):
    info = f"{name}-{version}.dist-info"
    deps = "".join(f"Requires-Dist: {spec}\n" for spec in requirements)
    files = {
        f"{info}/METADATA": f"Metadata-Version: 2.1\nName: {name}\nVersion: {version}\n{deps}",
        f"{info}/WHEEL": "Wheel-Version: 1.0\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
    }
    files[f"{info}/RECORD"] = "".join(f"{name},,\n" for name in [*files, f"{info}/RECORD"])
    with zipfile.ZipFile(directory / f"{name}-{version}-py3-none-any.whl", "w") as archive:
        for path, content in files.items():
            archive.writestr(path, content)


class PyAVConfigTests(unittest.TestCase):
    def check_installer(self, windows):
        with tempfile.TemporaryDirectory() as temporary:
            root = Path(temporary)
            base = root / "AI"
            main_env = base / "comfy_env"
            venv.EnvBuilder(with_pip=True).create(main_env)
            python = venv_program(main_env, "python")
            site = Path(subprocess.check_output(
                [python, "-c", "import sysconfig;print(sysconfig.get_path('purelib'))"], text=True
            ).strip())
            for module in ("torch", "torchvision", "torchaudio", "kornia"):
                (site / f"{module}.py").touch()
            for version in ("17.0.0", "17.1.0", "18.1.1", "19.0.2"):
                make_wheel(root, "av", version)
            for version in ("0.10.2", "0.12.0", "0.15.1"):
                make_wheel(root, "aioice", version)
            make_wheel(root, "aiortc", "1.15.0", ["av>=14,<18", "aioice>=0.10.2"])
            make_wheel(root, "aiortc", "1.16.0", ["av>=14,<20", "aioice>=0.12.0"])
            env = dict(os.environ, UV_NO_INDEX="1", UV_OFFLINE="1", UV_FIND_LINKS=str(root),
                       UV_CACHE_DIR=str(root / "cache"))
            settings, packages = (ROOT / "config").read_text(encoding="utf-8").split("\n[packages]\n")
            default = "\n".join(line for line in packages.splitlines() if line.startswith(("av==", "aiortc==", "aioice==")))
            current = (("18.1.1", "1.16.0", "0.15.1") if sys.version_info >= (3, 11)
                       else ("17.1.0", "1.15.0", "0.10.2"))
            settings = settings.replace("MANAGE_PYTORCH=true", "MANAGE_PYTORCH=false")
            settings = settings.replace("INSTALL_COMFYUI_FRONTEND=true", "INSTALL_COMFYUI_FRONTEND=false")
            script = "install_comfy_env_win.ps1" if windows else "install_comfy_env.sh"
            for file in (script, "installer_support.py"):
                shutil.copyfile(ROOT / file, root / file)
            if windows:
                command = [POWERSHELL, "-NoProfile", "-File", str(root / script)]
                base_path = str(base)
                if os.name != "nt":
                    # The Windows installer requires a drive path. Native uv needs its Linux equivalent.
                    base_path = r"D:\AI"
                    driver = root / "driver.ps1"
                    driver.write_text(f'New-PSDrive D FileSystem $PSScriptRoot | Out-Null\n& "$PSScriptRoot/{script}"\nexit $LASTEXITCODE\n')
                    command[-1] = str(driver)
                    scripts = main_env / "Scripts"
                    scripts.mkdir()
                    (scripts / "python.exe").symlink_to(python)
                    (scripts / "Activate.ps1").write_text(
                        '$env:VIRTUAL_ENV = $env:PYAV_TEST_VENV\n'
                        '$env:PATH = (Join-Path $env:VIRTUAL_ENV bin) + [IO.Path]::PathSeparator + $env:PATH\n'
                    )
                    uv_shim = main_env / "bin/uv"
                    uv_shim.write_text('#!/bin/sh\nif [ "$1 $2" = "pip check" ]; then\n'
                                       '    exec "$PYAV_TEST_UV" pip check --python "$VIRTUAL_ENV/bin/python"\n'
                                       'fi\nexec "$PYAV_TEST_UV" "$@"\n')
                    uv_shim.chmod(0o755)
                    env.update(PYAV_TEST_UV=UV, PYAV_TEST_VENV=str(main_env))
                settings = settings.replace(r"BASE_PATH=D:\AI", f"BASE_PATH={base_path}")
            else:
                command = ["bash", str(root / script)]
                settings = settings.replace("BASE_PATH=/mnt/data/AI", f"BASE_PATH={base}")

            def run(steps, policy, expected):
                (root / "config").write_text(settings + "\n[packages]\n" + policy + "\n", encoding="utf-8")
                result = subprocess.run(command, cwd=root, env=env, input=f"s\n{steps}\ny\n",
                                        capture_output=True, text=True, errors="replace", timeout=45, check=False)
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
                probe = ("from importlib.metadata import distributions; "
                         "pkgs = {d.metadata['Name']: d.version for d in distributions()}; "
                         "print(*(pkgs.get(k, 'absent') for k in ('av', 'aiortc', 'aioice')))")
                installed = subprocess.check_output([python, "-c", probe], text=True).split()
                self.assertEqual(tuple(installed[:len(expected)]), expected, result.stdout + result.stderr)

            def set_versions(*requirements):
                subprocess.run([UV, "pip", "install", "--no-deps", "--python", python, *requirements],
                               env=env, capture_output=True, check=True)

            preserve = "av=-\naiortc=-\naioice=-"
            run("13", preserve, ("absent", "absent", "absent"))
            run("10,11", default, current)
            set_versions("aiortc==1.15.0", "av==19.0.2")
            run("13", preserve, ("19.0.2", "1.15.0", current[2]))
            run("13", "", current)
            run("13", "av==17.0.0\naiortc==1.15.0", ("17.0.0", "1.15.0"))
            # A matching aiortc on a source installation can still mask an outdated PyAV.
            run("13", default, current)
            set_versions("av==17.1.0", "aiortc==1.15.0")
            run("13", 'Av == 19.0.2; python_version >= "3"', ("19.0.2", "1.16.0"))
            run("13", "av==18.1.1\naiortc==1.16.0\naioice==0.12.0", ("18.1.1", "1.16.0", "0.12.0"))
            set_versions("aioice==0.10.2")
            run("13", "av==18.1.1\naiortc==1.16.0", ("18.1.1", "1.16.0", "0.15.1"))

    @unittest.skipUnless(sys.platform.startswith("linux") and UV, "Linux and uv required")
    def test_linux(self):
        self.check_installer(False)

    @unittest.skipUnless(POWERSHELL and UV, "PowerShell and uv required")
    def test_windows(self):
        self.check_installer(True)
