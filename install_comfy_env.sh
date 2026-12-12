#!/bin/bash
# ComfyUI Environment Installation Script
# Installs packages in specific order to avoid dependency conflicts

set -e  # Exit on error

# Suppress uv hardlink warnings when cache and venv are on different filesystems
export UV_LINK_MODE=copy

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SETTINGS_FILE="$SCRIPT_DIR/config"
NODE_LIST="$SCRIPT_DIR/custom-nodes.txt"
SUPPORT="$SCRIPT_DIR/installer_support.py"
log_name="install-linux-$(date +%Y%m%d-%H%M%S)-XXXXXX.log"
if ! { mkdir -p -- "$SCRIPT_DIR/logs" && RUN_LOG=$(mktemp "$SCRIPT_DIR/logs/$log_name"); } 2>/dev/null; then
    RUN_LOG=$(mktemp "${TMPDIR:-/tmp}/$log_name")
fi
exec 3>&1 4>&2
exec > >(tee -a -- "$RUN_LOG") 2>&1
LOG_PID=$!
RUN_WARNINGS=false
RUN_CANCELLED=false
MCP_SETUP_FAILED=false
CURRENT_STEP=configuration
RUN_TMP=""

warn() {
    RUN_WARNINGS=true
    printf '⚠️  %s\n' "$*"
}

finish_run() {
    local status=$? result
    trap - EXIT
    if $RUN_CANCELLED; then result=cancelled
    elif (( status != 0 )); then result="failed during $CURRENT_STEP"
    elif $RUN_WARNINGS; then result="completed with warnings"
    else result=completed
    fi
    [[ -z "$RUN_TMP" ]] || rm -rf -- "$RUN_TMP"
    printf '\nRun %s (exit %s). Log: %s\n' "$result" "$status" "$RUN_LOG"
    exec >&3 2>&4
    wait "$LOG_PID" || printf 'Could not finish writing the run log at %s\n' "$RUN_LOG" >&2
    exit "$status"
}
trap finish_run EXIT
trap 'RUN_CANCELLED=true; exit 130' INT
trap 'RUN_CANCELLED=true; exit 143' TERM
trap 'RUN_CANCELLED=true; exit 129' HUP
echo "Run log: $RUN_LOG"
RUN_TMP=$(mktemp -d)
CONSTRAINTS_FILE="$RUN_TMP/constraints.txt"

trim() {
    local value="$1"
    value="${value#"${value%%[![:space:]]*}"}"
    REPLY="${value%"${value##*[![:space:]]}"}"
}

config_error() { echo "$SETTINGS_FILE${line_number:+:$line_number}: $*" >&2; exit 1; }

setting_keys=(BASE_PATH USER_MODELS_PATH USER_INPUT_PATH USER_OUTPUT_PATH USER_USERDATA_PATH USER_CUSTOM_NODES_PATH
    PYTHON_VERSION PYTORCH_VERSION PYTORCH_WHEEL_VARIANT DEFAULT_COMFYUI_VERSION DEFAULT_FRONTEND_VERSION
    DEFAULT_ALIAS COMFYUI_LAUNCH_ARGS MANAGE_PYTHON MANAGE_PYTORCH INSTALL_MATCHING_CUDA_TOOLKIT INSTALL_NUNCHAKU
    INSTALL_COMFY_MCP INSTALL_COMFYUI_FRONTEND PIN_FRONTEND_VERSION_IN_ALIAS CREATE_LAUNCHER_FILES USE_CUSTOM_SHARED_PATHS SYMLINK_MODELS SYMLINK_INPUT
    SYMLINK_OUTPUT SYMLINK_USER SYMLINK_CUSTOM_NODES)
declare -A settings setting_lines package_names
PACKAGE_PINS=()
PACKAGE_EXCLUDES=()
section=""
line_number=0
while IFS= read -r line || [[ -n "$line" ]]; do
    ((++line_number))
    trim "${line#$'\xef\xbb\xbf'}"; line="$REPLY"
    [[ -z "$line" || "$line" == \#* ]] && continue
    case "${line,,}" in
        '[settings]'|'[linux]'|'[windows]'|'[packages]') section="${line:1:-1}"; section="${section,,}"; continue ;;
        '['*) config_error "Unknown section $line" ;;
    esac
    [[ "$section" != windows ]] || continue
    if [[ "$section" == packages ]]; then
        pattern='^([a-zA-Z0-9][a-zA-Z0-9._-]*)([[:space:]]*([<>=!~;].*))?$'
        [[ "$line" =~ $pattern ]] || config_error "Expected a named package requirement: $line"
        name=$(printf '%s' "${BASH_REMATCH[1],,}" | sed -E 's/[-_.]+/-/g')
        case "$name" in torch|torchvision|torchaudio|comfyui-frontend-package|nunchaku)
            config_error "$name uses its dedicated installer settings" ;;
        esac
        if [[ "$line" == *=- ]]; then
            [[ ! -v 'package_names[$name]' ]] || config_error "Conflicting entries for $name"
            PACKAGE_EXCLUDES+=("$name")
            package_names[$name]=preserve
        else
            [[ "${package_names[$name]-}" != preserve ]] || config_error "$name is also marked for preservation"
            PACKAGE_PINS+=("$line")
            package_names[$name]=pin
        fi
        continue
    fi
    [[ -n "$section" && "$line" == *=* ]] || config_error "Expected KEY=value inside a settings section"
    trim "${line%%=*}"; key="${REPLY^^}"
    [[ "$key" =~ ^[A-Z_]+$ && " ${setting_keys[*]} " == *" $key "* ]] || config_error "Unknown setting $key"
    [[ ! -v 'settings[$section.$key]' ]] || config_error "Duplicate $key in [$section]"
    trim "${line#*=}"; settings[$section.$key]="$REPLY"
    setting_lines[$section.$key]=$line_number
done < "$SETTINGS_FILE"
# Config files from 0.14.0 created launchers by default.
: "${settings[settings.CREATE_LAUNCHER_FILES]=true}"
: "${settings[settings.INSTALL_COMFY_MCP]=false}"
for key in "${setting_keys[@]}"; do
    value="${settings[linux.$key]-${settings[settings.$key]-}}"
    line_number="${setting_lines[linux.$key]-${setting_lines[settings.$key]-}}"
    case "$key" in
        BASE_PATH|USER_*_PATH)
            case "$value" in \"*\"|\'*\') value="${value:1:${#value}-2}" ;; esac ;;
        COMFYUI_LAUNCH_ARGS) ;;
        SYMLINK_*|INSTALL_*|PIN_FRONTEND_VERSION_IN_ALIAS|CREATE_LAUNCHER_FILES|USE_CUSTOM_SHARED_PATHS|MANAGE_*)
            value="${value,,}"
            [[ "$value" == true || "$value" == false ]] || config_error "$key must be true or false" ;;
        *) [[ -n "$value" ]] || config_error "Missing $key" ;;
    esac
    printf -v "$key" '%s' "$value"
