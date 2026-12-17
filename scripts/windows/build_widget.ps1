<#
.SYNOPSIS
    编译打包 Windows 原生桌面伴生端（YajiMeeting.exe，WPF + WebView2 + WASAPI 双路内录）。
.EXAMPLE
    .\scripts\windows\build_widget.ps1
.EXAMPLE
    .\scripts\windows\build_widget.ps1 -FrameworkDependent
#>
param(
    [switch]$FrameworkDependent,  # 体积更小（约 3MB），需机器已安装 .NET 8 Desktop Runtime
    [switch]$Launch               # 编译完成后自动启动
)

$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
$Csproj = Join-Path $ProjectRoot "windows-widget\YajiMeeting.csproj"
$OutDir = Join-Path $ProjectRoot "dist\YajiMeeting"

if (-not (Get-Command dotnet -ErrorAction SilentlyContinue)) {
    throw "未找到 .NET 8 SDK，请先安装：winget install Microsoft.DotNet.SDK.8"
}

Write-Host "=== 编译伢记 Windows 原生桌面端 ===" -ForegroundColor Cyan
if (Test-Path $OutDir) {
    Remove-Item -Recurse -Force $OutDir
}

$selfContained = if ($FrameworkDependent) { "false" } else { "true" }
dotnet publish $Csproj `
    -c Release `
    -r win-x64 `
    --self-contained $selfContained `
    -p:PublishSingleFile=true `
    -p:IncludeNativeLibrariesForSelfExtract=true `
    -p:EnableCompressionInSingleFile=true `
    -o $OutDir

$ExePath = Join-Path $OutDir "YajiMeeting.exe"
if (-not (Test-Path $ExePath)) {
    throw "未生成 $ExePath"
}

Write-Host "编译成功: $ExePath" -ForegroundColor Green
Write-Host "提示：请将 YajiMeeting.exe 留在项目 dist\YajiMeeting\ 目录（或设置环境变量 YAJI_PROJECT_DIR 指向项目根目录）。"

if ($Launch) {
    Start-Process $ExePath
}
