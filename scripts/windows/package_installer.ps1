<#
.SYNOPSIS
    构建完整的 Windows 一键安装包 YajiMeeting-Setup-<version>-win-x64.exe：
    - YajiMeeting.exe (WPF + WebView2 + WASAPI 双路系统内录桌面端)
    - 独立可迁移 Python 3.11 + CPU 版 PyTorch + FunASR + FastAPI/Uvicorn 全部后端依赖
    - 内置 ffmpeg.exe + ffprobe.exe
    - Inno Setup 标准安装向导（免管理员权限，双击下一步即可用）
#>
param(
    [string]$Version = "0.7.0",
    [switch]$SkipInnoSetup
)

$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$StageDir = Join-Path $ProjectRoot "dist\stage"
$InstallerOutDir = Join-Path $ProjectRoot "dist\installer"
$DownloadCache = Join-Path $ProjectRoot "dist\cache"

New-Item -ItemType Directory -Force -Path $DownloadCache | Out-Null
New-Item -ItemType Directory -Force -Path $InstallerOutDir | Out-Null

if (Test-Path $StageDir) {
    Remove-Item -Recurse -Force $StageDir
}
New-Item -ItemType Directory -Force -Path $StageDir | Out-Null

Write-Host "=== [1/6] 发布 Windows 原生桌面端 (YajiMeeting.exe) ===" -ForegroundColor Cyan
dotnet publish (Join-Path $ProjectRoot "windows-widget\YajiMeeting.csproj") `
    -c Release `
    -r win-x64 `
    --self-contained true `
    -p:PublishSingleFile=true `
    -p:IncludeNativeLibrariesForSelfExtract=true `
    -p:EnableCompressionInSingleFile=true `
    -o $StageDir
if ($LASTEXITCODE -ne 0) { throw "dotnet publish failed" }

# 清理不需要的调试符号
Get-ChildItem -Path $StageDir -Filter *.pdb -ErrorAction SilentlyContinue | Remove-Item -Force

Write-Host "=== [2/6] 复制应用源码与静态资源 ===" -ForegroundColor Cyan
Copy-Item -Recurse -Force (Join-Path $ProjectRoot "app") (Join-Path $StageDir "app")
Copy-Item -Recurse -Force (Join-Path $ProjectRoot "static") (Join-Path $StageDir "static")
foreach ($f in @("config.yaml.example", ".env.example", "pyproject.toml", "README.md", "LICENSE")) {
    $src = Join-Path $ProjectRoot $f
    if (Test-Path $src) {
        Copy-Item -Force $src (Join-Path $StageDir $f)
    }
}
# 清理源目录里的 __pycache__
Get-ChildItem -Path (Join-Path $StageDir "app") -Directory -Recurse -Filter "__pycache__" -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force

Write-Host "=== [3/6] 准备独立可迁移 Python 3.11 运行时 ===" -ForegroundColor Cyan
$pyArchive = Join-Path $DownloadCache "python-3.11-win64.tar.gz"
if (-not (Test-Path $pyArchive)) {
    $headers = @{ "User-Agent" = "yaji-meeting-builder" }
    if ($env:GITHUB_TOKEN) {
        $headers["Authorization"] = "Bearer $($env:GITHUB_TOKEN)"
    }
    $rel = Invoke-RestMethod -Uri "https://api.github.com/repos/astral-sh/python-build-standalone/releases/latest" -Headers $headers
    $asset = $rel.assets | Where-Object {
        $_.name -match '^cpython-3\.11\.\d+\+\d+-x86_64-pc-windows-msvc-install_only_stripped\.tar\.gz$'
    } | Select-Object -First 1
    if (-not $asset) {
        $asset = $rel.assets | Where-Object {
            $_.name -match '^cpython-3\.11\.\d+\+\d+-x86_64-pc-windows-msvc-install_only\.tar\.gz$'
        } | Select-Object -First 1
    }
    if (-not $asset) { throw "未能从 python-build-standalone 找到 Windows 3.11 资源包" }
    Write-Host "  Downloading $($asset.name)..."
    Invoke-WebRequest -Uri $asset.browser_download_url -OutFile $pyArchive -UseBasicParsing
}
tar -xzf $pyArchive -C $StageDir
if ($LASTEXITCODE -ne 0) { throw "解压 Python 运行时失败" }

$StagePy = Join-Path $StageDir "python\python.exe"
if (-not (Test-Path $StagePy)) { throw "未找到 $StagePy" }

Write-Host "=== [4/6] 安装后端依赖（PyTorch CPU + FunASR + FastAPI） ===" -ForegroundColor Cyan
if (-not (Get-Command uv -ErrorAction SilentlyContinue)) {
    Write-Host "  Installing uv..."
    powershell -ExecutionPolicy ByPass -c "irm https://astral.sh/uv/install.ps1 | iex"
    $env:Path = "$env:USERPROFILE\.local\bin;$env:USERPROFILE\.cargo\bin;$env:Path"
}

$writeConstraintPy = 'import sys, torch, torchaudio; open(sys.argv[1], "w", encoding="utf-8").write(f"torch=={torch.__version__}\ntorchaudio=={torchaudio.__version__}\n")'
$torchConstraint = Join-Path $DownloadCache "torch-constraints.txt"

if (Get-Command uv -ErrorAction SilentlyContinue) {
    uv pip install --python $StagePy --index-url https://download.pytorch.org/whl/cpu "torch>=2.2,<2.7" "torchaudio>=2.2,<2.7"
    if ($LASTEXITCODE -ne 0) { throw "安装 PyTorch CPU 失败" }
    & $StagePy -c $writeConstraintPy $torchConstraint
    if ($LASTEXITCODE -ne 0) { throw "生成 PyTorch 版本约束失败" }
    uv pip install --python $StagePy `
        --extra-index-url https://download.pytorch.org/whl/cpu `
        --index-strategy unsafe-best-match `
        -c $torchConstraint `
        "fastapi>=0.110" `
        "uvicorn[standard]>=0.27" `
        "python-multipart>=0.0.9" `
        "funasr>=1.1" `
        "modelscope>=1.15" `
        "openai>=1.30" `
        "pyyaml>=6.0" `
        "numpy>=1.26,<2.3" `
        "python-docx>=1.1" `
        "websockets>=12"
    if ($LASTEXITCODE -ne 0) { throw "安装业务依赖失败" }
} else {
    & $StagePy -m pip install --no-cache-dir --index-url https://download.pytorch.org/whl/cpu "torch>=2.2,<2.7" "torchaudio>=2.2,<2.7"
    if ($LASTEXITCODE -ne 0) { throw "安装 PyTorch CPU 失败" }
    & $StagePy -c $writeConstraintPy $torchConstraint
    if ($LASTEXITCODE -ne 0) { throw "生成 PyTorch 版本约束失败" }
    & $StagePy -m pip install --no-cache-dir `
        --extra-index-url https://download.pytorch.org/whl/cpu `
        -c $torchConstraint `
        "fastapi>=0.110" `
        "uvicorn[standard]>=0.27" `
        "python-multipart>=0.0.9" `
        "funasr>=1.1" `
        "modelscope>=1.15" `
        "openai>=1.30" `
        "pyyaml>=6.0" `
        "numpy>=1.26,<2.3" `
        "python-docx>=1.1" `
        "websockets>=12"
    if ($LASTEXITCODE -ne 0) { throw "安装业务依赖失败" }
}