done
line_number=""
[[ "$BASE_PATH" == /* ]] || config_error "BASE_PATH must be an absolute Linux path"
BASE_PATH=$(realpath -ms -- "$BASE_PATH")

resolve_shared_path() {
    local path="$1" folder="$2" enabled="$3"
    local prefix='^(base_path|\$base_path|\$\{base_path\}|%base_path%|base path)[/\\]'
    if ! $enabled || ! $USE_CUSTOM_SHARED_PATHS || [[ -z "$path" ]]; then path="$folder"
    elif [[ "${path,,}" =~ $prefix ]]; then path="${path:${#BASH_REMATCH[0]}}"
    elif [[ "$path" =~ ^[a-zA-Z]: || "$path" == \\* ]]; then
        echo "Expected a Linux path for $folder in $SETTINGS_FILE: $path" >&2
        return 1
    fi
    [[ "$path" == /* ]] || path="$BASE_PATH/$path"
    realpath -ms -- "$path"
}


PYENV_ROOT="${PYENV_ROOT:-$HOME/.pyenv}"
NUNCHAKU_VERSION="1.2.1"
NUNCHAKU_SUPPORTED_PYTHON_TAGS="cp310 cp311 cp312 cp313"
FLASH_ATTN_VERSION="2.8.3"
SAGEATTENTION_REPOSITORY="https://github.com/thu-ml/SageAttention.git"
SAGEATTENTION_REF="main"
SAGEATTENTION_FALLBACK_VERSION="1.0.6"
MANAGE_COMFYUI=true
MANAGE_NUNCHAKU=true
MANAGE_FRONTEND=true
MANAGE_LAUNCHER=true
MANAGE_SYMLINK_MODELS=true
MANAGE_SYMLINK_INPUT=true
MANAGE_SYMLINK_OUTPUT=true
MANAGE_SYMLINK_USER=true
MANAGE_SYMLINK_CUSTOM_NODES=true
CONFIG_MODE="easy"
HARDWARE_BACKEND=""

normalize_pytorch_version() {
    case "$1" in
        2.13) echo "2.13.0" ;;
        2.12) echo "2.12.1" ;;
        2.11) echo "2.11.0" ;;
        2.10) echo "2.10.0" ;;
        2.9) echo "2.9.1" ;;
        2.8) echo "2.8.0" ;;
        2.7) echo "2.7.1" ;;
        2.6) echo "2.6.0" ;;
        *) echo "$1" ;;
    esac
}

normalize_wheel_channel() {
    case "${1,,}" in
        nvidia|n) [[ "$PYTORCH_WHEEL_VARIANT" == cu* ]] && echo "$PYTORCH_WHEEL_VARIANT" || echo cu130 ;;
        amd|rocm|7.1|rocm7.1) echo rocm7.1 ;;
        c|cpu) echo cpu ;;
        12.6|126|cu126) echo cu126 ;;
        12|12.8|128|cu128) echo cu128 ;;
        13|13.0|130|cu130) echo cu130 ;;
        *) echo "Unknown Linux hardware backend or wheel channel: $1" >&2; return 1 ;;
    esac
}

resolve_pytorch_stack() {
    PYTORCH_WHEEL_VARIANT=$(normalize_wheel_channel "$PYTORCH_WHEEL_VARIANT")
    PYTORCH_VERSION="$(normalize_pytorch_version "$PYTORCH_VERSION")"
    case "$PYTORCH_VERSION" in
        2.13.0) TORCHVISION_VERSION="0.28.0"; TORCHAUDIO_VERSION="2.11.0"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu130 rocm7.1 cpu" ;;
        2.12.1) TORCHVISION_VERSION="0.27.1"; TORCHAUDIO_VERSION="2.11.0"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu130 rocm7.1 cpu" ;;
        2.12.0) TORCHVISION_VERSION="0.27.0"; TORCHAUDIO_VERSION="2.11.0"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu130 rocm7.1 cpu" ;;
        2.11.0) TORCHVISION_VERSION="0.26.0"; TORCHAUDIO_VERSION="2.11.0"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu128 cu130 rocm7.1 cpu" ;;
        2.10.0) TORCHVISION_VERSION="0.25.0"; TORCHAUDIO_VERSION="2.10.0"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu128 cu130 rocm7.1 cpu" ;;
        2.9.1) TORCHVISION_VERSION="0.24.1"; TORCHAUDIO_VERSION="2.9.1"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu128 cu130 cpu" ;;
        2.9.0) TORCHVISION_VERSION="0.24.0"; TORCHAUDIO_VERSION="2.9.0"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu128 cu130 cpu" ;;
        2.8.0) TORCHVISION_VERSION="0.23.0"; TORCHAUDIO_VERSION="2.8.0"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu128 cpu" ;;
        2.7.1) TORCHVISION_VERSION="0.22.1"; TORCHAUDIO_VERSION="2.7.1"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu128 cpu" ;;
        2.7.0) TORCHVISION_VERSION="0.22.0"; TORCHAUDIO_VERSION="2.7.0"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cu128 cpu" ;;
        2.6.0) TORCHVISION_VERSION="0.21.0"; TORCHAUDIO_VERSION="2.6.0"; SUPPORTED_PYTORCH_WHEEL_VARIANTS="cu126 cpu" ;;
        *)
            echo "Unsupported PyTorch version: $PYTORCH_VERSION" >&2
            return 1
            ;;
    esac

    if [[ " $SUPPORTED_PYTORCH_WHEEL_VARIANTS " != *" $PYTORCH_WHEEL_VARIANT "* ]]; then
        echo "PyTorch $PYTORCH_VERSION is not available for $PYTORCH_WHEEL_VARIANT on Linux." >&2
        echo "Supported variants: $SUPPORTED_PYTORCH_WHEEL_VARIANTS" >&2
        return 1
    fi

    PYTORCH_MAJOR_MINOR="${PYTORCH_VERSION%.*}"
    PYTORCH_FULL_VERSION="${PYTORCH_VERSION}+${PYTORCH_WHEEL_VARIANT}"
    TORCHVISION_FULL_VERSION="${TORCHVISION_VERSION}+${PYTORCH_WHEEL_VARIANT}"
    TORCHAUDIO_FULL_VERSION="${TORCHAUDIO_VERSION}+${PYTORCH_WHEEL_VARIANT}"
    PYTORCH_INDEX_URL="https://download.pytorch.org/whl/${PYTORCH_WHEEL_VARIANT}"

    case "$PYTORCH_WHEEL_VARIANT" in
        cu*) HARDWARE_BACKEND="nvidia" ;;
        rocm*) HARDWARE_BACKEND="rocm" ;;
        cpu) HARDWARE_BACKEND="cpu" ;;
    esac

    case "$PYTORCH_WHEEL_VARIANT" in
        cu128)
            NUNCHAKU_CUDA_VARIANT="cu12.8"
            NUNCHAKU_SUPPORTED_TORCH_VERSIONS="2.8 2.9 2.10 2.11"
            ;;
        cu130)
            NUNCHAKU_CUDA_VARIANT="cu13.0"
            NUNCHAKU_SUPPORTED_TORCH_VERSIONS="2.9 2.10 2.11"
            ;;
        *)
            NUNCHAKU_CUDA_VARIANT=""
            NUNCHAKU_SUPPORTED_TORCH_VERSIONS=""
            ;;
    esac
}

# Detect shell and config file
DETECTED_SHELL="Unknown"
SHELL_CONFIG_FILE=""
if [ -n "$BASH_VERSION" ]; then
    DETECTED_SHELL="bash"
    SHELL_CONFIG_FILE="~/.bashrc"
elif [ -n "$ZSH_VERSION" ]; then
    DETECTED_SHELL="zsh"
    SHELL_CONFIG_FILE="~/.zshrc"
elif [[ "$SHELL" == *"fish"* ]]; then
    DETECTED_SHELL="fish"
    SHELL_CONFIG_FILE="~/.config/fish/config.fish"
elif [[ "$SHELL" == *"bash"* ]]; then
    DETECTED_SHELL="bash"
    SHELL_CONFIG_FILE="~/.bashrc"
elif [[ "$SHELL" == *"zsh"* ]]; then
    DETECTED_SHELL="zsh"
    SHELL_CONFIG_FILE="~/.zshrc"
else
    DETECTED_SHELL="$(basename "$SHELL" 2>/dev/null || echo "Unknown")"
    SHELL_CONFIG_FILE="~/.profile"
fi

alias_name_exists() {
    local candidate="$1"
    local config_file

    if [ -e "$BASE_PATH/start_${candidate}.sh" ]; then
        return 0
    fi

    for config_file in "$HOME/.bashrc" "$HOME/.zshrc" "$HOME/.profile" "$HOME/.config/fish/config.fish"; do
        if [ -f "$config_file" ] && {
            grep -q "^alias ${candidate}=" "$config_file" 2>/dev/null ||
            grep -q "^function ${candidate}\$" "$config_file" 2>/dev/null
        }; then
            return 0
        fi
    done

    return 1
}

get_next_alias_name() {
    local candidate="$DEFAULT_ALIAS"
    local suffix=1

    while alias_name_exists "$candidate"; do
        candidate="${DEFAULT_ALIAS}${suffix}"
        suffix=$((suffix + 1))
    done

    echo "$candidate"
}

# ============================================
# Interactive Prompts
# ============================================
prompt_text() {
    local variable_name="$1"
    local label="$2"
    local default_value="$3"
    local answer
    read -r -p "  $label [$default_value]: " answer
    printf -v "$variable_name" '%s' "${answer:-$default_value}"
}

prompt_policy() {
    local variable_name="$1"
    local label="$2"
    local default_value="$3"
    local answer
    while true; do
        read -r -p "  $label [$default_value] (y/n/-): " answer
        answer="${answer:-$default_value}"
        case "${answer,,}" in
            y|yes|true) printf -v "$variable_name" '%s' true; return ;;
            n|no|false) printf -v "$variable_name" '%s' false; return ;;
            -) printf -v "$variable_name" '%s' preserve; return ;;
            *) echo "  Enter y, n, or - to preserve the installed state." ;;
        esac
    done
}

echo "=========================================="
echo "ComfyUI Environment Setup"
echo "=========================================="
echo ""
echo "Configuration mode:"
echo "  [E]asy (default) - review installation choices"
echo "  [S]kip questions - use config and select steps"
while true; do
    read -r -p "Mode [E]: " MODE_SELECTION
    case "${MODE_SELECTION,,}" in
        ''|e|easy) CONFIG_MODE=easy; break ;;
        s|skip) CONFIG_MODE=skip; break ;;
        *) echo "Enter E or S." ;;
    esac
done
echo ""

INPUT_COMFYUI_VERSION="$DEFAULT_COMFYUI_VERSION"
INPUT_FRONTEND_VERSION="$DEFAULT_FRONTEND_VERSION"
INPUT_ALIAS="$DEFAULT_ALIAS"

if [ "$CONFIG_MODE" = "easy" ]; then
    echo "Easy configuration (Enter accepts the config value; - preserves a setting)."
    if $MANAGE_PYTORCH; then
        while true; do
            prompt_text channel "Hardware backend or wheel channel (NVIDIA/ROCm/CPU)" "$PYTORCH_WHEEL_VARIANT"
            if [[ "$channel" == - ]]; then MANAGE_PYTORCH=false; break; fi
            if selected_channel=$(normalize_wheel_channel "$channel"); then PYTORCH_WHEEL_VARIANT="$selected_channel"; break; fi
        done
    fi
    prompt_text INPUT_COMFYUI_VERSION "ComfyUI version" "$DEFAULT_COMFYUI_VERSION"
    if [ "$INPUT_COMFYUI_VERSION" = "-" ]; then
        MANAGE_COMFYUI=false
        INPUT_COMFYUI_VERSION="$DEFAULT_COMFYUI_VERSION"
    fi

    prompt_policy NUNCHAKU_POLICY "Install Nunchaku library" "$($INSTALL_NUNCHAKU && echo y || echo n)"
    case "$NUNCHAKU_POLICY" in
        true) INSTALL_NUNCHAKU=true ;;
        false) INSTALL_NUNCHAKU=false ;;
        preserve) MANAGE_NUNCHAKU=false ;;
    esac

    prompt_policy CUDA_TOOLKIT_POLICY "Install matching CUDA build toolkit when missing" "$($INSTALL_MATCHING_CUDA_TOOLKIT && echo y || echo n)"
    case "$CUDA_TOOLKIT_POLICY" in
        true) INSTALL_MATCHING_CUDA_TOOLKIT=true ;;
        false|preserve) INSTALL_MATCHING_CUDA_TOOLKIT=false ;;
    esac

    prompt_policy FRONTEND_POLICY "Manage ComfyUI frontend package" "$($INSTALL_COMFYUI_FRONTEND && echo y || echo n)"
    case "$FRONTEND_POLICY" in
        true)
            INSTALL_COMFYUI_FRONTEND=true
            prompt_text INPUT_FRONTEND_VERSION "Frontend version" "$DEFAULT_FRONTEND_VERSION"
            if [ "$INPUT_FRONTEND_VERSION" = "-" ]; then
                MANAGE_FRONTEND=false
                INPUT_FRONTEND_VERSION="$DEFAULT_FRONTEND_VERSION"
            fi
            prompt_policy PIN_POLICY "Pin frontend in launcher" "$($PIN_FRONTEND_VERSION_IN_ALIAS && echo y || echo n)"
            case "$PIN_POLICY" in
                true) PIN_FRONTEND_VERSION_IN_ALIAS=true ;;
                false) PIN_FRONTEND_VERSION_IN_ALIAS=false ;;
                preserve) MANAGE_LAUNCHER=false ;;
            esac
            ;;
        false) INSTALL_COMFYUI_FRONTEND=false ;;
        preserve) MANAGE_FRONTEND=false ;;
    esac

    SUGGESTED_ALIAS=$(get_next_alias_name)
    prompt_text INPUT_ALIAS "Launch alias" "$SUGGESTED_ALIAS"
    [ "$INPUT_ALIAS" = "-" ] && MANAGE_LAUNCHER=false && INPUT_ALIAS="$DEFAULT_ALIAS"
    prompt_text INPUT_LAUNCH_ARGS "Launcher arguments" "$COMFYUI_LAUNCH_ARGS"
    if [ "$INPUT_LAUNCH_ARGS" = "-" ]; then
        MANAGE_LAUNCHER=false
    else
        COMFYUI_LAUNCH_ARGS="$INPUT_LAUNCH_ARGS"
    fi

    prompt_policy MODELS_POLICY "Share models" "$($SYMLINK_MODELS && echo y || echo n)"
    prompt_policy INPUT_POLICY "Share input" "$($SYMLINK_INPUT && echo y || echo n)"
    prompt_policy OUTPUT_POLICY "Share output" "$($SYMLINK_OUTPUT && echo y || echo n)"
    prompt_policy USER_POLICY "Share user data" "$($SYMLINK_USER && echo y || echo n)"
    prompt_policy NODES_POLICY "Share custom nodes" "$($SYMLINK_CUSTOM_NODES && echo y || echo n)"
    for policy in MODELS INPUT OUTPUT USER NODES; do
        value_var="${policy}_POLICY"
        value="${!value_var}"
        manage_var="MANAGE_SYMLINK_$policy"
        setting_var="SYMLINK_$policy"
        [ "$policy" = "NODES" ] && manage_var="MANAGE_SYMLINK_CUSTOM_NODES" && setting_var="SYMLINK_CUSTOM_NODES"
        if [ "$value" = "preserve" ]; then
            printf -v "$manage_var" '%s' false
        else
            printf -v "$setting_var" '%s' "$value"
        fi
    done
else
    echo "Skip mode: using config without configuration questions."
fi
echo ""

if $MANAGE_PYTORCH; then
    resolve_pytorch_stack
    PYTHON_MINOR=$(printf '%s' "$PYTHON_VERSION" | cut -d. -f2)
    if ! [[ "$PYTHON_VERSION" =~ ^3\.(10|11|12|13|14)(\.|$) ]]; then
        echo "Python $PYTHON_VERSION is outside the configured 3.10-3.14 range." >&2
        exit 1
    fi
    if [ "$PYTHON_MINOR" = "14" ] && [[ "$PYTORCH_VERSION" =~ ^2\.(6|7)\. ]]; then
        echo "PyTorch $PYTORCH_VERSION is not configured for Python 3.14." >&2
        exit 1
    fi
else
    HARDWARE_BACKEND="preserve"
    INSTALL_NUNCHAKU=false
    NUNCHAKU_CUDA_VARIANT=""
    NUNCHAKU_SUPPORTED_TORCH_VERSIONS=""
fi

if [ "$HARDWARE_BACKEND" != "nvidia" ]; then
    INSTALL_NUNCHAKU=false
fi

# Resolve storage once, using the selected platform settings.
VENV_PATH="$BASE_PATH/comfy_env"
COMFYUI_PARENT_DIR="$BASE_PATH"
USER_MODELS_PATH=$(resolve_shared_path "$USER_MODELS_PATH" models "$SYMLINK_MODELS")
USER_INPUT_PATH=$(resolve_shared_path "$USER_INPUT_PATH" input "$SYMLINK_INPUT")
USER_OUTPUT_PATH=$(resolve_shared_path "$USER_OUTPUT_PATH" output "$SYMLINK_OUTPUT")
USER_USERDATA_PATH=$(resolve_shared_path "$USER_USERDATA_PATH" user "$SYMLINK_USER")
USER_CUSTOM_NODES_PATH=$(resolve_shared_path "$USER_CUSTOM_NODES_PATH" custom_nodes "$SYMLINK_CUSTOM_NODES")

COMFYUI_VERSION="v${INPUT_COMFYUI_VERSION}"
COMFYUI_DIR_NAME="ComfyUI_${INPUT_COMFYUI_VERSION}"
COMFYUI_FRONTEND_VERSION="$INPUT_FRONTEND_VERSION"
COMFYUI_ALIAS="$INPUT_ALIAS"
COMFYUI_WAS_CLONED=false


[[ "$COMFYUI_ALIAS" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || config_error "Invalid launcher alias: $COMFYUI_ALIAS"
[[ "$INPUT_COMFYUI_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]] || config_error "Invalid ComfyUI version: $INPUT_COMFYUI_VERSION"
[[ "$INPUT_FRONTEND_VERSION" =~ ^[a-zA-Z0-9][a-zA-Z0-9._+-]*$ ]] || config_error "Invalid frontend version: $INPUT_FRONTEND_VERSION"

UV_POLICY_ARGS=(--constraint "$CONSTRAINTS_FILE")
# CLI file options supersede uv's environment defaults, so forward both.
append_uv_files() {
    local flag="$1" paths="$2" file
    local files
    [[ -n "$paths" ]] || return 0
    if [[ -f "$paths" ]]; then
        UV_POLICY_ARGS+=("$flag" "$paths")
    else
        read -r -a files <<< "$paths"
        for file in "${files[@]}"; do UV_POLICY_ARGS+=("$flag" "$file"); done
    fi
}
append_uv_files --constraint "${UV_CONSTRAINT-}"
MANAGED_PINS=("${PACKAGE_PINS[@]}")
if $MANAGE_FRONTEND && $INSTALL_COMFYUI_FRONTEND; then
    frontend_pin="comfyui-frontend-package==$COMFYUI_FRONTEND_VERSION"
    MANAGED_PINS+=("$frontend_pin")
    # A checkout may name a different exact frontend than the one selected.
    printf '%s\n' "$frontend_pin" > "$RUN_TMP/frontend.txt"
    append_uv_files --overrides "${UV_OVERRIDE-}"
    UV_POLICY_ARGS+=(--overrides "$RUN_TMP/frontend.txt")
else
    PACKAGE_EXCLUDES+=(comfyui-frontend-package)
fi
$MANAGE_PYTORCH || PACKAGE_EXCLUDES+=(torch torchvision torchaudio)
append_uv_files --excludes "${UV_EXCLUDE-}"
MCP_POLICY_ARGS=("${UV_POLICY_ARGS[@]}")
if (( ${#PACKAGE_EXCLUDES[@]} )); then
    printf '%s\n' "${PACKAGE_EXCLUDES[@]}" > "$RUN_TMP/excludes.txt"
    MCP_POLICY_ARGS+=(--preserve-file "$RUN_TMP/excludes.txt")
    UV_POLICY_ARGS+=(--excludes "$RUN_TMP/excludes.txt")
fi
install_packages() { uv pip install "${UV_POLICY_ARGS[@]}" "$@"; }

enforce_package_pins() {
    (( ${#MANAGED_PINS[@]} )) || return 0
    install_packages "$@" "${MANAGED_PINS[@]}"
    "$VENV_PATH/bin/python" "$SUPPORT" verify "${MANAGED_PINS[@]}"
}

distribution_installed() {
    python -c 'import importlib.metadata,sys; importlib.metadata.version(sys.argv[1])' "$1" >/dev/null 2>&1
}

remove_flash_attention() {
    if [[ -v 'package_names[flash-attn]' ]]; then
        echo "Using the Flash Attention policy from config."
        return 0
    fi
    if distribution_installed flash-attn; then
        echo "Removing incompatible Flash Attention installation..."
        uv pip uninstall flash-attn >/dev/null 2>&1 || true
    fi
}

verify_kornia_import() {
    python -c 'import kornia' >/dev/null 2>&1
}

verify_flash_attention_import() {
    python -c 'import flash_attn' >/dev/null 2>&1
}

cuda_toolkit_version() {
    "$1/bin/nvcc" --version 2>/dev/null | sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1
}

install_matching_cuda_toolkit() {
    local torch_cuda="$1"
    local toolkit_home="/usr/local/cuda-${torch_cuda}"
    local compiler_package="cuda-compiler-${torch_cuda//./-}"
    local libraries_dev_package="cuda-libraries-dev-${torch_cuda//./-}"
    local package

    if [ -x "$toolkit_home/bin/nvcc" ] && \
        [ "$(cuda_toolkit_version "$toolkit_home")" = "$torch_cuda" ] && \
        [ -f "$toolkit_home/include/cusparse.h" ]; then
        return 0
    fi

    if ! $INSTALL_MATCHING_CUDA_TOOLKIT; then
        echo "ℹ️  Automatic CUDA compiler toolkit installation is disabled."
        return 1
    fi

    echo "Installing the CUDA $torch_cuda compiler and development libraries side-by-side (requires sudo)..."
    if command -v apt-get >/dev/null 2>&1; then
        for package in "$compiler_package" "$libraries_dev_package"; do
            if ! apt-cache show "$package" >/dev/null 2>&1; then
                warn "$package is unavailable from the configured APT repositories."
                return 1
            fi
        done
        sudo apt-get install -y "$compiler_package" "$libraries_dev_package" || return 1
    elif command -v dnf >/dev/null 2>&1; then
        for package in "$compiler_package" "$libraries_dev_package"; do
            if ! dnf --quiet list --available "$package" >/dev/null 2>&1 && ! rpm -q "$package" >/dev/null 2>&1; then
                warn "$package is unavailable from the configured DNF repositories."
                return 1
            fi
        done
        sudo dnf install -y "$compiler_package" "$libraries_dev_package" || return 1
    elif command -v yum >/dev/null 2>&1; then
        for package in "$compiler_package" "$libraries_dev_package"; do
            if ! yum --quiet list available "$package" >/dev/null 2>&1 && ! rpm -q "$package" >/dev/null 2>&1; then
                warn "$package is unavailable from the configured Yum repositories."
                return 1
            fi
        done
        sudo yum install -y "$compiler_package" "$libraries_dev_package" || return 1
    elif command -v zypper >/dev/null 2>&1; then
        for package in "$compiler_package" "$libraries_dev_package"; do
            if ! zypper --non-interactive search --match-exact "$package" 2>/dev/null | grep -Fq "$package"; then
                warn "$package is unavailable from the configured Zypper repositories."
                return 1
            fi
        done
        sudo zypper --non-interactive install "$compiler_package" "$libraries_dev_package" || return 1
    else
        warn "Automatic versioned CUDA toolkit installation is not supported by this package manager."
        return 1
    fi

    if [ ! -x "$toolkit_home/bin/nvcc" ] || \
        [ "$(cuda_toolkit_version "$toolkit_home")" != "$torch_cuda" ] || \
        [ ! -f "$toolkit_home/include/cusparse.h" ]; then
        warn "CUDA $torch_cuda packages installed, but the compiler toolkit is incomplete at $toolkit_home."
        return 1
    fi

    echo "✓ CUDA $torch_cuda compiler toolkit is available at $toolkit_home"
}

verify_sage_attention() {
    python - <<'PY'
import importlib.metadata
from packaging.version import Version

version = importlib.metadata.version("sageattention")
if Version(version).major < 2:
    raise RuntimeError(f"SageAttention {version} is obsolete; version 2 or newer is required")

import torch
from sageattention import sageattn
from sageattention.core import get_cuda_arch_versions

if not torch.cuda.is_available():
    raise RuntimeError("CUDA is unavailable for the SageAttention smoke test")

expected_arch = "sm" + "".join(map(str, torch.cuda.get_device_capability()))
available_arches = get_cuda_arch_versions()
if expected_arch not in available_arches:
    raise RuntimeError(
        f"SageAttention does not expose the active GPU architecture "
        f"{expected_arch}: {available_arches}"
    )

query = torch.randn((1, 4, 128, 64), device="cuda", dtype=torch.float16)
sageattn(query, query, query, tensor_layout="HND")
torch.cuda.synchronize()
PY
}

sage_attention_is_modern() {
    local major
    major=$(python -c 'import importlib.metadata; from packaging.version import Version; print(Version(importlib.metadata.version("sageattention")).major)' 2>/dev/null) || return 1
    [[ "$major" =~ ^[0-9]+$ ]] && [ "$major" -ge 2 ]
}

verify_sage_attention_fallback() {
    python - <<'PY'
import importlib.metadata
import sageattention
from packaging.version import Version

version = importlib.metadata.version("sageattention")
if Version(version).major >= 2:
    raise RuntimeError(f"SageAttention {version} is not the legacy fallback")
PY
}

install_sage_attention_fallback() {
    [[ ! -v 'package_names[sageattention]' ]] || return 1
    echo "Installing SageAttention $SAGEATTENTION_FALLBACK_VERSION as the no-compile fallback..."
    if install_packages --reinstall --no-deps "sageattention==$SAGEATTENTION_FALLBACK_VERSION" && verify_sage_attention_fallback; then
        warn "SageAttention $SAGEATTENTION_FALLBACK_VERSION fallback installed; integrations that require SageAttention 2 remain unavailable."
        return 0
    fi

    warn "SageAttention fallback installation failed; SageAttention is unavailable."
    uv pip uninstall sageattention >/dev/null 2>&1 || true
    return 1
}

install_sage_attention() {
    if [[ -v 'package_names[sageattention]' ]]; then
        echo "Using the SageAttention policy from config."
        return 0
    fi
    local cuda_home matching_cuda_home torch_cuda nvcc_cuda gpu_arch available_kb available_memory_kb
    local existing_sage_usable=false
    local existing_fallback_usable=false
    local sage_build_ready=true

    torch_cuda=$(python -c 'import torch; print(torch.version.cuda or "")' 2>/dev/null || true)
    gpu_arch=$(python -c 'import torch; print(".".join(map(str, torch.cuda.get_device_capability()))) if torch.cuda.is_available() else print("")' 2>/dev/null || true)

    if [ -n "$torch_cuda" ]; then
        install_matching_cuda_toolkit "$torch_cuda" || true
    fi

    cuda_home=$(python -c 'from torch.utils.cpp_extension import CUDA_HOME; print(CUDA_HOME or "")' 2>/dev/null || true)

    # Prefer a matching side-by-side toolkit without changing the system-wide
    # /usr/local/cuda alternative. CUDA packages conventionally use this path.
    matching_cuda_home="/usr/local/cuda-${torch_cuda}"
    if [ -n "$torch_cuda" ] && [ -x "$matching_cuda_home/bin/nvcc" ]; then
        cuda_home="$matching_cuda_home"
    fi

    if distribution_installed sageattention; then
        if sage_attention_is_modern && verify_sage_attention; then
            existing_sage_usable=true
        elif ! sage_attention_is_modern && verify_sage_attention_fallback; then
            existing_fallback_usable=true
        else
            echo "Removing incompatible SageAttention installation..."
            uv pip uninstall sageattention >/dev/null 2>&1 || true
        fi
    fi

    if [ -z "$cuda_home" ] || [ ! -x "$cuda_home/bin/nvcc" ]; then
        warn "Latest SageAttention build skipped: nvcc was not found in CUDA_HOME."
        sage_build_ready=false
    else
        nvcc_cuda=$("$cuda_home/bin/nvcc" --version 2>/dev/null | sed -n 's/.*release \([0-9][0-9]*\.[0-9][0-9]*\).*/\1/p' | head -n 1)
        if [ "$nvcc_cuda" != "$torch_cuda" ]; then
            warn "Latest SageAttention build skipped: CUDA toolkit $nvcc_cuda does not match Torch CUDA $torch_cuda."
            sage_build_ready=false
        fi
    fi
    case "$gpu_arch" in
        8.0|8.6|8.9|9.0|10.0|12.0|12.1) ;;
        *)
            warn "Latest SageAttention build skipped: unsupported or unavailable GPU architecture ${gpu_arch:-unknown}."
            sage_build_ready=false
            ;;
    esac
    command -v g++ >/dev/null 2>&1 || sage_build_ready=false
    command -v ninja >/dev/null 2>&1 || sage_build_ready=false
    available_kb=$(df -Pk "${TMPDIR:-/tmp}" 2>/dev/null | awk 'NR==2 {print $4}')
    available_memory_kb=$(awk '/MemAvailable:/ {print $2}' /proc/meminfo 2>/dev/null)
    if [ -z "$available_kb" ] || [ "$available_kb" -lt 10485760 ]; then
        warn "Latest SageAttention build skipped: at least 10 GiB of temporary disk space is required."
        sage_build_ready=false
    fi
    if [ -z "$available_memory_kb" ] || [ "$available_memory_kb" -lt 16777216 ]; then
        warn "Latest SageAttention build skipped: at least 16 GiB of available memory is required."
        sage_build_ready=false
    fi

    if $sage_build_ready; then
        echo "Building the latest SageAttention from ${SAGEATTENTION_REPOSITORY}@${SAGEATTENTION_REF}..."
        echo "Bypassing cached builds to compile against the active PyTorch and CUDA toolkit."
        # Git wheel caches are keyed by source commit, not the installed Torch ABI.
        # Refresh/reinstall alone can reuse an extension built before a Torch upgrade.
        if CUDA_HOME="$cuda_home" CUDA_PATH="$cuda_home" CUDA_VERSION="$torch_cuda" \
            CUDACXX="$cuda_home/bin/nvcc" PATH="$cuda_home/bin:$PATH" \
            CFLAGS="-I$cuda_home/include" CXXFLAGS="-I$cuda_home/include" \
            LDFLAGS="-L$cuda_home/lib64" LIBRARY_PATH="$cuda_home/lib64" \
            LD_LIBRARY_PATH="$cuda_home/lib64" MAX_JOBS=4 \
            NVCC_APPEND_FLAGS="--threads 4" install_packages \
            --no-cache \
            --no-deps \
            --reinstall \
            --no-build-isolation \
            "git+${SAGEATTENTION_REPOSITORY}@${SAGEATTENTION_REF}" && verify_sage_attention; then
            echo "✓ Latest SageAttention source build passed its CUDA and architecture smoke tests"
            return 0
        fi
        warn "Latest SageAttention build or smoke test failed."
        if $existing_sage_usable && sage_attention_is_modern && verify_sage_attention; then
            echo "ℹ️  The previously working SageAttention 2 installation was retained."
            return 0
        fi
        if $existing_fallback_usable && ! sage_attention_is_modern && verify_sage_attention_fallback; then
            echo "ℹ️  The existing SageAttention $SAGEATTENTION_FALLBACK_VERSION fallback was retained."
            return 0
        fi
        # A newly installed v2 package may have replaced the old package before
        # failing its smoke test. Do not trust the pre-build state after this point.
        existing_sage_usable=false
        existing_fallback_usable=false
    fi

    if $existing_sage_usable; then
        echo "ℹ️  SageAttention rebuild was skipped; the existing installation passed the CUDA and architecture smoke tests."
        return 0
    fi
    if $existing_fallback_usable; then
        warn "SageAttention 2 is unavailable; retaining the existing $SAGEATTENTION_FALLBACK_VERSION fallback."
        return 0
    fi

    install_sage_attention_fallback || true
    return 0
}

