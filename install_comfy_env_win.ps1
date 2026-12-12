# ComfyUI Environment Installation Script for Windows (PowerShell)
# Installs packages in specific order to avoid dependency conflicts
#
# Usage: Run in PowerShell 5.1+ or PowerShell 7+
#   .\install_comfy_env_win.ps1
#
# Requirements:
#   - Windows 10/11 (AMD ROCm acceleration requires Windows 11)
#   - Git installed and in PATH
#   - Internet connection
#   - NVIDIA CUDA or a supported AMD ROCm GPU/APU (for GPU acceleration)
#
# Note: Run PowerShell as Administrator if you want to create directory symlinks.
#       Without admin, the script uses directory junctions (which work for most cases).

#Requires -Version 5.1
$ErrorActionPreference = "Stop"

$SettingsFile = Join-Path $PSScriptRoot "config"
$NodeList = Join-Path $PSScriptRoot "custom-nodes.txt"
$Support = Join-Path $PSScriptRoot "installer_support.py"
$logName = "install-windows-$(Get-Date -Format yyyyMMdd-HHmmss)-$([guid]::NewGuid().ToString('N')).log"
try {
    $logDir = [IO.Directory]::CreateDirectory((Join-Path $PSScriptRoot "logs"))
    $RunLog = Join-Path $logDir.FullName $logName
    Start-Transcript -LiteralPath $RunLog -ErrorAction Stop | Out-Null
}
catch {
    $RunLog = Join-Path ([IO.Path]::GetTempPath()) $logName
    Start-Transcript -LiteralPath $RunLog -ErrorAction Stop | Out-Null
}
$RunResult = "cancelled"
$RunWarnings = $false
$mcpSetupFailed = $false
$CurrentStep = "configuration"
$RunTemp = $null
try {
Write-Host "Run log: $RunLog"
$RunTemp = [IO.Directory]::CreateDirectory((Join-Path ([IO.Path]::GetTempPath()) ([guid]::NewGuid().ToString('N')))).FullName
$ConstraintFile = Join-Path $RunTemp "constraints.txt"
$settingKeys = @(
    "BASE_PATH", "USER_MODELS_PATH", "USER_INPUT_PATH", "USER_OUTPUT_PATH", "USER_USERDATA_PATH", "USER_CUSTOM_NODES_PATH",
    "PYTHON_VERSION", "PYTORCH_VERSION", "PYTORCH_WHEEL_VARIANT", "DEFAULT_COMFYUI_VERSION", "DEFAULT_FRONTEND_VERSION",
    "DEFAULT_ALIAS", "COMFYUI_LAUNCH_ARGS", "MANAGE_PYTHON", "MANAGE_PYTORCH", "INSTALL_NUNCHAKU", "INSTALL_COMFY_MCP",
    "INSTALL_COMFYUI_FRONTEND", "PIN_FRONTEND_VERSION_IN_ALIAS", "CREATE_LAUNCHER_FILES", "USE_CUSTOM_SHARED_PATHS",
    "SYMLINK_MODELS", "SYMLINK_INPUT", "SYMLINK_OUTPUT", "SYMLINK_USER", "SYMLINK_CUSTOM_NODES"
)
$settings = @{}
$packageNames = @{}
$packagePins = @()
$packageExcludes = @()
$section = ""
$lineNumber = 0
foreach ($line in [IO.File]::ReadAllLines($SettingsFile)) {
    $lineNumber++
    $line = $line.Trim()
    if (-not $line -or $line.StartsWith("#")) { continue }
    if ($line -match '^\[(settings|windows|linux|packages)\]$') { $section = $Matches[1]; continue }
    if ($line.StartsWith("[")) { throw "$SettingsFile line $lineNumber - unknown section $line" }
    if ($section -eq "linux") { continue }
    if ($section -eq "packages") {
        if ($line -notmatch '^([a-zA-Z0-9][a-zA-Z0-9._-]*)(\s*([<>=!~;].*))?$') {
            throw "$SettingsFile line $lineNumber - expected a named package requirement: $line"
        }
        $name = $Matches[1].ToLowerInvariant() -replace '[-_.]+', '-'
        if ($name -in @("torch", "torchvision", "torchaudio", "comfyui-frontend-package", "nunchaku")) {
            throw "$SettingsFile line $lineNumber - $name uses its dedicated installer settings"
        }
        if ($line.EndsWith("=-")) {
            if ($packageNames.ContainsKey($name)) { throw "$SettingsFile line $lineNumber - conflicting entries for $name" }
            $packageExcludes += $name
            $packageNames[$name] = "preserve"
        }
        else {
            if ($packageNames[$name] -eq "preserve") { throw "$SettingsFile line $lineNumber - $name is also marked for preservation" }
            $packagePins += $line
            $packageNames[$name] = "pin"
        }
        continue
    }
    if (-not $section -or $line -notmatch '^([A-Z_]+)\s*=(.*)$') { throw "$SettingsFile line $lineNumber - expected KEY=value" }
    $key = $Matches[1].ToUpperInvariant()
    $value = $Matches[2].Trim()
    if ($key -notin $settingKeys) { throw "$SettingsFile line $lineNumber - unknown setting $key" }
    if ($settings.ContainsKey("$section.$key")) { throw "$SettingsFile line $lineNumber - duplicate $key" }
    $settings["$section.$key"] = $value
}
if (-not $settings.ContainsKey("settings.CREATE_LAUNCHER_FILES")) { $settings["settings.CREATE_LAUNCHER_FILES"] = "true" }
if (-not $settings.ContainsKey("settings.INSTALL_COMFY_MCP")) { $settings["settings.INSTALL_COMFY_MCP"] = "false" }
foreach ($key in $settingKeys) {
    $value = if ($settings.ContainsKey("windows.$key")) { $settings["windows.$key"] } else { $settings["settings.$key"] }
    if (($key -eq "BASE_PATH" -or $key -like "USER_*_PATH") -and $value -match '^([''"])(.*)\1$') {
        $value = $Matches[2]
    }
    if ($key -match '^(SYMLINK_|INSTALL_|MANAGE_|PIN_FRONTEND_VERSION_IN_ALIAS$|CREATE_LAUNCHER_FILES$|USE_CUSTOM_SHARED_PATHS$)') {
        if ($value -notin @("true","false")) { throw "$SettingsFile - $key must be true or false" }
        $value = $value -eq "true"
    }
    elseif (-not $value -and $key -notlike "USER_*_PATH" -and $key -ne "COMFYUI_LAUNCH_ARGS") {
        throw "$SettingsFile - missing $key"
    }
    Set-Variable -Name $key -Value $value
}

$absoluteWindowsPath = '^(?:[a-z]:\\|\\\\[^\\]+\\[^\\]+(?:\\|$))'
$BASE_PATH = $BASE_PATH.Replace("/", "\")
if ($BASE_PATH -notmatch $absoluteWindowsPath) { throw "$SettingsFile - BASE_PATH must be an absolute drive or UNC path" }
function Resolve-SharedPath {
    param([string]$Path, [string]$Folder, [bool]$Enabled)
    $path = $Path.Replace("/", "\")
    if (-not $Enabled -or -not $USE_CUSTOM_SHARED_PATHS -or -not $path) { $path = $Folder }
    elseif ($path -match '^(?:BASE_PATH|\$BASE_PATH|\$\{BASE_PATH\}|%BASE_PATH%|base path)\\') {
        $path = $path.Substring($Matches[0].Length)
    }
    elseif ($path -match $absoluteWindowsPath) { return $path }
    elseif ($path -match '^(?:[a-z]:|\\)') { throw "$SettingsFile - expected a drive, UNC or base-relative path for $Folder, got $path" }
    return $BASE_PATH.TrimEnd("\") + "\" + $path
}


$NUNCHAKU_VERSION = "1.2.1"
$NUNCHAKU_SUPPORTED_PYTHON_TAGS = @("cp310", "cp311", "cp312", "cp313")
$FLASH_ATTN_VERSION = "2.8.3"
$SAGEATTENTION_REPOSITORY = "https://github.com/thu-ml/SageAttention.git"
$SAGEATTENTION_REF = "main"
$SAGEATTENTION_FALLBACK_VERSION = "1.0.6"
$AMD_ROCM_VERSION = "7.2.1"
$AMD_ROCM_REQUIRED_DRIVER = "26.2.2"
$AMD_ROCM_REQUIRED_PYTHON = "3.12"
$AMD_ROCM_PYTORCH_VERSION = "2.9.1"
$AMD_ROCM_TORCHVISION_VERSION = "0.24.1"
$AMD_ROCM_TORCHAUDIO_VERSION = "2.9.1"
$AMD_ROCM_BASE_URL = "https://repo.radeon.com/rocm/windows/rocm-rel-$AMD_ROCM_VERSION"
$AMD_ROCM_SDK_PACKAGES = @(
    "$AMD_ROCM_BASE_URL/rocm_sdk_core-$AMD_ROCM_VERSION-py3-none-win_amd64.whl"
    "$AMD_ROCM_BASE_URL/rocm_sdk_devel-$AMD_ROCM_VERSION-py3-none-win_amd64.whl"
    "$AMD_ROCM_BASE_URL/rocm_sdk_libraries_custom-$AMD_ROCM_VERSION-py3-none-win_amd64.whl"
    "$AMD_ROCM_BASE_URL/rocm-$AMD_ROCM_VERSION.tar.gz"
)

$Manage = @{
    Python = $MANAGE_PYTHON
    Torch = $MANAGE_PYTORCH
    Comfy = $true
    Nunchaku = $true
    Frontend = $true
    Launcher = $true
    Models = $true
    Input = $true
    Output = $true
    User = $true
    Nodes = $true
}
$CONFIG_MODE = "easy"
$HARDWARE_BACKEND = ""

$PYTORCH_COMPATIBILITY = @{
    "2.13.0" = @{ TorchVision = "0.28.0"; TorchAudio = "2.11.0"; Variants = @("cu126", "cu130", "cpu") }
    "2.12.1" = @{ TorchVision = "0.27.1"; TorchAudio = "2.11.0"; Variants = @("cu126", "cu130", "cpu") }
    "2.12.0" = @{ TorchVision = "0.27.0"; TorchAudio = "2.11.0"; Variants = @("cu126", "cu130", "cpu") }
    "2.11.0" = @{ TorchVision = "0.26.0"; TorchAudio = "2.11.0"; Variants = @("cu126", "cu128", "cu130", "cpu") }
    "2.10.0" = @{ TorchVision = "0.25.0"; TorchAudio = "2.10.0"; Variants = @("cu126", "cu128", "cu130", "cpu") }
    "2.9.1" = @{ TorchVision = "0.24.1"; TorchAudio = "2.9.1"; Variants = @("cu126", "cu128", "cu130", "rocm7.2.1", "cpu") }
    "2.9.0" = @{ TorchVision = "0.24.0"; TorchAudio = "2.9.0"; Variants = @("cu126", "cu128", "cu130", "cpu") }
    "2.8.0" = @{ TorchVision = "0.23.0"; TorchAudio = "2.8.0"; Variants = @("cu126", "cu128", "cpu") }
    "2.7.1" = @{ TorchVision = "0.22.1"; TorchAudio = "2.7.1"; Variants = @("cu126", "cu128", "cpu") }
    "2.7.0" = @{ TorchVision = "0.22.0"; TorchAudio = "2.7.0"; Variants = @("cu126", "cu128", "cpu") }
    "2.6.0" = @{ TorchVision = "0.21.0"; TorchAudio = "2.6.0"; Variants = @("cu126", "cpu") }
}

function Normalize-PyTorchVersion {
    param([string]$Version)
    $patches = @{
        "2.13" = "2.13.0"; "2.12" = "2.12.1"; "2.11" = "2.11.0"
        "2.10" = "2.10.0"; "2.9" = "2.9.1"; "2.8" = "2.8.0"
        "2.7" = "2.7.1"; "2.6" = "2.6.0"
    }
    if ($patches.ContainsKey($Version)) { return $patches[$Version] }
    return $Version
}

function Resolve-PyTorchStack {
    $script:PYTORCH_WHEEL_VARIANT = Resolve-WheelChannel $PYTORCH_WHEEL_VARIANT
    $script:PYTORCH_VERSION = Normalize-PyTorchVersion $PYTORCH_VERSION
    if (-not $PYTORCH_COMPATIBILITY.ContainsKey($PYTORCH_VERSION)) {
        throw "Unsupported PyTorch version: $PYTORCH_VERSION"
    }
    $stack = $PYTORCH_COMPATIBILITY[$PYTORCH_VERSION]
    if ($stack.Variants -notcontains $PYTORCH_WHEEL_VARIANT) {
        throw "PyTorch $PYTORCH_VERSION is not available for $PYTORCH_WHEEL_VARIANT on Windows. Supported variants: $($stack.Variants -join ', ')"
    }
    $script:PYTORCH_MAJOR_MINOR = ($PYTORCH_VERSION -split '\.')[0..1] -join '.'
    $script:TORCHVISION_VERSION = $stack.TorchVision
    $script:TORCHAUDIO_VERSION = $stack.TorchAudio
    $script:PYTORCH_FULL_VERSION = "$PYTORCH_VERSION+$PYTORCH_WHEEL_VARIANT"
    $script:TORCHVISION_FULL_VERSION = "$TORCHVISION_VERSION+$PYTORCH_WHEEL_VARIANT"
    $script:TORCHAUDIO_FULL_VERSION = "$TORCHAUDIO_VERSION+$PYTORCH_WHEEL_VARIANT"
    if ($PYTORCH_WHEEL_VARIANT -eq "rocm$AMD_ROCM_VERSION") {
        if ($PYTORCH_VERSION -ne $AMD_ROCM_PYTORCH_VERSION -or
            $TORCHVISION_VERSION -ne $AMD_ROCM_TORCHVISION_VERSION -or
            $TORCHAUDIO_VERSION -ne $AMD_ROCM_TORCHAUDIO_VERSION) {
            throw "Windows ROCm $AMD_ROCM_VERSION requires torch $AMD_ROCM_PYTORCH_VERSION, torchvision $AMD_ROCM_TORCHVISION_VERSION, and torchaudio $AMD_ROCM_TORCHAUDIO_VERSION."
        }
        $script:PYTORCH_INDEX_URL = $AMD_ROCM_BASE_URL
        $script:HARDWARE_BACKEND = "rocm"
        $script:AMD_ROCM_TORCH_PACKAGES = @(
            "$AMD_ROCM_BASE_URL/torch-$PYTORCH_FULL_VERSION-cp312-cp312-win_amd64.whl"
            "$AMD_ROCM_BASE_URL/torchaudio-$TORCHAUDIO_FULL_VERSION-cp312-cp312-win_amd64.whl"
            "$AMD_ROCM_BASE_URL/torchvision-$TORCHVISION_FULL_VERSION-cp312-cp312-win_amd64.whl"
        )
    }
    else {
        $script:PYTORCH_INDEX_URL = "https://download.pytorch.org/whl/$PYTORCH_WHEEL_VARIANT"
        $script:HARDWARE_BACKEND = if ($PYTORCH_WHEEL_VARIANT -eq "cpu") { "cpu" } else { "nvidia" }
        $script:AMD_ROCM_TORCH_PACKAGES = @()
    }

    switch ($PYTORCH_WHEEL_VARIANT) {
        "cu128" {
            $script:NUNCHAKU_CUDA_VARIANT = "cu12.8"
            $script:NUNCHAKU_SUPPORTED_TORCH_VERSIONS = @("2.8", "2.9", "2.10", "2.11")
        }
        "cu130" {
            $script:NUNCHAKU_CUDA_VARIANT = "cu13.0"
            $script:NUNCHAKU_SUPPORTED_TORCH_VERSIONS = @("2.9", "2.10", "2.11")
        }
        default {
            $script:NUNCHAKU_CUDA_VARIANT = ""
            $script:NUNCHAKU_SUPPORTED_TORCH_VERSIONS = @()
        }
    }
}

function Write-Header {
    param([string]$Text)
    Write-Host ""
    Write-Host ("=" * 67) -ForegroundColor Cyan
    Write-Host "  $Text" -ForegroundColor Cyan
    Write-Host ("=" * 67) -ForegroundColor Cyan
    Write-Host ""
}

function Write-Success {
    param([string]$Text)
    Write-Host "[OK] $Text" -ForegroundColor Green
}

function Write-Warn {
    param([string]$Text)
    $script:RunWarnings = $true
    Write-Host "[!!] $Text" -ForegroundColor Yellow
}

function Write-Step {
    param([string]$Text)
    Write-Host " ->  $Text" -ForegroundColor White
}

function Test-CommandExists {
    param([string]$Command)
    $null -ne (Get-Command $Command -ErrorAction SilentlyContinue)
}

function Test-ComfyAliasNameExists {
    param([string]$Candidate)

    if ((Test-Path -LiteralPath (Join-Path $BASE_PATH "$Candidate.bat")) -or
        (Test-Path -LiteralPath (Join-Path $BASE_PATH "$Candidate.ps1"))) {
        return $true
    }

    $escapedCandidate = [regex]::Escape($Candidate)
    $profilePaths = @($PROFILE.CurrentUserAllHosts, $PROFILE) | Where-Object { $_ } | Select-Object -Unique
    foreach ($profilePath in $profilePaths) {
        if (Test-Path -LiteralPath $profilePath) {
            $profileContent = Get-Content -LiteralPath $profilePath -Raw -ErrorAction SilentlyContinue
            if ($profileContent -match "(?m)^\s*function\s+$escapedCandidate(?:\s|\{)") {
                return $true
            }
        }
    }

    return $false
}

function Get-NextComfyAliasName {
    $candidate = $DEFAULT_ALIAS
    $suffix = 1

    while (Test-ComfyAliasNameExists -Candidate $candidate) {
        $candidate = "$DEFAULT_ALIAS$suffix"
        $suffix++
    }

    return $candidate
}

function Invoke-SafeCommand {
    # Run a command and return $true/$false instead of throwing on failure
    param(
        [string]$Description,
        [scriptblock]$Command,
        [switch]$Optional
    )
    Write-Step $Description
    try {
        & $Command
        if ($LASTEXITCODE -and $LASTEXITCODE -ne 0) {
            if ($Optional) {
                Write-Warn "$Description failed (optional, continuing)"
                return $false
            }
            throw "Command exited with code $LASTEXITCODE"
        }
        return $true
    }

    catch {
        if ($Optional) {
            Write-Warn "$Description failed: $($_.Exception.Message) (optional, continuing)"
            return $false
        }
        throw
    }
}

function Test-DistributionInstalled {
    param([string]$Distribution)
    $ErrorActionPreference = "Continue"
    python -c "import importlib.metadata,sys; importlib.metadata.version(sys.argv[1])" $Distribution 2>$null | Out-Null
    return $LASTEXITCODE -eq 0
}

function Remove-FlashAttention {
    if ($packageNames.ContainsKey("flash-attn")) { Write-Host "Using the Flash Attention policy from config."; return }
    if (Test-DistributionInstalled "flash-attn") {
        Write-Step "Removing incompatible Flash Attention installation..."
        uv pip uninstall flash-attn 2>$null | Out-Null
    }
}

function Test-PythonImport {
    param([string]$ImportStatement)
    # Native stderr must not terminate an optional probe in Windows PowerShell 5.1.
    $ErrorActionPreference = "Continue"
    python -c $ImportStatement 2>$null | Out-Null
    return $LASTEXITCODE -eq 0
}

function Test-AmdRocmTorch {
    $probe = @'
import torch
if not torch.version.hip:
    raise RuntimeError("The installed PyTorch build does not report a HIP runtime")
if not torch.cuda.is_available():
    raise RuntimeError("PyTorch ROCm cannot access a supported AMD GPU")
torch.empty(1, device="cuda")
torch.cuda.synchronize()
'@
    python -c $probe 2>$null
    return $LASTEXITCODE -eq 0
}

function Test-SageAttention {
    $probe = @'
import importlib.metadata
from packaging.version import Version

version = importlib.metadata.version('sageattention')
if Version(version).major < 2:
    raise RuntimeError(f'SageAttention {version} is obsolete; version 2 or newer is required')

import torch
from sageattention import sageattn
from sageattention.core import get_cuda_arch_versions

if not torch.cuda.is_available():
    raise RuntimeError('CUDA is unavailable for the SageAttention smoke test')
expected_arch = 'sm' + ''.join(map(str, torch.cuda.get_device_capability()))
available_arches = get_cuda_arch_versions()
if expected_arch not in available_arches:
    raise RuntimeError(f'SageAttention does not expose the active GPU architecture {expected_arch}: {available_arches}')

query = torch.randn((1, 4, 128, 64), device='cuda', dtype=torch.float16)
sageattn(query, query, query, tensor_layout='HND')
torch.cuda.synchronize()
'@
    return Test-PythonImport $probe
}

function Test-ModernSageAttention {
    return Test-PythonImport "import importlib.metadata; from packaging.version import Version; assert Version(importlib.metadata.version('sageattention')).major >= 2"
}

function Test-SageAttentionFallback {
    $probe = @'
import importlib.metadata
import sageattention
from packaging.version import Version
version = importlib.metadata.version('sageattention')
if Version(version).major >= 2:
    raise RuntimeError(f'SageAttention {version} is not the legacy fallback')
'@
    return Test-PythonImport $probe
}

function Install-SageAttentionFallback {
    if ($packageNames.ContainsKey("sageattention")) { return }
    Write-Step "Installing SageAttention $SAGEATTENTION_FALLBACK_VERSION as the no-compile fallback..."
    Install-Packages --reinstall --no-deps "sageattention==$SAGEATTENTION_FALLBACK_VERSION"
    if ($LASTEXITCODE -eq 0 -and (Test-SageAttentionFallback)) {
        Write-Warn "SageAttention $SAGEATTENTION_FALLBACK_VERSION fallback installed; integrations that require SageAttention 2 remain unavailable."
    }
    else {
        Write-Warn "SageAttention fallback installation failed; SageAttention is unavailable."
        uv pip uninstall sageattention | Out-Null
    }
}

function Install-SageAttention {
    if ($packageNames.ContainsKey("sageattention")) { Write-Host "Using the SageAttention policy from config."; return }

    # Capture optional metadata without turning native stderr into a terminating
    # PowerShell 5.1 error. Empty results fail preflight and preserve usable installs.
    $previousErrorAction = $ErrorActionPreference
    try {
        $ErrorActionPreference = "Continue"
        $cudaHome = (python -c "from torch.utils.cpp_extension import CUDA_HOME; print(CUDA_HOME or '')" 2>$null | Select-Object -First 1)
        $torchCuda = (python -c "import torch; print(torch.version.cuda or '')" 2>$null | Select-Object -First 1)
        $gpuArch = (python -c "import torch; print('.'.join(map(str, torch.cuda.get_device_capability()))) if torch.cuda.is_available() else print('')" 2>$null | Select-Object -First 1)
    }
    finally { $ErrorActionPreference = $previousErrorAction }

    # Prefer a matching side-by-side toolkit without changing the system CUDA path.
    if ($torchCuda) {
        $versionedCudaPath = [Environment]::GetEnvironmentVariable("CUDA_PATH_V$($torchCuda.Replace('.', '_'))", "Process")
        $cudaCandidates = @($versionedCudaPath)
        if ($env:ProgramFiles) {
            $cudaCandidates += Join-Path $env:ProgramFiles "NVIDIA GPU Computing Toolkit\CUDA\v$torchCuda"
        }
        foreach ($candidate in $cudaCandidates) {
            if ($candidate -and (Test-Path -LiteralPath (Join-Path $candidate "bin\nvcc.exe"))) {
                $cudaHome = $candidate
                break
            }
        }
    }

    $existingSageUsable = $false
    $existingFallbackUsable = $false
    if (Test-DistributionInstalled "sageattention") {
        if ((Test-ModernSageAttention) -and (Test-SageAttention)) {
            $existingSageUsable = $true
        }
        elseif (-not (Test-ModernSageAttention) -and (Test-SageAttentionFallback)) {
            $existingFallbackUsable = $true
        }
        else {
            Write-Warn "Removing incompatible SageAttention installation."
            uv pip uninstall sageattention | Out-Null
        }
    }

    $nvccPath = if ($cudaHome) { Join-Path $cudaHome "bin\nvcc.exe" } else { $null }
    $buildReady = $true

    if (-not $nvccPath -or -not (Test-Path $nvccPath)) {
        Write-Warn "Latest SageAttention build skipped: install the CUDA $torchCuda toolkit with nvcc and development libraries."
        $buildReady = $false
    }
    else {
        $nvccText = (& $nvccPath --version 2>$null) -join "`n"
        $nvccCuda = if ($nvccText -match "release\s+(\d+\.\d+)") { $Matches[1] } else { "" }
        if ($nvccCuda -ne $torchCuda) {
            Write-Warn "Latest SageAttention build skipped: CUDA toolkit $nvccCuda does not match Torch CUDA $torchCuda."
            $buildReady = $false
        }
    }
    if (@("8.0", "8.6", "8.9", "9.0", "10.0", "12.0", "12.1") -notcontains $gpuArch) {
        Write-Warn "Latest SageAttention build skipped: unsupported or unavailable GPU architecture $gpuArch."
        $buildReady = $false
    }
    if (-not (Test-CommandExists "cl") -or -not (Test-CommandExists "ninja")) {
        Write-Warn "Latest SageAttention build skipped: Visual C++ and ninja are required."
        $buildReady = $false
    }
    try {
        $tempDrive = New-Object System.IO.DriveInfo((Get-Item $env:TEMP).PSDrive.Name)
        if ($tempDrive.AvailableFreeSpace -lt 10GB) {
            Write-Warn "Latest SageAttention build skipped: at least 10 GiB of temporary disk space is required."
            $buildReady = $false
        }
    }
    catch {
        Write-Warn "SageAttention build disk-space preflight failed."
        $buildReady = $false
    }
    try {
        $availableMemory = (Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).FreePhysicalMemory * 1KB
        if ($availableMemory -lt 16GB) {
            Write-Warn "Latest SageAttention build skipped: at least 16 GiB of available memory is required."
            $buildReady = $false
        }
    }
    catch {
        Write-Warn "SageAttention build memory preflight failed."
        $buildReady = $false
    }

    if ($buildReady) {
        Write-Step "Building the latest SageAttention from ${SAGEATTENTION_REPOSITORY}@${SAGEATTENTION_REF}..."
        Write-Host "   Bypassing cached builds to compile against the active PyTorch and CUDA toolkit."
        $buildEnvironment = @{
            CUDA_HOME = $cudaHome
            CUDA_PATH = $cudaHome
            CUDA_VERSION = $torchCuda
            CUDACXX = $nvccPath
            PATH = "$(Join-Path $cudaHome 'bin');$env:PATH"
            MAX_JOBS = "4"
            NVCC_APPEND_FLAGS = "--threads 4"
            CFLAGS = $null
            CXXFLAGS = $null
            CXX_APPEND_FLAGS = $null
            LDFLAGS = $null
            LIBRARY_PATH = $null
            LD_LIBRARY_PATH = $null
        }
        $oldEnvironment = @{}
        foreach ($name in $buildEnvironment.Keys) {
            $oldEnvironment[$name] = [Environment]::GetEnvironmentVariable($name, "Process")
        }
        try {
            foreach ($name in $buildEnvironment.Keys) {
                [Environment]::SetEnvironmentVariable($name, $buildEnvironment[$name], "Process")
            }
            # Git wheel caches omit the active Torch ABI; refresh/reinstall alone
            # can reuse an extension compiled before a PyTorch upgrade.
            Install-Packages --no-cache --no-deps --reinstall --no-build-isolation "git+${SAGEATTENTION_REPOSITORY}@${SAGEATTENTION_REF}"
            if ($LASTEXITCODE -eq 0 -and (Test-SageAttention)) {
                Write-Success "Latest SageAttention source build passed its CUDA and architecture smoke tests"
                return
            }
        }
        catch { Write-Warn "SageAttention source build failed: $($_.Exception.Message)" }
        finally {
            foreach ($name in $oldEnvironment.Keys) {
                [Environment]::SetEnvironmentVariable($name, $oldEnvironment[$name], "Process")
            }
        }
        Write-Warn "Latest SageAttention build or smoke test failed."
        # Recheck after a failed install: the new package may have replaced the old one.
        if ($existingSageUsable -and (Test-ModernSageAttention) -and (Test-SageAttention)) {
            Write-Success "The previously working SageAttention 2 installation was retained"
            return
        }
        if ($existingFallbackUsable -and -not (Test-ModernSageAttention) -and (Test-SageAttentionFallback)) {
            Write-Warn "The existing SageAttention $SAGEATTENTION_FALLBACK_VERSION fallback was retained."
            return
        }
        $existingSageUsable = $false
        $existingFallbackUsable = $false
    }

    if ($existingSageUsable) {
        Write-Success "SageAttention rebuild was skipped; the existing installation passed the CUDA and architecture smoke tests"
        return
    }
    if ($existingFallbackUsable) {
        Write-Warn "SageAttention 2 is unavailable; retaining the existing $SAGEATTENTION_FALLBACK_VERSION fallback."
        return
    }
    Install-SageAttentionFallback
}

function Test-DirectoryContainsOnlyPristineRepoContent {
    param(
        [string]$DirectoryPath,
        [string]$RepoPath
    )

    $ErrorActionPreference = "Continue"
    & git -C $RepoPath rev-parse --is-inside-work-tree 2>$null | Out-Null
    if ($LASTEXITCODE -ne 0) {
        return $false
    }

    $repoPrefix = $RepoPath.TrimEnd([System.IO.Path]::DirectorySeparatorChar, [System.IO.Path]::AltDirectorySeparatorChar) + [System.IO.Path]::DirectorySeparatorChar
    $entries = @(Get-ChildItem -LiteralPath $DirectoryPath -Recurse -Force -ErrorAction SilentlyContinue | Where-Object {
        -not $_.PSIsContainer -or ($_.Attributes -band [System.IO.FileAttributes]::ReparsePoint)
    })

    foreach ($entry in $entries) {
        if (-not $entry.FullName.StartsWith($repoPrefix, [System.StringComparison]::OrdinalIgnoreCase)) {
            return $false
        }

        $repoRelativePath = $entry.FullName.Substring($repoPrefix.Length).Replace('\', '/')
        & git -C $RepoPath ls-files --error-unmatch -- $repoRelativePath 2>$null | Out-Null
        if ($LASTEXITCODE -ne 0) {
            return $false
        }

        & git -C $RepoPath diff --quiet HEAD -- $repoRelativePath
        if ($LASTEXITCODE -ne 0) {
            return $false
        }
    }

    return $true
}

function Copy-MissingDirectoryContent {
    param(
        [string]$SourcePath,
        [string]$DestinationPath
    )

    foreach ($sourceItem in @(Get-ChildItem -LiteralPath $SourcePath -Force -ErrorAction Stop)) {
        $destinationItemPath = Join-Path $DestinationPath $sourceItem.Name

        if ($sourceItem.PSIsContainer -and -not ($sourceItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
            if (-not (Test-Path -LiteralPath $destinationItemPath)) {
                New-Item -ItemType Directory -Path $destinationItemPath -Force -ErrorAction Stop | Out-Null
            }

            $destinationItem = Get-Item -LiteralPath $destinationItemPath -Force -ErrorAction Stop
            if ($destinationItem.PSIsContainer -and -not ($destinationItem.Attributes -band [System.IO.FileAttributes]::ReparsePoint)) {
                Copy-MissingDirectoryContent -SourcePath $sourceItem.FullName -DestinationPath $destinationItemPath
            }
        }
        elseif (-not (Test-Path -LiteralPath $destinationItemPath)) {
            Copy-Item -LiteralPath $sourceItem.FullName -Destination $destinationItemPath -Recurse -Force -ErrorAction Stop
        }
    }
}

function Set-ComfyDirectorySharing {
    param(
        [string]$Name,
        [string]$LocalPath,
        [string]$SharedPath,
        [bool]$Enabled,
        [bool]$NewInstall = $false
    )

    if (-not $Enabled) {
        if (Test-Path -LiteralPath $LocalPath) {
            $item = Get-Item -LiteralPath $LocalPath -Force
            if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
                Write-Warn "$Name sharing is disabled, but the existing junction is preserved: $LocalPath -> $($item.Target)"
                Write-Host "   Remove the junction manually if you want this installation to use a local directory."
            }
            elseif ($item.PSIsContainer) {
                Write-Success "$Name uses local directory $LocalPath"
            }
            else {
                Write-Warn "$Name cannot use a local directory because a non-directory path exists at $LocalPath"
            }
        }
        else {
            New-Item -ItemType Directory -Path $LocalPath -Force | Out-Null
            Write-Success "$Name created local directory $LocalPath"
        }
        return
    }

    & "$VENV_PATH\Scripts\python.exe" $Support check-shared $LocalPath $SharedPath
    if ($LASTEXITCODE -ne 0) { throw "Invalid shared path for $Name" }
    [void][IO.Directory]::CreateDirectory($SharedPath)
    $item = Get-Item -LiteralPath $LocalPath -Force -ErrorAction SilentlyContinue
    $isLink = $item -and ($item.Attributes -band [IO.FileAttributes]::ReparsePoint)
    if ($isLink -and ($item.Target -eq $SharedPath)) {
        Write-Success "$Name is already shared at $SharedPath"
        return
    }
    if ($item -and -not $isLink) {
        if (-not $item.PSIsContainer) {
            Write-Warn "$Name cannot be shared because a file exists at $LocalPath"
            return
        }
        $localItems = @(Get-ChildItem -LiteralPath $LocalPath -Force)
        $sharedItems = @(Get-ChildItem -LiteralPath $SharedPath -Force)
        if ($localItems.Count -and $sharedItems.Count -and -not $NewInstall -and
            -not (Test-DirectoryContainsOnlyPristineRepoContent -DirectoryPath $LocalPath -RepoPath $COMFYUI_DIR)) {
            Write-Warn "$Name has data in both $LocalPath and $SharedPath. Merge them manually before sharing."
            return
        }
    }

    # Stage the link before moving local data. UNC shares require directory symbolic links.
    $linkType = "Junction"
    if ($SharedPath.StartsWith("\\") -or ([IO.DriveInfo]::new([IO.Path]::GetPathRoot($SharedPath))).DriveType -eq "Network") {
        $linkType = "SymbolicLink"
    }
    $temporaryLink = "$LocalPath.link.$([guid]::NewGuid().ToString('N'))"
    $previous = "$temporaryLink.previous"
    try {
        try { New-Item -ItemType $linkType -Path $temporaryLink -Target $SharedPath -ErrorAction Stop | Out-Null }
        catch { throw "Cannot create $linkType for $Name at $SharedPath. $($_.Exception.Message)" }
        if ($item -and -not $isLink) {
            try { Copy-MissingDirectoryContent -SourcePath $LocalPath -DestinationPath $SharedPath }
            catch { Write-Warn "$Name copy failed. Keeping $LocalPath. $_"; return }
        }
        if ($item) { [IO.Directory]::Move($LocalPath, $previous) }
        try { [IO.Directory]::Move($temporaryLink, $LocalPath) }
        catch {
            if ($item) { [IO.Directory]::Move($previous, $LocalPath) }
            throw
        }
        if ($isLink) { [IO.Directory]::Delete($previous) }
        elseif ($item) { Remove-Item -LiteralPath $previous -Recurse -Force }
        Write-Success "Shared $LocalPath -> $SharedPath ($linkType)"
    }
    finally {
        if (Get-Item -LiteralPath $temporaryLink -Force -ErrorAction SilentlyContinue) { [IO.Directory]::Delete($temporaryLink) }
    }
}

function Write-ComfyDirectoryState {
    param(
        [string]$Name,
        [string]$Path,
        [bool]$Enabled
    )

    if (Test-Path -LiteralPath $Path) {
        $item = Get-Item -LiteralPath $Path -Force
        if ($item.Attributes -band [System.IO.FileAttributes]::ReparsePoint) {
            if ($Enabled) {
                Write-Host "  ${Name}: Shared ($($item.Target))"
            } else {
                Write-Host "  ${Name}: Existing junction preserved ($($item.Target))"
            }
            return
        }
    }
    Write-Host "  ${Name}: Local ($Path)"
}

function Copy-IfMissing {
    param([string]$RepoUrl)
    $repoNameOriginal = ([System.IO.Path]::GetFileName($RepoUrl) -replace '\.git$', '')
    $repoName = $repoNameOriginal.ToLowerInvariant()

    $repoPath = Join-Path $CUSTOM_NODES_DIR $repoName
    $originalRepoPath = Join-Path $CUSTOM_NODES_DIR $repoNameOriginal
    $disabledRoot = Join-Path $CUSTOM_NODES_DIR ".disabled"
    $disabledMatch = if (Test-Path -LiteralPath $disabledRoot) {
        Get-ChildItem -LiteralPath $disabledRoot -Force -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -ieq $repoName } | Select-Object -First 1
    } else { $null }
    $legacyDisabledMatch = Get-ChildItem -LiteralPath $CUSTOM_NODES_DIR -Force -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ieq "$repoName.disabled" } | Select-Object -First 1

    if (Test-Path -LiteralPath (Join-Path $repoPath ".git")) {
        Write-Success "$repoName already exists"
    }
    elseif (Test-Path -LiteralPath $repoPath) {
        Write-Warn "$repoName already exists but is not a Git checkout; preserving it as unmanaged"
    }
    elseif (Test-Path -LiteralPath (Join-Path $originalRepoPath ".git")) {
        # Also handle Windows directories with case-sensitive lookup enabled.
        Rename-Item -LiteralPath $originalRepoPath -NewName $repoName -ErrorAction Stop
        Write-Success "Renamed $repoNameOriginal to $repoName"
    }
    elseif (Test-Path -LiteralPath $originalRepoPath) {
        Write-Warn "$repoNameOriginal already exists but is not a Git checkout; preserving it as unmanaged"
    }
    elseif ($disabledMatch) {
        Write-Host " [--] $repoName is disabled by ComfyUI-Manager; leaving $($disabledMatch.FullName) untouched"
    }
    elseif ($legacyDisabledMatch) {
        Write-Host " [--] $repoName has a legacy .disabled directory; leaving $($legacyDisabledMatch.FullName) untouched"
    }
    else {
        Write-Step "Cloning $repoName..."
        Invoke-LoggedCommand git clone $RepoUrl $repoPath
        if ($LASTEXITCODE -ne 0) {
            Write-Warn "Failed to clone $repoName"
        }
    }
}

# ============================================
# ============================================
# Interactive Prompts
# ============================================
function Resolve-WheelChannel([string]$Channel) {
    switch -Regex ($Channel) {
        '^(n|nvidia)$' { if ($PYTORCH_WHEEL_VARIANT -like "cu*") { return $PYTORCH_WHEEL_VARIANT }; return "cu130" }
        '^(amd|rocm|(?:rocm)?7\.2(?:\.1)?)$' { return "rocm$AMD_ROCM_VERSION" }
        '^(c|cpu)$' { return "cpu" }
        '^(12\.6|126|cu126)$' { return "cu126" }
        '^(12|12\.8|128|cu128)$' { return "cu128" }
        '^(13|13\.0|130|cu130)$' { return "cu130" }
        default { throw "Unknown Windows hardware backend or wheel channel: $Channel" }
    }
}

function Assert-AmdRocmWindowsCompatibility {
    if ($HARDWARE_BACKEND -ne "rocm") { return }

    $configuredPython = ($PYTHON_VERSION -split '\.')[0..1] -join '.'
    if ($configuredPython -ne $AMD_ROCM_REQUIRED_PYTHON) {
        throw "Windows ROCm $AMD_ROCM_VERSION requires Python $AMD_ROCM_REQUIRED_PYTHON; configured Python is $PYTHON_VERSION."
    }
    if (-not [Environment]::Is64BitOperatingSystem) {
        throw "Windows ROCm $AMD_ROCM_VERSION requires 64-bit Windows 11."
    }

    try {
        $osBuild = [int](Get-CimInstance Win32_OperatingSystem -ErrorAction Stop).BuildNumber
    }
    catch {
        $osBuild = [Environment]::OSVersion.Version.Build
        Write-Warn "Could not query the Windows build through CIM; using environment build $osBuild."
    }
    if ($osBuild -lt 22000) {
        throw "Windows ROCm $AMD_ROCM_VERSION requires Windows 11 build 22000 or newer; detected build $osBuild."
    }

    $adapterNames = @()
    try {
        $adapterNames = @(Get-CimInstance Win32_VideoController -ErrorAction Stop |
            Where-Object { $_.Name -match '(?i)AMD|Radeon' } |
            ForEach-Object { $_.Name })
    }
    catch {
        Write-Warn "Could not inspect display adapters before installing ROCm."
    }
    if ($adapterNames.Count -eq 0) {
        Write-Warn "No AMD display adapter was detected. The install will stop if the ROCm runtime probe cannot access a supported GPU."
    }
    else {
        Write-Host "  Detected AMD adapter(s): $($adapterNames -join ', ')"
    }

    Write-Warn "Windows ROCm $AMD_ROCM_VERSION requires AMD Software: PyTorch on Windows Edition driver $AMD_ROCM_REQUIRED_DRIVER and hardware listed in AMD's support matrix."
    if ($COMFYUI_LAUNCH_ARGS -notmatch '(?:^|\s)--disable-pinned-memory(?:\s|$)') {
        Write-Warn "AMD recommends adding --disable-pinned-memory to ComfyUI launch arguments; --lowvram can also help on lower-memory systems."
    }
}

function Install-ManagedPyTorchStack {
    if ($HARDWARE_BACKEND -eq "rocm") {
        $activePython = python -c "import sys; print(f'{sys.version_info.major}.{sys.version_info.minor}')" | Select-Object -First 1
        if ($activePython) { $activePython = $activePython.Trim() }
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($activePython)) {
            throw "Could not inspect the active Python version before installing AMD ROCm."
        }
        if ($activePython -ne $AMD_ROCM_REQUIRED_PYTHON) {
            throw "The active environment uses Python $activePython; Windows ROCm $AMD_ROCM_VERSION wheels require Python $AMD_ROCM_REQUIRED_PYTHON."
        }

        Write-Step "Installing the official AMD ROCm $AMD_ROCM_VERSION SDK packages..."
        Install-Packages @AMD_ROCM_SDK_PACKAGES
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to install the official AMD ROCm $AMD_ROCM_VERSION SDK packages."
        }

        Write-Step "Installing the official AMD PyTorch $PYTORCH_FULL_VERSION packages..."
        Install-Packages @AMD_ROCM_TORCH_PACKAGES
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to install the official AMD PyTorch on Windows packages."
        }
    }
    else {
        Install-Packages "torch==$PYTORCH_FULL_VERSION" "torchvision==$TORCHVISION_FULL_VERSION" "torchaudio==$TORCHAUDIO_FULL_VERSION" --index-url $PYTORCH_INDEX_URL
        if ($LASTEXITCODE -ne 0) {
            throw "Failed to install the managed PyTorch stack."
        }
    }
}

