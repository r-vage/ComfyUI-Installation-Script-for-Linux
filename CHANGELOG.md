# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [0.15.1] - 2026-12-12

### Fixed

- Both installers select PyAV 18.1.1, aiortc 1.16.0 and aioice 0.15.1 on Python 3.11 and newer for hardware video encoding, faster-whisper audio decoding and WebRTC. Python 3.10 uses PyAV 17.1.0, aiortc 1.15.0 and aioice 0.10.2. Step 13 repairs the media packages together using the user's requirements and honors package preservation.

## [0.15.0] - 2026-11-30

### Added

- Step 6 installs the optional local ComfyUI MCP server in `comfy_env` on Linux and Windows. It reuses compatible packages, respects pins and preserved packages, and checks imports, executable versions, the selected checkout and a local stdio handshake before writing client settings. Select `6` directly or enable `INSTALL_COMFY_MCP` for all-step runs.
- The optional `mcp-config` file selects AI clients, a server name, and a local ComfyUI address. It defaults to `http://127.0.0.1:8188`. Step 6 writes the selected JSON or TOML examples beside the run log. The README covers Claude Code and Desktop, Cursor, Codex and ChatGPT desktop, Cline in VSCodium, VS Code, Visual Studio, and the hosted ChatGPT connection.
- The compatibility audit checks the installed MCP server, its CLI, the MCP SDK, Pydantic, and AnyIO in the shared environment. Selecting `6,13` runs the audit after an MCP setup failure and returns a failing exit status. Windows records Unicode paths in the MCP transcript. The guide includes an unattended image-generation example using an API workflow export.

### Changed

- Former steps 6–12 are now 7–13. Configure launchers with step 12 and run the compatibility audit with step 13.
- The supplied package list leaves Pydantic unpinned. A Pydantic range a user adds to `config` applies to MCP installation along with the other package constraints.

## [0.14.1] - 2026-11-29

### Added

- Set `CREATE_LAUNCHER_FILES=false` for an alias-only installation. Step 11 still configures the launch and activation commands. The default is `true`, including for configurations from 0.14.0.

### Fixed

- Bash and Zsh profiles again show a readable, quoted alias with the frontend pin and ComfyUI arguments inline. Fish and PowerShell launch functions also run directly from the profile.
- Corrected the default frontend pin from `1.59.4` to `1.59.6`.

---

## [0.14.0] - 2026-11-29

### Added

- Both installers read the same `config` file for package requirements, platform-specific base paths, sharing, acceleration, and launcher settings. Each shared folder accepts a path relative to `BASE_PATH` or an absolute path. Windows also supports UNC targets.
- Each run writes a timestamped log with the selected steps, output, errors, and final status. The installer prints the path and falls back to the temporary directory when it cannot write a log beside the script.
- Step 12 tests imports for the packages on both sides of each remaining dependency conflict. The log shows the import, any error or timeout, and counts of passed, failed, and skipped distributions.

### Changed

- Easy is the default setup mode and still prompts for the launcher alias. Skip loads the configured choices and goes straight to step selection. Settings previously entered in Advanced mode can be edited in `config`, including library versions and launcher arguments.
- Steps 9 and 10 install and verify the requirements in `[packages]`. The same list constrains other installation steps and takes precedence over step 12's suggested package versions. An unsatisfied explicit pin fails the pinning step.
- Step 6 reads one repository URL per line from `custom-nodes.txt`, with `#` headings for categories. The default list uses the Eclipse, SmartModelLoader, and SmartLLM `_Nova` repositories and drops ComfyUI-Easy-Use.
- Updated the configured ComfyUI checkout to `0.46.0` and the frontend to `1.59.4`.

### Fixed

- Shared-folder setup checks for overlapping checkout and target paths before linking them.
- Step 12 distinguishes a failed `uv pip check` command from a completed check that found dependency conflicts.

**Changed files** — `config`, `custom-nodes.txt`, `install_comfy_env.sh`, `install_comfy_env_win.ps1`, `installer_support.py`, `tests/test_storage_config.py`, `tests/test_conflict_imports.py`, `README.md`, `CHANGELOG.md`, `pyproject.toml`

---

## [0.13.4] - 2026-09-22

### Added
- Included ComfyUI_SmartModelLoader and ComfyUI_SmartLLM in both installers' custom-node lists

