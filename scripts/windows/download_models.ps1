<#
.SYNOPSIS
    从 ModelScope 预下载 FunASR 所需的 4 个本地离线模型（Windows PowerShell 版）。
#>
param(
    [string]$ModelsDir = ""
)

$ErrorActionPreference = "Stop"
$ProjectRoot = (Resolve-Path (Join-Path $PSScriptRoot "..\..")).Path
if (-not $ModelsDir) {
    $ModelsDir = Join-Path $ProjectRoot "models"
}
New-Item -ItemType Directory -Force -Path $ModelsDir | Out-Null

if (-not (Get-Command git -ErrorAction SilentlyContinue)) {
    throw "未找到 git，请先安装 Git for Windows（winget install Git.Git）"
}

try { git lfs install | Out-Null } catch {}

function Clone-Model {
    param(
        [string]$Url,
        [string]$DestName
    )
    $dest = Join-Path $ModelsDir $DestName
    if (Test-Path $dest) {
        $weights = Get-ChildItem -Path $dest -Recurse -Include *.pt,*.bin,*.onnx -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($weights) {
            Write-Host "[skip] $DestName (已存在)" -ForegroundColor DarkGray
            return
        }
        Remove-Item -Recurse -Force $dest
    }

    Write-Host "[download] $DestName" -ForegroundColor Cyan
    Write-Host "  from: $Url"
    git clone --depth 1 $Url $dest
    $gitDir = Join-Path $dest ".git"
    if (Test-Path $gitDir) {
        Remove-Item -Recurse -Force $gitDir
    }
    Write-Host "[ok] $DestName" -ForegroundColor Green
}

Clone-Model "https://www.modelscope.cn/iic/speech_seaco_paraformer_large_asr_nat-zh-cn-16k-common-vocab8404-pytorch.git" "paraformer-zh"
Clone-Model "https://www.modelscope.cn/iic/speech_fsmn_vad_zh-cn-16k-common-pytorch.git" "fsmn-vad"
Clone-Model "https://www.modelscope.cn/iic/punc_ct-transformer_zh-cn-common-vocab272727-pytorch.git" "ct-punc"
Clone-Model "https://www.modelscope.cn/iic/speech_campplus_sv_zh-cn_16k-common.git" "campp"

Write-Host ""
Write-Host "全部模型已就绪: $ModelsDir" -ForegroundColor Green
