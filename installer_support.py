"""Operations shared by the installers after Python is available."""

import json
import os
import re
import shlex
import stat
import subprocess
import sys
import tempfile
from importlib.metadata import PackageNotFoundError, distribution, version
from pathlib import Path


def verify_packages(requirements):
    if not requirements:
        return True
    try:
        from packaging.requirements import Requirement
    except ImportError:
        try:
            from pip._vendor.packaging.requirements import Requirement
        except ImportError:
            # An existing uv-created environment may have neither pip nor packaging.
            env = os.environ.copy()
            for key in ("UV_OVERRIDE", "UV_EXCLUDE", "UV_CONSTRAINT"):
                env.pop(key, None)
            result = subprocess.run(
                ["uv", "pip", "install", "--check", "--no-deps", "--no-index",
                 "--python", sys.executable, *requirements], env=env,
            )
            return result.returncode == 0

    success = True
    for spec in requirements:
        requirement = Requirement(spec)
        if requirement.marker and not requirement.marker.evaluate():
            continue
        try:
            installed = version(requirement.name)
            matches = requirement.specifier.contains(installed, prereleases=True)
        except PackageNotFoundError:
            installed, matches = "missing", False
        print(f"{requirement}: installed {installed}" + ("" if matches else " (pin unmet)"))
        if not matches:
            success = False
    return success


# These distributions share a namespace, expose a lazy API, or have an empty
# package initializer. Probe an import used by their callers.
CONFLICT_IMPORTS = {
    "cuda-bindings": "cuda.bindings.runtime",
    "google-ai-generativelanguage": "google.ai.generativelanguage",
    "google-genai": "google.genai",
    "grpcio-status": "grpc_status.rpc_status",
    "inference": "inference:get_model",
    "inference-gpu": "inference:get_model",
    "inference-cli": "inference_cli.main",
    "nvidia-ml-py": "pynvml",
    "pillow": "PIL.Image",
    "protobuf": "google.protobuf.descriptor",
}


def conflict_distributions(lines):
    names = set()
    for line in lines:
        match = re.match(r"\s*The package `([\w.-]+)`(?: requires `([\w.-]+))?", line)
        if match:
            for name in match.groups():
                if name:
                    names.add(re.sub(r"[-_.]+", "-", name).lower())
    return sorted(names)


def conflict_import_target(name, dist):
    if name in CONFLICT_IMPORTS:
        return CONFLICT_IMPORTS[name]
    # RECORD also identifies modules inside shared namespaces and wheels
    # without top_level.txt. Ignore scripts and files outside site-packages.
    declared = set((dist.read_text("top_level.txt") or "").split())
    modules = set()
    for path in dist.files or ():
        if path.suffix not in {".py", ".so", ".pyd"}:
            continue
        parts = path.parts[:-1]
        stem = path.name.split(".", 1)[0]
        if stem != "__init__":
            parts += (stem,)
        if not parts or not all(part.isidentifier() and not part.startswith("_") for part in parts):
            continue
        if parts[0] in {"tests", "test", "examples", "setup", "conftest"}:
            continue
        if not declared or parts[0] in declared:
            modules.add(".".join(parts))

    candidates = modules or {item for item in declared if item.isidentifier()}
    conventional = name.replace("-", "_")
    if conventional in candidates:
        return conventional
    if candidates:
        depth = min(item.count(".") for item in candidates)
        roots = [item for item in candidates if item.count(".") == depth]
        if len(roots) == 1:
            return roots[0]
    return None


IMPORT_PROBE = """\
import importlib
import sys

name, _, attribute = sys.argv[1].partition(":")
try:
    module = importlib.import_module(name)
    if attribute:
        getattr(module, attribute)
except (Exception, SystemExit) as error:
    message = " ".join(str(error).splitlines())
    sys.exit(f"{type(error).__name__}: {message}")
"""


def probe_import(target, timeout=60):
    try:
        result = subprocess.run(
            [sys.executable, "-I", "-B", "-X", "utf8", "-c", IMPORT_PROBE, target],
            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
            encoding="utf-8", errors="replace", timeout=timeout,
        )
    except subprocess.TimeoutExpired:
        return f"timed out after {timeout}s"
    if result.returncode:
        lines = result.stdout.rstrip().splitlines()
        detail = f" - {lines[-1][:500]}" if lines else ""
        return f"exit {result.returncode}{detail}"
    return None


