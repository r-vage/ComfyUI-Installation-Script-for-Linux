"""Operations shared by the installers after Python is available."""

import argparse
import asyncio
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
from urllib.parse import urlsplit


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
                 "--python", sys.executable, *requirements], env=env, check=False,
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


def write_media_repairs(audit_file, constraints_file, output_file, *preserved):
    """Select the configured media stack for step 13, including source checkouts of ComfyUI."""
    media_names = {"av", "aiortc", "aioice"}
    selected = {}
    for line in Path(constraints_file).read_text(encoding="utf-8-sig").splitlines():
        name = re.split(r"[\s<>=!~;]", line, maxsplit=1)[0].lower()
        if name in media_names:
            selected.setdefault(name, []).append(line)

    requirements = [spec for specs in selected.values() for spec in specs]
    audit = Path(audit_file).read_text(encoding="utf-8-sig", errors="replace")
    conflict = re.search(r"\baiortc\b.*?requires.*?\b(?:av|aioice)\b", audit, re.IGNORECASE)
    if not conflict and verify_packages(requirements):
        requirements = []
    elif not selected and media_names.isdisjoint(preserved):
        # Older configs have no media entries. Install both sides of the reported conflict.
        if sys.version_info >= (3, 11):
            requirements = ["av==18.1.1", "aiortc==1.16.0", "aioice==0.15.1"]
        else:
            requirements = ["av==17.1.0", "aiortc==1.15.0", "aioice==0.10.2"]
    elif selected and "aiortc" not in selected and "aiortc" not in preserved:
        # Include an installed aiortc so uv can reconcile its PyAV and aioice dependencies.
        try:
            distribution("aiortc")
        except PackageNotFoundError:
            pass
        else:
            requirements.append("aiortc")
    Path(output_file).write_text("".join(f"{spec}\n" for spec in requirements), encoding="utf-8")


# These distributions share a namespace, expose a lazy API, or have an empty
# package initializer. Probe an import used by their callers.
MCP_IMPORTS = {
    "comfy-mcp": "comfy_mcp.server:main",
    "comfy-cli": "comfy_cli.__main__:main",
    "mcp": "mcp",
    "pydantic": "pydantic:BaseModel",
    "anyio": "anyio",
}

