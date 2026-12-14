<#
.SYNOPSIS
    Pushes the Multi-VPS Multi-Account Mobile Hub repository to GitHub (main branch)
    to trigger GitHub Actions cloud Android APK compilation and GitHub Release publishing.

.DESCRIPTION
    Compatible with Windows PowerShell 5.1+.
    1. Verifies git installation, repository state on branch 'main', and clean working tree.
    2. Guards against accidentally tracking sensitive .env / .p12 / .jks secret files.
    3. Configures the 'origin' remote (accepting -RepoUrl or prompting interactively).
    4. Pushes 'main' to GitHub and prints clickable URLs for:
       - GitHub Actions Build Progress (Build Flutter Mobile Hub APK)
       - /releases/latest Direct Android APK Download (multi-vps-mobile-hub-v1.0.0.apk)

.PARAMETER RepoUrl
    GitHub repository URL, e.g. https://github.com/<owner>/<repo>.git
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $false)]
    [string]$RepoUrl = "",

    [Parameter(Mandatory = $false)]
    [string]$Branch = "main"
)

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

function Write-Step {
    param([string]$Message)
    Write-Host "[push-apk] $Message" -ForegroundColor Cyan
}

function Resolve-GitHubWebBaseUrl {
    param([string]$RemoteUrl)

    $trimmed = $RemoteUrl.Trim()
    # Match https://github.com/owner/repo(.git) or git@github.com:owner/repo(.git)
    if ($trimmed -match '^https?://github\.com/([^/]+)/([^/]+?)(\.git)?/?$') {
        return "https://github.com/$($Matches[1])/$($Matches[2])"
    }
    if ($trimmed -match '^git@github\.com:([^/]+)/([^/]+?)(\.git)?$') {
        return "https://github.com/$($Matches[1])/$($Matches[2])"
    }
    return $null
}