function Read-Default {
    param([string]$Label, [string]$Default)
    $answer = Read-Host "  $Label [$Default]"
    if ([string]::IsNullOrWhiteSpace($answer)) { return $Default }
    return $answer
}

function Read-Policy {
    param([string]$Label, [bool]$Default)
    $shownDefault = if ($Default) { "y" } else { "n" }
    while ($true) {
        $answer = Read-Default $Label $shownDefault
        switch -Regex ($answer.ToLowerInvariant()) {
            '^(y|yes|true)$' { return "true" }
            '^(n|no|false)$' { return "false" }
            '^-$' { return "preserve" }
            default { Write-Warn "Enter y, n, or - to preserve the installed state." }
        }
    }
}

Write-Host ""
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host "ComfyUI Environment Setup (Windows)" -ForegroundColor Cyan
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""
Write-Host "Configuration mode:"
Write-Host "  [E]asy (default) - review installation choices"
Write-Host "  [S]kip questions - use config and select steps"
do {
    $modeAnswer = Read-Default "Mode" "E"
    if ($modeAnswer -match '^(e|easy)$') { $CONFIG_MODE = "easy"; break }
    if ($modeAnswer -match '^(s|skip)$') { $CONFIG_MODE = "skip"; break }
    Write-Warn "Enter E or S."
} while ($true)
Write-Host ""

