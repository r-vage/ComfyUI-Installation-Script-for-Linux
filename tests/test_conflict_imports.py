"""Exercise the conflict report with isolated packages and real Python imports."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch
import venv

from installer_support import conflict_distributions, probe_import


HELPER = Path(__file__).resolve().parents[1] / "installer_support.py"


class ConflictImportTests(unittest.TestCase):
    def test_package_names_come_from_conflict_lines(self):
        report = [
            "Using Python 3.12.10 environment at: /some/venv",
            "The package `Owner_lib` requires `Pillow[extra]>=2 ; python_full_version < '4'`, but `1` is installed",
            "The package `owner.lib` requires `PILLOW<2`, but it's not installed",
            "The package `decord` was built for a different platform",
            "The package `old` requires Python >=3.15, but `3.12.10` is installed",
        ]
        self.assertEqual(conflict_distributions(report), ["decord", "old", "owner-lib", "pillow"])
        self.assertEqual(conflict_distributions(["All installed packages are compatible"]), [])

    def test_timeout_is_reported(self):
        with patch("installer_support.IMPORT_PROBE", "import time\ntime.sleep(5)"):
            self.assertEqual(probe_import("slow_module", timeout=0.1), "timed out after 0.1s")

    def test_real_imports_cover_shared_namespaces_missing_and_crashing_packages(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            venv.EnvBuilder(with_pip=False).create(root / "env")
            python = root / "env" / ("Scripts/python.exe" if os.name == "nt" else "bin/python")
            site = Path(subprocess.check_output(
                [str(python), "-c", "import sysconfig; print(sysconfig.get_path('purelib'))"], text=True
            ).strip())

            def install(name, files):
                folder = site / (name.replace("-", "_") + "-1.0.dist-info")
                folder.mkdir()
                (folder / "METADATA").write_text(f"Metadata-Version: 2.1\nName: {name}\nVersion: 1.0\n")
                (folder / "RECORD").write_text("".join(f"{path},,\n" for path in files))
                for relative, code in files.items():
                    path = site / relative
                    path.parent.mkdir(parents=True, exist_ok=True)
                    path.write_text(code)

            count = root / "imports"
            shared = {"inference/__init__.py": f"with open({str(count)!r}, 'a') as f: f.write('x')\nget_model = None\n"}
            install("inference", shared)
            install("inference-gpu", shared)
            install("pillow", {"PIL/Image.py": ""})
            install("namespace-example", {"shared/actual/__init__.py": "raise OSError('binary mismatch')"})
            install("broken", {"broken.py": "import os\nos._exit(7)"})
            install("meta", {})
            report = root / "uv-check.txt"
            report.write_text(
                "The package `inference-gpu` requires `pillow==2`, but `1.0` is installed\n"
                "The package `inference` requires `pillow<1`, but `1.0` is installed\n"
                "The package `namespace-example` requires `absent-lib`, but it's not installed\n"
                "The package `broken` was built for a different platform\n"
                "The package `meta` requires Python >=3.15, but `3.12` is installed\n", encoding="utf-8-sig",
            )
            result = subprocess.run(
                [str(python), str(HELPER), "check-conflict-imports", str(report)],
                capture_output=True, text=True, check=False, timeout=30,
            )
            self.assertEqual(result.returncode, 1, result.stderr)
            self.assertIn("PASS  inference-gpu 1.0 (from inference import get_model)", result.stdout)
            self.assertEqual(count.read_text(), "x")
            self.assertIn("PASS  pillow 1.0 (import PIL.Image)", result.stdout)
            self.assertIn("FAIL  namespace-example 1.0 (import shared.actual) - exit 1 - OSError: binary mismatch", result.stdout)
            self.assertIn("FAIL  absent-lib - distribution is missing", result.stdout)
            self.assertIn("FAIL  broken 1.0 (import broken) - exit 7", result.stdout)
            self.assertIn("SKIP  meta 1.0", result.stdout)
            self.assertIn("3 passed, 3 failed, 1 skipped", result.stdout)