# Derive envact alias: always "envact" since all installs share the same venv
ENVACT_ALIAS="envact"

# ============================================
# ============================================
# Configuration Summary
# ============================================
sharing_summary() {
    local enabled="$1"
    local managed="$2"
    local path="$3"
    if ! $managed; then
        echo "Preserve existing entry"
    elif $enabled; then
        echo "Shared ($path)"
    else
        echo "Local"
    fi
}

echo "──────────────────────────────────────────"
echo "Resolved configuration ($CONFIG_MODE):"
$MANAGE_COMFYUI && echo "  ComfyUI Version: $COMFYUI_VERSION" || echo "  ComfyUI Version: Preserved (location uses $COMFYUI_DIR_NAME)"
if ! $MANAGE_FRONTEND; then
    echo "  ComfyUI Frontend: Preserved"
elif $INSTALL_COMFYUI_FRONTEND; then
    echo "  ComfyUI Frontend Version: $COMFYUI_FRONTEND_VERSION"
else
    echo "  ComfyUI Frontend: Unmanaged"
fi
$MANAGE_PYTHON && echo "  Python Version: $PYTHON_VERSION" || echo "  Python Version: Preserved"
if $MANAGE_PYTORCH; then
    echo "  Hardware Backend: $HARDWARE_BACKEND"
    echo "  PyTorch Stack: torch $PYTORCH_FULL_VERSION, torchvision $TORCHVISION_FULL_VERSION, torchaudio $TORCHAUDIO_FULL_VERSION"
else
    echo "  PyTorch Stack: Preserved (installed metadata will be inspected only when required)"
fi
echo "  Package requirements (${#PACKAGE_PINS[@]}): ${PACKAGE_PINS[*]}"
echo "  Preserved packages: ${PACKAGE_EXCLUDES[*]:-none}"
if ! $MANAGE_NUNCHAKU; then
    echo "  Nunchaku: Preserved"
elif $INSTALL_NUNCHAKU; then
    echo "  Nunchaku: Enabled ($NUNCHAKU_VERSION, $NUNCHAKU_CUDA_VARIANT)"
else
    echo "  Nunchaku: Disabled/unavailable for $HARDWARE_BACKEND"
fi
if [ "$HARDWARE_BACKEND" = "nvidia" ]; then
    $INSTALL_MATCHING_CUDA_TOOLKIT && echo "  CUDA Build Toolkit: Install matching version if missing" || echo "  CUDA Build Toolkit: Preserve installed toolkits"
fi
echo "  Shell: $DETECTED_SHELL ($SHELL_CONFIG_FILE)"
echo ""
echo "  Base Path: $BASE_PATH"
echo "  ComfyUI Location: $COMFYUI_PARENT_DIR/$COMFYUI_DIR_NAME"
echo "  Virtual Env: $VENV_PATH"
$MANAGE_LAUNCHER && echo "  Aliases: $COMFYUI_ALIAS (launch), envact (activate venv)" || echo "  Launchers: Preserved"
$MANAGE_LAUNCHER && echo "  Create standalone launcher files: $CREATE_LAUNCHER_FILES"
echo "  Launch Arguments: ${COMFYUI_LAUNCH_ARGS:-None}"
echo ""
echo "  Custom shared paths: $USE_CUSTOM_SHARED_PATHS"
echo "  Directory Sharing:"
echo "    Models:       $(sharing_summary $SYMLINK_MODELS $MANAGE_SYMLINK_MODELS "$USER_MODELS_PATH")"
echo "    Input:        $(sharing_summary $SYMLINK_INPUT $MANAGE_SYMLINK_INPUT "$USER_INPUT_PATH")"
echo "    Output:       $(sharing_summary $SYMLINK_OUTPUT $MANAGE_SYMLINK_OUTPUT "$USER_OUTPUT_PATH")"
echo "    User Data:    $(sharing_summary $SYMLINK_USER $MANAGE_SYMLINK_USER "$USER_USERDATA_PATH")"
echo "    Custom Nodes: $(sharing_summary $SYMLINK_CUSTOM_NODES $MANAGE_SYMLINK_CUSTOM_NODES "$USER_CUSTOM_NODES_PATH")"
echo "=========================================="
echo ""

CONFIGURED_PYTHON_TAG="cp$(printf '%s' "$PYTHON_VERSION" | cut -d. -f1,2 | tr -d '.')"
NUNCHAKU_AVAILABLE=true
NUNCHAKU_UNAVAILABLE_REASON=""
if ! $MANAGE_NUNCHAKU; then
    NUNCHAKU_AVAILABLE=false
    NUNCHAKU_UNAVAILABLE_REASON="installed Nunchaku state is preserved"
elif ! $INSTALL_NUNCHAKU; then
    NUNCHAKU_AVAILABLE=false
    NUNCHAKU_UNAVAILABLE_REASON="Nunchaku is disabled or the selected backend is not NVIDIA"