$INPUT_COMFYUI_VERSION = $DEFAULT_COMFYUI_VERSION
$INPUT_FRONTEND_VERSION = $DEFAULT_FRONTEND_VERSION
$INPUT_ALIAS = $DEFAULT_ALIAS

if ($CONFIG_MODE -eq "easy") {
    Write-Host "Easy configuration (Enter accepts the config value; - preserves a setting)."
    if ($Manage.Torch) {
        while ($true) {
            $channel = Read-Default "Hardware backend or wheel channel (NVIDIA/ROCm/CPU)" $PYTORCH_WHEEL_VARIANT
            if ($channel -eq "-") { $Manage.Torch = $false; break }
            try { $PYTORCH_WHEEL_VARIANT = Resolve-WheelChannel $channel; break }
            catch { Write-Warn $_.Exception.Message }
        }
    }
    $INPUT_COMFYUI_VERSION = Read-Default "ComfyUI version" $DEFAULT_COMFYUI_VERSION
    if ($INPUT_COMFYUI_VERSION -eq "-") {
        $Manage.Comfy = $false
        $INPUT_COMFYUI_VERSION = $DEFAULT_COMFYUI_VERSION
    }

    switch (Read-Policy "Install Nunchaku library" $INSTALL_NUNCHAKU) {
        "true" { $INSTALL_NUNCHAKU = $true }
        "false" { $INSTALL_NUNCHAKU = $false }
        "preserve" { $Manage.Nunchaku = $false }
    }

    switch (Read-Policy "Manage ComfyUI frontend package" $INSTALL_COMFYUI_FRONTEND) {
        "true" {
            $INSTALL_COMFYUI_FRONTEND = $true
            $INPUT_FRONTEND_VERSION = Read-Default "Frontend version" $DEFAULT_FRONTEND_VERSION
            if ($INPUT_FRONTEND_VERSION -eq "-") {
                $Manage.Frontend = $false
                $INPUT_FRONTEND_VERSION = $DEFAULT_FRONTEND_VERSION
            }
            switch (Read-Policy "Pin frontend in launchers" $PIN_FRONTEND_VERSION_IN_ALIAS) {
                "true" { $PIN_FRONTEND_VERSION_IN_ALIAS = $true }
                "false" { $PIN_FRONTEND_VERSION_IN_ALIAS = $false }
                "preserve" { $Manage.Launcher = $false }
            }
        }
        "false" { $INSTALL_COMFYUI_FRONTEND = $false }
        "preserve" { $Manage.Frontend = $false }
    }

    $SUGGESTED_ALIAS = Get-NextComfyAliasName
    $INPUT_ALIAS = Read-Default "Launcher name" $SUGGESTED_ALIAS
    if ($INPUT_ALIAS -eq "-") { $Manage.Launcher = $false; $INPUT_ALIAS = $DEFAULT_ALIAS }
    $answer = Read-Default "Launcher arguments" $COMFYUI_LAUNCH_ARGS
    if ($answer -eq "-") { $Manage.Launcher = $false } else { $COMFYUI_LAUNCH_ARGS = $answer }

    foreach ($item in @(
        @("Models", "Share models", $SYMLINK_MODELS),
        @("Input", "Share input", $SYMLINK_INPUT),
        @("Output", "Share output", $SYMLINK_OUTPUT),
        @("User", "Share user data", $SYMLINK_USER),
        @("Nodes", "Share custom nodes", $SYMLINK_CUSTOM_NODES)
    )) {
        $policy = Read-Policy $item[1] $item[2]
        if ($policy -eq "preserve") {
            $Manage[$item[0]] = $false
        }
        else {
            $value = $policy -eq "true"
            switch ($item[0]) {
                "Models" { $SYMLINK_MODELS = $value }
                "Input" { $SYMLINK_INPUT = $value }
                "Output" { $SYMLINK_OUTPUT = $value }
                "User" { $SYMLINK_USER = $value }
                "Nodes" { $SYMLINK_CUSTOM_NODES = $value }
            }
        }
    }
}
else {
    Write-Host "Skip mode: using config without configuration questions."
}
Write-Host ""