### Changed
- Aligned shared Windows defaults with Linux: PyTorch 2.10.0/cu130, Transformers 5.3.0, ComfyUI 0.37.0, frontend 1.53.6, Nunchaku enabled, and launcher name comfy1
- Windows now attempts the latest official SageAttention source with matching side-by-side CUDA detection, scoped build settings, architecture verification, and retention of verified existing installations
- Windows SageAttention fallback and audit now distinguish legacy 1.0.6 from modern integrations, preserve dependencies, and remove failed fallback installations
- New Windows custom-node clones use lowercase directory names and preserve dots in repository names
- Removed Custom Scripts, rgthree, Find Perfect Resolution, DaSiWa Nodes, Ultimate SD Upscale, CorridorKey, and WanMoeKSampler from both installers' custom-node lists

### Fixed
- SageAttention source installs now bypass cached Git wheels and preserve dependencies so PyTorch upgrades trigger a fresh native build against the active environment
- Corrected invalid Python expressions in Windows SageAttention preflight and isolated optional probe failures from PowerShell 5.1 error handling
- Windows creates the base directory before entering it and resolves the selected pyenv interpreter before leaving that directory
- Windows checks native exit codes when selecting Python, creating the venv, fetching/checking out ComfyUI, and installing requirements

**Changed files:** `install_comfy_env.sh`, `install_comfy_env_win.ps1`, `README.md`, `CHANGELOG.md`, `pyproject.toml`

---

## [0.13.3] - 2026-09-06

### Fixed
- Reusing an existing launcher name now updates its Bash, Zsh, Fish, or PowerShell profile entry to the newly selected ComfyUI installation instead of leaving the old target in place

**Changed files:** `install_comfy_env.sh`, `install_comfy_env.ps1`, `README.md`, `CHANGELOG.md`, `pyproject.toml`

---


## [0.13.2] - 2026-09-06

### Changed
- Linux now refreshes and builds the latest official SageAttention source for every supported NVIDIA CUDA variant, including CUDA 12.8 and CUDA 13.0
- Preferred SageAttention 2 verification distinguishes the 1.x fallback and checks the GPU architecture API required by current custom-node integrations
- Failed Linux SageAttention refreshes retain a working installation when possible and otherwise install the no-compile 1.0.6 fallback, with a warning that v2-only integrations remain unavailable
- Linux SageAttention preflight prefers a matching side-by-side `/usr/local/cuda-<version>` toolkit and accurately reports when a verified existing build is retained
- Linux Step 8 can install matching versioned NVIDIA CUDA compiler and development-library packages when PyTorch's CUDA version changes, while preserving older toolkits and the global CUDA alternative
- SageAttention source builds isolate CUDA paths and compiler/linker flags from stale toolkit environment variables

**Changed files:** `install_comfy_env.sh`, `README.md`, `CHANGELOG.md`, `pyproject.toml`

---

## [0.13.1] - 2026-08-16

### Added
- Native Windows AMD ROCm 7.2.1 installation with official AMD SDK and PyTorch wheels, Windows 11 and Python 3.12 validation, preserved-environment detection, and a HIP GPU runtime probe

### Changed
- Windows Advanced configuration now offers AMD/ROCm alongside NVIDIA and CPU, while disabling NVIDIA-only Nunchaku and attention packages for AMD installations

**Changed files:** `install_comfy_env_win.ps1`, `README.md`, `CHANGELOG.md`, `pyproject.toml`

---

## [0.13.0] - 2026-08-16

### Added
- Easy, Advanced, and Skip configuration modes with context-aware `-` preservation and selective embedded-default saving
- NVIDIA, Linux ROCm, and CPU backend selection with validated PyTorch companion-package resolution
- Step 12 compatibility audit with `uv pip check`, conservative directional repair for known shared intersections, core runtime import probes, and explicit unresolved-conflict reporting
- Toolchain-gated SageAttention 2.2.0 builds with a verified 1.0.6 fallback

### Changed
- ComfyUI-Manager nodes under `custom_nodes/.disabled/` and legacy `*.disabled` directories are preserved, excluded from cloning, and skipped during dependency installation
- Flash Attention now installs only an exact official upstream Linux wheel, is force-replaced and import-tested, and is removed when unavailable or ABI-incompatible; Windows no longer uses community wheels or an automatic source build
- Package upgrade work uses package-scoped uv upgrades so ultralytics and GGUF updates preserve compatible Filelock, OpenCV, Packaging, AV, protobuf, inference, tokenizers, and related runtime stacks
- Compatibility repair prioritizes the managed runtime when legacy inference packages conflict with current inference-cli, Hugging Face, Pillow, Aiohttp, Click, or typing requirements
- Installation progress and selection now consistently cover 12 steps while preserving launcher behavior as step 11