elif [ -z "$NUNCHAKU_CUDA_VARIANT" ]; then
    NUNCHAKU_AVAILABLE=false
    NUNCHAKU_UNAVAILABLE_REASON="no official $NUNCHAKU_VERSION wheel exists for $PYTORCH_WHEEL_VARIANT"
elif [[ " $NUNCHAKU_SUPPORTED_TORCH_VERSIONS " != *" $PYTORCH_MAJOR_MINOR "* ]]; then
    NUNCHAKU_AVAILABLE=false
    NUNCHAKU_UNAVAILABLE_REASON="no official wheel exists for PyTorch $PYTORCH_MAJOR_MINOR"
elif [[ " $NUNCHAKU_SUPPORTED_PYTHON_TAGS " != *" $CONFIGURED_PYTHON_TAG "* ]]; then
    NUNCHAKU_AVAILABLE=false
    NUNCHAKU_UNAVAILABLE_REASON="no official wheel exists for $CONFIGURED_PYTHON_TAG"
fi

offer_save_defaults() {
    [[ "$CONFIG_MODE" == easy ]] || return 0
    local answer python_cmd key manage_var
    local updates=()
    read -r -p "Save successful choices in config? (y/N) " answer || return 0
    [[ "$answer" =~ ^[Yy]$ ]] || return 0
    if { $STEP_2 || $STEP_11; } && $MANAGE_PYTORCH; then updates+=("PYTORCH_WHEEL_VARIANT=$PYTORCH_WHEEL_VARIANT"); fi
    if $STEP_5 && $MANAGE_COMFYUI; then updates+=("DEFAULT_COMFYUI_VERSION=$INPUT_COMFYUI_VERSION"); fi
    if $STEP_5; then
        for key in MODELS INPUT OUTPUT USER CUSTOM_NODES; do
            manage_var="MANAGE_SYMLINK_$key"
            key="SYMLINK_$key"
            ${!manage_var} && updates+=("$key=${!key}")
        done
    fi
    if { $STEP_2 || $STEP_4 || $STEP_5 || $STEP_8 || $STEP_10 || $STEP_11; } && $MANAGE_FRONTEND; then
        updates+=("INSTALL_COMFYUI_FRONTEND=$INSTALL_COMFYUI_FRONTEND")
        $INSTALL_COMFYUI_FRONTEND && updates+=("DEFAULT_FRONTEND_VERSION=$COMFYUI_FRONTEND_VERSION")
    fi
    if $STEP_3 && $MANAGE_NUNCHAKU; then updates+=("INSTALL_NUNCHAKU=$INSTALL_NUNCHAKU"); fi
    if $STEP_9 && [[ "$CUDA_TOOLKIT_POLICY" != preserve ]]; then updates+=("INSTALL_MATCHING_CUDA_TOOLKIT=$INSTALL_MATCHING_CUDA_TOOLKIT"); fi
    if $STEP_12 && $MANAGE_LAUNCHER; then
        updates+=("DEFAULT_ALIAS=$COMFYUI_ALIAS" "COMFYUI_LAUNCH_ARGS=$COMFYUI_LAUNCH_ARGS")
        if $MANAGE_FRONTEND && $INSTALL_COMFYUI_FRONTEND; then updates+=("PIN_FRONTEND_VERSION_IN_ALIAS=$PIN_FRONTEND_VERSION_IN_ALIAS"); fi
    fi
    python_cmd="$VENV_PATH/bin/python"
    [[ -x "$python_cmd" ]] || python_cmd=python3
    "$python_cmd" "$SUPPORT" save "$SETTINGS_FILE" linux "${updates[@]}" || warn "Could not save choices to $SETTINGS_FILE"
}

echo "Select installation steps (numbers, ranges, or 'a' for all — e.g., 7-11 or 1 5 7-9 or 5,12):"
echo ""
echo "  1) Python environment (pyenv + venv)"
echo "  2) PyTorch and base dependencies"
echo "  3) Nunchaku acceleration library"
echo "  4) Face recognition libraries"
echo "  5) ComfyUI core"
echo "  6) Install local ComfyUI MCP server (included in 'a': $INSTALL_COMFY_MCP)"
echo "  7) Clone custom nodes"
echo "  8) Install custom node dependencies"
echo "  9) Performance libraries (llama-cpp, flash-attn, sageattention)"
echo " 10) Upgrade and pin package versions"
echo " 11) Enforce final package versions"
echo " 12) Configure shell aliases ($COMFYUI_ALIAS, $ENVACT_ALIAS)"
echo " 13) Compatibility audit and curated repair"
echo ""
echo "Unavailable steps:"
$MANAGE_PYTHON || echo "  1) Python version is preserved"
$MANAGE_PYTORCH || echo "  2) PyTorch stack is preserved"
$NUNCHAKU_AVAILABLE || echo "  3) $NUNCHAKU_UNAVAILABLE_REASON"
$MANAGE_COMFYUI || echo "  5) ComfyUI checkout is preserved"
$MANAGE_LAUNCHER || echo " 12) Launchers are preserved"
echo ""
echo "  a) All steps (default)"
echo ""
read -p "Your selection [a]: " STEP_SELECTION
STEP_SELECTION=${STEP_SELECTION:-a}

# Initialize step flags
STEP_1=false
STEP_2=false
STEP_3=false
STEP_4=false
STEP_5=false
STEP_6=false
STEP_7=false
STEP_8=false
STEP_9=false
STEP_10=false
STEP_11=false
STEP_12=false
STEP_13=false

# Normalize commas to spaces so "5,12" and "5 12" both work
STEP_SELECTION=$(echo "$STEP_SELECTION" | tr ',' ' ')

# Parse selection
if [[ "$STEP_SELECTION" == "a" ]]; then
    STEP_1=true
    STEP_2=true
    STEP_3=$INSTALL_NUNCHAKU  # Only install Nunchaku if enabled (NVIDIA GPU required)
    STEP_4=true
    STEP_5=true
    STEP_6=$INSTALL_COMFY_MCP
    STEP_7=true
    STEP_8=true
    STEP_9=true
    STEP_10=true
    STEP_11=true
    STEP_12=true
    STEP_13=true
else
    # Expand ranges (e.g., "7-11" → "7 8 9 10 11") and individual numbers
    EXPANDED=""
    for token in $STEP_SELECTION; do
        if [[ "$token" =~ ^([0-9]+)-([0-9]+)$ ]]; then
            start="${BASH_REMATCH[1]}"
            end="${BASH_REMATCH[2]}"
            for ((i=start; i<=end; i++)); do
                EXPANDED="$EXPANDED $i"
            done
        else
            EXPANDED="$EXPANDED $token"
        fi
    done

    for num in $EXPANDED; do
        case $num in
            1) STEP_1=true ;;
            2) STEP_2=true ;;
            3) STEP_3=true ;;
            4) STEP_4=true ;;
            5) STEP_5=true ;;
            6) STEP_6=true ;;
            7) STEP_7=true ;;
            8) STEP_8=true ;;
            9) STEP_9=true ;;
            10) STEP_10=true ;;
            11) STEP_11=true ;;
            12) STEP_12=true ;;
            13) STEP_13=true ;;
            *) echo "Unknown option: $num" ;;
        esac
    done
fi

# Disable selected work whose configuration was explicitly preserved.
disable_step() {
    local step_var="$1"
    local reason="$2"
    if ${!step_var}; then
        warn "Step ${step_var#STEP_} unavailable: $reason"
        printf -v "$step_var" '%s' false
    fi
}

$MANAGE_PYTHON || disable_step STEP_1 "Python version is preserved"
$MANAGE_PYTORCH || disable_step STEP_2 "the installed PyTorch stack is preserved"
$NUNCHAKU_AVAILABLE || disable_step STEP_3 "$NUNCHAKU_UNAVAILABLE_REASON"
$MANAGE_COMFYUI || disable_step STEP_5 "ComfyUI checkout management is preserved"
$MANAGE_LAUNCHER || disable_step STEP_12 "launcher alias, arguments, or pinning are preserved"

ANY_SELECTED=false
for step_var in STEP_{1..13}; do
    ${!step_var} && ANY_SELECTED=true