# 瘦身：清理编译缓存与大型测试目录（不影响运行）
Write-Host "  Pruning __pycache__ and test folders in bundled python..."
Get-ChildItem -Path (Join-Path $StageDir "python") -Directory -Recurse -Filter "__pycache__" -ErrorAction SilentlyContinue | Remove-Item -Recurse -Force -ErrorAction SilentlyContinue
foreach ($pruneRel in @(
    "python\Lib\site-packages\torch\test",
    "python\Lib\site-packages\torch\include",
    "python\Lib\site-packages\scipy\tests",
    "python\Lib\test",
    "python\Lib\idlelib",
    "python\Lib\tkinter"
)) {
    $p = Join-Path $StageDir $pruneRel
    if (Test-Path $p) { Remove-Item -Recurse -Force $p -ErrorAction SilentlyContinue }
}

Write-Host "=== [5/6] 内置 ffmpeg.exe 与 ffprobe.exe ===" -ForegroundColor Cyan
$BinDir = Join-Path $StageDir "bin"
New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
$ffZip = Join-Path $DownloadCache "ffmpeg-win64.zip"
if (-not (Test-Path $ffZip)) {
    $headers = @{ "User-Agent" = "yaji-meeting-builder" }
    if ($env:GITHUB_TOKEN) {
        $headers["Authorization"] = "Bearer $($env:GITHUB_TOKEN)"
    }
    $ffUrl = $null
    try {
        $ffRel = Invoke-RestMethod -Uri "https://api.github.com/repos/GyanD/codexffmpeg/releases/latest" -Headers $headers
        $ffAsset = $ffRel.assets | Where-Object { $_.name -match 'essentials_build\.zip$' } | Select-Object -First 1
        if ($ffAsset) { $ffUrl = $ffAsset.browser_download_url }
    } catch {
        Write-Host "  GyanD/codexffmpeg API lookup failed, falling back to BtbN/FFmpeg-Builds..." -ForegroundColor Yellow
    }
    if (-not $ffUrl) {
        $ffUrl = "https://github.com/BtbN/FFmpeg-Builds/releases/download/latest/ffmpeg-master-latest-win64-gpl.zip"
    }
    Write-Host "  Downloading ffmpeg from $ffUrl ..."
    Invoke-WebRequest -Uri $ffUrl -OutFile $ffZip -UseBasicParsing
}
$ffExtract = Join-Path $DownloadCache "ffmpeg-extract"
if (Test-Path $ffExtract) { Remove-Item -Recurse -Force $ffExtract }
Expand-Archive -Path $ffZip -DestinationPath $ffExtract -Force
$ffBin = Get-ChildItem -Path $ffExtract -Recurse -Filter "ffmpeg.exe" | Select-Object -First 1
$fpBin = Get-ChildItem -Path $ffExtract -Recurse -Filter "ffprobe.exe" | Select-Object -First 1
if (-not $ffBin -or -not $fpBin) { throw "未能从压缩包中提取 ffmpeg.exe / ffprobe.exe" }
Copy-Item -Force $ffBin.FullName (Join-Path $BinDir "ffmpeg.exe")
Copy-Item -Force $fpBin.FullName (Join-Path $BinDir "ffprobe.exe")