if ($Manage.Torch) {
    Resolve-PyTorchStack
    Assert-AmdRocmWindowsCompatibility
    if ($PYTHON_VERSION -notmatch '^3\.(10|11|12|13|14)(\.|$)') {
        throw "Python $PYTHON_VERSION is outside the configured 3.10-3.14 range."
    }
    if ($PYTHON_VERSION -match '^3\.14' -and $PYTORCH_VERSION -match '^2\.(6|7)\.') {
        throw "PyTorch $PYTORCH_VERSION is not configured for Python 3.14."
    }
}
else {
    $HARDWARE_BACKEND = "preserve"
    $INSTALL_NUNCHAKU = $false
    $NUNCHAKU_CUDA_VARIANT = ""
    $NUNCHAKU_SUPPORTED_TORCH_VERSIONS = @()
}
if ($HARDWARE_BACKEND -ne "nvidia") { $INSTALL_NUNCHAKU = $false }

$VENV_PATH = "$BASE_PATH\comfy_env"
$COMFYUI_PARENT_DIR = $BASE_PATH
$USER_MODELS_PATH = Resolve-SharedPath $USER_MODELS_PATH "models" $SYMLINK_MODELS
$USER_INPUT_PATH = Resolve-SharedPath $USER_INPUT_PATH "input" $SYMLINK_INPUT
$USER_OUTPUT_PATH = Resolve-SharedPath $USER_OUTPUT_PATH "output" $SYMLINK_OUTPUT
$USER_USERDATA_PATH = Resolve-SharedPath $USER_USERDATA_PATH "user" $SYMLINK_USER
$USER_CUSTOM_NODES_PATH = Resolve-SharedPath $USER_CUSTOM_NODES_PATH "custom_nodes" $SYMLINK_CUSTOM_NODES

$COMFYUI_VERSION = "v$INPUT_COMFYUI_VERSION"
$COMFYUI_DIR_NAME = "ComfyUI_$INPUT_COMFYUI_VERSION"
$COMFYUI_FRONTEND_VERSION = $INPUT_FRONTEND_VERSION
$COMFYUI_ALIAS = $INPUT_ALIAS
$COMFYUI_WAS_CLONED = $false


if ($COMFYUI_ALIAS -notmatch '^[a-zA-Z_][a-zA-Z0-9_-]*$') { throw "Invalid launcher alias: $COMFYUI_ALIAS" }
if ($INPUT_COMFYUI_VERSION -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._-]*$') { throw "Invalid ComfyUI version: $INPUT_COMFYUI_VERSION" }
if ($INPUT_FRONTEND_VERSION -notmatch '^[a-zA-Z0-9][a-zA-Z0-9._+-]*$') { throw "Invalid frontend version: $INPUT_FRONTEND_VERSION" }

$uvPolicyArgs = @("--constraint", $ConstraintFile)
# CLI file options supersede uv's environment defaults, so forward both.
function Get-UvFileOptions([string]$Flag, [string]$Paths) {
    if (-not $Paths) { return }
    $files = if (Test-Path -LiteralPath $Paths -PathType Leaf) { $Paths } else { $Paths.Trim() -split '\s+' }
    foreach ($file in $files) { $Flag; $file }
}
$uvPolicyArgs += @(Get-UvFileOptions "--constraint" $env:UV_CONSTRAINT)
$managedPins = @($packagePins)
if ($Manage.Frontend -and $INSTALL_COMFYUI_FRONTEND) {
    $frontendPin = "comfyui-frontend-package==$COMFYUI_FRONTEND_VERSION"
    $managedPins += $frontendPin
    $frontendFile = Join-Path $RunTemp "frontend.txt"
    [IO.File]::WriteAllLines($frontendFile, [string[]]@($frontendPin))
    $uvPolicyArgs += @(Get-UvFileOptions "--overrides" $env:UV_OVERRIDE)
    $uvPolicyArgs += @("--overrides", $frontendFile)
} else { $packageExcludes += "comfyui-frontend-package" }
if (-not $Manage.Torch) { $packageExcludes += @("torch", "torchvision", "torchaudio") }
$uvPolicyArgs += @(Get-UvFileOptions "--excludes" $env:UV_EXCLUDE)
$mcpPolicyArgs = @($uvPolicyArgs)
if ($packageExcludes.Count) {
    $excludeFile = Join-Path $RunTemp "excludes.txt"
    [IO.File]::WriteAllLines($excludeFile, [string[]]$packageExcludes)
    $mcpPolicyArgs += @("--preserve-file", $excludeFile)
    $uvPolicyArgs += @("--excludes", $excludeFile)
}

function Invoke-LoggedCommand {
    param([string]$Program)
    # Route native diagnostics through the host so the transcript also captures them in Windows PowerShell.
    $nativeCommand = Get-Command $Program -CommandType Application -ErrorAction Stop | Select-Object -First 1
    $ErrorActionPreference = "Continue"
    & $nativeCommand.Source @args 2>&1 | ForEach-Object { Write-Host "$_" }
}

function Invoke-LoggedInstallerSupport {
    # Python writes to a pipe. Both ends must agree on its encoding before
    # PowerShell forwards the text to the host and the installer transcript.
    $previousEncoding = [Console]::OutputEncoding
    $previousPythonEncoding = $env:PYTHONIOENCODING
    try {
        [Console]::OutputEncoding = [System.Text.UTF8Encoding]::new($false)
        $env:PYTHONIOENCODING = "utf-8"
        Invoke-LoggedCommand "$VENV_PATH\Scripts\python.exe" $Support @args
    } finally {
        $env:PYTHONIOENCODING = $previousPythonEncoding
        [Console]::OutputEncoding = $previousEncoding
    }
}

function Install-Packages { Invoke-LoggedCommand uv pip install @uvPolicyArgs @args }

function Install-ConfiguredPins {
    param([string[]]$UpgradeArgs = @())
    if (-not $managedPins.Count) { return }
    Install-Packages @UpgradeArgs @managedPins
    if ($LASTEXITCODE -ne 0) { throw "Could not install the package requirements from $SettingsFile" }
    & "$VENV_PATH\Scripts\python.exe" $Support verify @managedPins
    if ($LASTEXITCODE -ne 0) { throw "Configured package verification failed" }
}

# Configuration Summary
# ============================================
function Get-SharingSummary {
    param([bool]$Enabled, [bool]$Managed, [string]$Path)
    if (-not $Managed) { return "Preserve existing entry" }
    if ($Enabled) { return "Shared ($Path)" }
    return "Local"
}

Write-Host "------------------------------------------" -ForegroundColor DarkGray
Write-Host "Resolved configuration ($CONFIG_MODE):"
Write-Host "  ComfyUI Version: $(if ($Manage.Comfy) { $COMFYUI_VERSION } else { "Preserved (location uses $COMFYUI_DIR_NAME)" })"
Write-Host "  ComfyUI Frontend: $(if (-not $Manage.Frontend) { "Preserved" } elseif ($INSTALL_COMFYUI_FRONTEND) { $COMFYUI_FRONTEND_VERSION } else { "Unmanaged" })"
Write-Host "  Python Version: $(if ($Manage.Python) { $PYTHON_VERSION } else { "Preserved" })"
if ($Manage.Torch) {
    Write-Host "  Hardware Backend: $HARDWARE_BACKEND"
    Write-Host "  PyTorch Stack: torch $PYTORCH_FULL_VERSION, torchvision $TORCHVISION_FULL_VERSION, torchaudio $TORCHAUDIO_FULL_VERSION"
} else {
    Write-Host "  PyTorch Stack: Preserved (installed metadata is inspected only when required)"
}
Write-Host "  Package requirements ($($packagePins.Count)): $($packagePins -join ', ')"
Write-Host "  Preserved packages: $($packageExcludes -join ', ')"
Write-Host "  Nunchaku: $(if (-not $Manage.Nunchaku) { "Preserved" } elseif ($INSTALL_NUNCHAKU) { "Enabled ($NUNCHAKU_VERSION, $NUNCHAKU_CUDA_VARIANT)" } else { "Disabled/unavailable for $HARDWARE_BACKEND" })"
Write-Host "  PowerShell: $($PSVersionTable.PSVersion.ToString())"
Write-Host ""
Write-Host "  Base Path: $BASE_PATH"
Write-Host "  ComfyUI Location: $COMFYUI_PARENT_DIR\$COMFYUI_DIR_NAME"
Write-Host "  Virtual Env: $VENV_PATH"
Write-Host "  Launch alias: $(if ($Manage.Launcher) { $COMFYUI_ALIAS } else { "Preserved" })"
if ($Manage.Launcher) { Write-Host "  Create standalone launcher files: $CREATE_LAUNCHER_FILES" }
Write-Host "  Launch Arguments: $(if ([string]::IsNullOrWhiteSpace($COMFYUI_LAUNCH_ARGS)) { "None" } else { $COMFYUI_LAUNCH_ARGS })"
Write-Host ""
Write-Host "  Custom shared paths: $USE_CUSTOM_SHARED_PATHS"
Write-Host "  Directory Sharing:"
Write-Host "    Models:       $(Get-SharingSummary $SYMLINK_MODELS $Manage.Models $USER_MODELS_PATH)"
Write-Host "    Input:        $(Get-SharingSummary $SYMLINK_INPUT $Manage.Input $USER_INPUT_PATH)"
Write-Host "    Output:       $(Get-SharingSummary $SYMLINK_OUTPUT $Manage.Output $USER_OUTPUT_PATH)"
Write-Host "    User Data:    $(Get-SharingSummary $SYMLINK_USER $Manage.User $USER_USERDATA_PATH)"
Write-Host "    Custom Nodes: $(Get-SharingSummary $SYMLINK_CUSTOM_NODES $Manage.Nodes $USER_CUSTOM_NODES_PATH)"
Write-Host "==========================================" -ForegroundColor Cyan
Write-Host ""

$configuredPythonTag = "cp$(($PYTHON_VERSION -split '\.')[0..1] -join '')"
$NUNCHAKU_AVAILABLE = $true
$NUNCHAKU_UNAVAILABLE_REASON = ""
if (-not $Manage.Nunchaku) {
    $NUNCHAKU_AVAILABLE = $false
    $NUNCHAKU_UNAVAILABLE_REASON = "installed Nunchaku state is preserved"
}
elseif (-not $INSTALL_NUNCHAKU) {
    $NUNCHAKU_AVAILABLE = $false
    $NUNCHAKU_UNAVAILABLE_REASON = "Nunchaku is disabled or the selected backend is not NVIDIA"
}
elseif (-not $NUNCHAKU_CUDA_VARIANT) {
    $NUNCHAKU_AVAILABLE = $false
    $NUNCHAKU_UNAVAILABLE_REASON = "no official $NUNCHAKU_VERSION wheel exists for $PYTORCH_WHEEL_VARIANT"
}
elseif ($NUNCHAKU_SUPPORTED_TORCH_VERSIONS -notcontains $PYTORCH_MAJOR_MINOR) {
    $NUNCHAKU_AVAILABLE = $false
    $NUNCHAKU_UNAVAILABLE_REASON = "no official wheel exists for PyTorch $PYTORCH_MAJOR_MINOR"
}
elseif ($NUNCHAKU_SUPPORTED_PYTHON_TAGS -notcontains $configuredPythonTag) {
    $NUNCHAKU_AVAILABLE = $false
    $NUNCHAKU_UNAVAILABLE_REASON = "no official wheel exists for $configuredPythonTag"
}