def check_conflict_imports(report):
    with Path(report).open(encoding="utf-8-sig", errors="replace") as stream:
        names = conflict_distributions(stream)
    print("Import tests for packages in the remaining conflicts", flush=True)
    if not names:
        print("  SKIP  No package names recognized in the uv report.")
        return False

    results = {}
    passed = failed = skipped = 0
    for name in names:
        try:
            dist = distribution(name)
        except PackageNotFoundError:
            print(f"  FAIL  {name} - distribution is missing", flush=True)
            failed += 1
            continue
        label = f"{name} {dist.version}"
        target = conflict_import_target(name, dist)
        if not target:
            print(f"  SKIP  {label} - no unique import target in the installed metadata", flush=True)
            skipped += 1
            continue
        if target not in results:
            results[target] = probe_import(target)
        error = results[target]
        module, _, attribute = target.partition(":")
        statement = f"from {module} import {attribute}" if attribute else f"import {module}"
        if error:
            print(f"  FAIL  {label} ({statement}) - {error}", flush=True)
            failed += 1
        else:
            print(f"  PASS  {label} ({statement})", flush=True)
            passed += 1
    print(f"Conflict imports ({len(names)} distributions) - {passed} passed, {failed} failed, {skipped} skipped.")
    return failed == 0


def save_defaults(filename, platform, changes):
    path = Path(filename)
    updates = dict(item.split("=", 1) for item in changes)
    if not updates:
        return
    lock = path.with_name(path.name + ".lock")
    # A second installer can still run. Only the optional save is serialized.
    with lock.open("x"):
        pass
    candidate = None
    try:
        original = path.read_bytes()
        mode = path.stat().st_mode
        if not mode & 0o222:
            raise OSError(f"{path} is read-only")
        lines = original.decode("utf-8").splitlines(keepends=True)
        locations = {}
        section = ""
        for index, line in enumerate(lines):
            stripped = line.lstrip("\ufeff").strip()
            if stripped.startswith("[") and stripped.endswith("]"):
                section = stripped[1:-1].lower()
            elif section in ("settings", platform) and not stripped.startswith("#") and "=" in stripped:
                key = stripped.split("=", 1)[0].strip().upper()
                locations[section, key] = index
        for key, value in updates.items():
            index = locations.get((platform, key), locations.get(("settings", key)))
            if index is None:
                raise ValueError(f"Cannot find {key} in {path}")
            line = lines[index]
            ending = line[len(line.rstrip("\r\n")):]
            prefix, old = line.rstrip("\r\n").split("=", 1)
            if old.strip() != value:
                lines[index] = f"{prefix}={value}{ending}"
        result = "".join(lines).encode("utf-8")
        if result != original:
            with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as stream:
                candidate = Path(stream.name)
                stream.write(result)
            candidate.chmod(stat.S_IMODE(mode))
            if path.read_bytes() != original:
                raise OSError(f"{path} changed during the save")
            os.replace(candidate, path)
        print(f"Saved successful choices in {path}")
    finally:
        if candidate is not None:
            candidate.unlink(missing_ok=True)
        lock.unlink()


def check_shared_path(local, shared):
    # Resolve parent links but keep the checkout's final link as a directory entry.
    local = Path(local)
    entry = local.parent.resolve() / local.name
    target = Path(shared)
    for path in (Path(os.path.abspath(target)), target.resolve()):
        if path == entry or path in entry.parents or entry in path.parents:
            raise ValueError(f"Shared path {shared} overlaps checkout folder {local}")


def launcher_arguments(platform, arguments="", *literal_words):
    lexer = shlex.shlex(arguments, posix=True)
    lexer.whitespace_split = True
    lexer.commenters = ""
    if platform == "windows":
        lexer.escape = ""  # Backslashes in Windows paths are literal.
        print(json.dumps(list(lexer), ensure_ascii=True))
    elif platform == "fish":
        # In Fish single quotes, both backslashes and single quotes need escaping.
        print(" ".join("'" + word.replace("\\", "\\\\").replace("'", "\\'") + "'"
                       for word in (*literal_words, *lexer)))
    else:
        print(shlex.join(lexer))


def main(command, *args):
    if command == "verify":
        return 0 if verify_packages(args) else 1
    if command == "check-conflict-imports":
        return 0 if check_conflict_imports(*args) else 1
    if command == "save":
        save_defaults(args[0], args[1], args[2:])
    elif command == "check-shared":
        check_shared_path(*args)
    elif command == "launcher-args":
        launcher_arguments(*args)
    else:
        raise ValueError(f"Unknown installer operation {command}")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(*sys.argv[1:]))
    except (OSError, ValueError) as error:
        sys.exit(str(error))