done
NODE_URLS=()
if $STEP_7; then
    declare -A node_destinations
    line_number=0
    while IFS= read -r line || [[ -n "$line" ]]; do
        ((++line_number))
        trim "${line#$'\xef\xbb\xbf'}"; url="${REPLY%/}"
        [[ -z "$url" || "$url" == \#* ]] && continue
        repo_pattern='^https://[^/?#[:space:]]+/([^/?#[:space:]]+/)*([a-zA-Z0-9_-][a-zA-Z0-9._-]*)$'
        [[ "$url" =~ $repo_pattern ]] || { echo "$NODE_LIST:$line_number: invalid repository URL: $url" >&2; exit 1; }
        repo="${BASH_REMATCH[2],,}"; repo="${repo%.git}"
        normalized="${url,,}"; normalized="${normalized%.git}"
        if [[ -v 'node_destinations[$repo]' ]]; then
            [[ "${node_destinations[$repo]}" == "$normalized" ]] || { echo "$NODE_LIST:$line_number: multiple repositories named $repo" >&2; exit 1; }
            continue
        fi
        node_destinations[$repo]="$normalized"
        NODE_URLS+=("$url")
    done < "$NODE_LIST"
fi

if ! $ANY_SELECTED; then
    echo "No available steps remain after applying the configuration." >&2
    exit 1
fi

NEEDS_VENV=false
for step_var in STEP_{2..13}; do
    ${!step_var} && NEEDS_VENV=true
done
if $NEEDS_VENV && ! $STEP_1 && [ ! -f "$VENV_PATH/bin/activate" ] && [ "${COMFY_INSTALLER_TEST_VENV_PRESENT:-0}" != "1" ]; then
    echo "Selected steps require an existing virtual environment at $VENV_PATH because step 1 was omitted." >&2
    exit 1
fi

NEEDS_COMFYUI=false
for step_var in STEP_7 STEP_8 STEP_9 STEP_12; do
    ${!step_var} && NEEDS_COMFYUI=true
done
COMFYUI_DIR="$COMFYUI_PARENT_DIR/$COMFYUI_DIR_NAME"
if $NEEDS_COMFYUI && ! $STEP_5 && [ ! -d "$COMFYUI_DIR" ] && [ "${COMFY_INSTALLER_TEST_COMFYUI_PRESENT:-0}" != "1" ]; then
    echo "Selected steps require an existing ComfyUI checkout at $COMFYUI_DIR because step 5 was omitted." >&2
    exit 1
fi

# Display selected steps
echo ""
echo "Selected steps:"
$STEP_1 && echo "  ✓ Python environment"
$STEP_2 && echo "  ✓ PyTorch and base dependencies"
$STEP_3 && echo "  ✓ Nunchaku"
$STEP_4 && echo "  ✓ Face recognition libraries"
$STEP_5 && echo "  ✓ ComfyUI core"
$STEP_6 && echo "  ✓ Local ComfyUI MCP server"
$STEP_7 && echo "  ✓ Clone custom nodes"
$STEP_8 && echo "  ✓ Custom node dependencies"
$STEP_9 && echo "  ✓ Performance libraries"
$STEP_10 && echo "  ✓ Upgrade/pin packages"
$STEP_11 && echo "  ✓ Enforce final versions"
$STEP_12 && echo "  ✓ Configure shell aliases"
$STEP_13 && echo "  ✓ Compatibility audit and curated repair"
echo ""
read -r -p "Continue with these steps? (y/N) " REPLY
if [[ ! $REPLY =~ ^[Yy]$ ]]; then
    RUN_CANCELLED=true
    echo "Installation cancelled."
    exit 0
fi
echo ""

if [ "${COMFY_INSTALLER_TEST_MODE:-0}" = "1" ]; then
    echo "Test mode: selected steps were simulated."
    offer_save_defaults
    exit 0
fi

# ============================================================================
# Activate existing virtual environment if present
# ============================================================================
# If running environment-dependent steps without step 1, activate the existing venv.
if [ -d "$VENV_PATH" ] && [ -f "$VENV_PATH/bin/activate" ]; then
    if ! $STEP_1; then
        echo "Found existing virtual environment at $VENV_PATH"
        echo "Activating virtual environment..."
        source "$VENV_PATH/bin/activate"
        echo "✓ Virtual environment activated"
        echo ""
    fi
fi

# ============================================================================
# [1/13] Python Environment Setup
# ============================================================================
if $STEP_1; then
    CURRENT_STEP="step 1"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  [1/13] Setting up Python Environment"
echo "═══════════════════════════════════════════════════════════════════"
echo ""

# Check if pyenv is installed
if ! command -v pyenv &> /dev/null; then
    echo "[Setup] pyenv not found. Installing pyenv..."
    
    # Detect package manager and install pyenv dependencies
    echo "Detecting package manager..."
    if command -v apt-get &> /dev/null; then
        echo "Detected: Debian/Ubuntu (apt-get)"
        echo "Installing pyenv dependencies (requires sudo)..."
        sudo apt-get update
        sudo apt-get install -y make build-essential libssl-dev zlib1g-dev \
            libbz2-dev libreadline-dev libsqlite3-dev wget curl llvm \
            libncursesw5-dev xz-utils tk-dev libxml2-dev libxmlsec1-dev \
            libffi-dev liblzma-dev
    elif command -v dnf &> /dev/null; then
        echo "Detected: Fedora/RHEL (dnf)"
        echo "Installing pyenv dependencies (requires sudo)..."
        # Check if dnf5 or dnf4 (dnf5 uses 'group install' and lowercase group names)
        if dnf --version 2>&1 | grep -q "^dnf5"; then
            sudo dnf group install -y development-tools
        else
            sudo dnf groupinstall -y "Development Tools"
        fi
        sudo dnf install -y gcc make patch zlib-devel bzip2 bzip2-devel \
            readline-devel sqlite sqlite-devel openssl-devel tk-devel \
            libffi-devel xz-devel libuuid-devel gdbm-devel libnsl2-devel
    elif command -v yum &> /dev/null; then
        echo "Detected: CentOS/RHEL (yum)"
        echo "Installing pyenv dependencies (requires sudo)..."
        sudo yum groupinstall -y "Development Tools"
        sudo yum install -y gcc make patch zlib-devel bzip2 bzip2-devel \
            readline-devel sqlite sqlite-devel openssl-devel tk-devel \
            libffi-devel xz-devel
    elif command -v pacman &> /dev/null; then
        echo "Detected: Arch Linux (pacman)"
        echo "Installing pyenv dependencies (requires sudo)..."
        sudo pacman -Syu --needed --noconfirm base-devel openssl zlib xz tk
    elif command -v zypper &> /dev/null; then
        echo "Detected: openSUSE (zypper)"
        echo "Installing pyenv dependencies (requires sudo)..."
        sudo zypper install -y gcc make patch zlib-devel bzip2 libbz2-devel \
            readline-devel sqlite3 sqlite3-devel libopenssl-devel tk-devel \
            libffi-devel xz-devel
    else
        warn "WARNING: Could not detect package manager"
        echo "   Supported: apt-get, dnf, yum, pacman, zypper"
        echo "   Attempting to install pyenv anyway (may fail without dependencies)"
        echo ""
        read -p "Continue without installing dependencies? (y/N) " -n 1 -r
        echo
        if [[ ! $REPLY =~ ^[Yy]$ ]]; then
            RUN_CANCELLED=true
            echo "Installation cancelled. Please install pyenv dependencies manually."
            exit 1
        fi
    fi
    
    # Check if pyenv directory already exists
    if [ -d "$PYENV_ROOT" ]; then
        echo "✓ Found existing pyenv installation at $PYENV_ROOT"
        echo "  Using existing pyenv installation"
    else
        # Install pyenv
        echo "Installing pyenv..."
        curl https://pyenv.run | bash
    fi
    
    # Add pyenv to PATH for this session
    export PYENV_ROOT="$PYENV_ROOT"
    export PATH="$PYENV_ROOT/bin:$PATH"
    eval "$(pyenv init -)"
    
    echo "✓ pyenv configured successfully"
    
    # Detect shell config file
    if [ -n "$BASH_VERSION" ]; then
        SHELL_CONFIG="$HOME/.bashrc"
    elif [ -n "$ZSH_VERSION" ]; then
        SHELL_CONFIG="$HOME/.zshrc"
    else
        SHELL_CONFIG="$HOME/.profile"
    fi
    
    # Check if pyenv initialization is already in config
    if [ -f "$SHELL_CONFIG" ] && grep -q 'PYENV_ROOT' "$SHELL_CONFIG"; then
        echo "✓ pyenv already configured in $SHELL_CONFIG"
    else
        echo "Adding pyenv initialization to $SHELL_CONFIG..."
        cat >> "$SHELL_CONFIG" << 'EOF'

# pyenv initialization
export PYENV_ROOT="$HOME/.pyenv"
export PATH="$PYENV_ROOT/bin:$PATH"
eval "$(pyenv init -)"
EOF
        echo "✓ pyenv initialization added to $SHELL_CONFIG"
        warn "IMPORTANT: Run 'source $SHELL_CONFIG' or restart your shell"
    fi
    echo ""
else
    echo "✓ pyenv is already installed"
    # Initialize pyenv for current session
    export PYENV_ROOT="$PYENV_ROOT"
    export PATH="$PYENV_ROOT/bin:$PATH"
    eval "$(pyenv init -)"
fi

# Check if the required Python version is installed
if ! pyenv versions --bare | grep -q "^${PYTHON_VERSION}$"; then
    echo "[Setup] Installing Python $PYTHON_VERSION via pyenv..."
    pyenv install "$PYTHON_VERSION"
    echo "✓ Python $PYTHON_VERSION installed"
else
    echo "✓ Python $PYTHON_VERSION already installed"
fi

# Set local Python version
echo "[Setup] Setting Python version to $PYTHON_VERSION..."
mkdir -p -- "$BASE_PATH"
cd -- "$BASE_PATH"
pyenv local "$PYTHON_VERSION"

# Verify Python version
CURRENT_PYTHON=$(python --version 2>&1 | awk '{print $2}')
echo "✓ Using Python $CURRENT_PYTHON"

# Extract Python version for wheel compatibility (e.g., 3.12.10 -> cp312)
PYTHON_MAJOR_MINOR=$(python -c 'import sys; print(f"{sys.version_info.major}{sys.version_info.minor}")')
PYTHON_WHEEL_TAG="cp${PYTHON_MAJOR_MINOR}"
echo "✓ Python wheel tag: $PYTHON_WHEEL_TAG"

# Validate Python version compatibility
SUPPORTED_VERSIONS=("cp310" "cp311" "cp312" "cp313" "cp314")
if [[ ! " ${SUPPORTED_VERSIONS[@]} " =~ " ${PYTHON_WHEEL_TAG} " ]]; then
    warn "WARNING: Python ${CURRENT_PYTHON} (${PYTHON_WHEEL_TAG}) may not have prebuilt wheels"
    echo "   Supported versions: Python 3.10, 3.11, 3.12, 3.13, 3.14"
    echo "   Installation will attempt fallback methods but may take longer or fail"
    echo ""
    read -p "Continue anyway? (y/N) " -n 1 -r
    echo
    if [[ ! $REPLY =~ ^[Yy]$ ]]; then
        RUN_CANCELLED=true
        echo "Installation cancelled. Please use Python 3.10, 3.11, 3.12, 3.13, or 3.14"
        exit 1
    fi
fi

# Check if venv exists, create if not
if [ ! -d "$VENV_PATH" ]; then
    echo "[1/13] Creating virtual environment at $VENV_PATH..."
    python -m venv "$VENV_PATH"
    echo "✓ Virtual environment created"
else
    echo "✓ Virtual environment already exists at $VENV_PATH"
fi

# Activate the virtual environment
echo "Activating virtual environment..."
source "$VENV_PATH/bin/activate"
echo "✓ Virtual environment activated"

# Install uv (ultra-fast pip replacement)
echo "Installing uv package manager..."
pip install --upgrade uv
echo "✓ uv installed successfully"

fi  # End STEP_1

# ============================================================================
# Inspect unmanaged versions only when selected dependency work needs exact
# constraints. A missing preserved package gets an impossible local constraint,
# so dependency resolution fails instead of silently installing it.
METADATA_REQUIRED=false
for step_var in STEP_2 STEP_3 STEP_4 STEP_5 STEP_6 STEP_8 STEP_9 STEP_10 STEP_11 STEP_13; do
    ${!step_var} && METADATA_REQUIRED=true
done

installed_distribution_version() {
    local distribution="$1"
    if [ ! -x "$VENV_PATH/bin/python" ]; then
        return 1
    fi
    "$VENV_PATH/bin/python" -c 'import importlib.metadata,sys; print(importlib.metadata.version(sys.argv[1]))' "$distribution" 2>/dev/null
}

if $METADATA_REQUIRED; then
    PYTHON_WHEEL_TAG=$(python -c 'import sys; print(f"cp{sys.version_info.major}{sys.version_info.minor}")')
    if ! $MANAGE_PYTORCH; then
        PYTORCH_FULL_VERSION=$(installed_distribution_version torch || echo "0+preserve")
        TORCHVISION_FULL_VERSION=$(installed_distribution_version torchvision || echo "0+preserve")
        TORCHAUDIO_FULL_VERSION=$(installed_distribution_version torchaudio || echo "0+preserve")
        INSTALLED_TORCH_BASE="${PYTORCH_FULL_VERSION%%+*}"
        PYTORCH_MAJOR_MINOR="${INSTALLED_TORCH_BASE%.*}"
        INSTALLED_BACKEND_METADATA=$(python -c 'import torch; print(f"nvidia:{torch.version.cuda}" if torch.version.cuda else (f"rocm:{torch.version.hip}" if torch.version.hip else "cpu"))' 2>/dev/null || echo unknown)
        case "$INSTALLED_BACKEND_METADATA" in
            nvidia:*)
                HARDWARE_BACKEND="nvidia"
                INSTALLED_CUDA_VERSION="${INSTALLED_BACKEND_METADATA#nvidia:}"
                PYTORCH_WHEEL_VARIANT="cu${INSTALLED_CUDA_VERSION//./}"
                PYTORCH_INDEX_URL="https://download.pytorch.org/whl/${PYTORCH_WHEEL_VARIANT}"
                ;;
            rocm:*)
                HARDWARE_BACKEND="rocm"
                INSTALLED_ROCM_VERSION="${INSTALLED_BACKEND_METADATA#rocm:}"
                PYTORCH_WHEEL_VARIANT="rocm$(printf '%s' "$INSTALLED_ROCM_VERSION" | cut -d. -f1,2)"
                PYTORCH_INDEX_URL="https://download.pytorch.org/whl/${PYTORCH_WHEEL_VARIANT}"
                ;;
            cpu) HARDWARE_BACKEND="cpu"; PYTORCH_WHEEL_VARIANT="cpu" ;;
            *) HARDWARE_BACKEND="unknown" ;;
        esac
        echo "ℹ️  Preserving installed PyTorch metadata: $PYTORCH_FULL_VERSION"
        echo "ℹ️  Detected installed hardware backend: $HARDWARE_BACKEND"
    fi

fi

# Every installer-initiated uv transaction uses the same package policy.
{
    for pin in "${PACKAGE_PINS[@]}"; do printf '%s\n' "$pin"; done
    printf '%s\n' "torch==$PYTORCH_FULL_VERSION" "torchvision==$TORCHVISION_FULL_VERSION" "torchaudio==$TORCHAUDIO_FULL_VERSION"
} > "$CONSTRAINTS_FILE"

# [2/13] Install PyTorch
# ============================================================================
if $STEP_2; then
    CURRENT_STEP="step 2"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  [2/13] Installing PyTorch and Base Dependencies"
echo "═══════════════════════════════════════════════════════════════════"
echo ""

# Install PyTorch
# Note: PyTorch version is configurable via PYTORCH_FULL_VERSION variable
# Ensure nunchaku and flash-attn wheels are available for selected PyTorch version
echo "Installing PyTorch ${PYTORCH_FULL_VERSION}..."
install_packages "torch==$PYTORCH_FULL_VERSION" "torchvision==$TORCHVISION_FULL_VERSION" "torchaudio==$TORCHAUDIO_FULL_VERSION" --index-url "$PYTORCH_INDEX_URL"

fi  # End STEP_2

# ============================================================================
# [3/13] Install Nunchaku
# ============================================================================
if $STEP_3; then
    CURRENT_STEP="step 3"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  [3/13] Installing Nunchaku Acceleration Library"
echo "═══════════════════════════════════════════════════════════════════"
echo ""

# Compute the wheel tag when step 3 is run against an existing environment
# without rerunning the Python setup step.
if [ -z "${PYTHON_WHEEL_TAG:-}" ]; then
    PYTHON_MAJOR_MINOR=$(python -c 'import sys; print(f"{sys.version_info.major}{sys.version_info.minor}")')
    PYTHON_WHEEL_TAG="cp${PYTHON_MAJOR_MINOR}"
    echo "✓ Python wheel tag: $PYTHON_WHEEL_TAG"
fi

# Install the official Nunchaku AI wheel matching the configured CUDA, PyTorch,
# and Python versions. Do not fall back to PyPI: it contains an unrelated
# package with the same distribution name.
if [ -z "$NUNCHAKU_CUDA_VARIANT" ]; then
    echo "❌ Nunchaku ${NUNCHAKU_VERSION} has no official wheel for PyTorch variant ${PYTORCH_WHEEL_VARIANT}." >&2
    echo "   Supported NVIDIA variants: cu128 and cu130." >&2
    exit 1
fi

if [[ " $NUNCHAKU_SUPPORTED_TORCH_VERSIONS " != *" $PYTORCH_MAJOR_MINOR "* ]]; then
    echo "❌ Nunchaku ${NUNCHAKU_VERSION} ${NUNCHAKU_CUDA_VARIANT} has no official wheel for PyTorch ${PYTORCH_MAJOR_MINOR}." >&2
    echo "   Supported PyTorch versions: ${NUNCHAKU_SUPPORTED_TORCH_VERSIONS}" >&2
    exit 1
fi

if [[ " $NUNCHAKU_SUPPORTED_PYTHON_TAGS " != *" $PYTHON_WHEEL_TAG "* ]]; then
    echo "❌ Nunchaku ${NUNCHAKU_VERSION} has no official wheel for Python ${PYTHON_WHEEL_TAG}." >&2
    echo "   Supported Python wheel tags: ${NUNCHAKU_SUPPORTED_PYTHON_TAGS}" >&2
    exit 1
fi

echo "Installing nunchaku ${NUNCHAKU_VERSION} (${NUNCHAKU_CUDA_VARIANT}) for PyTorch ${PYTORCH_MAJOR_MINOR} (Python ${PYTHON_WHEEL_TAG})..."
NUNCHAKU_WHEEL="https://github.com/nunchaku-ai/nunchaku/releases/download/v${NUNCHAKU_VERSION}/nunchaku-${NUNCHAKU_VERSION}+${NUNCHAKU_CUDA_VARIANT}torch${PYTORCH_MAJOR_MINOR}-${PYTHON_WHEEL_TAG}-${PYTHON_WHEEL_TAG}-linux_x86_64.whl"
if ! install_packages "$NUNCHAKU_WHEEL"; then
    echo "❌ Failed to install the official Nunchaku wheel:" >&2
    echo "   $NUNCHAKU_WHEEL" >&2
    echo "   No PyPI fallback was attempted because the package named 'nunchaku' there is unrelated." >&2
    exit 1
fi

fi  # End STEP_3

# ============================================================================
# [4/13] Install Face Recognition and Runtime Libraries
# ============================================================================
if $STEP_4; then
    CURRENT_STEP="step 4"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  [4/13] Installing Face Recognition and Runtime Libraries"
echo "═══════════════════════════════════════════════════════════════════"
echo ""


# Install packages that may pull wrong dependencies (install early to override later)
echo "Installing face recognition and runtime libraries..."
echo "Using package constraints from $SETTINGS_FILE"
install_packages facexlib
install_packages insightface
install_packages onnxruntime
install_packages onnxruntime-gpu
install_packages comfy-cli
install_packages "bitsandbytes>=0.46.1"
install_packages tensorflow
install_packages hf-xet
install_packages requests
install_packages pilgram
install_packages tf-keras

# Install facenet_pytorch
echo "Installing facenet_pytorch"
install_packages facenet_pytorch


fi  # End STEP_4

# ============================================================================
# [5/13] Install ComfyUI
# ============================================================================
if $STEP_5; then
    CURRENT_STEP="step 5"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  [5/13] Installing ComfyUI Core"
echo "═══════════════════════════════════════════════════════════════════"
echo ""

COMFYUI_DIR="${COMFYUI_PARENT_DIR}/${COMFYUI_DIR_NAME}"

# Check if ComfyUI is already cloned
if [ ! -d "$COMFYUI_DIR/.git" ]; then
    echo "Cloning ComfyUI repository to $COMFYUI_DIR..."
    mkdir -p "$COMFYUI_PARENT_DIR"
    cd "$COMFYUI_PARENT_DIR"
    git clone https://github.com/comfyanonymous/ComfyUI.git "$COMFYUI_DIR_NAME"
    COMFYUI_WAS_CLONED=true
    
    # Checkout specific version if specified
    if [ -n "$COMFYUI_VERSION" ]; then
        echo "Checking out ComfyUI version: $COMFYUI_VERSION"
        cd "$COMFYUI_DIR"
        git checkout "$COMFYUI_VERSION"
    fi