### Fixed
- Prevented a Flash Attention wheel compiled for an older Torch ABI from remaining installed after a Torch upgrade and breaking Kornia and ComfyUI core imports
- Existing non-Git custom-node directories are reported as unmanaged instead of receiving a failing clone attempt
- Audit-only and other partial-run summaries report versions from the configured venv, mark untouched ComfyUI checkouts, and omit nonexistent launcher paths
- Step 9 keeps `nvidia-ml-py` below 13 because the installed inference packages require the 12.x API
- Windows step 9 now writes its managed constraint file before using it

**Changed files:** `install_comfy_env.sh`, `install_comfy_env_win.ps1`, `README.md`, `CHANGELOG.md`, `pyproject.toml`

---

## [0.12.2] - 2026-08-07

### Added
- Independent `PIN_FRONTEND_VERSION_IN_ALIAS` control for enabling or disabling launch-time frontend pinning in generated Bash, Zsh, Fish, and PowerShell profile aliases while keeping installation-time frontend management enabled

### Changed
- PyTorch configuration now separates the base `PYTORCH_VERSION` from `PYTORCH_WHEEL_VARIANT`; both installers derive the index URL and compatible TorchVision and TorchAudio versions from those settings
- Compatibility maps now cover stable PyTorch releases through `2.13.0` and reject unavailable version/channel combinations before installation; Torch `2.12+` correctly uses the forward-compatible final TorchAudio `2.11.0` release

### Fixed
- Linux and Windows installation and dependency constraints now enforce matching `torch 2.9.1+cu128`, `torchvision 0.24.1+cu128`, and `torchaudio 2.9.1+cu128` builds to prevent native-extension ABI errors

**Changed files:** `install_comfy_env.sh`, `install_comfy_env_win.ps1`, `README.md`, `CHANGELOG.md`, `pyproject.toml`

---

## [0.12.1] - 2026-08-06

### Fixed
- New ComfyUI checkout files missing from shared directories are merged without overwriting existing files before enabled checkout folders are removed and replaced by symlinks or junctions
- Previous incomplete sharing setups are repaired when their local folders still contain only pristine ComfyUI checkout files

**Changed files:** `install_comfy_env.sh`, `install_comfy_env_win.ps1`, `README.md`, `CHANGELOG.md`, `pyproject.toml`

---

## [0.12.0] - 2026-08-06

### Added
- Optional frontend management through `INSTALL_COMFYUI_FRONTEND` on Linux and Windows
- Independent sharing controls for `models`, `input`, `output`, `user`, and `custom_nodes`
- Actual shared/local directory state in the installation summary
- Configurable `COMFYUI_LAUNCH_ARGS`, applied to every generated alias and launcher
- Automatic default alias selection (`comfy`, `comfy1`, `comfy2`, ...) when the alias prompt is left empty
- New custom nodes: `comfyui-krea2edit`, `ComfyUI-Krea2T-Enhancer`, `ComfyUI-CorridorKey`, `ComfyUI_Fill-Nodes`, `ComfyUI-TiledDiffusion`, and `WhatDreamsCost-ComfyUI`

### Changed
- Default ComfyUI version: `0.23.0` → `0.28.0` (Linux + Windows)
- Default frontend version: `1.44.19` → `1.45.21` (Linux + Windows)
- Frontend management can be disabled without ComfyUI or custom-node requirements reinstalling `comfyui-frontend-package`
- Directory migration now copies populated local data only into an empty shared target and preserves both locations when they conflict
- Existing links are preserved with a warning when sharing is disabled
- `ComfyUI_PuLID_Flux_ll` now clones from the `r-vage` fork
- Custom-node documentation and repository links synchronized with the shared `custom_nodes` installation

### Removed
- Global `CREATE_SYMLINKS` switch, replaced by the five independent `SYMLINK_*` settings
- Standalone `ComfyUI-GGUF` and `ComfyUI-Florence2` clones, because Eclipse supplies them through its external-node integration

### Fixed
- Prevented populated local model, input, output, user, or custom-node directories from being silently removed during sharing setup
- Generated aliases and launchers no longer overwrite a custom frontend when frontend management is disabled
- Linux alias setup no longer exits early when a shell configuration contains no existing ComfyUI aliases

**Changed files:** `install_comfy_env.sh`, `install_comfy_env_win.ps1`, `README.md`, `CHANGELOG.md`, `pyproject.toml`

---

## [0.11.3] - 2026-06-03

