<#
.SYNOPSIS
  一键打包 Mayoi：go tool mygo build -> 收集产物到 dist/ -> 压缩为 zip。

.USAGE
  双击 package.bat，或命令行：
    .\package.ps1                          # 默认 windows/amd64：构建 + 收集 + 打 zip
    .\package.ps1 -Platform linux/amd64    # 换目标平台（可逗号分隔多个）
    .\package.ps1 -SkipBuild               # 跳过构建，复用 build/ 里的现有产物
    .\package.ps1 -NoZip                   # 只整理 dist 目录，不打 zip
    .\package.ps1 -NoOpen                  # 结束不自动打开 dist 文件夹
    .\package.ps1 -DryRun                  # 只打印计划动作，不实际执行

  加 -Publish 即一键完成：构建打包 -> 提交源码 -> push -> tag -> GitHub Release 上传产物。
  -Publish 也支持 -NoCommit / -NoPush / -NoTag / -NoRelease / -Draft 逐项关闭。

.NOTES
  注意：Mayoi 官方发布是 scripts/bump.sh + .github/workflows/release.yml 驱动的。
  本脚本的 -Publish 是「本地构建后直接建 Release」，会 push 版本 tag，从而可能
  同时触发官方 CI 的 release workflow。若要走官方签名/公证与更新签名流程，请用
  scripts/bump.sh，而不要对本脚本使用 -Publish。

  Token 读取顺序：$env:GITHUB_TOKEN -> $env:GH_TOKEN -> ~/.github-release-token（首次提示保存）。
  GitHub API 代理读取顺序：-Proxy -> $env:HTTPS_PROXY -> $env:HTTP_PROXY；-NoProxy 强制直连。
#>
[CmdletBinding()]
param(
  [string]$Platform  = 'windows/amd64',  # 逗号分隔的 GOOS/GOARCH，交给 mygo build
  [switch]$SkipBuild,                    # 跳过 go tool mygo build，复用 build/ 现有产物
  [switch]$NoZip,                        # 只收集 dist 目录，不打 zip
  [switch]$NoOpen,                       # 结束不打开 dist 文件夹
  [switch]$DryRun,                       # 试运行：只打印计划动作

  [switch]$Publish,                      # 完整发布：提交 + push + tag + GitHub Release
  [string]$Message,                      # 自定义 commit message（默认 Release v<版本>）
  [switch]$NoCommit,                     # 不提交源码改动
  [switch]$NoPush,                       # 不 push 分支
  [switch]$NoTag,                        # 不创建/推送 tag
  [switch]$NoRelease,                    # 不创建 GitHub Release
  [switch]$Draft,                        # GitHub Release 作为草稿
  [string]$Remote,                       # 首次运行时设置 origin
  [string]$Repo,                         # 覆盖 owner/name（默认从 origin 推导）
  [string]$Proxy,                        # GitHub API 代理，如 http://127.0.0.1:7897
  [switch]$NoProxy                       # 强制直连 GitHub API
)

$ErrorActionPreference = 'Stop'
$ProgressPreference    = 'SilentlyContinue'   # Compress-Archive 提速

# ---------------------------------------------------------------- helpers
function Info { param($m) Write-Host "[*] $m" -ForegroundColor Cyan }
function Ok   { param($m) Write-Host "[+] $m" -ForegroundColor Green }
function Warn { param($m) Write-Host "[!] $m" -ForegroundColor Yellow }
function Stop2 {
  param($m)
  Write-Host "[x] $m" -ForegroundColor Red
  exit 1
}
function Run-Git {
  param([Parameter(ValueFromRemainingArguments = $true)][string[]]$GitArgs, [switch]$Optional, [switch]$ReadOnly)
  if ($DryRun -and -not $ReadOnly) { Info "git $($GitArgs -join ' ')"; return $null }
  $eap = $ErrorActionPreference
  $ErrorActionPreference = 'Continue'   # git 进度写 stderr，不让其抛异常
  $out = & git @GitArgs 2>&1
  $ErrorActionPreference = $eap
  if ($LASTEXITCODE -ne 0) {
    if ($Optional) { return $null }
    Write-Host $out
    Stop2 "git $($GitArgs[0]) 失败 (exit $LASTEXITCODE)"
  }
  return ($out | Out-String).Trim()
}

$sw = [Diagnostics.Stopwatch]::StartNew()
Set-Location -Path $PSScriptRoot

