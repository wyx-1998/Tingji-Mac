<#
.SYNOPSIS
    一键初始化「伢记 · 小伢儿的会议助手」Windows 本地运行环境（Python 虚拟环境、依赖、ffmpeg 检查与模型下载）。
.EXAMPLE
    .\scripts\windows\setup.ps1
.EXAMPLE
    .\scripts\windows\setup.ps1 -Cuda cu124
#>
param(
    [string]$Cuda = "",          # 可选: cu124 / cu121（有 NVIDIA 独显时加速 FunASR）
    [switch]$SkipModels,         # 跳过模型预下载
    [switch]$WithDev             # 同时安装 pytest 等测试依赖
)

$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
Set-Location $ProjectRoot

Write-Host "=== 伢记 (yaji-meeting) Windows 环境初始化 ===" -ForegroundColor Cyan
Write-Host "项目目录: $ProjectRoot"

# 1. 检查或安装 uv
if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
    Write-Host "[1/5] 未检测到 uv，正在尝试安装 uv..." -ForegroundColor Yellow
    powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"
    $env:Path = "$env:USERPROFILE\.local\bin;$env:USERPROFILE\.cargo\bin;$env:Path"
}

if (Get-Command uv -ErrorAction SilentlyContinue) {
    Write-Host "[1/5] 使用 uv 创建 Python 3.11 虚拟环境 (.venv)..." -ForegroundColor Green
    if (-not (Test-Path ".venv")) {
        uv venv --python 3.11 .venv
    }
    $extra = if ($WithDev) { "--extra dev" } else { "" }
    Write-Host "[2/5] 安装 Python 依赖..." -ForegroundColor Green
    if ($WithDev) {
        uv pip install --python .venv\Scripts\python.exe -e ".[dev]"
    } else {
        uv pip install --python .venv\Scripts\python.exe -e .
    }

    if ($Cuda) {
        Write-Host "[2.5/5] 覆盖安装 CUDA ($Cuda) 版 PyTorch..." -ForegroundColor Green
        uv pip install --python .venv\Scripts\python.exe --reinstall torch torchaudio --index-url "https://download.pytorch.org/whl/$Cuda"
    }
} else {
    Write-Host "[1/5] 未能使用 uv，回退到本机 Python..." -ForegroundColor Yellow
    if (-not (Get-Command python -ErrorAction SilentlyContinue)) {
        throw "未找到 python，请先安装 Python 3.11 或 3.12（winget install Python.Python.3.11）"
    }
    if (-not (Test-Path ".venv")) {
        python -m venv .venv
    }
    & .\.venv\Scripts\python.exe -m pip install --upgrade pip
    if ($WithDev) {
        & .\.venv\Scripts\python.exe -m pip install -e ".[dev]"
    } else {
        & .\.venv\Scripts\python.exe -m pip install -e .
    }
    if ($Cuda) {
        & .\.venv\Scripts\python.exe -m pip install --force-reinstall torch torchaudio --index-url "https://download.pytorch.org/whl/$Cuda"
    }
}

# 2. 初始化配置文件
Write-Host "[3/5] 检查配置文件..." -ForegroundColor Green
if (-not (Test-Path "config.yaml") -and (Test-Path "config.yaml.example")) {
    Copy-Item "config.yaml.example" "config.yaml"
    Write-Host "  已生成 config.yaml"
}
if (-not (Test-Path ".env") -and (Test-Path ".env.example")) {
    Copy-Item ".env.example" ".env"
    Write-Host "  已生成 .env（如使用在线大模型 API，请在网页设置或 .env 中填入 LLM_API_KEY）"
}

# 3. 检查 ffmpeg
Write-Host "[4/5] 检查 ffmpeg / ffprobe..." -ForegroundColor Green
$hasFfmpeg = (Get-Command ffmpeg -ErrorAction SilentlyContinue) -or (Test-Path "bin\ffmpeg.exe")
if (-not $hasFfmpeg) {
    Write-Host "  未检测到 ffmpeg！建议执行: winget install Gyan.FFmpeg（或将 ffmpeg.exe / ffprobe.exe 放入 .\bin\）" -ForegroundColor Yellow
} else {
    Write-Host "  ffmpeg 已就绪"
}

# 4. 下载 FunASR 模型
if (-not $SkipModels) {
    Write-Host "[5/5] 预下载 FunASR 本地离线模型（约 1.3GB）..." -ForegroundColor Green
    & (Join-Path $PSScriptRoot "download_models.ps1")
} else {
    Write-Host "[5/5] 已跳过模型预下载（首次运行时将自动下载）" -ForegroundColor Yellow
}

Write-Host ""
Write-Host "=== 初始化完成 ===" -ForegroundColor Cyan
Write-Host "启动方式 1（推荐）：运行 .\scripts\windows\build_widget.ps1 编译并启动原生桌面组件 YajiMeeting.exe"
Write-Host "启动方式 2（快速）：双击 .\scripts\windows\start_yaji.bat"