### Added
- New **Audio & Media** clone category: `ComfyUI-MMAudio`, `ComfyUI-MelBandRoFormer`, `comfyui-audio-expo`
- New nodes: `ComfyUI-DaSiWa-Nodes`, `comfyui-find-perfect-resolution`, `Nvidia_RTX_Nodes_ComfyUI`, `comfyui-WhiteRabbit`, `ComfyUI-SCAIL-Pose`, `ComfyUI-YOLO`, `ComfyUI-VFI`, `ComfyUI-WanAnimatePreprocess`, `ComfyUI-LTXVideo`

### Removed
- Deprecated `ComfyUI_SmartLML` (superseded by Eclipse)
- `ComfyUI-nunchaku` conditional clone block
- `ComfyUI_IPAdapter_plus`, `Comfyui_TTP_Toolset`, `ComfyUI-VAE-Utils`, `was-node-suite-comfyui`, `comfy_mtb`, `ComfyUI-ReActor`

### Changed
- Updated fork URLs to upstream where applicable: `rgthree-comfy`, `ComfyUI-TeaCache`, `ComfyUI_Patches_ll`, `ComfyUI-Raffle`, `ComfyUI-Crystools-MonitorOnly`

**Changed files:** `install_comfy_env.sh`, `install_comfy_env_win.ps1`

---

## [0.11.2] - 2026-06-03

### Fixed
- Step selection now accepts comma-separated input (e.g. `5,11` or `1,5,6-8`) in addition to space-separated and ranges (Linux + Windows)

### Changed
- Default ComfyUI version: `0.19.3` → `0.23.0` (Linux + Windows)
- Default frontend version: `1.42.11` → `1.44.19` (Linux + Windows)

**Changed files:** `install_comfy_env.sh`, `install_comfy_env_win.ps1`

---

## [0.11.0] - 2026-04-30

### Added
- Shared `input/` folder across ComfyUI installations (`USER_INPUT_PATH`)
- Shared `user/` folder (settings, workflows, templates) across ComfyUI installations (`USER_USERDATA_PATH`)
  — cross-version safe: `comfy.settings.json` is merged against frontend defaults at runtime
- `pyproject.toml` with project metadata for ComfyUI Registry compatibility
- This `CHANGELOG.md`

### Changed
- Default ComfyUI version: `0.18.0` → `0.19.3`
- Default frontend version: `1.41.21` → `1.42.11` (Linux); `1.39.14` → `1.42.11` (Windows)

## [0.10.0] - 2026-04-03

### Added
- Step range selection (e.g. `6-10` or `1 5 6-8`) for partial re-runs

### Fixed
- Use full version (e.g. `0.18.2`) in ComfyUI folder name instead of major.minor only
- `UV_LINK_MODE=copy` exported at top of script to suppress hardlink warnings

### Changed
- README updates

## [0.9.0] - 2026-04-03

### Added
- Interactive prompts for ComfyUI version, frontend version, launcher alias
- Frontend version pinning to specific release
- Lowercase folder cloning
- Custom node list synchronization

## [0.8.0] - 2026-02-27

### Added
- PowerShell installation script for Windows (`install_comfy_env_win.ps1`)

### Fixed
- Suppress `git clone` stderr noise
- Use prebuilt flash-attn wheels instead of source compilation

## [0.7.0] - 2026-02-12

### Changed
- Centralized `BASE_PATH` configuration — single variable derives all paths
- Reorganized configuration summary output for better readability

## [0.6.0] - 2026-02-11

### Added
- `uv` package manager integration for faster pip operations
- Python 3.12 compatibility fixes

### Fixed
- `dnf5` compatibility for Fedora 43+
- Handle existing pyenv installations without re-prompting

## [0.5.0] - 2026-02-11

### Added
- Frontend version pinning support
- Symlink support for `custom_nodes/` (shared across installations)
- Documentation for multiple parallel ComfyUI installations

### Fixed
- Quoting and copy syntax for `custom_nodes` symlink
- Error handling for `custom_nodes` copy operations

## [0.4.0] - 2026-02-11

### Added
- ComfyUI version selection feature
- Version comparison logic with fallback for unresolvable versions

## [0.3.0] - 2026-02-09

### Changed
- Only clone `ComfyUI-nunchaku` when `INSTALL_NUNCHAKU=true`
- Moved nodes into correct category (video processing)

## [0.2.0] - 2026-02-09

### Changed
- README update

## [0.1.0] - 2026-02-09

### Added
- Initial release — Linux bash installer for isolated ComfyUI environments
- Pyenv + venv setup with PyTorch, transformers, numpy version pinning
- Symlinks for shared `models/` and `output/` folders