function Save-InstallerDefaults {
    if ($CONFIG_MODE -eq "skip") { return }
    if ((Read-Host "Save successful choices in config? (y/N)") -notmatch '^[Yy]$') { return }
    $updates = @{}
    if (($Steps[2] -or $Steps[11]) -and $Manage.Torch) { $updates.PYTORCH_WHEEL_VARIANT = $PYTORCH_WHEEL_VARIANT }
    if ($Steps[5]) {
        if ($Manage.Comfy) { $updates.DEFAULT_COMFYUI_VERSION = $INPUT_COMFYUI_VERSION }
        foreach ($pair in @(@("Models","MODELS"), @("Input","INPUT"), @("Output","OUTPUT"), @("User","USER"), @("Nodes","CUSTOM_NODES"))) {
            $key = "SYMLINK_" + $pair[1]
            if ($Manage[$pair[0]]) { $updates[$key] = Get-Variable $key -ValueOnly }
        }
    }
    if (($Steps[2] -or $Steps[4] -or $Steps[5] -or $Steps[8] -or $Steps[10] -or $Steps[11]) -and $Manage.Frontend) {
        $updates.INSTALL_COMFYUI_FRONTEND = $INSTALL_COMFYUI_FRONTEND
        if ($INSTALL_COMFYUI_FRONTEND) { $updates.DEFAULT_FRONTEND_VERSION = $COMFYUI_FRONTEND_VERSION }
    }
    if ($Steps[3] -and $Manage.Nunchaku) { $updates.INSTALL_NUNCHAKU = $INSTALL_NUNCHAKU }
    if ($Steps[12] -and $Manage.Launcher) {
        $updates.DEFAULT_ALIAS = $COMFYUI_ALIAS
        $updates.COMFYUI_LAUNCH_ARGS = $COMFYUI_LAUNCH_ARGS
        if ($Manage.Frontend -and $INSTALL_COMFYUI_FRONTEND) { $updates.PIN_FRONTEND_VERSION_IN_ALIAS = $PIN_FRONTEND_VERSION_IN_ALIAS }
    }
    $changes = @(foreach ($key in $updates.Keys) {
        $value = $updates[$key]
        if ($value -is [bool]) { $value = $value.ToString().ToLowerInvariant() }
        "$key=$value"
    })
    $pythonCmd = "$VENV_PATH\Scripts\python.exe"
    if (-not (Test-Path -LiteralPath $pythonCmd)) { $pythonCmd = "python" }
    try {
        & $pythonCmd $Support save $SettingsFile windows @changes
        if ($LASTEXITCODE -ne 0) { throw "configuration update failed" }
    } catch { Write-Warn "Could not save choices to $SettingsFile. $_" }
}


# Step Selection
# ============================================
Write-Host "Select installation steps (numbers, ranges, or 'a' for all - e.g., 7-11 or 1 5 7-9 or 5,12):"
Write-Host ""
Write-Host "   1) Python environment (pyenv-win + venv)"
Write-Host "   2) PyTorch and base dependencies"
Write-Host "   3) Nunchaku acceleration library"
Write-Host "   4) Face recognition libraries"
Write-Host "   5) ComfyUI core"
Write-Host "   6) Install local ComfyUI MCP server (included in 'a': $INSTALL_COMFY_MCP)"
Write-Host "   7) Clone custom nodes"
Write-Host "   8) Install custom node dependencies"
Write-Host "   9) Performance libraries (llama-cpp, sageattention)"
Write-Host "  10) Upgrade and pin package versions"
Write-Host "  11) Enforce final package versions"
Write-Host "  12) Configure PowerShell aliases ($COMFYUI_ALIAS, envact)"
Write-Host "  13) Compatibility audit and curated repair"
Write-Host ""
Write-Host "Unavailable steps:"
if (-not $Manage.Python) { Write-Host "   1) Python version is preserved" }
if (-not $Manage.Torch) { Write-Host "   2) PyTorch stack is preserved" }
if (-not $NUNCHAKU_AVAILABLE) { Write-Host "   3) $NUNCHAKU_UNAVAILABLE_REASON" }
if (-not $Manage.Comfy) { Write-Host "   5) ComfyUI checkout is preserved" }
if (-not $Manage.Launcher) { Write-Host "  12) Launchers are preserved" }
Write-Host ""
Write-Host "   a) All steps (default)"
Write-Host ""
$STEP_SELECTION = Read-Host "Your selection [a]"
if ([string]::IsNullOrWhiteSpace($STEP_SELECTION)) { $STEP_SELECTION = "a" }
# Normalize commas to spaces so "5,12" and "5 12" both work
$STEP_SELECTION = $STEP_SELECTION -replace ',', ' '

# Initialize step flags
$Steps = @{}
for ($i = 1; $i -le 13; $i++) { $Steps[$i] = $false }

if ($STEP_SELECTION -eq "a") {
    for ($i = 1; $i -le 13; $i++) { $Steps[$i] = $true }
    if (-not $INSTALL_NUNCHAKU) { $Steps[3] = $false }
    $Steps[6] = $INSTALL_COMFY_MCP
}
else {
    # Expand ranges (e.g., "7-11" -> 6,7,8,9,10) and individual numbers
    $expanded = @()
    foreach ($token in ($STEP_SELECTION -split '\s+')) {
        if ($token -match '^(\d+)-(\d+)$') {
            $start = [int]$Matches[1]
            $end   = [int]$Matches[2]
            for ($i = $start; $i -le $end; $i++) { $expanded += $i }
        }
        else {
            $expanded += $token
        }
    }

    foreach ($num in $expanded) {
        $n = 0
        if ([int]::TryParse("$num", [ref]$n) -and $n -ge 1 -and $n -le 13) {
            $Steps[$n] = $true
        }
        else {
            Write-Warn "Unknown option: $num"
        }
    }
}

function Disable-Step {
    param([int]$Number, [string]$Reason)
    if ($Steps[$Number]) { Write-Warn "Step $Number unavailable: $Reason" }
    $Steps[$Number] = $false
}

if (-not $Manage.Python) { Disable-Step 1 "Python version is preserved" }
if (-not $Manage.Torch) { Disable-Step 2 "the installed PyTorch stack is preserved" }
if (-not $NUNCHAKU_AVAILABLE) { Disable-Step 3 $NUNCHAKU_UNAVAILABLE_REASON }
if (-not $Manage.Comfy) { Disable-Step 5 "ComfyUI checkout management is preserved" }
if (-not $Manage.Launcher) { Disable-Step 12 "launcher alias, arguments, or pinning are preserved" }

$nodeUrls = @()
if ($Steps[7]) {
    $destinations = @{}
    $lineNumber = 0
    foreach ($line in [IO.File]::ReadAllLines($NodeList)) {
        $lineNumber++
        $url = $line.Trim().TrimEnd("/")
        if (-not $url -or $url.StartsWith("#")) { continue }
        if ($url -notmatch '^https://[^/?#\s]+/(?:[^/?#\s]+/)*([a-zA-Z0-9_-][a-zA-Z0-9._-]*)$') {
            throw "$NodeList line $lineNumber - invalid repository URL: $url"
        }
        $repo = $Matches[1] -replace '\.git$', ''
        $normalized = $url -replace '\.git$', ''
        if ($destinations.ContainsKey($repo)) {
            if ($destinations[$repo] -ne $normalized) { throw "$NodeList line $lineNumber - multiple repositories named $repo" }
            continue
        }
        $destinations[$repo] = $normalized
        $nodeUrls += $url
    }
}

if (($Steps.Values | Where-Object { $_ }).Count -eq 0) {
    throw "No available steps remain after applying the configuration."
}

$needsVenvSteps = @(2..13)
$needsVenv = @($needsVenvSteps | Where-Object { $Steps[$_] }).Count -gt 0
$activateScriptForCheck = Join-Path $VENV_PATH "Scripts\Activate.ps1"
if ($needsVenv -and -not $Steps[1] -and -not (Test-Path -LiteralPath $activateScriptForCheck) -and
    $env:COMFY_INSTALLER_TEST_VENV_PRESENT -ne "1") {
    throw "Selected steps require an existing virtual environment at $VENV_PATH because step 1 was omitted."
}

$needsComfy = @((7, 8, 9, 12) | Where-Object { $Steps[$_] }).Count -gt 0
$COMFYUI_DIR = Join-Path $COMFYUI_PARENT_DIR $COMFYUI_DIR_NAME
if ($needsComfy -and -not $Steps[5] -and -not (Test-Path -LiteralPath $COMFYUI_DIR) -and
    $env:COMFY_INSTALLER_TEST_COMFYUI_PRESENT -ne "1") {
    throw "Selected steps require an existing ComfyUI checkout at $COMFYUI_DIR because step 5 was omitted."
}

# Display selected steps
Write-Host ""
Write-Host "Selected steps:" -ForegroundColor White
$stepNames = @{
    1 = "Python environment"
    2 = "PyTorch and base dependencies"
    3 = "Nunchaku"
    4 = "Face recognition libraries"
    5 = "ComfyUI core"
    6 = "Local ComfyUI MCP server"
    7 = "Clone custom nodes"
    8 = "Custom node dependencies"
    9 = "Performance libraries"
    10 = "Upgrade/pin packages"
    11 = "Enforce final versions"
    12 = "Configure PowerShell aliases"
    13 = "Compatibility audit and curated repair"
}
foreach ($i in 1..13) {
    if ($Steps[$i]) {
        Write-Host "  [x] $($stepNames[$i])" -ForegroundColor Green
    }
}
Write-Host ""

$confirm = Read-Host "Continue with these steps? (y/N)"
if ($confirm -notmatch '^[Yy]') {
    Write-Host "Installation cancelled."
    exit 0
}
Write-Host ""

if ($env:COMFY_INSTALLER_TEST_MODE -eq "1") {
    Write-Host "Test mode: selected steps were simulated."
    Save-InstallerDefaults
    $RunResult = "completed"
    exit 0
}

# ============================================
# Activate an existing venv for environment-dependent steps when step 1 is omitted
# ============================================
$COMFYUI_DIR = Join-Path $COMFYUI_PARENT_DIR $COMFYUI_DIR_NAME
$ACTIVATE_SCRIPT = Join-Path $VENV_PATH "Scripts\Activate.ps1"

if ((Test-Path -LiteralPath $VENV_PATH) -and (Test-Path -LiteralPath $ACTIVATE_SCRIPT) -and (-not $Steps[1])) {
    Write-Host "Found existing virtual environment at $VENV_PATH"
    Write-Step "Activating virtual environment..."
    & $ACTIVATE_SCRIPT
    Write-Success "Virtual environment activated"
    Write-Host ""
}

# ============================================================================
# [1/13] Python Environment Setup
# ============================================================================
if ($Steps[1]) {
    $CurrentStep = "step 1"

    Write-Header "[1/13] Setting up Python Environment"

    # Check if pyenv-win is installed
    $pyenvInstalled = Test-CommandExists "pyenv"

    if (-not $pyenvInstalled) {
        Write-Step "pyenv-win not found. Installing pyenv-win..."

        # Install pyenv-win via PowerShell (official method)
        $pyenvHome = "$env:USERPROFILE\.pyenv\pyenv-win"
        if (-not (Test-Path $pyenvHome)) {
            Write-Step "Downloading pyenv-win..."
            # Use the official installer
            Invoke-WebRequest -UseBasicParsing -Uri "https://raw.githubusercontent.com/pyenv-win/pyenv-win/master/pyenv-win/install-pyenv-win.ps1" -OutFile "$env:TEMP\install-pyenv-win.ps1"
            & "$env:TEMP\install-pyenv-win.ps1"
            Remove-Item "$env:TEMP\install-pyenv-win.ps1" -Force -ErrorAction SilentlyContinue
        }
        else {
            Write-Success "Found existing pyenv-win installation at $pyenvHome"
        }

        # Add pyenv-win to PATH for this session
        $env:PYENV = "$env:USERPROFILE\.pyenv\pyenv-win"
        $env:PYENV_HOME = $env:PYENV
        $env:PYENV_ROOT = $env:PYENV
        $env:PATH = "$env:PYENV\bin;$env:PYENV\shims;$env:PATH"

        # Verify pyenv is now available
        if (-not (Test-CommandExists "pyenv")) {
            Write-Host ""
            Write-Warn "pyenv-win installation may require a shell restart."
            Write-Host "  Please close this PowerShell window, open a new one, and re-run this script."
            Write-Host "  If pyenv-win is still not found, follow: https://github.com/pyenv-win/pyenv-win#installation"
            Write-Host ""
            Read-Host "Press Enter to exit"
            throw "Python environment setup stopped"
        }

        Write-Success "pyenv-win configured successfully"
        Write-Host ""
    }
    else {
        Write-Success "pyenv-win is already installed"
        # Ensure pyenv paths are set for this session
        $env:PYENV = "$env:USERPROFILE\.pyenv\pyenv-win"
        $env:PYENV_HOME = $env:PYENV
        $env:PYENV_ROOT = $env:PYENV
    }

    # Check if the required Python version is installed
    $installedVersions = & pyenv versions --bare 2>$null
    if ($installedVersions -notcontains $PYTHON_VERSION) {
        Write-Step "Installing Python $PYTHON_VERSION via pyenv-win..."
        Invoke-LoggedCommand pyenv install $PYTHON_VERSION
        if ($LASTEXITCODE -ne 0) { throw "Failed to install Python $PYTHON_VERSION." }
        Write-Success "Python $PYTHON_VERSION installed"
    }
    else {
        Write-Success "Python $PYTHON_VERSION already installed"
    }

    # Set local Python version
    Write-Step "Setting Python version to $PYTHON_VERSION..."
    if (-not (Test-Path -LiteralPath $BASE_PATH)) { New-Item -ItemType Directory -Path $BASE_PATH -Force | Out-Null }
    Push-Location -LiteralPath $BASE_PATH
    try {
        pyenv local $PYTHON_VERSION
        if ($LASTEXITCODE -ne 0) { throw "Failed to select Python $PYTHON_VERSION." }
        pyenv rehash
        if ($LASTEXITCODE -ne 0) { throw "Failed to refresh pyenv shims." }
        # Resolve while the local version selection is in scope, then keep the
        # absolute executable path after returning to the caller's directory.
        $pythonCmd = & pyenv which python
        if ($LASTEXITCODE -ne 0 -or -not $pythonCmd) {
            throw "Could not locate Python $PYTHON_VERSION through pyenv."
        }
        $pythonCmd = ($pythonCmd | Select-Object -First 1).Trim()
    }
    finally { Pop-Location }

    # Verify the executable used to create the environment, not the caller's shim.
    $currentPython = & $pythonCmd -c "import platform; print(platform.python_version())"
    if ($LASTEXITCODE -ne 0 -or $currentPython -ne $PYTHON_VERSION) {
        throw "Expected Python $PYTHON_VERSION, but $pythonCmd reported $currentPython."
    }
    Write-Success "Using Python $currentPython"

    # Extract Python wheel tag (e.g., 3.12 -> cp312)
    $pyMajorMinor = ($PYTHON_VERSION -split '\.')[0..1] -join ''
    $PYTHON_WHEEL_TAG = "cp$pyMajorMinor"
    Write-Success "Python wheel tag: $PYTHON_WHEEL_TAG"

    # Validate Python version compatibility
    $supportedVersions = @("cp310", "cp311", "cp312", "cp313", "cp314")
    if ($supportedVersions -notcontains $PYTHON_WHEEL_TAG) {
        Write-Warn "Python $currentPython ($PYTHON_WHEEL_TAG) may not have prebuilt wheels"
        Write-Host "   Supported versions: Python 3.10, 3.11, 3.12, 3.13, 3.14"
        $reply = Read-Host "Continue anyway? (y/N)"
        if ($reply -notmatch '^[Yy]') {
            Write-Host "Installation cancelled."
            throw "Python environment setup stopped"
        }
    }

    # Create venv if it doesn't exist
    if (-not (Test-Path -LiteralPath $VENV_PATH)) {
        Write-Step "Creating virtual environment at $VENV_PATH..."
        & $pythonCmd -m venv $VENV_PATH
        if ($LASTEXITCODE -ne 0) { throw "Failed to create the virtual environment at $VENV_PATH." }
        Write-Success "Virtual environment created"
    }
    else {
        Write-Success "Virtual environment already exists at $VENV_PATH"
    }

    # Activate the virtual environment
    Write-Step "Activating virtual environment..."
    & "$VENV_PATH\Scripts\Activate.ps1"
    Write-Success "Virtual environment activated"

    # Install uv (ultra-fast pip replacement)
    Write-Step "Installing uv package manager..."
    Invoke-LoggedCommand pip install --upgrade uv
    if ($LASTEXITCODE -ne 0) { throw "Failed to install uv" }
    Write-Success "uv installed successfully"

    # Configure uv to use copy mode
    $env:UV_LINK_MODE = "copy"

    # Store wheel tag for later steps
    $script:PYTHON_WHEEL_TAG = $PYTHON_WHEEL_TAG
}
else {
    # Compute wheel tag if not set by step 1
    $pyMajorMinor = ($PYTHON_VERSION -split '\.')[0..1] -join ''
    $script:PYTHON_WHEEL_TAG = "cp$pyMajorMinor"
}