CONFLICT_IMPORTS = {
    **MCP_IMPORTS,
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
            encoding="utf-8", errors="replace", timeout=timeout, check=False,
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
    return check_package_imports(names, "Conflict imports")


def check_package_imports(names, heading):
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
    print(f"{heading} ({len(names)} distributions) - {passed} passed, {failed} failed, {skipped} skipped.", flush=True)
    return failed == 0


# 0.8.0 added COMFY_PROJECT, which anchors CLI calls to the chosen checkout.
COMFY_MCP_REQUIREMENTS = ("comfy-mcp>=0.8.0", "comfy-cli>=1.14.0")
MCP_CLIENT_DESTINATIONS = {
    "claude-code": ".mcp.json in the project where you run Claude Code",
    "claude-desktop": "Claude Desktop > Settings > Developer > Edit Config, then restart the app",
    "cursor": ".cursor/mcp.json in your project, or ~/.cursor/mcp.json for all projects",
    "codex": "~/.codex/config.toml for Codex CLI, the IDE extension and local ChatGPT desktop sessions",
    "cline": "Cline > MCP Servers > Configure > Configure MCP Servers (including in VSCodium)",
    "vscode": "~/.copilot/mcp-config.json for the VS Code Copilot agent (under COPILOT_HOME if set)",
    "vscode-editor": ".vscode/mcp.json for a VS Code editor-managed workspace configuration",
    "visual-studio": r".vs\mcp.json in the Visual Studio solution directory",
}


def read_mcp_settings(path, *, windows):
    settings = {"MCP_CLIENTS": "", "MCP_SERVER_NAME": "comfy-mcp", "COMFY_LOCAL_URL": ""}
    seen = set()
    try:
        lines = path.read_text(encoding="utf-8-sig").splitlines()
    except FileNotFoundError:
        lines = []
    for number, line in enumerate(lines, 1):
        if not line.strip() or line.lstrip().startswith("#"):
            continue
        key, sep, value = line.partition("=")
        key = key.strip().upper()
        if not sep or key not in settings:
            raise ValueError(f"{path}:{number}: expected MCP_CLIENTS, MCP_SERVER_NAME or COMFY_LOCAL_URL as KEY=value")
        if key in seen:
            raise ValueError(f"{path}:{number}: duplicate {key}")
        seen.add(key)
        settings[key] = value.strip()

    name = settings["MCP_SERVER_NAME"]
    if not re.fullmatch(r"[A-Za-z0-9_-]+", name):
        raise ValueError(f"{path}: use letters, digits, underscores or hyphens for MCP_SERVER_NAME")
    url = settings["COMFY_LOCAL_URL"]
    if url:
        try:
            address = urlsplit(url if "://" in url else f"http://{url}")
            if (address.scheme != "http" or not address.hostname or address.port == 0 or address.username is not None
                    or address.path not in ("", "/") or address.query or address.fragment
                    or "\\" in url or any(c.isspace() for c in url)):
                raise ValueError
        except ValueError:
            raise ValueError(f"{path}: COMFY_LOCAL_URL must be a ComfyUI address such as http://127.0.0.1:8188") from None

    choices = [choice.strip().lower() for choice in settings["MCP_CLIENTS"].split(",") if choice.strip()]
    if choices == ["all"]:
        clients = list(MCP_CLIENT_DESTINATIONS)
    else:
        clients = list(dict.fromkeys("codex" if choice == "chatgpt-desktop" else choice for choice in choices))
        for client in clients:
            if client not in MCP_CLIENT_DESTINATIONS:
                raise ValueError(f"{path}: unknown MCP_CLIENTS selection {client!r}. Use all by itself or "
                                 f"choose from {', '.join(MCP_CLIENT_DESTINATIONS)}, chatgpt-desktop")
    if not windows and "visual-studio" in clients:
        clients.remove("visual-studio")
        if "visual-studio" in choices:
            print("Visual Studio uses a Windows executable. Select visual-studio in the Windows installer.")
    return name, clients, url


def toml_string(value):
    # JSON basic strings also quote TOML paths. Keep non-BMP Unicode literal.
    return json.dumps(value, ensure_ascii=False).replace("\x7f", "\\u007f")


def write_mcp_client_files(run_log, clients, name, server):
    if not clients:
        return
    directory = run_log.with_name(f"{run_log.stem}-mcp")
    # Publish the set together. Each installer's log name is unique to its run.
    with tempfile.TemporaryDirectory(dir=run_log.parent) as temporary:
        draft = Path(temporary) / "clients"
        draft.mkdir()
        for client in clients:
            if client == "codex":
                table = f"mcp_servers.{name}"
                lines = [f"[{table}]", f"command = {toml_string(server['command'])}", "", f"[{table}.env]"]
                lines.extend(f"{key} = {toml_string(value)}" for key, value in server["env"].items())
                (draft / "codex.toml").write_text("\n".join(lines) + "\n", encoding="utf-8")
            else:
                entry = {"command": server["command"], "args": [], "env": server["env"]}
                if client in ("claude-code", "cursor", "vscode", "vscode-editor", "visual-studio"):
                    entry["type"] = "stdio"
                if client == "vscode":
                    entry["tools"] = ["*"]
                key = "servers" if client in ("vscode-editor", "visual-studio") else "mcpServers"
                doc = json.dumps({key: {name: entry}}, indent=2, ensure_ascii=False)
                (draft / f"{client}.json").write_text(doc + "\n", encoding="utf-8")
        draft.rename(directory)
    print(f"MCP client files: {directory}")
    print(f"Merge the {name!r} entry from your file into the app's configuration:")
    for client in clients:
        filename = "codex.toml" if client == "codex" else f"{client}.json"
        print(f"  {filename} -> {MCP_CLIENT_DESTINATIONS[client]}")


def venv_program(env_dir, name):
    if os.name == "nt":
        return env_dir / "Scripts" / f"{name}.exe"
    return env_dir / "bin" / name


def check_comfy_mcp(*, required=False):
    try:
        version("comfy-mcp")
    except PackageNotFoundError:
        if required:
            print(f"FAIL  The requested comfy-mcp distribution is missing from {sys.prefix}.", flush=True)
            return False
        print(f"Local ComfyUI MCP server check skipped (not installed in {sys.prefix}).")
        return True
    print(f"Checking local ComfyUI MCP server in {sys.prefix}", flush=True)
    versions_ok = verify_packages(COMFY_MCP_REQUIREMENTS)
    imports_ok = check_package_imports(MCP_IMPORTS, "MCP imports")
    if not versions_ok or not imports_ok:
        return False
    for name in ("comfy-mcp", "comfy"):
        subprocess.run([venv_program(Path(sys.prefix), name), "--version"],
                       stdin=subprocess.DEVNULL, check=True, timeout=30)
    return True


def verify_mcp_workspace(checkout, server_env):
    result = subprocess.run(
        [server_env["COMFY_BIN"], "--json", "--where", "local", "which"], cwd=checkout,
        env={**os.environ, **server_env, "PYTHONIOENCODING": "utf-8"}, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, encoding="utf-8", check=False, timeout=30,
    )
    if result.returncode:
        raise ValueError(f"comfy which failed for {checkout} (exit {result.returncode}): {result.stdout.strip()}")
    try:
        workspace = Path(json.loads(result.stdout)["data"]["workspace_path"])
    except (KeyError, TypeError, ValueError) as error:
        raise ValueError(f"comfy which did not report a workspace for {checkout}: {result.stdout.strip()}") from error
    if not workspace.is_absolute() or not workspace.is_dir() or not checkout.samefile(workspace):
        raise ValueError(f"comfy-cli selected {workspace}. Expected the ComfyUI checkout at {checkout}.")
    print(f"Verified comfy-cli workspace: {checkout}", flush=True)


async def initialize_mcp(server):
    # Import the client only after the installer has resolved and checked the SDK.
    from mcp import ClientSession, StdioServerParameters, stdio_client

    async with stdio_client(StdioServerParameters(**server)) as (reader, writer):
        async with ClientSession(reader, writer) as session:
            await session.initialize()
    print("MCP stdio handshake passed.", flush=True)


def install_mcp_packages(policy_args):
    parser = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    parser.add_argument("--preserve-file", type=Path)
    options, uv_args = parser.parse_known_args(policy_args)
    with tempfile.TemporaryDirectory() as temporary:
        if options.preserve_file:
            # uv's --excludes removes dependency edges. Keep them visible to the
            # resolver so a required preserved package cannot silently go missing.
            pins = []
            for package in options.preserve_file.read_text(encoding="utf-8-sig").splitlines():
                try:
                    installed_version = version(package)
                except PackageNotFoundError:
                    pins.append(f"{package}<0,>=0")
                    print(f"Preserving {package} as absent during MCP setup.", flush=True)
                else:
                    pins.append(f"{package}=={installed_version}")
                    print(f"Preserving {package} {installed_version} during MCP setup.", flush=True)
            constraints = Path(temporary) / "preserved.txt"
            constraints.write_text("\n".join(pins) + "\n", encoding="utf-8")
            uv_args.extend(["--constraint", str(constraints)])
        subprocess.run(["uv", "pip", "install", "--python", sys.executable, *uv_args, *COMFY_MCP_REQUIREMENTS],
                       check=True)


def install_comfy_mcp(checkout, settings_file, run_log, *policy_args):
    name, clients, url = read_mcp_settings(Path(settings_file), windows=os.name == "nt")
    checkout = Path(checkout).resolve()
    if not (checkout / "main.py").is_file():
        raise ValueError(f"Missing ComfyUI main.py in {checkout}. Check the configured checkout or run step 5.")
    comfy_env = Path(sys.prefix)
    try:
        installed = version("comfy-mcp")
    except PackageNotFoundError:
        print(f"Installing comfy-mcp in {comfy_env} with the configured package constraints.", flush=True)
    else:
        print(f"Found comfy-mcp {installed} in {comfy_env}. Checking the configured requirements.", flush=True)
    install_mcp_packages(policy_args)
    if not check_comfy_mcp(required=True):
        raise ValueError("The requested MCP installation failed its version or import checks.")
    server = {
        "command": str(venv_program(comfy_env, "comfy-mcp")),
        "env": {
            "COMFY_BIN": str(venv_program(comfy_env, "comfy")),
            "COMFY_PROJECT": str(checkout),
            "VIRTUAL_ENV": str(comfy_env),
        },
    }
    if url:
        server["env"]["COMFY_LOCAL_URL"] = url
    verify_mcp_workspace(checkout, server["env"])
    try:
        asyncio.run(asyncio.wait_for(initialize_mcp(server), timeout=60))
    except asyncio.TimeoutError:
        raise ValueError("MCP stdio initialization timed out after 60 seconds.") from None
    write_mcp_client_files(Path(run_log), clients, name, server)
    print("Local MCP server settings for your app (stdio):")
    print(json.dumps(server, indent=2, ensure_ascii=False))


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
    if command == "media-repairs":
        write_media_repairs(*args)
        return 0
    if command == "check-conflict-imports":
        return 0 if check_conflict_imports(*args) else 1
    if command == "install-comfy-mcp":
        install_comfy_mcp(*args)
        return 0
    if command == "check-comfy-mcp":
        return 0 if check_comfy_mcp(required="--required" in args) else 1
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
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        sys.exit(str(error))
