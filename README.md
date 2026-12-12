# ComfyUI Installation Script for Linux & Windows

The **Linux** and **Windows** installers set up a Python environment, ComfyUI, and custom nodes. Both use the same editable settings and node list, record each run, and offer a dependency and import audit in step 13.

**Version 0.15.1** installs PyAV 18.1.1, aiortc 1.16.0 and aioice 0.15.1 on Python 3.11 and newer. Both installers use the media versions you select in `config` for installations and step 13 repairs.

## 🌟 Features

- **Automated Environment Setup**: Installs pyenv, Python, and creates an isolated virtual environment
- **Interactive Prompts**: Easy reviews the checkout, frontend, launcher, and sharing choices. Skip loads them from `config`
- **Version Control**: Pin specific versions of ComfyUI, PyTorch, NumPy, Transformers, and other critical packages
- **Optional Frontend Pinning**: Pin a frontend per launcher or preserve a custom/existing frontend package
- **GPU Acceleration**: Supports CUDA 13.0, CUDA 12.8, CUDA 12.6, Linux ROCm 7.1, native Windows ROCm 7.2.1, and CPU-only installations
- **Performance Optimization**: Verifies exact Flash Attention wheels; attempts the latest SageAttention source with a matching CUDA toolchain and preserves verified installations when a rebuild fails
- **Custom Node Collection**: Clones repositories from the categorized `custom-nodes.txt` list
- **Lowercase Cloning**: Clones custom nodes with lowercase directory names to match ComfyUI-Manager convention
- **Selective Installation**: Choose which components to install via interactive menu
- **Smart Dependency Management**: Uses editable package constraints during installation and verifies explicit pins
- **Per-Directory Sharing**: Independently centralize models, input, output, user data, and custom_nodes
- **Multi-Install Support**: Run multiple ComfyUI versions side-by-side with per-version aliases and launchers
- **Shell Integration**: Adds user-chosen aliases (e.g., `comfy2`, `comfy3`) and retargets a selected name when it already exists
- **Automatic Alias Naming**: Enter accepts an available name based on the configured alias
- **Multiple Shell Support**: Auto-detects and configures bash, zsh, and fish shells
- **Launch Arguments**: Append configurable flags to every generated alias and launcher

## 📋 Prerequisites

### Linux
- **Operating System**: Linux (Ubuntu, Debian, Fedora, Arch, openSUSE, etc.)
- **Permissions**: Sudo access for installing system dependencies
- **Disk Space**: ~10-20GB for full installation (varies with custom nodes)
- **GPU** (optional): NVIDIA GPU with CUDA support or an AMD GPU supported by the configured ROCm release
- **Git**: For cloning repositories