# ---------------------------------------------------------------- 1. 版本与产物名
$configPath = Join-Path $PSScriptRoot 'mygo.json'
if (-not (Test-Path $configPath)) { Stop2 '找不到 mygo.json' }
try {
  $cfg = Get-Content $configPath -Raw -Encoding UTF8 | ConvertFrom-Json
} catch {
  Stop2 "解析 mygo.json 失败：$($_.Exception.Message)"
}
$Version = "$($cfg.version)"
if (-not $Version) { Stop2 'mygo.json 里找不到 version 字段' }
$Name    = "$($cfg.name)"
if (-not $Name) { $Name = 'Mayoi' }
$Slug    = $Name.ToLowerInvariant()
$OutDir  = if ($cfg.out) { "$($cfg.out)" } else { 'build' }

# windows/amd64 -> windows-amd64；逗号分隔多平台
$targets = @($Platform -split ',' | ForEach-Object { ($_ -replace '/', '-').Trim() } | Where-Object { $_ })
if ($targets.Count -eq 0) { Stop2 '-Platform 为空' }

$DistDir  = Join-Path $PSScriptRoot 'dist'
$StageDir = Join-Path $DistDir $Name
$ZipName  = if ($targets.Count -eq 1) { "$Slug-v$Version-$($targets[0]).zip" } else { "$Slug-v$Version-all.zip" }
$ZipPath  = Join-Path $DistDir $ZipName
$SumPath  = Join-Path $DistDir 'SHA256SUMS'
Ok "Version: v$Version  Platform: $Platform  Slug: $Slug"

# ---------------------------------------------------------------- 2. 构建
if ($SkipBuild) {
  Warn '跳过构建 (-SkipBuild)，复用 build/ 里的现有产物'
} else {
  Info "go tool mygo build -platform $Platform ...（首次构建较慢，Windows 安装包可能需下载 NSIS）"
  if (-not $DryRun) {
    $eap = $ErrorActionPreference
    $ErrorActionPreference = 'Continue'
    & go tool mygo build -platform $Platform
    $ec = $LASTEXITCODE
    $ErrorActionPreference = $eap
    if ($ec -ne 0) { Stop2 "go tool mygo build 失败 (exit $ec)" }
  }
  if ($DryRun) { Info 'DryRun: 跳过实际构建' } else { Ok '构建完成' }
}

# ---------------------------------------------------------------- 3. 收集产物到 dist/
foreach ($t in $targets) {
  $src = Join-Path $PSScriptRoot "$OutDir\$t"
  if (-not $DryRun -and -not (Test-Path $src)) {
    Stop2 "找不到构建产物目录：$src（去掉 -SkipBuild 先跑一次构建）"
  }
}
if ($DryRun) {
  Info "DryRun: 将收集 $($targets | ForEach-Object { "$OutDir\$_" }) 里的产物到 dist\$Name\"
} else {
  if (Test-Path $StageDir) { Remove-Item $StageDir -Recurse -Force }
  New-Item $StageDir -ItemType Directory -Force | Out-Null
  foreach ($t in $targets) {
    $src = Join-Path $PSScriptRoot "$OutDir\$t"
    Copy-Item (Join-Path $src '*') $StageDir -Recurse -Force
  }
  Ok "产物已收集：dist\$Name\"
}

# ---------------------------------------------------------------- 4. SHA256SUMS + 打 zip
$assetFiles = @()
if ($DryRun) {
  Info "DryRun: 将生成 $ZipPath 与 dist\SHA256SUMS"
  $assetFiles = @($ZipPath, $SumPath)
} else {
  # 收集需要上传/校验的文件：stage 下所有文件（含子目录里的 install.*）
  $assetFiles = @(Get-ChildItem $StageDir -File -Recurse | ForEach-Object { $_.FullName })

  # SHA256SUMS：dist 根目录下除自身外的交付文件（zip 生成后append）
  $lines = foreach ($f in $assetFiles) {
    "{0}  {1}" -f (Get-FileHash $f -Algorithm SHA256).Hash.ToLower(), [IO.Path]::GetFileName($f)
  }
  $lines | Set-Content -Encoding Ascii $SumPath

  if ($NoZip) {
    Warn '跳过打 zip (-NoZip)'
  } else {
    if (Test-Path $ZipPath) { Remove-Item $ZipPath -Force }
    Compress-Archive -Path (Join-Path $StageDir '*') -DestinationPath $ZipPath
    $mb = [math]::Round((Get-Item $ZipPath).Length / 1MB, 2)
    $zipSum = "{0}  {1}" -f (Get-FileHash $ZipPath -Algorithm SHA256).Hash.ToLower(), (Split-Path $ZipPath -Leaf)
    Add-Content -Encoding Ascii $SumPath $zipSum
    $assetFiles += $ZipPath
    Ok "打包完成：$ZipPath  ($mb MB)"
  }
  $assetFiles += $SumPath
  Ok "校验清单：dist\SHA256SUMS"
}