# Ensure UV_LINK_MODE is set for all steps
$env:UV_LINK_MODE = "copy"

# ============================================================================
# Inspect unmanaged versions only when selected dependency work needs exact
# constraints. Missing preserved packages receive an impossible constraint.
function Get-InstalledDistributionVersion {
    param([string]$Distribution)
    $ErrorActionPreference = "Continue"
    $venvPython = Join-Path $VENV_PATH "Scripts\python.exe"
    if (-not (Test-Path -LiteralPath $venvPython)) {
        return "0+preserve"
    }
    $result = & $venvPython -c "import importlib.metadata,sys; print(importlib.metadata.version(sys.argv[1]))" $Distribution 2>$null
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($result)) { return "0+preserve" }
    return ($result | Select-Object -First 1).Trim()
}

$metadataRequired = @((2, 3, 4, 5, 6, 8, 9, 10, 11, 13) | Where-Object { $Steps[$_] }).Count -gt 0
if ($metadataRequired) {
    $script:PYTHON_WHEEL_TAG = (python -c "import sys; print(f'cp{sys.version_info.major}{sys.version_info.minor}')").Trim()
    if ($LASTEXITCODE -ne 0) { throw "Could not inspect the active Python wheel tag." }
    if (-not $Manage.Torch) {
        $PYTORCH_FULL_VERSION = Get-InstalledDistributionVersion "torch"
        $TORCHVISION_FULL_VERSION = Get-InstalledDistributionVersion "torchvision"
        $TORCHAUDIO_FULL_VERSION = Get-InstalledDistributionVersion "torchaudio"
        $installedTorchBase = ($PYTORCH_FULL_VERSION -split '\+')[0]
        $PYTORCH_MAJOR_MINOR = ($installedTorchBase -split '\.')[0..1] -join '.'
        $backendMetadata = & {
            $ErrorActionPreference = "Continue"
            python -c "import torch; print(f'nvidia:{torch.version.cuda}' if torch.version.cuda else ('cpu' if not torch.version.hip else f'rocm:{torch.version.hip}'))" 2>$null
        }
        if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($backendMetadata)) {
            $backendMetadata = "unknown"
        } else {
            $backendMetadata = ($backendMetadata | Select-Object -First 1).Trim()
        }
        switch -Regex ($backendMetadata) {
            '^nvidia:' {
                $HARDWARE_BACKEND = "nvidia"
                $installedCudaVersion = $backendMetadata.Substring(7)
                $PYTORCH_WHEEL_VARIANT = "cu$($installedCudaVersion.Replace('.', ''))"
                $PYTORCH_INDEX_URL = "https://download.pytorch.org/whl/$PYTORCH_WHEEL_VARIANT"
            }
            '^rocm:' {
                $HARDWARE_BACKEND = "rocm"
                $installedVariant = ($PYTORCH_FULL_VERSION -split '\+', 2)[1]
                $PYTORCH_WHEEL_VARIANT = if ($installedVariant -match '^rocm') { $installedVariant } else { "rocm" }
                $PYTORCH_INDEX_URL = $AMD_ROCM_BASE_URL
            }
            '^cpu$' {
                $HARDWARE_BACKEND = "cpu"
                $PYTORCH_WHEEL_VARIANT = "cpu"
                $PYTORCH_INDEX_URL = "https://download.pytorch.org/whl/cpu"
            }
            default { $HARDWARE_BACKEND = "unknown" }
        }
        Write-Host "   Preserving installed PyTorch metadata: $PYTORCH_FULL_VERSION"
        Write-Host "   Detected installed hardware backend: $HARDWARE_BACKEND"
    }

}

[IO.File]::WriteAllLines($ConstraintFile, [string[]]@(
    $packagePins
    "torch==$PYTORCH_FULL_VERSION"
    "torchvision==$TORCHVISION_FULL_VERSION"
    "torchaudio==$TORCHAUDIO_FULL_VERSION"
))

# [2/13] Install PyTorch
# ============================================================================
if ($Steps[2]) {
    $CurrentStep = "step 2"

    Write-Header "[2/13] Installing PyTorch and Base Dependencies"

    Write-Step "Installing PyTorch ${PYTORCH_FULL_VERSION}..."
    Install-ManagedPyTorchStack
    if ($HARDWARE_BACKEND -eq "rocm") {
        if (Test-AmdRocmTorch) {
            $amdDeviceName = (python -c "import torch; print(torch.cuda.get_device_name(0))" | Select-Object -First 1)
            Write-Success "AMD ROCm GPU runtime probe: $amdDeviceName"
        }
        else {
            throw "AMD PyTorch installed, but ROCm could not access a supported GPU. Verify Windows 11, driver $AMD_ROCM_REQUIRED_DRIVER, and AMD's supported-hardware matrix."
        }
    }
}

# ============================================================================
# [3/13] Install Nunchaku
# ============================================================================
if ($Steps[3]) {
    $CurrentStep = "step 3"
    Write-Header "[3/13] Installing Nunchaku Acceleration Library"

    $PYTHON_WHEEL_TAG = (python -c "import sys; print(f'cp{sys.version_info.major}{sys.version_info.minor}')").Trim()
    if ($LASTEXITCODE -ne 0) { throw "Could not inspect the active Python wheel tag." }
    if (-not $NUNCHAKU_CUDA_VARIANT) {
        throw "Nunchaku $NUNCHAKU_VERSION has no official wheel for $PYTORCH_WHEEL_VARIANT."
    }
    if ($NUNCHAKU_SUPPORTED_TORCH_VERSIONS -notcontains $PYTORCH_MAJOR_MINOR) {
        throw "Nunchaku $NUNCHAKU_VERSION $NUNCHAKU_CUDA_VARIANT has no official wheel for PyTorch $PYTORCH_MAJOR_MINOR."
    }
    if ($NUNCHAKU_SUPPORTED_PYTHON_TAGS -notcontains $PYTHON_WHEEL_TAG) {
        throw "Nunchaku $NUNCHAKU_VERSION has no official wheel for $PYTHON_WHEEL_TAG."
    }

    $NUNCHAKU_WHEEL = "https://github.com/nunchaku-ai/nunchaku/releases/download/v$NUNCHAKU_VERSION/nunchaku-$NUNCHAKU_VERSION+${NUNCHAKU_CUDA_VARIANT}torch$PYTORCH_MAJOR_MINOR-$PYTHON_WHEEL_TAG-$PYTHON_WHEEL_TAG-win_amd64.whl"
    Write-Step "Installing official Nunchaku wheel ($NUNCHAKU_CUDA_VARIANT, torch $PYTORCH_MAJOR_MINOR, $PYTHON_WHEEL_TAG)..."
    Install-Packages $NUNCHAKU_WHEEL
    if ($LASTEXITCODE -ne 0) {
        throw "Failed to install official Nunchaku wheel: $NUNCHAKU_WHEEL. No PyPI fallback was attempted."
    }
}

# ============================================================================
# [4/13] Install Face Recognition and Runtime Libraries
# ============================================================================
if ($Steps[4]) {
    $CurrentStep = "step 4"

    Write-Header "[4/13] Installing Face Recognition and Runtime Libraries"


    Write-Step "Installing face recognition and runtime libraries..."
    Write-Host "   Using package constraints from $SettingsFile"

    $packages = @(
        "facexlib",
        "insightface",
        "onnxruntime",
        "onnxruntime-gpu",
        "comfy-cli",
        "bitsandbytes>=0.46.1",
        "hf-xet",
        "requests",
        "pilgram",
        "facenet_pytorch"
    )

    foreach ($pkg in $packages) {
        Invoke-SafeCommand "Installing $pkg" {
            Install-Packages $pkg
        } -Optional
    }

    # Note: tensorflow and tf-keras are often problematic on Windows
    # Attempt installation but don't fail
    Invoke-SafeCommand "Installing tensorflow" {
        Install-Packages tensorflow
    } -Optional

    Invoke-SafeCommand "Installing tf-keras" {
        Install-Packages tf-keras
    } -Optional

}

# ============================================================================
# [5/13] Install ComfyUI
# ============================================================================
if ($Steps[5]) {
    $CurrentStep = "step 5"

    Write-Header "[5/13] Installing ComfyUI Core"

    $COMFYUI_DIR = Join-Path $COMFYUI_PARENT_DIR $COMFYUI_DIR_NAME

    if (-not (Test-Path -LiteralPath (Join-Path $COMFYUI_DIR ".git"))) {
        Write-Step "Cloning ComfyUI repository to $COMFYUI_DIR..."
        if (-not (Test-Path -LiteralPath $COMFYUI_PARENT_DIR)) {
            New-Item -ItemType Directory -Path $COMFYUI_PARENT_DIR -Force | Out-Null
        }
        Push-Location -LiteralPath $COMFYUI_PARENT_DIR
        Invoke-LoggedCommand git clone https://github.com/comfyanonymous/ComfyUI.git $COMFYUI_DIR_NAME
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath (Join-Path $COMFYUI_DIR ".git"))) {
            throw "Failed to clone ComfyUI into $COMFYUI_DIR"
        }
        $COMFYUI_WAS_CLONED = $true

        if ($COMFYUI_VERSION) {
            Write-Step "Checking out ComfyUI version: $COMFYUI_VERSION"
            Set-Location -LiteralPath $COMFYUI_DIR
            Invoke-LoggedCommand git checkout $COMFYUI_VERSION
            if ($LASTEXITCODE -ne 0) { throw "Failed to check out ComfyUI $COMFYUI_VERSION." }
        }
        Pop-Location
    }
    else {
        Write-Success "ComfyUI already exists at $COMFYUI_DIR"

        if ($COMFYUI_VERSION) {
            Push-Location -LiteralPath $COMFYUI_DIR
            $currentCommit = git rev-parse HEAD
            $targetCommit = $null

            $previousErrorAction = $ErrorActionPreference
            try {
                $ErrorActionPreference = "Continue"
                $targetCommit = git rev-parse --verify $COMFYUI_VERSION 2>$null
                $targetResolved = $LASTEXITCODE -eq 0
            }
            finally { $ErrorActionPreference = $previousErrorAction }
            if (-not $targetResolved) {
                Write-Step "Fetching updates to resolve version: $COMFYUI_VERSION"
                Invoke-LoggedCommand git fetch origin
                if ($LASTEXITCODE -ne 0) { throw "Failed to fetch ComfyUI updates." }
                try {
                    $ErrorActionPreference = "Continue"
                    $targetCommit = git rev-parse --verify $COMFYUI_VERSION 2>$null
                    if ($LASTEXITCODE -ne 0) { $targetCommit = $null }
                }
                finally { $ErrorActionPreference = $previousErrorAction }
            }

            if (-not $targetCommit) {
                Write-Warn "Could not resolve version '$COMFYUI_VERSION'. Attempting checkout..."
                Invoke-LoggedCommand git checkout $COMFYUI_VERSION
                if ($LASTEXITCODE -ne 0) { throw "Failed to check out ComfyUI $COMFYUI_VERSION." }
            }
            elseif ($currentCommit -ne $targetCommit) {
                Write-Step "Checking out ComfyUI version: $COMFYUI_VERSION"
                Invoke-LoggedCommand git checkout $COMFYUI_VERSION
                if ($LASTEXITCODE -ne 0) { throw "Failed to check out ComfyUI $COMFYUI_VERSION." }
            }
            else {
                Write-Success "Already on version: $COMFYUI_VERSION"
            }
            Pop-Location
        }
    }

    # Install ComfyUI base requirements
    Write-Host ""
    Write-Step "Installing ComfyUI dependencies..."
    Push-Location -LiteralPath $COMFYUI_DIR


    Write-Host "   Using package constraints from $SettingsFile"
    Install-Packages -r requirements.txt
    if ($LASTEXITCODE -ne 0) { throw "Could not install ComfyUI requirements" }
    Pop-Location
}

# ============================================================================
# Configure Shared/Local ComfyUI Directories
# ============================================================================

Write-Header "Configuring Shared and Local Directories"

$COMFYUI_DIR = Join-Path $COMFYUI_PARENT_DIR $COMFYUI_DIR_NAME