### Windows
- **Operating System**: Windows 10 or Windows 11
- **PowerShell**: Version 5.1+ (included with Windows 10/11) or PowerShell 7+
- **Disk Space**: ~10-20GB for full installation
- **GPU** (optional): NVIDIA GPU with CUDA support, or an AMD GPU/APU in AMD's Windows ROCm support matrix
- **AMD ROCm**: Windows 11, Python 3.12, and AMD Software: PyTorch on Windows Edition driver 26.2.2 are required for ROCm 7.2.1
- **Git**: Git for Windows installed and in PATH ([download](https://git-scm.com/download/win))
- **Visual Studio Build Tools, ninja, and a matching CUDA toolkit** (optional): Required for attempting a SageAttention source build; SageAttention 1.0.6 is the fallback when it can be import-verified

## 🚀 Quick Start

Clone the repository so the settings files and `installer_support.py` sit beside the installer. Set `BASE_PATH` for your operating system in `config`. For step 6, review the optional AI client choices in `mcp-config`. For step 7, choose the repositories in `custom-nodes.txt`. [Installer settings](config) · [MCP settings](mcp-config) · [Custom-node list](custom-nodes.txt)

### Linux

```bash
# Clone the repository
git clone https://github.com/r-vage/ComfyUI-Installation-Script-for-Linux.git
cd ComfyUI-Installation-Script-for-Linux

# Make executable
chmod +x install_comfy_env.sh

# Run the script
./install_comfy_env.sh
```

### Windows

```powershell
# Clone the repository
git clone https://github.com/r-vage/ComfyUI-Installation-Script-for-Linux.git
cd ComfyUI-Installation-Script-for-Linux

# Allow script execution (if not already enabled)
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser

# Run the script
.\install_comfy_env_win.ps1
```

> Windows uses junctions for local shared folders and directory symbolic links for UNC network shares.

The script will display your configuration and prompt you to select which installation steps to run.

## ⚙️ Configuration

Open [config](config) next to the installers. Both scripts read it even when started from another directory. Put shared settings in `[settings]` and platform-specific values in `[linux]` or `[windows]`. A platform entry takes precedence over the same key in `[settings]`. Use UTF-8, plain `true` or `false`, and put `#` comments on their own lines.

If you customized a 0.13.x installer, copy your settings into `config` and your extra repository URLs into `custom-nodes.txt`. Both Easy and Skip read these files.

### Installation and shared folder paths

Set `BASE_PATH` to an absolute Linux path or a Windows drive or UNC path in the section for your operating system. Each base has one `comfy_env`. Versioned ComfyUI checkouts under that base share the Python packages in it. Launchers and the five default shared folders also live under the base.

```text
[linux]
BASE_PATH=/mnt/data/AI
USER_MODELS_PATH=/mnt/large disk/models
USER_USERDATA_PATH=BASE_PATH/user

[windows]
BASE_PATH=D:\AI
USER_MODELS_PATH=E:\Comfy Models
USER_USERDATA_PATH=BASE_PATH\user
```

Set `USE_CUSTOM_SHARED_PATHS=true` to use the five `USER_*_PATH` fields. A blank field uses the usual folder, a relative value such as `storage/models` is joined to `BASE_PATH`, and an absolute path selects that exact location. `BASE_PATH/models` and `BASE_PATH\models` are explicit base-relative forms for Linux and Windows respectively. Enter paths literally. Spaces and matching outer quotes are supported. A Windows UNC target such as `\\nas\ai\models` uses a directory symbolic link and needs permission to create one. Local Windows targets use junctions. Set `USE_CUSTOM_SHARED_PATHS=false` to use the default subfolders for all five.

| Checkout folder | Sharing switch | Optional path | Default under `BASE_PATH` |
| --- | --- | --- | --- |
| Models | `SYMLINK_MODELS` | `USER_MODELS_PATH` | `models` |
| Input | `SYMLINK_INPUT` | `USER_INPUT_PATH` | `input` |
| Output | `SYMLINK_OUTPUT` | `USER_OUTPUT_PATH` | `output` |
| User settings and workflows | `SYMLINK_USER` | `USER_USERDATA_PATH` | `user` |
| Custom nodes | `SYMLINK_CUSTOM_NODES` | `USER_CUSTOM_NODES_PATH` | `custom_nodes` |

Each sharing switch is independent. Step 5 creates the target directory and links the checkout folder when enabled. Turning a switch off uses a local folder on a new checkout and preserves an existing link on a rerun. If an existing local folder and the target both contain user data, the installer reports both paths for manual merging.

### Python and PyTorch

Configure `PYTHON_VERSION`, `PYTORCH_VERSION` and `PYTORCH_WHEEL_VARIANT` in `config`. TorchVision, TorchAudio and the wheel source follow the selected PyTorch version and backend. `MANAGE_PYTHON=false` skips environment creation. `MANAGE_PYTORCH=false` preserves the installed stack. The configured Python range is 3.10 through 3.14. Optional acceleration libraries also need a compatible wheel for that Python version.

The installers accept these version and channel combinations for PyTorch 2.9.1 and later.

| PyTorch | TorchVision | TorchAudio | Linux variants | Windows variants |
| --- | --- | --- | --- | --- |
| `2.9.1` | `0.24.1` | `2.9.1` | `cu126`, `cu128`, `cu130`, `cpu` | `cu126`, `cu128`, `cu130`, `rocm7.2.1`, `cpu` |
| `2.10.0` | `0.25.0` | `2.10.0` | `cu126`, `cu128`, `cu130`, `rocm7.1`, `cpu` | `cu126`, `cu128`, `cu130`, `cpu` |
| `2.11.0` | `0.26.0` | `2.11.0` | `cu126`, `cu128`, `cu130`, `rocm7.1`, `cpu` | `cu126`, `cu128`, `cu130`, `cpu` |
| `2.12.0` | `0.27.0` | `2.11.0` | `cu126`, `cu130`, `rocm7.1`, `cpu` | `cu126`, `cu130`, `cpu` |
| `2.12.1` | `0.27.1` | `2.11.0` | `cu126`, `cu130`, `rocm7.1`, `cpu` | `cu126`, `cu130`, `cpu` |
| `2.13.0` | `0.28.0` | `2.11.0` | `cu126`, `cu130`, `rocm7.1`, `cpu` | `cu126`, `cu130`, `cpu` |

The installers select TorchAudio `2.11.0` for the PyTorch 2.11–2.13 entries above. They validate the version and channel before installation. PyTorch `2.11.0` is the last entry that accepts `cu128`.

**Available wheel channels**:

Linux ROCm uses the PyTorch wheel index. Native Windows ROCm uses AMD's official SDK and framework wheels from `repo.radeon.com`, which the PowerShell installer resolves separately from the NVIDIA/CPU indexes.

- **CUDA 13.0**: `cu130` (default)
- **CUDA 12.8**: `cu128`
- **CUDA 12.6**: `cu126`
- **ROCm 7.1**: `rocm7.1` (AMD GPUs on Linux)
- **ROCm 7.2.1**: `rocm7.2.1` (supported AMD GPUs/APUs on Windows 11)
- **CPU only**: `cpu` (no GPU)

For NVIDIA set `PYTORCH_WHEEL_VARIANT=cu130`. Linux AMD can use `PYTORCH_WHEEL_VARIANT=rocm7.1`. For native Windows AMD set `PYTORCH_VERSION=2.9.1` and `PYTORCH_WHEEL_VARIANT=rocm7.2.1` in `[windows]`.

The Windows installer validates Windows 11 and Python 3.12, installs the [official AMD ROCm 7.2.1 SDK and PyTorch wheels](https://rocm.docs.amd.com/projects/radeon-ryzen/en/latest/docs/install/installrad/windows/install-pytorch.html), disables NVIDIA-only Nunchaku and attention packages, and verifies a real HIP tensor operation. Install [AMD driver 26.2.2](https://www.amd.com/en/resources/support-articles/release-notes/RN-AMDGPU-WINDOWS-PYTORCH-7-2-1.html) first and confirm the GPU or APU appears in AMD's [Radeon](https://rocm.docs.amd.com/projects/radeon-ryzen/en/latest/docs/compatibility/compatibilityrad/windows/windows_compatibility.html) or [Ryzen](https://rocm.docs.amd.com/projects/radeon-ryzen/en/latest/docs/compatibility/compatibilityryz/windows/windows_compatibility.html) support matrix.

For a CPU installation set `PYTORCH_WHEEL_VARIANT=cpu`.

### Package versions

Edit `[packages]` in `config` to change a library version for either installer. Enter one named requirement per line. Exact versions, ranges and environment markers are supported. Use `package-name=-` to preserve a package, including its absence. PyAV uses the package name `av`. On Python 3.11 and newer, PyAV 18.1.1 supports DaSiWa hardware encoding and faster-whisper 1.2.1 audio decoding. The WebRTC defaults are aiortc 1.16.0 and aioice 0.15.1. Python 3.10 uses PyAV 17.1.0, aiortc 1.15.0 and aioice 0.10.2. Edit the entries for your Python version to override these defaults, or replace all entries for that package with a preservation entry such as `av=-`.

```text
[packages]
av==18.1.1 ; python_version >= '3.11'
aiortc==1.16.0 ; python_version >= '3.11'
aioice==0.15.1 ; python_version >= '3.11'
numpy==2.3.0
transformers==5.3.0
pillow>=11,<12
```

Core, custom-node and performance installs use the same constraints. Steps 10 and 11 also install missing listed packages, including on a fresh install. Step 10 looks for upgrades within the configured bounds. Step 11 enforces the list and the managed PyTorch stack. If the pins cannot be installed or verified, the step fails and logs the reason. Incompatible optional node requirements in step 8 produce a warning naming the node. The PyTorch stack, Nunchaku and the frontend use their dedicated settings.

### Easy and Skip

Press Enter for **Easy**. Review the hardware backend, ComfyUI and frontend settings, the launcher alias and arguments, Nunchaku, and the five sharing switches. Linux also offers matching CUDA toolkit installation. Enter accepts the displayed value. At the alias prompt, Easy suggests an available name based on `DEFAULT_ALIAS`. Enter an existing alias explicitly to retarget it in step 12. A `-` at a configuration prompt preserves that setting for this run. Easy can save eligible answers from the selected steps back to `config` after a successful run.

**Skip** loads the configured alias and all settings and opens the same numbered step selector. Both modes show the resolved locations before installation.

### Run logs

The installer prints the log path at startup. Look for `logs/install-linux-*.log` or `logs/install-windows-*.log` beside the script. If that directory cannot be written, the installer uses the system temporary directory. The log records the configuration, selected steps, output and errors. The `Run` summary near the end reports completion, warnings, cancellation, or the stage that failed.

**Include step 13 to see unresolved conflicts.** Steps 10 and 11 verify the configured pins. Step 13 checks the whole environment and logs the remaining dependency conflicts and their import results. [Reading the audit results](#custom-node-dependencies-conflict)

### Launch aliases and frontend pinning

For an alias-only setup, update or add these entries under the existing `[settings]` section of `config`.

```ini
DEFAULT_ALIAS=comfy1
DEFAULT_FRONTEND_VERSION=1.59.6
INSTALL_COMFYUI_FRONTEND=true
PIN_FRONTEND_VERSION_IN_ALIAS=true
CREATE_LAUNCHER_FILES=false
```

With these settings, step 12 writes `comfy1` to the shell profile and adds `envact` if needed. Launching `comfy1` activates the environment, applies the configured frontend pin when both frontend switches are enabled, then starts ComfyUI. Running `envact` activates the environment on its own.

The default is `CREATE_LAUNCHER_FILES=true`, including when the key is absent. Step 12 then also writes `start_<alias>.sh` on Linux. On Windows it writes `<alias>.ps1` and `<alias>.bat` and creates `envact.bat` if needed. Switching to alias-only mode preserves any previously generated files with their earlier settings.

### Optional features

On Linux, `INSTALL_MATCHING_CUDA_TOOLKIT` controls installation of the optional CUDA build tools.

`INSTALL_NUNCHAKU` controls only step 3's Nunchaku Python/CUDA acceleration library. The installers pin stable [Nunchaku `1.2.1`](https://github.com/nunchaku-ai/nunchaku/releases/tag/v1.2.1), derive its `cu12.8` or `cu13.0` wheel tag from the PyTorch channel, validate OS/Python/PyTorch/CUDA support, and install only the official GitHub wheel. They never fall back to the unrelated PyPI package and never clone or install the `ComfyUI-Nunchaku` custom node. ROCm and CPU configurations mark step 3 unavailable; explicitly selecting it prints a clear warning and leaves it disabled.

Step 9 treats compiled attention extensions as ABI-specific. Linux installs Flash Attention only when the exact official upstream wheel URL exists for the configured Python, Torch, and CUDA-12 stack, forces replacement of an older same-version wheel, and verifies both Flash Attention and Kornia imports. Windows removes Flash Attention because upstream does not publish a matching official Windows wheel. When Flash Attention is unavailable or broken, it is removed so ComfyUI can use PyTorch attention instead of failing during Kornia import.

On Linux, the latest SageAttention source is refreshed from the [official upstream `main` branch](https://github.com/thu-ml/SageAttention) and built only after the installer verifies a matching Torch/CUDA toolkit, `nvcc`, compiler, Ninja, supported GPU architecture, temporary disk space, and memory. This applies to every supported NVIDIA CUDA variant, including `cu128` and `cu130`; SageAttention is not restricted to CUDA 13. When the selected PyTorch CUDA version changes, Step 9 automatically installs NVIDIA's matching versioned `cuda-compiler-X-Y` and `cuda-libraries-dev-X-Y` packages and prefers their side-by-side path, such as `/usr/local/cuda-13.0`, without uninstalling older toolkits or changing the system-wide `/usr/local/cuda` alternative. System package installation runs through `sudo`, so the user can enter a password directly in the console when required. This requires the NVIDIA CUDA package repository to already be configured and can be disabled in `config`. The installer also isolates the source build from stale CUDA environment variables. PyTorch wheels continue to supply their own CUDA runtime and cuDNN libraries. A failed refresh retains an already-working SageAttention installation; if no usable installation remains after a failed toolkit check, compilation, or v2 smoke test, the installer uses the no-compile SageAttention 1.0.6 fallback. That fallback does not satisfy integrations such as the MiniMax H3 patch that explicitly require SageAttention 2. Windows follows the same source-refresh, verification, retention, and fallback policy, with platform-specific toolchain detection and best-effort native compilation (see the Windows troubleshooting section below).

Both installers bypass uv's cache for SageAttention source builds and disable dependency changes during the build. Git wheel caches identify the source commit, which can stay the same after a PyTorch upgrade; refreshing the source and reinstalling alone can reuse an incompatible native extension. After changing PyTorch, rerun steps `9,13` to rebuild and verify the attention libraries. A real source compilation can take several minutes.

ComfyUI-Manager-disabled nodes are preserved. Step 7 recognizes repositories moved into `custom_nodes/.disabled/<node>` and does not clone a second active copy. Step 8 never installs requirements from that quarantine folder or from legacy top-level `<node>.disabled` directories.

## 📦 What Gets Installed

### Installation Steps

The installer offers 13 steps. If you saved a selection from v0.14.1, increase each number from 6 through 12 by one.

1. **Python Environment** - pyenv, Python version, virtual environment
2. **PyTorch** - compatible PyTorch, TorchVision, and TorchAudio stack for NVIDIA CUDA, Linux or Windows ROCm, or CPU
3. **Nunchaku** - stable acceleration library only (optional, supported NVIDIA combinations only)
4. **Face Recognition** - facexlib, insightface, onnxruntime-gpu, facenet_pytorch
5. **ComfyUI Core** - ComfyUI base installation and requirements
6. **Local ComfyUI MCP server** - Install Comfy-Org’s `comfy-mcp` and its CLI in `comfy_env` for use with an MCP-compatible app
7. **Custom Nodes** - Clone the repositories listed in `custom-nodes.txt`
8. **Custom Node Dependencies** - Install requirements for active custom nodes; Manager-disabled and legacy `.disabled` nodes are skipped
9. **Performance Libraries** - llama-cpp-python, verified official Flash Attention wheels, and a verified latest-source SageAttention build with a no-compile fallback
10. **Upgrade/Pin Packages** - Upgrade selected direct packages without broadly upgrading already-compatible transitive runtime dependencies
11. **Enforce Versions** - Install and verify the managed PyTorch stack, frontend, and configured package list
12. **Launchers and shell aliases** - Add the chosen launch command and `envact` to the shell profile and optionally create launcher files under `BASE_PATH`
13. **Compatibility Audit/Repair** - Check shared dependencies, apply curated repairs, and test core imports, conflicting packages, and an installed MCP server

### Optional local MCP server

For an existing installation, choose **Skip** and enter **6**. This works even with the default `INSTALL_COMFY_MCP=false`. Set it to `true` in `config` to include MCP whenever you select `a` for all steps. On a fresh install the step runs after ComfyUI core.

Step 6 installs `comfy-mcp>=0.8.0` and `comfy-cli>=1.14.0` in `BASE_PATH/comfy_env` using your `[packages]` constraints. Reruns reuse compatible installations. Before writing client files, the installer checks imports and executable versions, verifies that `comfy --json --where local which` resolves to your selected checkout, and opens a test MCP connection over standard input and output (stdio). ComfyUI can be stopped during setup. Your AI app starts its own MCP process when you connect. [Comfy-Org’s setup guide](https://github.com/Comfy-Org/comfy-mcp#configure-your-ai-client)

Leave Pydantic out of `[packages]` to let the resolver install a compatible version for ComfyUI and MCP. If you add a pin, step 6 respects it. For example, the MCP SDK 2.3.0 requires `pydantic>=2.12.0`. An explicit `pydantic=-` preserves the installed version or its absence. If that prevents resolution, step 6 logs the error. Selecting `6,13` lets the audit finish and returns a failing exit status for the requested setup. [MCP SDK package metadata](https://pypi.org/pypi/mcp/2.3.0/json)

Step 13 checks the server and CLI versions and tests imports for both, the MCP SDK, Pydantic, and AnyIO. When you select step 6 in the same run, a missing or broken MCP installation fails the run. During an audit-only run, a missing server is reported as skipped and a broken installation produces a warning.

#### Connect your AI app

1. Edit `mcp-config` beside the installers. The supplied `MCP_CLIENTS=all` generates examples for every supported local client on your platform. You can choose a comma-separated list. This example selects Codex and Cursor and uses ComfyUI’s standard local address.

   ```text
   MCP_CLIENTS=codex,cursor
   MCP_SERVER_NAME=comfy-mcp
   COMFY_LOCAL_URL=http://127.0.0.1:8188
   ```

   If you launch ComfyUI with `--port 8190`, set `COMFY_LOCAL_URL=http://127.0.0.1:8190`. Clear the value to let `comfy-cli` choose the local address. For two checkouts running at once, give each launcher its own port and each client entry its matching URL and a distinct `MCP_SERVER_NAME`. [ComfyUI address settings](https://github.com/Comfy-Org/comfy-mcp#targeting-a-non-default-comfyui-address)

2. Run step **6**. The log prints the absolute server command, the CLI path (`COMFY_BIN`), the checkout (`COMFY_PROJECT`), and `VIRTUAL_ENV`. It also lists the generated files in a sibling folder named after the log, ending in `-mcp`. Each run gets its own folder. A blank `MCP_CLIENTS` or a missing `mcp-config` gives you just the connection block in the log.
3. Open the destination for your app below. For a new configuration, copy the file there under the destination name. For an existing configuration, merge just your named server entry or TOML tables. Use paths for the machine where the client launches the server. [MCP client settings](mcp-config)

| App and selection | Where to use the generated file | How to check |
| --- | --- | --- |
| Claude Code · `claude-code` | Merge `claude-code.json` into `.mcp.json` at the root of the project where you run Claude. | Open Claude Code in that project, approve the server, and run `/mcp`. [Claude Code](https://code.claude.com/docs/en/mcp) |
| Claude Desktop · `claude-desktop` | Open **Settings → Developer → Edit Config**. Merge `claude-desktop.json` into `claude_desktop_config.json`, then fully quit and reopen Claude. | Look for your server in the tools menu. [Claude Desktop](https://modelcontextprotocol.io/docs/develop/connect-local-servers) |
| Cursor · `cursor` | Merge `cursor.json` into `.cursor/mcp.json` in the project or `~/.cursor/mcp.json` for all local projects. | Check that the server is enabled in Cursor’s MCP settings. [Cursor](https://cursor.com/docs/mcp) |
| Codex CLI / IDE · `codex`, or local ChatGPT desktop · `chatgpt-desktop` | Both selections generate `codex.toml`. Merge its tables once into `~/.codex/config.toml` on the same host. ChatGPT desktop also offers **Settings → MCP servers**. | Open a local session and type `/mcp`. In a terminal, `codex mcp get comfy-mcp` shows the saved entry. [OpenAI](https://learn.chatgpt.com/docs/extend/mcp) |
| Cline in VSCodium or VS Code · `cline` | In Cline, open **MCP Servers → Configure → Configure MCP Servers**. Merge `cline.json` into the file it opens. | Check the connection in Cline’s MCP Servers panel. [Cline guide](https://docs.cline.bot/mcp/mcp-overview) · [Cline on Open VSX](https://open-vsx.org/extension/saoudrizwan/claude-dev) |
| VS Code with GitHub Copilot · `vscode` | Merge `vscode.json` into `~/.copilot/mcp-config.json` (under `COPILOT_HOME` if set). For an editor-managed `.vscode/mcp.json`, select `vscode-editor` and use `vscode-editor.json`. | In the intended Copilot session, open **Chat: Open Customizations → MCP Servers**. [VS Code configuration reference](https://code.visualstudio.com/docs/agents/reference/mcp-configuration) |
| Visual Studio on Windows · `visual-studio` | Merge `visual-studio.json` into `.vs\mcp.json` in your solution directory. | Enable the server’s tools in GitHub Copilot Chat. [Visual Studio](https://learn.microsoft.com/en-us/visualstudio/ide/mcp-servers) |

**Using the VSCodium terminal?** Choose the client you run there, such as `codex` or `claude-code`. Choose `cline` when you want the tools in Cline’s sidebar. To check the connection, start ComfyUI with your usual launcher and ask the client to call `server_info` and report the checkout, Python environment, and server address. [Comfy-Org’s connection check](https://github.com/Comfy-Org/comfy-mcp#targeting-a-non-default-comfyui-address)

**ChatGPT in a browser** can reach this local server through OpenAI’s Secure MCP Tunnel. This requires an eligible workspace, a tunnel ID, and a runtime API key. On the ComfyUI machine, use the tunnel client’s `sample_mcp_stdio_local` profile. Set its MCP command to the absolute `comfy-mcp` executable printed by step 6 and supply the printed environment values to that process. Use the tunnel client’s own credential settings for its key. Check the profile with `tunnel-client doctor --profile local-stdio --explain`, then start it with `tunnel-client run --profile local-stdio`. [Secure MCP Tunnel setup](https://developers.openai.com/api/docs/guides/secure-mcp-tunnels)

In ChatGPT, open **Plugins → Add custom MCP server → Connection → Tunnel**, select the same tunnel and review the discovered tools. If you already host an HTTPS MCP endpoint, the same dialog accepts its URL. `COMFY_LOCAL_URL` is the address of ComfyUI’s own API. [ChatGPT web setup](https://help.openai.com/en/articles/12584461-connecting-custom-mcp-servers-in-chatgpt)

#### Generate your first image with a saved workflow

1. Start the intended ComfyUI checkout with its launcher. Open a working text-to-image workflow and check its prompt and save destination.
2. For unattended generation, choose a workflow that can reach its save node without manual input. For example, in a copy of `IGEN_ONE_MS_Nova.json`, use the text prompt branch, set **Smart Folder** to a batch of one and enable **Auto confirm** in **Image Selector**. In **Wildcard Processor → Fixed**, enter your prompt in **Result**. Keep the **Save Images** node’s folder and filename settings.
3. Use **Export (API)** to save a separate file such as `first-image-api.json`. The frontend resolves Eclipse Nova’s custom routing nodes during export. Its selector can reset on serialization, so check the **Image Selector** node’s `inputs.configuration` in the API copy and set its `auto_confirm` field to `true` for the unattended run. Keep the editable workflow JSON for reopening the canvas.
4. Close the browser tab and leave ComfyUI running. Give the AI app the absolute path to the API export on the machine running MCP. For example, ask it to “Call `run_workflow` with this file and `wait=false`. Use the returned prompt ID to check `job` until it finishes, then show me the final PNG from the save node.” Look for the returned filename and subfolder in the checkout’s output directory or the configured shared output folder. [ComfyUI MCP workflow tools](https://github.com/Comfy-Org/comfy-mcp#tools)

### Custom Nodes Included

#### Core Extensions
- [ComfyUI-Manager](https://github.com/Comfy-Org/ComfyUI-Manager) - Node manager
- [ComfyUI_Eclipse_Nova](https://github.com/r-vage/ComfyUI_Eclipse_Nova) - Extended toolkit with Smart LM subsystem
- [ComfyUI_SmartModelLoader_Nova](https://github.com/r-vage/ComfyUI_SmartModelLoader_Nova) - Model loading, conditioning, and sampling workflows
- [ComfyUI_SmartLLM_Nova](https://github.com/r-vage/ComfyUI_SmartLLM_Nova) - Language and vision models, tagging, and detection

> `ComfyUI-GGUF` and `ComfyUI-Florence2` are supplied through Eclipse's external-node integration and are not cloned separately.

#### UI & Workflow Tools
- [ComfyUI-Crystools-MonitorOnly](https://github.com/BobRandomNumber/ComfyUI-Crystools-MonitorOnly) - System resource monitoring
- [ComfyUI_essentials](https://github.com/cubiq/ComfyUI_essentials) - Essential utilities
- [ComfyUI_essentials_mb](https://github.com/MinorBoy/ComfyUI_essentials_mb) - Additional essentials
- [cg-image-filter](https://github.com/chrisgoringe/cg-image-filter) - Image filter/selector
- [WhatDreamsCost-ComfyUI](https://github.com/WhatDreamsCost/WhatDreamsCost-ComfyUI) - Free workflow and media-generation utilities
- [Nvidia_RTX_Nodes_ComfyUI](https://github.com/Comfy-Org/Nvidia_RTX_Nodes_ComfyUI) - NVIDIA RTX optimization nodes

#### Model Support & Optimization
- [ComfyUI-TeaCache](https://github.com/welltop-cn/ComfyUI-TeaCache) - Cache-based inference acceleration
- [ComfyUI_Patches_ll](https://github.com/lldacing/ComfyUI_Patches_ll) - Performance patches

#### Sampling & Scheduling
- [RES4LYF](https://github.com/r-vage/RES4LYF) - Advanced samplers, schedulers, and noise types (fork)
- [sd-dynamic-thresholding](https://github.com/mcmonkeyprojects/sd-dynamic-thresholding) - Dynamic CFG thresholding
- [SeedVarianceEnhancer](https://github.com/ChangeTheConstants/SeedVarianceEnhancer) - Adds diversity to Z-Image Turbo outputs
- [ComfyUI-DyPE](https://github.com/wildminder/ComfyUI-DyPE) - Artifact-free 4K+ image generation
- [comfyui-WhiteRabbit](https://github.com/Artificial-Sweetener/comfyui-WhiteRabbit) - White Rabbit nodes

#### ControlNet & Advanced Control
- [ComfyUI-Advanced-ControlNet](https://github.com/Kosinkadink/ComfyUI-Advanced-ControlNet) - Advanced ControlNet features
- [comfyui_controlnet_aux](https://github.com/Fannovel16/comfyui_controlnet_aux) - ControlNet preprocessors

#### Image Processing & Effects
- [ComfyUI-Impact-Pack](https://github.com/ltdrdata/ComfyUI-Impact-Pack) - Image enhancement suite
- [ComfyUI-Impact-Subpack](https://github.com/ltdrdata/ComfyUI-Impact-Subpack) - Impact Pack extensions
- [ComfyUI_LayerStyle](https://github.com/chflame163/ComfyUI_LayerStyle) - Layer effects
- [ComfyUI_LayerStyle_Advance](https://github.com/chflame163/ComfyUI_LayerStyle_Advance) - Advanced layer effects
- [ComfyUI-Detail-Daemon](https://github.com/Jonseed/ComfyUI-Detail-Daemon) - Detail enhancement
- [ComfyUI-KJNodes](https://github.com/kijai/ComfyUI-KJNodes) - Various utilities
- [ComfyUI_Fill-Nodes](https://github.com/filliptm/ComfyUI_Fill-Nodes) - Image, video, audio, file, and workflow utilities
- [ComfyUI-TiledDiffusion](https://github.com/shiimizu/ComfyUI-TiledDiffusion) - Tiled diffusion and VAE processing for large images

#### Specialized Models
- [ComfyUI_PuLID_Flux_ll](https://github.com/r-vage/ComfyUI_PuLID_Flux_ll) - Face ID for Flux (project fork)
- [ComfyUI-SUPIR](https://github.com/kijai/ComfyUI-SUPIR) - Super resolution
- [ComfyUI_BiRefNet_ll](https://github.com/lldacing/ComfyUI_BiRefNet_ll) - Background removal
- [comfyui-krea2edit](https://github.com/lbouaraba/comfyui-krea2edit) - Instruction-based Krea 2 image editing
- [ComfyUI-Krea2T-Enhancer](https://github.com/capitan01R/ComfyUI-Krea2T-Enhancer) - Krea 2 prompt-adherence enhancement
- [ComfyUI-SCAIL-Pose](https://github.com/kijai/ComfyUI-SCAIL-Pose) - Pose estimation

#### Audio & Media
- [ComfyUI-MMAudio](https://github.com/kijai/ComfyUI-MMAudio) - Multi-modal audio generation
- [ComfyUI-MelBandRoFormer](https://github.com/kijai/ComfyUI-MelBandRoFormer) - Audio source separation
- [comfyui-audio-expo](https://github.com/mattjohnpowell/comfyui-audio-expo) - Audio export utilities

#### Video Processing
- [ComfyUI-LTXVideo](https://github.com/r-vage/ComfyUI-LTXVideo) - LTX video generation
- [ComfyUI-VideoHelperSuite](https://github.com/Kosinkadink/ComfyUI-VideoHelperSuite) - Video utilities
- [ComfyUI-Frame-Interpolation](https://github.com/Fannovel16/ComfyUI-Frame-Interpolation) - Video frame interpolation
- [ComfyUI-GIMM-VFI](https://github.com/kijai/ComfyUI-GIMM-VFI) - GIMM video frame interpolation
- [ComfyUI-VFI](https://github.com/GACLove/ComfyUI-VFI) - RIFE video frame interpolation
- [ComfyUI-WanVideoWrapper](https://github.com/kijai/ComfyUI-WanVideoWrapper) - Wan video generation
- [ComfyUI-WanAnimatePreprocess](https://github.com/kijai/ComfyUI-WanAnimatePreprocess) - Wan animate preprocessing
- [ComfyUI-SeedVR2_VideoUpscaler](https://github.com/numz/ComfyUI-SeedVR2_VideoUpscaler) - Video upscaling

## 🎯 Usage

### Interactive Installation

Run the installer, choose Easy or Skip, then select numbered work.

```bash
./install_comfy_env.sh
```

```powershell
.\install_comfy_env_win.ps1
```

The step selector accepts individual numbers, spaces or commas, inclusive ranges, and `a` for all available steps.

**Examples:**

- Easy accepts the file defaults at each prompt, then `a` installs all available work.
- Skip + `10-12` proceeds directly to upgrade/pin, final enforcement, and launcher setup.
- `1 2 5` sets up Python, PyTorch, and ComfyUI core.
- `6` adds the MCP server to an existing setup. Select `6,13` to run the full compatibility audit as well.
- `7-8` clones custom nodes and installs their dependencies for an existing checkout.
- `11` only re-enforces settings that are managed; values entered as `-` stay untouched.
- `11,13` enforces the configured versions and then audits the result. For core installation, pinning, launcher setup, and the audit in one run, select `5,10-13`.
- `13` runs the compatibility audit on an existing environment, including curated repairs and import tests.
- Selecting an unavailable dependent step prints its reason and removes it.

When step 1 is omitted, package work requires the configured virtual environment to exist. Steps that operate on a checkout likewise require step 5 or an existing configured ComfyUI directory. These checks run before confirmation.

### Running ComfyUI

After step 12, open a new terminal and enter the launch alias shown in the completion summary. With the example settings, the command is the same in Bash, Zsh, Fish, and PowerShell.

```text
comfy1
```

The standalone and manual examples below use ComfyUI `0.46.0`.

#### Linux

**Standalone launcher (`CREATE_LAUNCHER_FILES=true`)**

```bash
/mnt/data/AI/start_comfy1.sh
```

**Manual launch**

```bash
source /mnt/data/AI/comfy_env/bin/activate
cd /mnt/data/AI/ComfyUI_0.46.0
python main.py --disable-pinned-memory
```

#### Windows

**Double-click launcher (`CREATE_LAUNCHER_FILES=true`)**

```
D:\AI\comfy1.bat
```

**PowerShell launcher file (`CREATE_LAUNCHER_FILES=true`)**

```powershell
& "D:\AI\comfy1.ps1"
```

**Manual launch**

```powershell
& "D:\AI\comfy_env\Scripts\Activate.ps1"
cd "D:\AI\ComfyUI_0.46.0"
python main.py --disable-pinned-memory
```

The launch alias and standalone launchers pass `COMFYUI_LAUNCH_ARGS` followed by any arguments you type. With `COMFYUI_LAUNCH_ARGS=--disable-pinned-memory`, running `comfy1 --multi-user` passes both flags. Leave the setting empty to supply all flags at launch. Quote individual values containing spaces. For a manual launch, supply your flags after `main.py`.

### Activating Virtual Environment Only

```bash
# Shared across all installations (Step 12)
envact

# Or manually
source /mnt/data/AI/comfy_env/bin/activate
```

## 🔧 Customizing Custom Nodes

Edit [custom-nodes.txt](custom-nodes.txt). Put one HTTPS repository URL per line. Start a line with `#` to add a category heading or to skip a URL during cloning. Blank lines can separate groups. For example, `https://github.com/r-vage/ComfyUI_SmartLLM_Nova` and the same URL ending in `.git` select the same node.

Step 7 clones missing repositories and respects Manager-disabled nodes. Removing a URL removes it from future clone runs. Step 8 processes requirements for active nodes on disk, including manually installed nodes.

## 🐛 Troubleshooting

### pyenv Installation Fails

If pyenv dependencies fail to install, you may need to manually install build dependencies for your distribution:

**Ubuntu/Debian:**
```bash
sudo apt-get update
sudo apt-get install build-essential libssl-dev zlib1g-dev \
libbz2-dev libreadline-dev libsqlite3-dev curl git \
libncursesw5-dev xz-utils tk-dev libxml2-dev libxmlsec1-dev libffi-dev liblzma-dev
```

**Fedora:**
```bash
sudo dnf install make gcc patch zlib-devel bzip2 bzip2-devel readline-devel sqlite sqlite-devel openssl-devel tk-devel libffi-devel xz-devel libuuid-devel gdbm-libs libnsl2
```

### Nunchaku, Flash Attention, or SageAttention Is Unavailable

Nunchaku and the compiled attention accelerators require a compatible NVIDIA, Python, PyTorch, and CUDA combination. ComfyUI can use PyTorch attention when Flash Attention is unavailable. Both installers attempt to retain a working SageAttention installation after a failed source build and can try the no-compile 1.0.6 fallback. Nodes that require SageAttention 2 need a verified 2.x build. [Windows toolchain details](#windows-flash-attention-not-available)

If `bz2` or another Python standard-library module cannot import, install the operating system development package and rebuild that Python version through pyenv. The installer reports this condition and never creates a library symlink workaround.

### Custom Node Dependencies Conflict

Run step 13 after installing custom-node dependencies or changing pins. It runs `uv pip check` before and after attempting curated repairs. Package choices in `[packages]` take precedence over suggested version changes. A clean final check prints `pip check is clean after curated repair`. If conflicts remain, look for `Remaining tolerated or irreconcilable dependency conflicts` in the log.

The import summary counts each distribution once, including the packages declaring conflicts and the dependencies they name. Each distinct import runs in a separate process with a 60-second timeout. `PASS` means the displayed import loaded, `FAIL` gives the error or timeout, and `SKIP` gives the reason a test could not run. For example, a report can contain both of these lines.

```text
The package `inference` requires `numpy>=2.0.0,<2.3.0`, but `2.3.0` is installed
PASS  inference 0.59.1 (from inference import get_model)
```

Here, the import loaded with NumPy 2.3.0 and the installed version still falls outside the declared range. Unresolved conflicts and optional import failures appear as warnings. A failed core check for `bz2`, the managed PyTorch stack, or Kornia fails step 13.

### Shell Aliases Not Working

To refresh an existing alias after an upgrade, keep `DEFAULT_ALIAS` set to the name you already use. In `config`, set `DEFAULT_FRONTEND_VERSION` to the version you want (`1.59.6` for this release) and enable `INSTALL_COMFYUI_FRONTEND` and `PIN_FRONTEND_VERSION_IN_ALIAS`.

Check that `BASE_PATH` and `DEFAULT_COMFYUI_VERSION` identify the intended checkout. Run the installer, choose **Skip** (`S`), select only **12**, and confirm.

Open a new terminal, or reload the profile in your current shell. To inspect the generated command, substitute your alias name for `comfy1` below.

- **Bash** — Run `source ~/.bashrc`, then `alias comfy1`.
- **Zsh** — Run `source ~/.zshrc`, then `alias comfy1`.
- **Fish** — Run `source ~/.config/fish/config.fish`, then `functions comfy1`.
- **PowerShell** — Run `. $PROFILE.CurrentUserAllHosts`, then `(Get-Command comfy1 -CommandType Function).Definition`.

With the example settings, the definition shows `comfyui-frontend-package==1.59.6` before `main.py`. Step 12 records the pin in the profile. The next launch of `comfy1` applies it to the shared environment.

### Windows: Execution Policy Error

If you get a script execution error:
```powershell
Set-ExecutionPolicy -ExecutionPolicy RemoteSigned -Scope CurrentUser
```

### Windows: pyenv-win Not Found After Installation

Close and reopen PowerShell. If still not found, ensure these are in your PATH:
- `%USERPROFILE%\.pyenv\pyenv-win\bin`
- `%USERPROFILE%\.pyenv\pyenv-win\shims`

### Windows: Flash Attention Not Available

The Windows installer does not use community Flash Attention wheels or attempt a Flash Attention source build. It removes an incompatible installation and uses PyTorch attention. For SageAttention it attempts the latest official source when the CUDA, Visual C++, ninja, disk, and memory checks pass. It prefers the matching `CUDA_PATH_V<major>_<minor>` or standard versioned CUDA installation, restores the build environment afterward, and retains an existing installation only if it still passes verification. Install Windows CUDA development tools manually; automatic toolkit installation remains Linux-only.

Native Windows SageAttention compilation is best effort: the [upstream build configuration](https://github.com/thu-ml/SageAttention/blob/main/setup.py) includes Unix compiler flags, so passing preflight does not guarantee a successful MSVC build. If no verified installation remains, the script tries the no-compile 1.0.6 fallback without changing dependencies. That fallback still needs a working Triton runtime and does not provide SageAttention 2 integrations. A fallback that fails its import check is removed.

### Out of Disk Space

The full installation requires 10-20GB. To reduce space:
- Skip custom nodes (don't run step 7-8)
- Remove unused custom nodes manually from `custom_nodes/` directory
- Use symlinks to store models on a different drive

## 🤝 Contributing

Contributions are welcome! Here's how you can help:

1. **Fork the repository**
2. **Create a feature branch** (`git checkout -b feature/amazing-feature`)
3. **Make your changes**:
   - Add new custom nodes to the installation list
   - Update package versions
   - Add support for new Linux distributions
   - Improve error handling
4. **Test your changes** on a fresh system if possible
5. **Commit your changes** (`git commit -m 'Add amazing feature'`)
6. **Push to the branch** (`git push origin feature/amazing-feature`)
7. **Open a Pull Request**

### Reporting Issues

When reporting an issue, please include the following details.

- Your Linux distribution or Windows version
- Python version being installed
- The run log at the path printed by the installer
- Which installation step failed

## 📝 License

This script is provided as-is for the ComfyUI community. Feel free to modify and distribute.

## 📜 Changelog

See [CHANGELOG.md](CHANGELOG.md) for the version history and recent changes.

## 🙏 Acknowledgments

- [ComfyUI](https://github.com/comfyanonymous/ComfyUI) - The amazing stable diffusion GUI
- [pyenv](https://github.com/pyenv/pyenv) - Python version management (Linux)
- [pyenv-win](https://github.com/pyenv-win/pyenv-win) - Python version management (Windows)
- All the custom node developers for their incredible work

## 📞 Support

If you encounter issues:
1. Check the [Troubleshooting](#-troubleshooting) section
2. Search existing [Issues](https://github.com/r-vage/ComfyUI-Installation-Script-for-Linux/issues)
3. Open a new issue with detailed information

---

**Happy ComfyUI-ing! 🎨**