else
    echo "✓ ComfyUI already exists at $COMFYUI_DIR"
    
    # Checkout specific version if specified and not already on it
    if [ -n "$COMFYUI_VERSION" ]; then
        cd "$COMFYUI_DIR"
        # Get current commit SHA
        CURRENT_COMMIT=$(git rev-parse HEAD)
        
        # Try to resolve target version to commit SHA
        TARGET_COMMIT=""
        if git rev-parse --verify "$COMFYUI_VERSION" >/dev/null 2>&1; then
            TARGET_COMMIT=$(git rev-parse --verify "$COMFYUI_VERSION")
        else
            # If we can't resolve locally, fetch and try again
            echo "Fetching updates to resolve version: $COMFYUI_VERSION"
            git fetch origin
            if git rev-parse --verify "$COMFYUI_VERSION" >/dev/null 2>&1; then
                TARGET_COMMIT=$(git rev-parse --verify "$COMFYUI_VERSION")
            fi
        fi
        
        if [ -z "$TARGET_COMMIT" ]; then
            echo "Warning: Could not resolve version '$COMFYUI_VERSION'."
            echo "Please verify this version exists in the repository (check tags/branches/commits)."
            echo "Attempting checkout anyway..."
            git checkout "$COMFYUI_VERSION"
        elif [ "$CURRENT_COMMIT" != "$TARGET_COMMIT" ]; then
            echo "Checking out ComfyUI version: $COMFYUI_VERSION"
            git checkout "$COMFYUI_VERSION"
        else
            echo "✓ Already on version: $COMFYUI_VERSION"
        fi
    fi
fi

# Install ComfyUI base requirements
echo ""
echo "Installing ComfyUI dependencies..."
cd "$COMFYUI_DIR"

echo "Using package constraints from $SETTINGS_FILE"
install_packages -r requirements.txt

fi  # End STEP_5

# ============================================================================
# Configure Shared/Local ComfyUI Directories
# ============================================================================

# Ensure COMFYUI_DIR is set (may not be if STEP_5 was skipped)
COMFYUI_DIR="${COMFYUI_DIR:-${COMFYUI_PARENT_DIR}/${COMFYUI_DIR_NAME}}"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  Configuring Shared and Local Directories"
echo "═══════════════════════════════════════════════════════════════════"
echo ""

directory_contains_only_pristine_repo_content() {
    local directory="$1"
    local repo_root="$2"
    local entry
    local repo_relative_path

    git -C "$repo_root" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 1

    while IFS= read -r -d '' entry; do
        repo_relative_path="${entry#"$repo_root"/}"
        if ! git -C "$repo_root" ls-files --error-unmatch -- "$repo_relative_path" >/dev/null 2>&1; then
            return 1
        fi
        if ! git -C "$repo_root" diff --quiet HEAD -- "$repo_relative_path"; then
            return 1
        fi
    done < <(find "$directory" \( -type f -o -type l \) -print0)

    return 0
}

copy_missing_directory_content() {
    local source_path="$1"
    local destination_path="$2"
    local source_entry
    local destination_entry
    local entry_name

    while IFS= read -r -d '' source_entry; do
        entry_name="${source_entry##*/}"
        destination_entry="$destination_path/$entry_name"

        if [ -d "$source_entry" ] && [ ! -L "$source_entry" ]; then
            if [ ! -e "$destination_entry" ] && [ ! -L "$destination_entry" ]; then
                if ! mkdir -p "$destination_entry"; then
                    return 1
                fi
            fi

            if [ -d "$destination_entry" ] && [ ! -L "$destination_entry" ]; then
                if ! copy_missing_directory_content "$source_entry" "$destination_entry"; then
                    return 1
                fi
            fi
        elif [ ! -e "$destination_entry" ] && [ ! -L "$destination_entry" ]; then
            if ! cp -a "$source_entry" "$destination_entry"; then
                return 1
            fi
        fi
    done < <(find "$source_path" -mindepth 1 -maxdepth 1 -print0)

    return 0
}

configure_shared_directory() {
    local name="$1"
    local local_path="$2"
    local shared_path="$3"
    local enabled="$4"
    local new_install="${5:-false}"

    if [ "$enabled" != true ]; then
        if [ -L "$local_path" ]; then
            warn "$name: sharing is disabled, but an existing symlink is preserved: $local_path -> $(readlink "$local_path")"
            echo "   Remove the symlink manually if you want this installation to use a local directory."
        elif [ -d "$local_path" ]; then
            echo "✓ $name: using local directory $local_path"
        elif [ -e "$local_path" ]; then
            warn "$name: cannot create a local directory because a non-directory path exists at $local_path"
        else
            mkdir -p "$local_path"
            echo "✓ $name: created local directory $local_path"
        fi
        return
    fi

    "$VENV_PATH/bin/python" "$SUPPORT" check-shared "$local_path" "$shared_path" || return 1
    mkdir -p "$shared_path"

    if [ -L "$local_path" ]; then
        local current_target
        current_target=$(readlink "$local_path")
        if [ "$current_target" = "$shared_path" ]; then
            echo "✓ $name: already shared at $shared_path"
        else
            warn "$name: symlink points to $current_target; relinking to $shared_path"
            ln -sfnT -- "$shared_path" "$local_path"
            echo "✓ $name: fixed shared symlink"
        fi
        return
    fi

    if [ -d "$local_path" ]; then
        if [ -z "$(ls -A "$local_path" 2>/dev/null)" ]; then
            rmdir "$local_path"
        elif [ "$new_install" = true ] || directory_contains_only_pristine_repo_content "$local_path" "$COMFYUI_DIR"; then
            echo "→ $name: moving checkout files that are missing from $shared_path"
            if copy_missing_directory_content "$local_path" "$shared_path"; then
                rm -rf "$local_path"
            else
                warn "$name: merge failed; preserving the local directory and skipping the symlink"
                return
            fi
        elif [ -z "$(ls -A "$shared_path" 2>/dev/null)" ]; then
            echo "→ $name: copying existing local data to $shared_path"
            if cp -a "$local_path/." "$shared_path/"; then
                rm -rf "$local_path"
            else
                warn "$name: copy failed; preserving the local directory and skipping the symlink"
                return
            fi
        else
            warn "$name: local and shared directories both contain data; preserving both and skipping the symlink"
            echo "   Merge them manually, then rerun the installer."
            return
        fi
    elif [ -e "$local_path" ]; then
        warn "$name: cannot create a symlink because a non-directory path exists at $local_path"
        return
    fi

    ln -s "$shared_path" "$local_path"
    echo "✓ $name: shared $local_path -> $shared_path"
}

print_directory_state() {
    local name="$1"
    local path="$2"
    local enabled="$3"

    if [ -L "$path" ]; then
        if [ "$enabled" = true ]; then
            echo "  $name: Shared ($(readlink "$path"))"
        else
            echo "  $name: Existing symlink preserved ($(readlink "$path"))"
        fi
    else
        echo "  $name: Local ($path)"
    fi
}

$STEP_5 && $MANAGE_SYMLINK_MODELS && configure_shared_directory "Models" "$COMFYUI_DIR/models" "$USER_MODELS_PATH" "$SYMLINK_MODELS" "$COMFYUI_WAS_CLONED"
$STEP_5 && $MANAGE_SYMLINK_INPUT && configure_shared_directory "Input" "$COMFYUI_DIR/input" "$USER_INPUT_PATH" "$SYMLINK_INPUT" "$COMFYUI_WAS_CLONED"
$STEP_5 && $MANAGE_SYMLINK_OUTPUT && configure_shared_directory "Output" "$COMFYUI_DIR/output" "$USER_OUTPUT_PATH" "$SYMLINK_OUTPUT" "$COMFYUI_WAS_CLONED"
$STEP_5 && $MANAGE_SYMLINK_USER && configure_shared_directory "User Data" "$COMFYUI_DIR/user" "$USER_USERDATA_PATH" "$SYMLINK_USER" "$COMFYUI_WAS_CLONED"
$STEP_5 && $MANAGE_SYMLINK_CUSTOM_NODES && configure_shared_directory "Custom Nodes" "$COMFYUI_DIR/custom_nodes" "$USER_CUSTOM_NODES_PATH" "$SYMLINK_CUSTOM_NODES" "$COMFYUI_WAS_CLONED"

# ============================================================================
# [6/13] Local ComfyUI MCP server
# ============================================================================
if $STEP_6; then
    CURRENT_STEP="step 6"
    echo "[6/13] Installing local ComfyUI MCP server"
    if ! "$VENV_PATH/bin/python" "$SUPPORT" install-comfy-mcp "$COMFYUI_DIR" \
            "$SCRIPT_DIR/mcp-config" "$RUN_LOG" "${MCP_POLICY_ARGS[@]}"; then
        $STEP_13 || exit 1
        MCP_SETUP_FAILED=true
        warn "MCP setup failed. The selected steps will continue through the audit and the run will exit with an error."
    fi
fi

# ============================================================================
# [7/13] Clone Custom Nodes
# ============================================================================
if $STEP_7; then
    CURRENT_STEP="step 7"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  [7/13] Cloning Custom Nodes"
echo "═══════════════════════════════════════════════════════════════════"
echo ""

# Ensure COMFYUI_DIR is set (may not be if STEP_5 was skipped)
COMFYUI_DIR="${COMFYUI_DIR:-${COMFYUI_PARENT_DIR}/${COMFYUI_DIR_NAME}}"

CUSTOM_NODES_DIR="$COMFYUI_DIR/custom_nodes"

# Create custom_nodes directory if it doesn't exist
mkdir -p "$CUSTOM_NODES_DIR"
cd "$CUSTOM_NODES_DIR"

# Function to clone a custom node if not already present
# Uses lowercase directory names to match ComfyUI-Manager convention
clone_if_missing() {
    local repo_url="$1"
    local repo_name_original repo_name disabled_match legacy_disabled_match
    repo_name_original=$(basename "$repo_url" .git)
    repo_name=$(echo "$repo_name_original" | tr '[:upper:]' '[:lower:]')
    disabled_match=""
    legacy_disabled_match=""

    if [ -d "$CUSTOM_NODES_DIR/.disabled" ]; then
        disabled_match=$(find "$CUSTOM_NODES_DIR/.disabled" -mindepth 1 -maxdepth 1 -type d -iname "$repo_name" -print -quit 2>/dev/null || true)
    fi
    legacy_disabled_match=$(find "$CUSTOM_NODES_DIR" -mindepth 1 -maxdepth 1 -type d -iname "${repo_name}.disabled" -print -quit 2>/dev/null || true)

    if [ -d "$repo_name/.git" ]; then
        echo "✓ $repo_name already exists"
    elif [ -d "$repo_name" ]; then
        warn "$repo_name already exists but is not a Git checkout; preserving it as unmanaged"
    elif [ -d "$repo_name_original/.git" ] && [ "$repo_name_original" != "$repo_name" ]; then
        echo "→ Renaming $repo_name_original → $repo_name (lowercase)"
        mv "$repo_name_original" "$repo_name"
    elif [ -d "$repo_name_original" ]; then
        warn "$repo_name_original already exists but is not a Git checkout; preserving it as unmanaged"
    elif [ -n "$disabled_match" ]; then
        echo "⊘ $repo_name is disabled by ComfyUI-Manager; leaving $disabled_match untouched"
    elif [ -n "$legacy_disabled_match" ]; then
        echo "⊘ $repo_name has a legacy .disabled directory; leaving $legacy_disabled_match untouched"
    else
        echo "→ Cloning $repo_name..."
        git clone "$repo_url" "$repo_name" || warn "Failed to clone $repo_name"
    fi
}

for url in "${NODE_URLS[@]}"; do clone_if_missing "$url"; done

fi  # End STEP_7

# ============================================================================
# [8/13] Install Custom Node Dependencies
# ============================================================================
if $STEP_8; then
    CURRENT_STEP="step 8"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  [8/13] Installing Custom Node Dependencies"
echo "═══════════════════════════════════════════════════════════════════"
echo ""

# Ensure COMFYUI_DIR and CUSTOM_NODES_DIR are set
COMFYUI_DIR="${COMFYUI_DIR:-${COMFYUI_PARENT_DIR}/${COMFYUI_DIR_NAME}}"
CUSTOM_NODES_DIR="${CUSTOM_NODES_DIR:-$COMFYUI_DIR/custom_nodes}"


# Install dependencies for all custom nodes
echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "Installing dependencies for all custom nodes..."
echo "═══════════════════════════════════════════════════════════════════"
echo "Using package constraints from $SETTINGS_FILE"
if [ -d "$CUSTOM_NODES_DIR/.disabled" ]; then
    echo "⊘ Skipping ComfyUI-Manager disabled nodes in $CUSTOM_NODES_DIR/.disabled"
fi
node_constraints=()
if [[ ! -v 'package_names[numba]' ]]; then
    echo 'numba>=0.58.0' > "$RUN_TMP/node-constraints.txt"
    node_constraints=(--constraint "$RUN_TMP/node-constraints.txt")