if ($Steps[5] -and $Manage.Models) { Set-ComfyDirectorySharing -Name "Models" -LocalPath (Join-Path $COMFYUI_DIR "models") -SharedPath $USER_MODELS_PATH -Enabled $SYMLINK_MODELS -NewInstall $COMFYUI_WAS_CLONED }
if ($Steps[5] -and $Manage.Input) { Set-ComfyDirectorySharing -Name "Input" -LocalPath (Join-Path $COMFYUI_DIR "input") -SharedPath $USER_INPUT_PATH -Enabled $SYMLINK_INPUT -NewInstall $COMFYUI_WAS_CLONED }
if ($Steps[5] -and $Manage.Output) { Set-ComfyDirectorySharing -Name "Output" -LocalPath (Join-Path $COMFYUI_DIR "output") -SharedPath $USER_OUTPUT_PATH -Enabled $SYMLINK_OUTPUT -NewInstall $COMFYUI_WAS_CLONED }
if ($Steps[5] -and $Manage.User) { Set-ComfyDirectorySharing -Name "User Data" -LocalPath (Join-Path $COMFYUI_DIR "user") -SharedPath $USER_USERDATA_PATH -Enabled $SYMLINK_USER -NewInstall $COMFYUI_WAS_CLONED }
if ($Steps[5] -and $Manage.Nodes) { Set-ComfyDirectorySharing -Name "Custom Nodes" -LocalPath (Join-Path $COMFYUI_DIR "custom_nodes") -SharedPath $USER_CUSTOM_NODES_PATH -Enabled $SYMLINK_CUSTOM_NODES -NewInstall $COMFYUI_WAS_CLONED }

# ============================================================================
# [6/13] Local ComfyUI MCP server
# ============================================================================
if ($Steps[6]) {
    $CurrentStep = "step 6"
    Write-Header "[6/13] Installing local ComfyUI MCP server"
    $mcpSettings = Join-Path $PSScriptRoot "mcp-config"
    $checkoutPath = $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($COMFYUI_DIR)
    Invoke-LoggedInstallerSupport install-comfy-mcp $checkoutPath $mcpSettings $RunLog @mcpPolicyArgs
    if ($LASTEXITCODE -ne 0) {
        if (-not $Steps[13]) { throw "Local ComfyUI MCP server installation failed." }
        $mcpSetupFailed = $true
        Write-Warn "MCP setup failed. The selected steps will continue through the audit and the run will exit with an error."
    }
}

# ============================================================================
# [7/13] Clone Custom Nodes
# ============================================================================
if ($Steps[7]) {
    $CurrentStep = "step 7"

    Write-Header "[7/13] Cloning Custom Nodes"

    $COMFYUI_DIR = Join-Path $COMFYUI_PARENT_DIR $COMFYUI_DIR_NAME
    $CUSTOM_NODES_DIR = Join-Path $COMFYUI_DIR "custom_nodes"

    if (-not (Test-Path -LiteralPath $CUSTOM_NODES_DIR)) {
        New-Item -ItemType Directory -Path $CUSTOM_NODES_DIR -Force | Out-Null
    }
    Push-Location -LiteralPath $CUSTOM_NODES_DIR

    foreach ($url in $nodeUrls) { Copy-IfMissing $url }

    Pop-Location
}

# ============================================================================
# [8/13] Install Custom Node Dependencies
# ============================================================================
if ($Steps[8]) {
    $CurrentStep = "step 8"

    Write-Header "[8/13] Installing Custom Node Dependencies"

    $COMFYUI_DIR = Join-Path $COMFYUI_PARENT_DIR $COMFYUI_DIR_NAME
    $CUSTOM_NODES_DIR = Join-Path $COMFYUI_DIR "custom_nodes"


    Write-Host "Using package constraints from $SettingsFile"
    Write-Host ""

    $nodeConstraints = @()
    if (-not $packageNames.ContainsKey("numba")) {
        $nodeConstraintFile = Join-Path $RunTemp "node-constraints.txt"
        [IO.File]::WriteAllLines($nodeConstraintFile, [string[]]@("numba>=0.58.0"))
        $nodeConstraints = @("--constraint", $nodeConstraintFile)
    }
    $disabledRoot = Join-Path $CUSTOM_NODES_DIR ".disabled"
    if (Test-Path -LiteralPath $disabledRoot) {
        Write-Host " [--] Skipping ComfyUI-Manager disabled nodes in $disabledRoot"
    }
    $nodeDirs = Get-ChildItem -LiteralPath $CUSTOM_NODES_DIR -Force -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -ine ".disabled" -and -not $_.Name.EndsWith(".disabled", [System.StringComparison]::OrdinalIgnoreCase) }
    foreach ($nodeDir in $nodeDirs) {
        $reqFile = Join-Path $nodeDir.FullName "requirements.txt"
        if (Test-Path -LiteralPath $reqFile) {
            Write-Host ""
            Invoke-SafeCommand "Installing dependencies for: $($nodeDir.Name)" {
                Install-Packages -r $reqFile @nodeConstraints
            } -Optional
        }
    }
    $legacyDisabled = Get-ChildItem -LiteralPath $CUSTOM_NODES_DIR -Force -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name.EndsWith(".disabled", [System.StringComparison]::OrdinalIgnoreCase) }
    foreach ($disabledNode in $legacyDisabled) {
        Write-Host " [--] Skipping legacy disabled node: $($disabledNode.Name)"
    }

}

# ============================================================================
# [9/13] Install Performance Libraries
# ============================================================================
if ($Steps[9]) {
    $CurrentStep = "step 9"

    Write-Header "[9/13] Installing Performance Libraries"


    # Install llama-cpp-python
    Invoke-SafeCommand "Installing llama-cpp-python" {
        Install-Packages "llama-cpp-python>=0.3.16"
    } -Optional

    if ($HARDWARE_BACKEND -eq "nvidia") {
        Write-Host ""
        if ($packageNames.ContainsKey("flash-attn")) {
            Write-Host "Using the Flash Attention policy from config."
        } else {
            Write-Warn "Upstream Flash Attention does not publish official Windows wheels for this configuration."
            Remove-FlashAttention
            Write-Host "   Flash Attention is disabled; ComfyUI will use PyTorch attention."
        }
        if (-not (Test-PythonImport "import kornia")) {
            throw "Kornia still fails to import after removing Flash Attention."
        }

        Install-SageAttention
    }
    else {
        Write-Host ""
        Write-Warn "Removing CUDA-only attention accelerators for $HARDWARE_BACKEND"
        Remove-FlashAttention
        if (-not $packageNames.ContainsKey("sageattention")) { uv pip uninstall sageattention 2>$null | Out-Null }
    }

}

# ============================================================================
# [10/13] Upgrade & Pin Package Versions
# ============================================================================
if ($Steps[10]) {
    $CurrentStep = "step 10"
    Write-Header "[10/13] Upgrading & Pinning Package Versions"

    $upgradeArgs = @()
    foreach ($name in $packageNames.Keys) {
        if ($packageNames[$name] -eq "pin") { $upgradeArgs += @("--upgrade-package", $name) }
    }
    if (-not $packageNames.ContainsKey("nvidia-ml-py")) {
        $upgradeConstraints = Join-Path $RunTemp "upgrade-constraints.txt"
        [IO.File]::WriteAllLines($upgradeConstraints, [string[]]@("nvidia-ml-py>=12,<13"))
        $upgradeArgs += @("--constraint", $upgradeConstraints)
    }
    Install-ConfiguredPins -UpgradeArgs $upgradeArgs
}

# ============================================================================
# [11/13] Enforce Configured Package Versions
# ============================================================================
if ($Steps[11]) {
    $CurrentStep = "step 11"
    Write-Header "[11/13] Enforcing Configured Package Versions"

    if ($Manage.Torch) {
        Install-ManagedPyTorchStack
        & "$VENV_PATH\Scripts\python.exe" $Support verify "torch==$PYTORCH_FULL_VERSION" "torchvision==$TORCHVISION_FULL_VERSION" "torchaudio==$TORCHAUDIO_FULL_VERSION"
        if ($LASTEXITCODE -ne 0) { throw "Configured PyTorch verification failed" }
    }
    Install-ConfiguredPins
    Write-Success "Managed package versions enforced successfully"
}

# ============================================================================
# [12/13] Create Launcher Scripts and PowerShell Aliases
# ============================================================================
if ($Steps[12]) {
    $CurrentStep = "step 12"

    Write-Header "[12/13] Configuring PowerShell Aliases"

    $COMFYUI_DIR = Join-Path $COMFYUI_PARENT_DIR $COMFYUI_DIR_NAME

    function Quote-LauncherValue([string]$Value) { return "'" + $Value.Replace("'", "''") + "'" }

    $pythonLiteral = Quote-LauncherValue "$VENV_PATH\Scripts\python.exe"
    $activateLiteral = Quote-LauncherValue "$VENV_PATH\Scripts\Activate.ps1"
    $checkoutLiteral = Quote-LauncherValue $COMFYUI_DIR
    $argumentJson = & "$VENV_PATH\Scripts\python.exe" $Support launcher-args windows $COMFYUI_LAUNCH_ARGS
    if ($LASTEXITCODE -ne 0) { throw "Invalid launcher arguments in config" }
    $argumentLiterals = @(foreach ($argument in (ConvertFrom-Json -InputObject $argumentJson)) { Quote-LauncherValue $argument })

    $launchCommand = "& $pythonLiteral main.py @configuredArgs @args"
    $commands = @(
        "& $activateLiteral"
        "Set-Location -LiteralPath $checkoutLiteral -ErrorAction Stop"
        '$configuredArgs = @(' + ($argumentLiterals -join ', ') + ')'
        if ($Manage.Frontend -and $INSTALL_COMFYUI_FRONTEND -and $PIN_FRONTEND_VERSION_IN_ALIAS) {
            "& $pythonLiteral -m uv pip install -q --no-deps comfyui-frontend-package==$COMFYUI_FRONTEND_VERSION"
            "if (`$LASTEXITCODE -eq 0) { $launchCommand }"
        }
        else { $launchCommand }
    )
    if ($CREATE_LAUNCHER_FILES) {
        $launcherPs1 = Join-Path $COMFYUI_PARENT_DIR "$COMFYUI_ALIAS.ps1"
        $scriptLines = @("# ComfyUI launcher for $COMFYUI_DIR") + $commands + 'exit $LASTEXITCODE'
        Set-Content -LiteralPath $launcherPs1 -Value $scriptLines -Encoding UTF8
        Write-Success "Created launcher: $launcherPs1"

        $launcherBat = Join-Path $COMFYUI_PARENT_DIR "$COMFYUI_ALIAS.bat"
        @'
@echo off
powershell.exe -NoProfile -File "%~dpn0.ps1" %*
set "comfy_exit=%errorlevel%"
pause
exit /b %comfy_exit%
'@ | Set-Content -LiteralPath $launcherBat -Encoding ASCII
        Write-Success "Created launcher: $launcherBat"

        $envactBat = Join-Path $COMFYUI_PARENT_DIR "envact.bat"
        if (-not (Test-Path -LiteralPath $envactBat)) {
            @"
@echo off
REM Activate ComfyUI venv
REM Auto-generated by install_comfy_env.ps1

call "$VENV_PATH\Scripts\activate.bat"
"@ | Set-Content -LiteralPath $envactBat -Encoding ASCII
            Write-Success "Created envact launcher: $envactBat"
        } else {
            Write-Success "envact.bat already exists - skipping"
        }
    }

    # --- Add or update PowerShell profile functions ---
    Write-Host ""
    Write-Step "Configuring PowerShell profile aliases..."

    $profilePath = $PROFILE.CurrentUserAllHosts
    if (-not $profilePath) { $profilePath = $PROFILE }

    # Ensure profile directory and file exist
    $profileDir = Split-Path $profilePath -Parent
    if (-not (Test-Path -LiteralPath $profileDir)) {
        New-Item -ItemType Directory -Path $profileDir -Force | Out-Null
    }
    if (-not (Test-Path -LiteralPath $profilePath)) {
        New-Item -ItemType File -Path $profilePath -Force | Out-Null
        Write-Success "Created PowerShell profile: $profilePath"
    }

    $profileContent = Get-Content -LiteralPath $profilePath -Raw -ErrorAction SilentlyContinue
    if (-not $profileContent) { $profileContent = "" }

    # Show existing ComfyUI functions for context
    $existingFunctions = ($profileContent | Select-String -Pattern "^function (comfy|envact)" -AllMatches).Matches.Value
    if ($existingFunctions) {
        Write-Host "  Existing ComfyUI functions in profile:" -ForegroundColor DarkGray
        foreach ($fn in $existingFunctions) {
            Write-Host "    $fn" -ForegroundColor DarkGray
        }
        Write-Host ""
    }

    $added = $false

    $functionBody = ($commands | ForEach-Object { "    $_" }) -join [Environment]::NewLine
    $funcBlock = @"

# ComfyUI: $COMFYUI_ALIAS -> $COMFYUI_DIR
function $COMFYUI_ALIAS {
$functionBody
}
"@

    # The suggested default remains collision-free. If an existing name is
    # explicitly selected, retarget that function to this installation.
    $escapedAlias = [regex]::Escape($COMFYUI_ALIAS)
    $functionPattern = "(?ms)^(?:# ComfyUI: $escapedAlias ->[^\r\n]*\r?\n)?function\s+$escapedAlias\s*\{.*?^\}"
    if ([regex]::IsMatch($profileContent, $functionPattern)) {
        $replacementBlock = $funcBlock.TrimStart([char[]]"`r`n")
        $profileContent = [regex]::Replace($profileContent, $functionPattern, [System.Text.RegularExpressions.MatchEvaluator]{ param($match) $replacementBlock })
        Set-Content $profilePath $profileContent -Encoding UTF8 -NoNewline
        Write-Success "Updated function '$COMFYUI_ALIAS' in profile"
        $added = $true
    } else {
        Add-Content $profilePath $funcBlock -Encoding UTF8
        Write-Success "Added function '$COMFYUI_ALIAS' to profile"
        $added = $true
    }

    # Add envact function if it doesn't already exist (shared across installs)
    if ($profileContent -match "function envact\b") {
        Write-Success "Function 'envact' already exists in profile - skipping"
    } else {
        $envactBlock = @"

# ComfyUI: envact -> $VENV_PATH
function envact {
    & $activateLiteral
}
"@
        Add-Content $profilePath $envactBlock -Encoding UTF8
        Write-Success "Added function 'envact' to profile"
        $added = $true
    }

    if (-not $added) {
        Write-Host "  No changes needed in profile"
    }

    Write-Host ""
    Write-Host ("=" * 67) -ForegroundColor Cyan
    Write-Host "Launcher and alias configuration complete!" -ForegroundColor Cyan
    if ($Manage.Frontend -and $INSTALL_COMFYUI_FRONTEND -and $PIN_FRONTEND_VERSION_IN_ALIAS) {
        Write-Host "  - $COMFYUI_ALIAS : activate environment, pin frontend, launch ComfyUI"
    } elseif ($Manage.Frontend -and $INSTALL_COMFYUI_FRONTEND) {
        Write-Host "  - $COMFYUI_ALIAS : activate environment and launch ComfyUI (frontend managed, alias pin disabled)"
    } else {
        Write-Host "  - $COMFYUI_ALIAS : activate environment and launch ComfyUI (frontend unmanaged)"
    }
    Write-Host "  - envact  : activate environment only"
    Write-Host ""
    Write-Host "To use the PowerShell aliases, either:"
    Write-Host "  - Restart PowerShell"
    Write-Host "  - Or run: . $(Quote-LauncherValue $profilePath)"
    Write-Host ("=" * 67) -ForegroundColor Cyan
}