# ---------------------------------------------------------------- 5. 发布（-Publish）
if ($Publish) {
  if ($NoZip) { Stop2 '-Publish 需要 zip 产物，不能同时使用 -NoZip' }

  # git 仓库 / remote
  if (-not (Test-Path (Join-Path $PSScriptRoot '.git'))) {
    if (-not $Remote) { Stop2 '当前不是 git 仓库，首次运行请加 -Remote https://github.com/<user>/<repo>.git' }
    Info 'git init ...'
    if (-not $DryRun) {
      Run-Git init -b main | Out-Null
      Run-Git remote add origin $Remote | Out-Null
    }
  }
  $originUrl = Run-Git remote get-url origin -Optional -ReadOnly
  if (-not $originUrl) {
    if (-not $Remote) { Stop2 '没有配置 origin，请加 -Remote 或先执行 git remote add origin' }
    Run-Git remote add origin $Remote | Out-Null
    $originUrl = $Remote
    Ok "origin 已设置：$originUrl"
  }
  if (-not $Repo) {
    if ($originUrl -match 'github\.com[:/]([^/]+/[^/]+?)(?:\.git)?/?$') { $Repo = $Matches[1] }
    else { Stop2 '无法从 origin 推导 GitHub 仓库，请用 -Repo owner/name' }
  }
  $TagName = "v$Version"
  $Branch = Run-Git branch --show-current -Optional -ReadOnly
  if (-not $Branch) { $Branch = 'main' }
  Info "GitHub 仓库：$Repo  分支：$Branch  Tag：$TagName"

  # 提交源码改动：dist/ 和 build/ 是打包产物，不入库
  if ($NoCommit) {
    Warn '跳过提交 (-NoCommit)'
  } else {
    $dirty = Run-Git status --porcelain -ReadOnly
    if ($dirty) {
      $commitMsg = if ($Message) { $Message } else { "Release $TagName" }
      Info "提交源码改动：$commitMsg"
      if (-not $DryRun) {
        Run-Git add -A | Out-Null
        # 排除打包产物目录（脚本自身在仓库根，dist/build 尚未被 .gitignore 忽略）
        Run-Git reset -q -- dist build | Out-Null
      }
      Run-Git commit -m $commitMsg | Out-Null
      if ($DryRun) { Info "DryRun: 将提交：$commitMsg" } else { Ok "已提交：$commitMsg" }
    } else {
      Ok '源码无改动，跳过提交'
    }
  }

  # push
  if ($NoPush) {
    Warn '跳过 push (-NoPush)'
  } else {
    Info "推送分支 $Branch ..."
    Run-Git push -u origin $Branch | Out-Null
    if ($DryRun) { Info "DryRun: 将推送分支 $Branch" } else { Ok '分支已推送' }
  }

  # tag
  if ($NoTag) {
    Warn '跳过 tag (-NoTag)'
  } else {
    $tagExists = Run-Git rev-parse -q --verify "refs/tags/$TagName" -Optional -ReadOnly
    if ($tagExists) {
      Warn "Tag $TagName 已存在，跳过创建/推送（重发请先删除本地与远程 tag）"
    } else {
      Run-Git tag $TagName | Out-Null
      Run-Git push origin $TagName | Out-Null
      if ($DryRun) { Info "DryRun: 将创建并推送 Tag $TagName" } else { Ok "Tag $TagName 已创建并推送" }
    }
  }

  # GitHub Release
  if ($NoRelease) {
    Warn '跳过 GitHub Release (-NoRelease)'
  } elseif ($DryRun) {
    Info "DryRun: 将创建 Release $TagName 并上传 $($assetFiles.Count) 个产物"
  } else {
    $token = $env:GITHUB_TOKEN
    if (-not $token) { $token = $env:GH_TOKEN }
    $tokenFile = Join-Path $env:USERPROFILE '.github-release-token'
    if (-not $token -and (Test-Path $tokenFile)) { $token = (Get-Content $tokenFile -Raw).Trim() }
    if (-not $token -and [Environment]::UserInteractive) {
      Write-Host ''
      $sec = Read-Host '请输入有 repo 权限的 GitHub token（输入不显示）' -AsSecureString
      $b = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
      $token = [Runtime.InteropServices.Marshal]::PtrToStringBSTR($b)
      [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($b)
      if ($token) {
        Set-Content -Path $tokenFile -Value $token -Encoding Ascii
        Ok "Token 已保存到 $tokenFile（下次免输入）"
      }
    }
    if (-not $token) { Stop2 '没有 GitHub token，Release 未创建。代码与 tag 已推送；设置 GITHUB_TOKEN 后可重跑并加 -NoCommit -NoPush -NoTag' }

    $rp = @{}
    if (-not $NoProxy) {
      if (-not $Proxy) { $Proxy = if ($env:HTTPS_PROXY) { $env:HTTPS_PROXY } else { $env:HTTP_PROXY } }
      if ($Proxy) { $rp = @{ Proxy = $Proxy }; Info "GitHub API 代理：$Proxy" }
    }
    $headers = @{
      Authorization          = "Bearer $token"
      Accept                 = 'application/vnd.github+json'
      'X-GitHub-Api-Version' = '2022-11-28'
    }
    $body = @{
      tag_name               = $TagName
      name                   = "Mayoi $TagName"
      prerelease             = $false
      draft                  = [bool]$Draft
      generate_release_notes = $true
    } | ConvertTo-Json

    Info "创建 GitHub Release $TagName ..."
    $rel = $null
    try {
      $rel = Invoke-RestMethod -Method Post -Uri "https://api.github.com/repos/$Repo/releases" -Headers $headers -Body $body -ContentType 'application/json' -TimeoutSec 120 @rp
      Ok "Release 已创建：$($rel.html_url)"
    } catch {
      $code = 0
      try { $code = [int]$_.Exception.Response.StatusCode } catch {}
      if ($code -eq 422) {
        Warn "Release $TagName 已存在，复用"
        $rel = Invoke-RestMethod -Method Get -Uri "https://api.github.com/repos/$Repo/releases/tags/$TagName" -Headers $headers -TimeoutSec 120 @rp
      } else {
        Write-Host $_.Exception.Message
        Stop2 "创建 Release 失败 (HTTP $code)，请检查 token 权限或代理设置"
      }
    }

    $uploadHeaders = @{ Authorization = "Bearer $token"; Accept = 'application/vnd.github+json' }
    foreach ($file in $assetFiles) {
      $name = [IO.Path]::GetFileName($file)
      $enc = [Uri]::EscapeDataString($name)
      foreach ($asset in @($rel.assets)) {
        if ($asset.name -eq $name) {
          Invoke-RestMethod -Method Delete -Uri "https://api.github.com/repos/$Repo/releases/assets/$($asset.id)" -Headers $headers -TimeoutSec 120 @rp | Out-Null
          Warn "已删除同名旧资产：$name"
        }
      }
      $ctype = if ($name -like '*.zip') { 'application/zip' } else { 'text/plain' }
      Info "上传 $name ..."
      Invoke-RestMethod -Method Post -Uri "https://uploads.github.com/repos/$Repo/releases/$($rel.id)/assets?name=$enc" -Headers $uploadHeaders -InFile $file -ContentType $ctype -TimeoutSec 300 @rp | Out-Null
      Ok "已上传：$name"
    }
    $script:ReleaseUrl = $rel.html_url
    Ok "发布页：$($rel.html_url)"
  }
}

# ---------------------------------------------------------------- 6. 收尾
$sw.Stop()
Ok ("总耗时 {0:mm\:ss}s" -f $sw.Elapsed)
Write-Host ''
Write-Host 'Summary:' -ForegroundColor White
Write-Host "  版本   : v$Version"
Write-Host "  平台   : $Platform"
Write-Host "  目录   : dist\$Name"
if (-not $NoZip -and -not $DryRun) { Write-Host "  压缩包 : dist\$ZipName" }
Write-Host "  校验   : dist\SHA256SUMS"
if ($Publish) {
  Write-Host "  发布   : $(if ($NoRelease) { '未创建 GitHub Release' } elseif ($DryRun) { 'DryRun（未实际发布）' } else { $script:ReleaseUrl })"
}

if (-not $NoOpen -and -not $DryRun) {
  Start-Process explorer.exe -ArgumentList $DistDir
}