fi
for node_dir in "$CUSTOM_NODES_DIR"/*; do
    [ -d "$node_dir" ] || continue
    node_name=$(basename "$node_dir")
    case "${node_name,,}" in
        *.disabled)
            echo "⊘ Skipping legacy disabled node: $node_name"
            continue
            ;;
    esac
    if [ -f "$node_dir/requirements.txt" ]; then
        echo ""
        echo "→ Installing dependencies for: $node_name"
        install_packages -r "$node_dir/requirements.txt" "${node_constraints[@]}" || warn "Some dependencies for $node_name failed (may be optional)"
    fi
done


fi  # End STEP_8

# ============================================================================
# [9/13] Install Performance Libraries
# ============================================================================
if $STEP_9; then
    CURRENT_STEP="step 9"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  [9/13] Installing Performance Libraries"
echo "═══════════════════════════════════════════════════════════════════"
echo ""


# Install llama-cpp-python
echo "Installing llama-cpp-python..."
install_packages "llama-cpp-python>=0.3.16"

if [ "$HARDWARE_BACKEND" = "nvidia" ]; then
    if [[ -v 'package_names[flash-attn]' ]]; then
        echo "Using the Flash Attention policy from config."
    else
        flash_usable=false
        case "$PYTORCH_WHEEL_VARIANT" in
            cu126|cu128)
                echo "Installing the exact official Flash Attention $FLASH_ATTN_VERSION wheel for PyTorch ${PYTORCH_MAJOR_MINOR} (Python ${PYTHON_WHEEL_TAG})..."
                FLASH_ATTN_WHEEL="https://github.com/Dao-AILab/flash-attention/releases/download/v${FLASH_ATTN_VERSION}/flash_attn-${FLASH_ATTN_VERSION}+cu12torch${PYTORCH_MAJOR_MINOR}cxx11abiTRUE-${PYTHON_WHEEL_TAG}-${PYTHON_WHEEL_TAG}-linux_x86_64.whl"
                if install_packages --reinstall --no-deps "$FLASH_ATTN_WHEEL" && verify_flash_attention_import; then
                    flash_usable=true
                    echo "✓ Flash Attention passed its import check"
                else
                    warn "No compatible official Flash Attention wheel was installed for this exact ABI."
                fi
                ;;
            *)
                echo "ℹ️  No official Flash Attention $FLASH_ATTN_VERSION wheel is configured for $PYTORCH_WHEEL_VARIANT."
                ;;
        esac
        if ! $flash_usable; then
            remove_flash_attention
            echo "ℹ️  Flash Attention is disabled; ComfyUI will use PyTorch attention."
        fi
    fi
    if ! verify_kornia_import; then
        remove_flash_attention
        if ! verify_kornia_import; then
            echo "❌ Kornia still fails to import after removing Flash Attention." >&2
            exit 1
        fi
    fi

    install_sage_attention
else
    echo "ℹ️  Removing CUDA-only attention accelerators for $HARDWARE_BACKEND"
    remove_flash_attention
    if [[ ! -v 'package_names[sageattention]' ]]; then uv pip uninstall sageattention >/dev/null 2>&1 || true; fi
fi


fi  # End STEP_9

# ============================================================================
# [10/13] Upgrade & Pin Package Versions
# ============================================================================
if $STEP_10; then
    CURRENT_STEP="step 10"
    echo ""
    echo "═══════════════════════════════════════════════════════════════════"
    echo "  [10/13] Upgrading & Pinning Package Versions"
    echo "═══════════════════════════════════════════════════════════════════"
    echo ""

    upgrade_args=()
    for name in "${!package_names[@]}"; do
        [[ "${package_names[$name]}" != pin ]] || upgrade_args+=(--upgrade-package "$name")
    done
    if [[ ! -v 'package_names[nvidia-ml-py]' ]]; then
        echo 'nvidia-ml-py>=12,<13' > "$RUN_TMP/upgrade-constraints.txt"
        upgrade_args+=(--constraint "$RUN_TMP/upgrade-constraints.txt")
    fi
    enforce_package_pins "${upgrade_args[@]}"
fi

# ============================================================================
# [11/13] Enforce Configured Package Versions
# ============================================================================
if $STEP_11; then
    CURRENT_STEP="step 11"
    echo ""
    echo "═══════════════════════════════════════════════════════════════════"
    echo "  [11/13] Enforcing Configured Package Versions"
    echo "═══════════════════════════════════════════════════════════════════"
    echo ""

    if $MANAGE_PYTORCH; then
        install_packages "torch==$PYTORCH_FULL_VERSION" "torchvision==$TORCHVISION_FULL_VERSION" "torchaudio==$TORCHAUDIO_FULL_VERSION" --index-url "$PYTORCH_INDEX_URL"
        "$VENV_PATH/bin/python" "$SUPPORT" verify "torch==$PYTORCH_FULL_VERSION" "torchvision==$TORCHVISION_FULL_VERSION" "torchaudio==$TORCHAUDIO_FULL_VERSION"
    fi
    enforce_package_pins
    echo "✓ Managed package versions enforced successfully"
fi

# ============================================================================
# [12/13] Configure Shell Aliases
# ============================================================================
if $STEP_12; then
    CURRENT_STEP="step 12"

echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  [12/13] Configuring Shell Aliases"
echo "═══════════════════════════════════════════════════════════════════"
echo ""

# Ensure COMFYUI_DIR is set (may not be if STEP_5 was skipped)
COMFYUI_DIR="${COMFYUI_DIR:-${COMFYUI_PARENT_DIR}/${COMFYUI_DIR_NAME}}"

LAUNCHER_SCRIPT="$COMFYUI_PARENT_DIR/start_${COMFYUI_ALIAS}.sh"
LAUNCH_ARG_WORDS=$("$VENV_PATH/bin/python" "$SUPPORT" launcher-args linux "$COMFYUI_LAUNCH_ARGS")
printf -v ACTIVATE_WORD '%q' "$VENV_PATH/bin/activate"
printf -v COMFY_DIR_WORD '%q' "$COMFYUI_DIR"
FRONTEND_REQUIREMENT=""
if $MANAGE_FRONTEND && $INSTALL_COMFYUI_FRONTEND && $PIN_FRONTEND_VERSION_IN_ALIAS; then
    FRONTEND_REQUIREMENT="comfyui-frontend-package==$COMFYUI_FRONTEND_VERSION"
fi

# Quote the whole alias for profile loading, after quoting its individual words for launch.
print_shell_alias() {
    local command="$2" quote="'" escaped_quote="'\\''"
    printf "alias %s='%s'\n" "$1" "${command//"$quote"/"$escaped_quote"}"
}

# Function to add or update aliases in a bash/zsh config file.
add_bash_aliases() {
    local config_file="$1"
    local config_name="$2"
    local added=0
    local alias_comment alias_definition alias_command="source $ACTIVATE_WORD"

    if [[ -n "$FRONTEND_REQUIREMENT" ]]; then
        alias_comment="# ComfyUI: ${COMFYUI_ALIAS} -> $COMFYUI_DIR (frontend $COMFYUI_FRONTEND_VERSION)"
        alias_command+=" && command python -m uv pip install -q --no-deps $FRONTEND_REQUIREMENT"
    else
        alias_comment="# ComfyUI: ${COMFYUI_ALIAS} -> $COMFYUI_DIR"
    fi
    alias_command+=" && cd $COMFY_DIR_WORD && command python main.py${LAUNCH_ARG_WORDS:+ $LAUNCH_ARG_WORDS}"
    alias_definition=$(print_shell_alias "$COMFYUI_ALIAS" "$alias_command")

    # Show existing ComfyUI-related aliases for context
    if [ -f "$config_file" ]; then
        local existing
        existing=$(grep -E "^alias (comfy|envact)" "$config_file" 2>/dev/null || true)
        if [ -n "$existing" ]; then
            echo "  Existing ComfyUI aliases in $config_name:"
            echo "$existing" | while IFS= read -r line; do echo "    $line"; done
            echo ""
        fi
    fi

    # An explicitly selected alias name is authoritative. The prompt suggests a
    # free name by default, but selecting an existing name should retarget it.
    if [ -f "$config_file" ] && grep -q "^alias ${COMFYUI_ALIAS}=" "$config_file"; then
        local temp_config
        temp_config=$(mktemp "${config_file}.tmp.XXXXXX")
        NEW_ALIAS="$alias_definition" NEW_COMMENT="$alias_comment" awk \
            -v comment_prefix="# ComfyUI: ${COMFYUI_ALIAS} -> " \
            -v alias_prefix="alias ${COMFYUI_ALIAS}=" '
                index($0, comment_prefix) == 1 { print ENVIRON["NEW_COMMENT"]; next }
                index($0, alias_prefix) == 1 { print ENVIRON["NEW_ALIAS"]; next }
                { print }
            ' "$config_file" > "$temp_config"
        chmod --reference="$config_file" "$temp_config"
        mv "$temp_config" "$config_file"
        echo "  ✓ Updated alias '${COMFYUI_ALIAS}' in $config_name"
        added=1
    else
        {
            echo ""
            echo "$alias_comment"
            printf '%s\n' "$alias_definition"
        } >> "$config_file"
        echo "  ✓ Added alias '${COMFYUI_ALIAS}' to $config_name"
        added=1
    fi

    # Add venv activation alias if it doesn't already exist
    if [ -f "$config_file" ] && grep -q "^alias ${ENVACT_ALIAS}=" "$config_file"; then
        echo "  ✓ Alias '${ENVACT_ALIAS}' already exists in $config_name — skipping"
    else
        {
            echo "# ComfyUI: ${ENVACT_ALIAS} -> $VENV_PATH"
            print_shell_alias "$ENVACT_ALIAS" "source $ACTIVATE_WORD"
        } >> "$config_file"
        echo "  ✓ Added alias '${ENVACT_ALIAS}' to $config_name"
        added=1
    fi

    if [ $added -eq 0 ]; then
        echo "  No changes needed in $config_name"
    fi
}

# Function to add or update Fish shell functions.
add_fish_functions() {
    local config_file="$1"
    local added=0
    local function_comment function_body fish_activate fish_checkout fish_args
    fish_activate=$("$VENV_PATH/bin/python" "$SUPPORT" launcher-args fish "" "$VENV_PATH/bin/activate.fish")
    fish_checkout=$("$VENV_PATH/bin/python" "$SUPPORT" launcher-args fish "" "$COMFYUI_DIR")
    fish_args=$("$VENV_PATH/bin/python" "$SUPPORT" launcher-args fish "$COMFYUI_LAUNCH_ARGS")
    function_body=$(
        printf 'function %s\n    source %s; or return\n' "$COMFYUI_ALIAS" "$fish_activate"
        if [[ -n "$FRONTEND_REQUIREMENT" ]]; then
            printf '    command python -m uv pip install -q --no-deps %s; or return\n' "$FRONTEND_REQUIREMENT"
        fi
        printf '    cd -- %s; or return\n' "$fish_checkout"
        printf '    command python main.py%s $argv\nend\n' "${fish_args:+ $fish_args}"
    )

    if [[ -n "$FRONTEND_REQUIREMENT" ]]; then
        function_comment="# ComfyUI: ${COMFYUI_ALIAS} -> $COMFYUI_DIR (frontend $COMFYUI_FRONTEND_VERSION)"
    else
        function_comment="# ComfyUI: ${COMFYUI_ALIAS} -> $COMFYUI_DIR (frontend not pinned on launch)"
    fi

    # Show existing ComfyUI-related functions for context
    if [ -f "$config_file" ]; then
        local existing
        existing=$(grep -E "^function (comfy|envact)" "$config_file" 2>/dev/null || true)
        if [ -n "$existing" ]; then
            echo "  Existing ComfyUI functions in Fish config:"
            echo "$existing" | while IFS= read -r line; do echo "    $line"; done
            echo ""
        fi
    fi

    # Update an existing selected function, mirroring Bash/Zsh alias behavior.
    if [ -f "$config_file" ] && grep -q "^function ${COMFYUI_ALIAS}\$" "$config_file"; then
        local temp_config
        temp_config=$(mktemp "${config_file}.tmp.XXXXXX")
        if ! NEW_COMMENT="$function_comment" NEW_FUNCTION="$function_body" awk \
            -v comment_prefix="# ComfyUI: ${COMFYUI_ALIAS} -> " \
            -v function_header="function ${COMFYUI_ALIAS}" \
            '
                index($0, comment_prefix) == 1 { print ENVIRON["NEW_COMMENT"]; next }
                $0 == function_header {
                    print ENVIRON["NEW_FUNCTION"]
                    replacing = 1
                    depth = 1
                    next
                }
                replacing {
                    if ($0 ~ /^[[:space:]]*(begin|for|function|if|switch|while)([[:space:]]|$)/) depth++
                    if ($0 ~ /^[[:space:]]*end([[:space:];]|$)/) {
                        depth--
                        if (depth == 0) replacing = 0
                    }
                    next
                }
                { print }
                END { if (replacing || depth != 0) exit 1 }
            ' "$config_file" > "$temp_config"; then
            rm -f "$temp_config"
            echo "  ❌ Could not safely update function '${COMFYUI_ALIAS}' in Fish config" >&2
            return 1
        fi
        chmod --reference="$config_file" "$temp_config"
        mv "$temp_config" "$config_file"
        echo "  ✓ Updated function '${COMFYUI_ALIAS}' in Fish config"
        added=1
    else
        {
            echo ""
            echo "$function_comment"
            printf '%s\n' "$function_body"
        } >> "$config_file"
        echo "  ✓ Added function '${COMFYUI_ALIAS}' to Fish config"
        added=1
    fi

    # Add venv activation function if it doesn't already exist
    if [ -f "$config_file" ] && grep -q "^function ${ENVACT_ALIAS}\$" "$config_file"; then
        echo "  ✓ Function '${ENVACT_ALIAS}' already exists in Fish config — skipping"
    else
        {
            echo "# ComfyUI: ${ENVACT_ALIAS} -> $VENV_PATH"
            echo "function ${ENVACT_ALIAS}"
            printf '    source %s\n' "$fish_activate"
            echo "end"
        } >> "$config_file"
        echo "  ✓ Added function '${ENVACT_ALIAS}' to Fish config"
        added=1
    fi

    if [ $added -eq 0 ]; then
        echo "  No changes needed in Fish config"
    fi
}

# Detect and configure all applicable shells
CONFIGS_UPDATED=0
CONFIGURED_SHELLS=""

# bash - Check both .bashrc and .bash_profile
if [ -f "$HOME/.bashrc" ] || [[ "$SHELL" == *"bash"* ]]; then
    echo "Configuring bash..."
    if [ ! -f "$HOME/.bashrc" ]; then
        touch "$HOME/.bashrc"
        echo "  Created $HOME/.bashrc"
    fi
    add_bash_aliases "$HOME/.bashrc" "~/.bashrc"
    CONFIGS_UPDATED=$((CONFIGS_UPDATED + 1))
    CONFIGURED_SHELLS="${CONFIGURED_SHELLS}~/.bashrc "
    echo ""
fi

# zsh
if [ -f "$HOME/.zshrc" ] || [[ "$SHELL" == *"zsh"* ]]; then
    echo "Configuring zsh..."
    if [ ! -f "$HOME/.zshrc" ]; then
        touch "$HOME/.zshrc"
        echo "  Created $HOME/.zshrc"
    fi
    add_bash_aliases "$HOME/.zshrc" "~/.zshrc"
    CONFIGS_UPDATED=$((CONFIGS_UPDATED + 1))
    CONFIGURED_SHELLS="${CONFIGURED_SHELLS}~/.zshrc "
    echo ""
fi

# Fish shell
if [ -f "$HOME/.config/fish/config.fish" ] || [[ "$SHELL" == *"fish"* ]]; then
    echo "Configuring Fish shell..."
    if [ ! -f "$HOME/.config/fish/config.fish" ]; then
        mkdir -p "$HOME/.config/fish"
        touch "$HOME/.config/fish/config.fish"
        echo "  Created $HOME/.config/fish/config.fish"
    fi
    add_fish_functions "$HOME/.config/fish/config.fish"
    CONFIGS_UPDATED=$((CONFIGS_UPDATED + 1))
    CONFIGURED_SHELLS="${CONFIGURED_SHELLS}~/.config/fish/config.fish "
    echo ""
fi

# Fallback to .profile if no other shell detected
if [ $CONFIGS_UPDATED -eq 0 ]; then
    echo "No common shell config detected, using ~/.profile as fallback..."
    if [ ! -f "$HOME/.profile" ]; then
        touch "$HOME/.profile"
        echo "  Created $HOME/.profile"
    fi
    add_bash_aliases "$HOME/.profile" "~/.profile"
    CONFIGURED_SHELLS="~/.profile"
    echo ""
fi

echo "═══════════════════════════════════════════════════════════════════"
echo "Alias configuration complete!"
echo "  - ${COMFYUI_ALIAS}: activate environment and launch ComfyUI"
echo "  - ${ENVACT_ALIAS}: activate environment only"
echo ""
echo "To use the aliases, either:"
echo "  - Restart your terminal"
echo "  - Or run: source ~/.bashrc (or ~/.zshrc, etc.)"
echo "═══════════════════════════════════════════════════════════════════"


# ============================================================================
# Create Launcher Script
# ============================================================================
if $CREATE_LAUNCHER_FILES; then
    {
        echo "#!/bin/bash"
        echo "set -e"
        if [[ -n "$FRONTEND_REQUIREMENT" ]]; then
            printf '%q -m uv pip install -q --no-deps --python %q %q\n' "$VENV_PATH/bin/python" "$VENV_PATH/bin/python" "$FRONTEND_REQUIREMENT"
        fi
        printf 'cd -- %q\n' "$COMFYUI_DIR"
        printf 'exec %q main.py %s "$@"\n' "$VENV_PATH/bin/python" "$LAUNCH_ARG_WORDS"
    } > "$LAUNCHER_SCRIPT"
    chmod +x "$LAUNCHER_SCRIPT"
    echo "✓ Launcher script created at: $LAUNCHER_SCRIPT"
fi

fi  # End STEP_12

# ============================================================================
# [13/13] Compatibility Audit and Curated Repair
# ============================================================================
if $STEP_13; then
    CURRENT_STEP="step 13"
    echo ""
    echo "═══════════════════════════════════════════════════════════════════"
    echo "  [13/13] Compatibility Audit and Curated Repair"
    echo "═══════════════════════════════════════════════════════════════════"
    echo ""

    PIP_CHECK_BEFORE="$RUN_TMP/pip-before.txt"
    PIP_CHECK_AFTER="$RUN_TMP/pip-after.txt"
    if uv pip check --python "$VENV_PATH/bin/python" >"$PIP_CHECK_BEFORE" 2>&1; then
        echo "✓ pip check found no declared dependency conflicts"
    else
        audit_status=$?
        if (( audit_status != 1 )); then cat "$PIP_CHECK_BEFORE" >&2; exit "$audit_status"; fi
        echo "Declared dependency conflicts before curated repair:"
        sed 's/^/   /' "$PIP_CHECK_BEFORE"
    fi

    CURATED_REPAIRS=()
    # Prefer versions shared by active inference packages and the wider runtime.
    grep -Eqi "(inference|inference-gpu).*requires.*filelock" "$PIP_CHECK_BEFORE" && CURATED_REPAIRS+=("filelock==3.16.1")
    grep -Eqi "(inference|inference-gpu).*requires.*opencv-python" "$PIP_CHECK_BEFORE" && CURATED_REPAIRS+=("opencv-python==4.10.0.84")
    grep -Eqi "(inference|inference-gpu).*requires.*packaging" "$PIP_CHECK_BEFORE" && CURATED_REPAIRS+=("packaging==24.2")
    grep -Eqi "(inference|inference-gpu).*requires.*rich" "$PIP_CHECK_BEFORE" && CURATED_REPAIRS+=("rich==13.9.4")
    grep -Eqi "(inference|inference-cli|inference-gpu).*requires.*nvidia-ml-py" "$PIP_CHECK_BEFORE" && CURATED_REPAIRS+=("nvidia-ml-py==12.575.51")

    # Restore the modern managed side if an older installer run downgraded it.
    # The legacy inference packages have mutually exclusive requirements here,
    # so their remaining declarations are reported instead of winning by count.
    grep -Eqi "huggingface-hub.*requires.*click" "$PIP_CHECK_BEFORE" && CURATED_REPAIRS+=("click==8.4.2")
    grep -Eqi "(typing-inspection|google-genai|runwayml|onnx).*requires.*typing-extensions" "$PIP_CHECK_BEFORE" && CURATED_REPAIRS+=("typing-extensions==4.16.0")
    grep -Eqi "inference-cli.*requires.*aiohttp" "$PIP_CHECK_BEFORE" && CURATED_REPAIRS+=("aiohttp==3.14.3")
    grep -Eqi "inference-cli.*requires.*pillow" "$PIP_CHECK_BEFORE" && CURATED_REPAIRS+=("pillow==12.3.0")

    # Explicit package choices take precedence over optional repair suggestions.
    unconfigured_repairs=()
    for pin in "${CURATED_REPAIRS[@]}"; do
        name="${pin%%==*}"
        [[ -v 'package_names[$name]' ]] || unconfigured_repairs+=("$pin")
    done
    CURATED_REPAIRS=("${unconfigured_repairs[@]}")
    "$VENV_PATH/bin/python" "$SUPPORT" media-repairs "$PIP_CHECK_BEFORE" "$CONSTRAINTS_FILE" \
        "$RUN_TMP/media-repairs.txt" "${PACKAGE_EXCLUDES[@]}"
    mapfile -t media_repairs < "$RUN_TMP/media-repairs.txt"
    CURATED_REPAIRS+=("${media_repairs[@]}")
    if [ ${#CURATED_REPAIRS[@]} -gt 0 ]; then
        REPAIR_CONSTRAINTS="$RUN_TMP/repair-constraints.txt"
        AUDIT_TORCH_VERSION=$(installed_distribution_version torch || echo "0+missing")
        AUDIT_TORCHVISION_VERSION=$(installed_distribution_version torchvision || echo "0+missing")
        AUDIT_TORCHAUDIO_VERSION=$(installed_distribution_version torchaudio || echo "0+missing")
        AUDIT_NUMPY_VERSION=$(installed_distribution_version numpy || echo "0+missing")
        AUDIT_TRANSFORMERS_VERSION=$(installed_distribution_version transformers || echo "0+missing")
        {
            echo "torch==$AUDIT_TORCH_VERSION"
            echo "torchvision==$AUDIT_TORCHVISION_VERSION"
            echo "torchaudio==$AUDIT_TORCHAUDIO_VERSION"
            [[ -v 'package_names[numpy]' ]] || echo "numpy==$AUDIT_NUMPY_VERSION"
            [[ -v 'package_names[transformers]' ]] || echo "transformers==$AUDIT_TRANSFORMERS_VERSION"
            [[ -v 'package_names[nvidia-ml-py]' ]] || echo "nvidia-ml-py>=12,<13"
        } > "$REPAIR_CONSTRAINTS"
        echo "→ Dry-running curated compatibility repairs: ${CURATED_REPAIRS[*]}"
        if install_packages --constraint "$REPAIR_CONSTRAINTS" --dry-run "${CURATED_REPAIRS[@]}"; then
            install_packages --constraint "$REPAIR_CONSTRAINTS" "${CURATED_REPAIRS[@]}" || warn "Curated compatibility repairs were not fully applied"
        else
            warn "Curated repairs were skipped because the complete candidate set was not resolvable."
        fi
        rm -f "$REPAIR_CONSTRAINTS"
    fi

    if distribution_installed flash-attn && ! verify_flash_attention_import; then
        warn "Flash Attention has a native-extension ABI failure."
        remove_flash_attention
    fi
    if ! verify_kornia_import; then
        remove_flash_attention
    fi
    if distribution_installed sageattention; then
        if sage_attention_is_modern; then
            if ! verify_sage_attention; then
                warn "SageAttention 2 failed verification; installing the no-compile fallback."
                install_sage_attention_fallback || true
            fi
        elif ! verify_sage_attention_fallback; then
            warn "SageAttention fallback failed its import check; reinstalling it."
            install_sage_attention_fallback || true
        fi
    fi

    CORE_IMPORT_FAILURE=false
    if python -c 'import bz2' >/dev/null 2>&1; then
        echo "✓ Python standard-library bz2 import"
    else
        echo "❌ Python cannot import bz2. Reinstall this Python version after installing the OS bzip2 development package; no library symlink was created." >&2
        CORE_IMPORT_FAILURE=true
    fi
    if python -c 'import torch, torchvision, torchaudio' >/dev/null 2>&1; then
        echo "✓ PyTorch, TorchVision, and TorchAudio imports"
    else
        echo "❌ The managed PyTorch stack failed its runtime import probe." >&2
        CORE_IMPORT_FAILURE=true
    fi
    if verify_kornia_import; then
        echo "✓ Kornia import"
    else
        echo "❌ Kornia still fails to import without Flash Attention." >&2
        CORE_IMPORT_FAILURE=true
    fi
    if distribution_installed nunchaku; then
        if python -c 'import nunchaku' >/dev/null 2>&1; then
            echo "✓ Nunchaku import"
        else
            warn "Nunchaku is installed but failed its import probe."
        fi
    fi
    if distribution_installed sageattention; then
        if sage_attention_is_modern && verify_sage_attention; then
            echo "✓ SageAttention verification"
        elif verify_sage_attention_fallback; then
            warn "SageAttention $SAGEATTENTION_FALLBACK_VERSION fallback import; SageAttention 2 integrations are unavailable."
        else
            warn "SageAttention remains unavailable; ComfyUI can use PyTorch attention."
        fi
    fi

    if uv pip check --python "$VENV_PATH/bin/python" >"$PIP_CHECK_AFTER" 2>&1; then
        echo "✓ pip check is clean after curated repair"
    else
        audit_status=$?
        if (( audit_status != 1 )); then cat "$PIP_CHECK_AFTER" >&2; exit "$audit_status"; fi
        warn "Remaining tolerated or irreconcilable dependency conflicts:"
        sed 's/^/   /' "$PIP_CHECK_AFTER"
        if grep -qi 'built for a different platform' "$PIP_CHECK_AFTER"; then
            echo "   Platform mismatch: the affected package needs a build for this OS and architecture."
        fi
        echo "   No broad resolver was run; working custom-node ecosystems were left in place."
        "$VENV_PATH/bin/python" "$SUPPORT" check-conflict-imports "$PIP_CHECK_AFTER" ||
            warn "One or more conflict imports failed or could not be checked."
    fi
    rm -f "$PIP_CHECK_BEFORE" "$PIP_CHECK_AFTER"

    if ! "$VENV_PATH/bin/python" "$SUPPORT" verify "${MANAGED_PINS[@]}"; then
        warn "Installed packages differ from config. Step 11 enforces the listed packages."
    fi
    mcp_audit_args=()
    $STEP_6 && mcp_audit_args+=(--required)
    if ! "$VENV_PATH/bin/python" "$SUPPORT" check-comfy-mcp "${mcp_audit_args[@]}"; then
        warn "Local ComfyUI MCP checks failed. See the version and import results above."
        if $STEP_6 && ! $MCP_SETUP_FAILED; then exit 1; fi
    fi
    if $CORE_IMPORT_FAILURE; then
        echo "❌ Compatibility audit failed because a ComfyUI core runtime import is broken." >&2
        exit 1
    fi
    if $MCP_SETUP_FAILED; then
        CURRENT_STEP="step 6"
        echo "Compatibility audit completed. The requested MCP setup failed in step 6." >&2
        exit 1
    fi
    echo "✓ Compatibility audit completed; optional unresolved conflicts are listed above"
fi

# ============================================================================
# Installation Complete
# ============================================================================
echo ""
echo "═══════════════════════════════════════════════════════════════════"
echo "  ✓ Installation Complete!"
echo "═══════════════════════════════════════════════════════════════════"
echo ""
SUMMARY_PYTORCH_VERSION=$(installed_distribution_version torch || echo "not installed")
SUMMARY_NUMPY_VERSION=$(installed_distribution_version numpy || echo "not installed")
SUMMARY_TRANSFORMERS_VERSION=$(installed_distribution_version transformers || echo "not installed")
echo "Installed Environment Versions:"
echo "  PyTorch: $SUMMARY_PYTORCH_VERSION"
echo "  NumPy: $SUMMARY_NUMPY_VERSION"
echo "  Transformers: $SUMMARY_TRANSFORMERS_VERSION"
echo ""
echo "Environment: $VENV_PATH"
COMFY_CONTEXT_SELECTED=false
for step_var in STEP_5 STEP_7 STEP_8 STEP_9 STEP_12; do
    ${!step_var} && COMFY_CONTEXT_SELECTED=true
done
if $COMFY_CONTEXT_SELECTED; then
    echo "ComfyUI Location: $COMFYUI_DIR"
echo "Directory Storage:"
print_directory_state "Models" "$COMFYUI_DIR/models" "$SYMLINK_MODELS"
print_directory_state "Input" "$COMFYUI_DIR/input" "$SYMLINK_INPUT"
print_directory_state "Output" "$COMFYUI_DIR/output" "$SYMLINK_OUTPUT"
print_directory_state "User Data" "$COMFYUI_DIR/user" "$SYMLINK_USER"
print_directory_state "Custom Nodes" "$COMFYUI_DIR/custom_nodes" "$SYMLINK_CUSTOM_NODES"
else
    echo "ComfyUI Checkout: not modified (configured location: $COMFYUI_DIR)"
fi
if [ -n "$CONFIGURED_SHELLS" ]; then
    echo "Shell Config(s): $CONFIGURED_SHELLS"
fi
echo ""
echo "Available start methods for the configured checkout:"
EXPECTED_LAUNCHER_SCRIPT="${COMFYUI_PARENT_DIR}/start_${COMFYUI_ALIAS}.sh"
if $CREATE_LAUNCHER_FILES && [ -f "$EXPECTED_LAUNCHER_SCRIPT" ]; then
    echo "  Launcher: $EXPECTED_LAUNCHER_SCRIPT"
fi
if grep -q "alias ${COMFYUI_ALIAS}=" "$HOME/.bashrc" 2>/dev/null || \
   grep -q "alias ${COMFYUI_ALIAS}=" "$HOME/.zshrc" 2>/dev/null || \
   grep -q "function ${COMFYUI_ALIAS}" "$HOME/.config/fish/config.fish" 2>/dev/null; then
    echo "  Shell alias: ${COMFYUI_ALIAS} (reload the shell profile first)"
    echo "  Venv alias:  ${ENVACT_ALIAS}"
fi
if [ -x "$VENV_PATH/bin/python" ] && [ -f "$COMFYUI_DIR/main.py" ]; then
    echo "  Manual: source $VENV_PATH/bin/activate && cd $COMFYUI_DIR && python main.py $COMFYUI_LAUNCH_ARGS"
else
    echo "  No verified launcher for the configured checkout was found in this run."
fi
echo ""
offer_save_defaults
echo ""
if [[ -t 0 ]]; then
    read -r -n 1 -s -p "Press any key to exit..." || true
fi