Push-Location -Path $PSScriptRoot
try {
    # 1. Ensure git CLI is available
    $gitCmd = Get-Command git -ErrorAction SilentlyContinue
    if (-not $gitCmd) {
        throw "未检测到 git 命令，请先安装 Git for Windows (https://git-scm.com/download/win) 后重试。"
    }

    # 2. Verify inside a Git working tree
    $insideWorkTree = & git rev-parse --is-inside-work-tree 2>$null
    if ($LASTEXITCODE -ne 0 -or $insideWorkTree -ne "true") {
        throw "当前目录尚未初始化 Git 仓库。请先执行: git init -b main ; git add . ; git commit -m 'Initial commit'"
    }

    # 3. Verify current branch matches $Branch (default: main)
    $currentBranch = (& git rev-parse --abbrev-ref HEAD 2>$null).Trim()
    if ($LASTEXITCODE -ne 0) {
        throw "无法读取当前 Git 分支，请确认已完成至少一次 git commit。"
    }
    if ($currentBranch -ne $Branch) {
        throw "当前分支为 '$currentBranch'，请先切换到 '$Branch' 分支 (git checkout $Branch 或 git branch -M $Branch) 后再推送。"
    }
    Write-Step "已确认当前处于分支 '$Branch'。"

    # 4. Verify clean git status
    $dirtyStatus = & git status --porcelain
    if ($LASTEXITCODE -ne 0) {
        throw "执行 git status 失败。"
    }
    if (-not [string]::IsNullOrWhiteSpace(($dirtyStatus -join ""))) {
        Write-Host "检测到未提交的工作区变更:" -ForegroundColor Yellow
        $dirtyStatus | ForEach-Object { Write-Host "  $_" -ForegroundColor Yellow }
        throw "工作区非干净状态 (git status not clean)。请先检查并执行 git add / git commit 后再推送。"
    }
    Write-Step "工作区状态干净 (clean git status)。"

    # 5. Guard against accidentally tracked secret files
    $trackedFiles = & git ls-files
    $leakedSecrets = @($trackedFiles | Where-Object {
        $_ -match '(^|/)\.env$' -or $_ -match '\.(p12|pfx|jks|keystore)$' -or $_ -match 'certs/private/'
    })
    if ($leakedSecrets.Count -gt 0) {
        throw "安全拦截：检测到敏感私钥或环境变量文件已被纳入 Git 追踪: $($leakedSecrets -join ', ')"
    }

    # 6. Resolve GitHub RepoUrl (parameter -> existing origin -> interactive prompt)
    if ([string]::IsNullOrWhiteSpace($RepoUrl)) {
        $existingOrigin = (& git remote get-url origin 2>$null)
        if ($LASTEXITCODE -eq 0 -and -not [string]::IsNullOrWhiteSpace($existingOrigin)) {
            $defaultOrigin = $existingOrigin.Trim()
            $inputUrl = Read-Host "检测到已有 origin ($defaultOrigin)，直接回车沿用或输入新的 GitHub 仓库地址"
            if ([string]::IsNullOrWhiteSpace($inputUrl)) {
                $RepoUrl = $defaultOrigin
            } else {
                $RepoUrl = $inputUrl.Trim()
            }
        } else {
            $RepoUrl = (Read-Host "请输入 GitHub 空仓库地址 (例如 https://github.com/<用户名>/<仓库名>.git)").Trim()
        }
    }

    if ([string]::IsNullOrWhiteSpace($RepoUrl)) {
        throw "未提供 GitHub 仓库地址 (-RepoUrl)，已取消推送。"
    }

    # 7. Configure 'origin' remote
    $remotes = @(& git remote)
    if ($remotes -contains "origin") {
        Write-Step "更新远程 origin -> $RepoUrl"
        & git remote set-url origin $RepoUrl
    } else {
        Write-Step "添加远程 origin -> $RepoUrl"
        & git remote add origin $RepoUrl
    }
    if ($LASTEXITCODE -ne 0) {
        throw "配置 git remote origin 失败。"
    }

    # 8. Push main branch to GitHub
    Write-Step "正在推送分支 '$Branch' 至 GitHub ($RepoUrl) ..."
    & git push -u origin $Branch
    if ($LASTEXITCODE -ne 0) {
        throw "git push 失败，请检查仓库地址与 GitHub 登录凭据/PAT 权限。"
    }

    # 9. Print clickable GitHub Actions & Release APK download URLs
    $webBase = Resolve-GitHubWebBaseUrl -RemoteUrl $RepoUrl
    if (-not $webBase) {
        $webBase = ($RepoUrl -replace '\.git$', '').TrimEnd('/')
    }

    $actionsUrl  = "$webBase/actions/workflows/build_mobile.yml"
    $releasesUrl = "$webBase/releases/latest"
    $directApk   = "$webBase/releases/download/v1.0.0-latest/multi-vps-mobile-hub-v1.0.0.apk"
    $secretsUrl  = "$webBase/settings/secrets/actions"

    Write-Host ""
    Write-Host "================================================================================" -ForegroundColor Green
    Write-Host "  推送成功！GitHub Actions 已开始云端自动编译签名版 Android APK" -ForegroundColor Green
    Write-Host "================================================================================" -ForegroundColor Green
    Write-Host "1. 查看编译实时进度 (约需 3-4 分钟):" -ForegroundColor White
    Write-Host "   $actionsUrl" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "2. 手机浏览器直达下载最新 Release APK (编译完成后生效):" -ForegroundColor White
    Write-Host "   Release 页面 : $releasesUrl" -ForegroundColor Yellow
    Write-Host "   APK 直链     : $directApk" -ForegroundColor Yellow
    Write-Host ""
    Write-Host "3. [推荐] 固定升级签名密钥 (避免后续版本覆盖安装清除手机缓存):" -ForegroundColor White
    Write-Host "   首次构建完成后从 Actions 页面下载 'signing-keystore-backup' 备份包，" -ForegroundColor Gray
    Write-Host "   转成 Base64 后填入仓库 Secret 'ANDROID_KEYSTORE_BASE64':" -ForegroundColor Gray
    Write-Host "   $secretsUrl" -ForegroundColor Yellow
    Write-Host "================================================================================" -ForegroundColor Green
}
finally {
    Pop-Location
}