# ============================================================================
# [13/13] Compatibility Audit and Curated Repair
# ============================================================================
if ($Steps[13]) {
    $CurrentStep = "step 13"
    Write-Header "[13/13] Compatibility Audit and Curated Repair"

    function Get-DependencyAudit {
        $command = Get-Command uv -CommandType Application -ErrorAction Stop | Select-Object -First 1
        $ErrorActionPreference = "Continue"
        $lines = @(& $command.Source pip check --python "$VENV_PATH\Scripts\python.exe" 2>&1)
        $status = $LASTEXITCODE
        if ($status -notin @(0, 1)) { throw ("uv pip check failed ($status): " + ($lines -join [Environment]::NewLine)) }
        return @{ Lines = $lines; Status = $status }
    }

    $audit = Get-DependencyAudit
    $pipBefore = $audit.Lines
    if ($audit.Status -eq 0) {
        Write-Success "pip check found no declared dependency conflicts"
    }
    else {
        Write-Host "Declared dependency conflicts before curated repair:"
        $pipBefore | ForEach-Object { Write-Host "   $_" }
    }
    $pipBeforeText = $pipBefore -join "`n"

    $curatedRepairs = @()
    # Prefer versions shared by active inference packages and the wider runtime.
    if ($pipBeforeText -match "(?i)(inference|inference-gpu).*requires.*filelock") { $curatedRepairs += "filelock==3.16.1" }
    if ($pipBeforeText -match "(?i)(inference|inference-gpu).*requires.*opencv-python") { $curatedRepairs += "opencv-python==4.10.0.84" }
    if ($pipBeforeText -match "(?i)(inference|inference-gpu).*requires.*packaging") { $curatedRepairs += "packaging==24.2" }
    if ($pipBeforeText -match "(?i)(inference|inference-gpu).*requires.*rich") { $curatedRepairs += "rich==13.9.4" }
    if ($pipBeforeText -match "(?i)(inference|inference-cli|inference-gpu).*requires.*nvidia-ml-py") { $curatedRepairs += "nvidia-ml-py==12.575.51" }

    # Restore the modern managed side if an older installer run downgraded it.
    # The legacy inference packages have mutually exclusive requirements here,
    # so their remaining declarations are reported instead of winning by count.
    if ($pipBeforeText -match "(?i)huggingface-hub.*requires.*click") { $curatedRepairs += "click==8.4.2" }
    if ($pipBeforeText -match "(?i)(typing-inspection|google-genai|runwayml|onnx).*requires.*typing-extensions") { $curatedRepairs += "typing-extensions==4.16.0" }
    if ($pipBeforeText -match "(?i)inference-cli.*requires.*aiohttp") { $curatedRepairs += "aiohttp==3.14.3" }
    if ($pipBeforeText -match "(?i)inference-cli.*requires.*pillow") { $curatedRepairs += "pillow==12.3.0" }

    $curatedRepairs = @($curatedRepairs | Where-Object { -not $packageNames.ContainsKey(($_ -split '==')[0]) })
    $auditFile = Join-Path $RunTemp "pip-before.txt"
    $mediaRepairFile = Join-Path $RunTemp "media-repairs.txt"
    [IO.File]::WriteAllText($auditFile, $pipBeforeText)
    Invoke-LoggedInstallerSupport media-repairs $auditFile $ConstraintFile $mediaRepairFile @packageExcludes
    if ($LASTEXITCODE -ne 0) { throw "Could not check the configured media packages" }
    $curatedRepairs += @([IO.File]::ReadAllLines($mediaRepairFile))
    if ($curatedRepairs.Count -gt 0) {
        $repairConstraints = Join-Path $RunTemp "repair-constraints.txt"
        $auditTorchVersion = Get-InstalledDistributionVersion "torch"
        $auditTorchVisionVersion = Get-InstalledDistributionVersion "torchvision"
        $auditTorchAudioVersion = Get-InstalledDistributionVersion "torchaudio"
        $auditNumpyVersion = Get-InstalledDistributionVersion "numpy"
        $auditTransformersVersion = Get-InstalledDistributionVersion "transformers"
        [System.IO.File]::WriteAllLines($repairConstraints, [string[]]@(
            "torch==$auditTorchVersion"
            "torchvision==$auditTorchVisionVersion"
            "torchaudio==$auditTorchAudioVersion"
            if (-not $packageNames.ContainsKey("numpy")) { "numpy==$auditNumpyVersion" }
            if (-not $packageNames.ContainsKey("transformers")) { "transformers==$auditTransformersVersion" }
            if (-not $packageNames.ContainsKey("nvidia-ml-py")) { "nvidia-ml-py>=12,<13" }
        ))
        Write-Step ("Dry-running curated compatibility repairs: " + ($curatedRepairs -join ", "))
        Install-Packages --constraint $repairConstraints --dry-run @curatedRepairs
        if ($LASTEXITCODE -eq 0) {
            Invoke-SafeCommand "Applying curated compatibility repairs" {
                Install-Packages --constraint $repairConstraints @curatedRepairs
            } -Optional | Out-Null
        }
        else {
            Write-Warn "Curated repairs were skipped because the complete candidate set was not resolvable."
        }
        Remove-Item $repairConstraints -Force -ErrorAction SilentlyContinue
    }

    if ((Test-DistributionInstalled "flash-attn") -and -not (Test-PythonImport "import flash_attn")) {
        Write-Warn "Flash Attention has a native-extension ABI failure."
        Remove-FlashAttention
    }
    if (-not (Test-PythonImport "import kornia")) {
        Remove-FlashAttention
    }
    if (Test-DistributionInstalled "sageattention") {
        if (Test-ModernSageAttention) {
            if (-not (Test-SageAttention)) {
                Write-Warn "SageAttention 2 failed verification; installing the no-compile fallback."
                Install-SageAttentionFallback
            }
        }
        elseif (-not (Test-SageAttentionFallback)) {
            Write-Warn "SageAttention fallback failed its import check; reinstalling it."
            Install-SageAttentionFallback
        }
    }

    $coreImportFailure = $false
    if (Test-PythonImport "import bz2") {
        Write-Success "Python standard-library bz2 import"
    }
    else {
        Write-Warn "Python cannot import bz2. Reinstall this Python version after installing bzip2 development support; no library workaround was created."
        $coreImportFailure = $true
    }
    if (Test-PythonImport "import torch, torchvision, torchaudio") {
        Write-Success "PyTorch, TorchVision, and TorchAudio imports"
    }
    else {
        Write-Warn "The managed PyTorch stack failed its runtime import probe."
        $coreImportFailure = $true
    }
    if ($HARDWARE_BACKEND -eq "rocm") {
        if (Test-AmdRocmTorch) {
            $amdDeviceName = (python -c "import torch; print(torch.cuda.get_device_name(0))" | Select-Object -First 1)
            Write-Success "AMD ROCm GPU runtime: $amdDeviceName"
        }
        else {
            Write-Warn "PyTorch reports ROCm, but the HIP runtime cannot access a supported AMD GPU."
            $coreImportFailure = $true
        }
    }
    if (Test-PythonImport "import kornia") {
        Write-Success "Kornia import"
    }
    else {
        Write-Warn "Kornia still fails to import without Flash Attention."
        $coreImportFailure = $true
    }
    if (Test-DistributionInstalled "nunchaku") {
        if (Test-PythonImport "import nunchaku") { Write-Success "Nunchaku import" }
        else { Write-Warn "Nunchaku is installed but failed its import probe." }
    }
    if (Test-DistributionInstalled "sageattention") {
        if ((Test-ModernSageAttention) -and (Test-SageAttention)) { Write-Success "SageAttention verification" }
        elseif (Test-SageAttentionFallback) {
            Write-Warn "SageAttention $SAGEATTENTION_FALLBACK_VERSION fallback import; SageAttention 2 integrations are unavailable."
        }
        else { Write-Warn "SageAttention remains unavailable; ComfyUI can use PyTorch attention." }
    }

    $audit = Get-DependencyAudit
    $pipAfter = $audit.Lines
    if ($audit.Status -eq 0) {
        Write-Success "pip check is clean after curated repair"
    }
    else {
        Write-Warn "Remaining tolerated or irreconcilable dependency conflicts:"
        $pipAfter | ForEach-Object { Write-Host "   $_" }
        if ($pipAfter -match "built for a different platform") {
            Write-Host "   Platform mismatch: the affected package needs a build for this OS and architecture."
        }
        Write-Host "   No broad resolver was run; working custom-node ecosystems were left in place."
        $report = Join-Path $RunTemp "pip-after.txt"
        [IO.File]::WriteAllLines($report, [string[]]$pipAfter)
        Invoke-LoggedInstallerSupport check-conflict-imports $report
        if ($LASTEXITCODE -ne 0) { Write-Warn "One or more conflict imports failed or could not be checked." }
    }

    & "$VENV_PATH\Scripts\python.exe" $Support verify @managedPins
    if ($LASTEXITCODE -ne 0) { Write-Warn "Installed packages differ from config. Step 11 enforces the listed packages." }
    $mcpAuditArgs = @()
    if ($Steps[6]) { $mcpAuditArgs += "--required" }
    Invoke-LoggedInstallerSupport check-comfy-mcp @mcpAuditArgs
    if ($LASTEXITCODE -ne 0) {
        if ($Steps[6] -and -not $mcpSetupFailed) { throw "The requested MCP server failed its final audit." }
        Write-Warn "Local ComfyUI MCP checks failed. See the version and import results above."
    }
    if ($coreImportFailure) {
        throw "Compatibility audit failed because a ComfyUI core runtime import is broken."
    }
    if ($mcpSetupFailed) {
        $CurrentStep = "step 6"
        throw "Compatibility audit completed. The requested MCP setup failed in step 6."
    }
    Write-Success "Compatibility audit completed; optional unresolved conflicts are listed above"
}

# ============================================================================
# Installation Complete
# ============================================================================
$COMFYUI_DIR = Join-Path $COMFYUI_PARENT_DIR $COMFYUI_DIR_NAME

Write-Host ""
Write-Host ("=" * 67) -ForegroundColor Green
Write-Host "  Installation Complete!" -ForegroundColor Green
Write-Host ("=" * 67) -ForegroundColor Green
Write-Host ""
$summaryTorchVersion = Get-InstalledDistributionVersion "torch"
$summaryNumpyVersion = Get-InstalledDistributionVersion "numpy"
$summaryTransformersVersion = Get-InstalledDistributionVersion "transformers"
Write-Host "Installed Environment Versions:"
Write-Host "  PyTorch: $summaryTorchVersion"
Write-Host "  NumPy: $summaryNumpyVersion"
Write-Host "  Transformers: $summaryTransformersVersion"
Write-Host ""
Write-Host "Environment: $VENV_PATH"
$comfyContextSelected = @((5, 7, 8, 9, 12) | Where-Object { $Steps[$_] }).Count -gt 0
if ($comfyContextSelected) {
    Write-Host "ComfyUI Location: $COMFYUI_DIR"
Write-Host "Directory Storage:"
Write-ComfyDirectoryState -Name "Models" -Path (Join-Path $COMFYUI_DIR "models") -Enabled $SYMLINK_MODELS
Write-ComfyDirectoryState -Name "Input" -Path (Join-Path $COMFYUI_DIR "input") -Enabled $SYMLINK_INPUT
Write-ComfyDirectoryState -Name "Output" -Path (Join-Path $COMFYUI_DIR "output") -Enabled $SYMLINK_OUTPUT
Write-ComfyDirectoryState -Name "User Data" -Path (Join-Path $COMFYUI_DIR "user") -Enabled $SYMLINK_USER
Write-ComfyDirectoryState -Name "Custom Nodes" -Path (Join-Path $COMFYUI_DIR "custom_nodes") -Enabled $SYMLINK_CUSTOM_NODES
} else {
    Write-Host "ComfyUI Checkout: not modified (configured location: $COMFYUI_DIR)"
}
Write-Host ""
Write-Host "Available start methods for the configured checkout:"
Write-Host ""

$launcherBat = Join-Path $COMFYUI_PARENT_DIR "$COMFYUI_ALIAS.bat"
$launcherPs1 = Join-Path $COMFYUI_PARENT_DIR "$COMFYUI_ALIAS.ps1"

if ($CREATE_LAUNCHER_FILES -and (Test-Path -LiteralPath $launcherBat)) {
    Write-Host "  Batch launcher: $launcherBat" -ForegroundColor White
}
if ($CREATE_LAUNCHER_FILES -and (Test-Path -LiteralPath $launcherPs1)) {
    Write-Host "  PowerShell launcher: $launcherPs1" -ForegroundColor White
}

$profilePaths = @($PROFILE.CurrentUserAllHosts, $PROFILE) | Where-Object { $_ -and (Test-Path -LiteralPath $_) } | Select-Object -Unique
if ($profilePaths -and (Select-String -LiteralPath $profilePaths -Pattern "^function $([regex]::Escape($COMFYUI_ALIAS))\s*\{" -Quiet)) {
    Write-Host "  PowerShell alias (after reloading profile): $COMFYUI_ALIAS"
    Write-Host "  Venv alias: envact"
}
Write-Host "  Manual activation:" -ForegroundColor White
if ((Test-Path -LiteralPath (Join-Path $VENV_PATH "Scripts\python.exe")) -and (Test-Path -LiteralPath (Join-Path $COMFYUI_DIR "main.py"))) {
    Write-Host "    & `"$VENV_PATH\Scripts\Activate.ps1`"; cd `"$COMFYUI_DIR`"; python main.py $COMFYUI_LAUNCH_ARGS"
} else {
    Write-Host "  No verified launcher for the configured checkout was found in this run."
}
Write-Host ""

Save-InstallerDefaults
$RunResult = "completed"
if (-not [Console]::IsInputRedirected) { Read-Host "Press Enter to exit" }
exit 0
}
catch {
    $RunResult = "failed during $CurrentStep"
    Write-Host "Error: $($_.Exception.Message)" -ForegroundColor Red
    exit 1
}
finally {
    if ($RunResult -eq "completed" -and $RunWarnings) { $RunResult = "completed with warnings" }
    if ($RunTemp) { Remove-Item -LiteralPath $RunTemp -Recurse -Force -ErrorAction SilentlyContinue }
    Write-Host "Run $RunResult. Log: $RunLog"
    Stop-Transcript | Out-Null
}