Write-Host "=== [5.5/6] 打包前冒烟验证（Python + FunASR + Torch + ffmpeg + MCP） ===" -ForegroundColor Cyan
Push-Location $StageDir
try {
    $env:PYTHONUTF8 = "1"
    $env:PYTHONNOUSERSITE = "1"
    & $StagePy -c "import torch, torchaudio, funasr, fastapi, uvicorn, openai, docx, app.main, app.mcp_server; assert not torch.version.cuda, f'Expected CPU torch, got {torch.__version__}'; print('Bundled Python OK:', torch.__version__, 'funasr:', funasr.__version__)"
    if ($LASTEXITCODE -ne 0) { throw "Python 依赖冒烟失败" }

    & (Join-Path $BinDir "ffmpeg.exe") -version | Select-Object -First 1
    if ($LASTEXITCODE -ne 0) { throw "ffmpeg.exe 冒烟失败" }

    $mcpInit = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"ci","version":"1"}}}'
    $mcpOut = $mcpInit | & $StagePy -m app.mcp_server
    if ($LASTEXITCODE -ne 0 -or $mcpOut -notmatch '"yaji-meeting"') {
        throw "MCP stdio 冒烟失败: $mcpOut"
    }
    Write-Host "  MCP stdio OK" -ForegroundColor Green
} finally {
    Pop-Location
}

if ($SkipInnoSetup) {
    Write-Host "已跳过 Inno Setup，组装目录位于: $StageDir" -ForegroundColor Yellow
    exit 0
}

Write-Host "=== [6/6] 使用 Inno Setup 生成一键安装程序 (.exe) ===" -ForegroundColor Cyan
$iscc = Get-Command ISCC.exe -ErrorAction SilentlyContinue | Select-Object -ExpandProperty Source -ErrorAction SilentlyContinue
if (-not $iscc) {
    foreach ($cand in @(
        "C:\Program Files (x86)\Inno Setup 6\ISCC.exe",
        "C:\Program Files\Inno Setup 6\ISCC.exe"
    )) {
        if (Test-Path $cand) { $iscc = $cand; break }
    }
}
if (-not $iscc) {
    throw "未找到 Inno Setup 6 (ISCC.exe)，请安装：winget install JRSoftware.InnoSetup"
}

$IssPath = Join-Path $ProjectRoot "installer\windows\YajiMeeting.iss"
& $iscc "/DAppVersion=$Version" "/DStageDir=$StageDir" "/DOutputDir=$InstallerOutDir" $IssPath
if ($LASTEXITCODE -ne 0) { throw "ISCC 编译安装包失败" }

$SetupExe = Join-Path $InstallerOutDir "YajiMeeting-Setup-$Version-win-x64.exe"
if (-not (Test-Path $SetupExe)) { throw "未找到输出安装包: $SetupExe" }
$sizeMb = [math]::Round((Get-Item $SetupExe).Length / 1MB, 1)
Write-Host ""
Write-Host "=== 打包完成: $SetupExe ($sizeMb MB) ===" -ForegroundColor Green
