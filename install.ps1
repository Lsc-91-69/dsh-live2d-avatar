#!/usr/bin/env pwsh
<#
.SYNOPSIS
    把 dsh-live2d-avatar 装进 DSH profile；装不上时告诉你到底缺什么。

.DESCRIPTION
    安装做三件事，每件都幂等（重复跑不会重复写）：
      1. 在 profile 的 package.json 里登记 link 依赖
      2. 把这个 bundle 加进 dsh.profile.bundles
      3. 在 profile 目录里跑 pnpm install

    装之前先自检四样东西 —— 缺任何一样，装上去也用不了：
      · PowerShell 7（pwsh）  桌宠外壳是 WinForms + WebView2，必须 Pow7
      · WebView2 Runtime      没有它 WebView2 控件建不出来
      · Node.js 22+           插件与 pnpm 都跑在它上面
      · pnpm                  没有它依赖装不进去

    装完还会**回读验证**一次：从 profile 目录解析这个包、打开它的 patch 文件。
    只听 pnpm 说 "已安装" 是不够的。

.PARAMETER ProfileName
    装进哪个 profile。默认 desktop。

.PARAMETER PluginPath
    插件本体在哪。默认是本脚本所在目录。

.PARAMETER SkipInstall
    只改配置，不跑 pnpm install。

.PARAMETER Force
    环境自检不通过也继续（比如你已经确认 pwsh 在非标准路径）。

.PARAMETER Doctor
    只诊断，不改任何文件。给人排查用。

.EXAMPLE
    ./install.ps1
    ./install.ps1 -Doctor
    ./install.ps1 -ProfileName desktop -Force
#>
[CmdletBinding()]
param(
    [string]$ProfileName = 'desktop',
    [string]$PluginPath = $PSScriptRoot,
    [switch]$SkipInstall,
    [switch]$Force,
    [switch]$Doctor
)

$ErrorActionPreference = 'Stop'

$script:problems = 0
function Say($msg) { Write-Host "  $msg" }
function Ok($msg) { Write-Host "  [ok] $msg" -ForegroundColor Green }
function Warn($msg) { Write-Host "  [!]  $msg" -ForegroundColor Yellow }
function Bad($msg) { Write-Host "  [x] $msg" -ForegroundColor Red; $script:problems++ }
function Die($msg) { Write-Host "  [x] $msg" -ForegroundColor Red; exit 1 }

# ── 自检 ───────────────────────────────────────────────────────────────────
function Find-Pwsh7 {
    $candidates = @(
        (Join-Path $env:ProgramFiles 'PowerShell\7\pwsh.exe'),
        (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps\pwsh.exe'),
        'C:\Program Files\PowerShell\7\pwsh.exe'
    )
    $cmd = Get-Command pwsh -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($cmd) { $candidates = @($cmd.Source) + $candidates }
    foreach ($c in $candidates) { if ($c -and (Test-Path $c)) { return $c } }
    return $null
}

function Get-WebView2Version {
    $ids = @(
        'HKLM:\SOFTWARE\WOW6432Node\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
        'HKCU:\Software\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}',
        'HKLM:\SOFTWARE\Microsoft\EdgeUpdate\Clients\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}'
    )
    foreach ($k in $ids) {
        try {
            $pv = (Get-ItemProperty -Path $k -Name 'pv' -ErrorAction Stop).pv
            if ($pv -and $pv -ne '0.0.0.0') { return $pv }
        } catch { }
    }
    return $null
}

function Test-Environment {
    Write-Host ""
    Write-Host "环境自检" -ForegroundColor Cyan

    $pwsh = Find-Pwsh7
    if ($pwsh) { Ok "PowerShell 7  $pwsh" }
    else {
        Bad "找不到 PowerShell 7（pwsh）。桌宠外壳跑不起来。"
        Say "    装：winget install Microsoft.PowerShell"
        Say "    装完重开一个终端再跑本脚本。"
    }

    $wv = Get-WebView2Version
    if ($wv) { Ok "WebView2 Runtime  $wv" }
    else {
        Bad "找不到 WebView2 Runtime。桌宠窗口建不出来（DSH 界面本身可能也在用别的方式）。"
        Say "    装：winget install Microsoft.EdgeWebView2Runtime"
    }

    $node = Get-Command node -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($node) {
        $v = (& node --version) -replace '^v', ''
        $major = [int](($v -split '\.')[0])
        if ($major -ge 22) { Ok "Node.js $v" }
        else { Bad "Node.js $v 太旧，需要 22+（插件用到较新的 ESM / fetch 行为）" }
    } else { Bad "找不到 node。" }

    return @{ Pwsh = $pwsh; WebView2 = $wv }
}

# ── 开始 ───────────────────────────────────────────────────────────────────
Write-Host ""
Write-Host "dsh-live2d-avatar 安装程序" -ForegroundColor Cyan
Write-Host "────────────────────────────────────────────"

$plugin = (Resolve-Path $PluginPath).Path
if (-not (Test-Path (Join-Path $plugin 'cordis.patch.yml'))) {
    Die "这里不像插件目录（找不到 cordis.patch.yml）：$plugin"
}
Ok "插件目录 $plugin"

$dshHome = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
$profileDir = Join-Path $dshHome "profiles\$ProfileName"
$profileJson = Join-Path $profileDir 'package.json'

if (-not (Test-Path $profileJson)) {
    $have = @()
    $root = Join-Path $dshHome 'profiles'
    if (Test-Path $root) { $have = @(Get-ChildItem $root -Directory | Select-Object -ExpandProperty Name) }
    Die ("找不到 profile '{0}'（{1}）。现有 profile: {2}。先启动一次 DSH 让它建好 profile，再来装。" -f `
        $ProfileName, $profileJson, $(if ($have.Count) { $have -join ', ' } else { '（一个都没有）' }))
}
Ok "profile $profileDir"

$modelDir = Join-Path $plugin 'model'
if (Test-Path $modelDir) {
    $n = @(Get-ChildItem $modelDir -Recurse -File).Count
    Ok "自带模型 $n 个文件"
} else {
    Warn "插件目录里没有 model/ —— 装好之后要在配置里指定 modelDir，否则桌宠是空的"
}

$envState = Test-Environment

if ($Doctor) {
    Write-Host ""
    if ($script:problems -eq 0) {
        Write-Host "诊断结果：环境齐全。" -ForegroundColor Green
        Say "桌宠没出现的话，看："
        Say "  %TEMP%\dsh-live2d-pet.log        桌宠外壳自己的日志"
        Say "  %TEMP%\dsh-live2d-pet-launch.log 拉起失败的原因"
        Say "  或访问 http://127.0.0.1:<端口>/live2d/health 看结构化结果"
    } else {
        Write-Host "诊断结果：有 $script:problems 项要处理（见上面的 [x]）。" -ForegroundColor Yellow
    }
    exit $(if ($script:problems -eq 0) { 0 } else { 1 })
}

if ($script:problems -gt 0 -and -not $Force) {
    Write-Host ""
    Die "环境不齐（$script:problems 项）。修好再跑，或加 -Force 强行继续（不推荐：装上也用不了）。"
}

# ── 1. 改 profile/package.json ─────────────────────────────────────────────
Write-Host ""
Write-Host "写入 profile" -ForegroundColor Cyan
$raw = Get-Content $profileJson -Raw
$cfg = $raw | ConvertFrom-Json

$pkgName = 'dsh-live2d-avatar'
$linkSpec = 'link:' + ($plugin -replace '\\', '/')

if ($null -eq $cfg.dependencies) {
    $cfg | Add-Member -NotePropertyName dependencies -NotePropertyValue ([pscustomobject]@{}) -Force
}
$depNames = @($cfg.dependencies.PSObject.Properties.Name)
$changed = $false

if ($depNames -contains $pkgName) {
    $current = $cfg.dependencies.$pkgName
    if ($current -ne $linkSpec) {
        Say "依赖已存在，指向 $current —— 改成 $linkSpec"
        $cfg.dependencies.$pkgName = $linkSpec
        $changed = $true
    } else { Say "依赖已登记，无需改动" }
} else {
    $cfg.dependencies | Add-Member -NotePropertyName $pkgName -NotePropertyValue $linkSpec -Force
    $changed = $true
    Say "登记依赖 $pkgName -> $linkSpec"
}

if ($null -eq $cfg.dsh -or $null -eq $cfg.dsh.profile) {
    Die "profile 的 package.json 里没有 dsh.profile 段 —— 这不是一个 DSH profile，先别乱改"
}
$bundles = @($cfg.dsh.profile.bundles)
if ($bundles -contains $pkgName) {
    Say "bundle 已在列表里"
} else {
    $cfg.dsh.profile.bundles = @($bundles + $pkgName)
    $changed = $true
    Say "加入 bundle 列表"
}

if ($changed) {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    $backup = "$profileJson.bak-before-live2d-install-$stamp"
    Copy-Item $profileJson $backup
    Ok "已备份到 $(Split-Path $backup -Leaf)"
    ($cfg | ConvertTo-Json -Depth 20) | Set-Content $profileJson -Encoding UTF8
    Ok "写入 $profileJson"
} else { Say "配置无需改动" }

# ── 2. pnpm install ────────────────────────────────────────────────────────
Write-Host ""
Write-Host "安装依赖" -ForegroundColor Cyan
if ($SkipInstall) {
    Warn "跳过 pnpm install（-SkipInstall）—— 别忘了自己装"
} else {
    $pnpm = $null
    $pnpmCandidates = @(
        (Join-Path $dshHome 'dsh-runtimes\dsh-primary-runtime\dependencies\pnpm\bin\pnpm.mjs'),
        (Join-Path $env:LOCALAPPDATA 'pnpm\pnpm.exe'),
        (Get-Command pnpm -ErrorAction SilentlyContinue | Select-Object -First 1 -ExpandProperty Source)
    )
    foreach ($c in $pnpmCandidates) { if ($c -and (Test-Path $c)) { $pnpm = $c; break } }

    if (-not $pnpm) {
        Bad "找不到 pnpm —— 没有它这一步等于没装。"
        Say "    三条路任选："
        Say "      1) winget install pnpm"
        Say "      2) npm i -g pnpm"
        Say "      3) cd `"$profileDir`" 然后自己跑 pnpm install"
        Die "装不上依赖，停在这里（配置已经写好了，装完 pnpm 再跑一次本脚本即可）。"
    }

    Say "pnpm: $pnpm"
    Push-Location $profileDir
    try {
        if ($pnpm -like '*.mjs') { & node $pnpm install } else { & $pnpm install }
        if ($LASTEXITCODE -ne 0) { Die "pnpm install 失败（exit $LASTEXITCODE）。上面通常有原因。" }
        Ok "依赖已安装"
    } finally { Pop-Location }
}

# ── 3. 回读验证 ────────────────────────────────────────────────────────────
# 只听 pnpm 说「装好了」不算数：link 依赖没建出来、patch 文件读不到，
# 症状都是「DSH 起来了一切正常，就是没有桌宠」——最难查的那种。
Write-Host ""
Write-Host "回读验证" -ForegroundColor Cyan
$installed = Join-Path $profileDir "node_modules\$pkgName"
if (Test-Path $installed) { Ok "node_modules 里能找到 $pkgName" }
else {
    Bad "node_modules 里没有 $pkgName —— 依赖没真的装上。"
    Say "    手动跑：cd `"$profileDir`" ; pnpm install"
    exit 1
}
if (Test-Path (Join-Path $installed 'cordis.patch.yml')) { Ok "bundle patch 可读" }
else { Bad "patch 文件不在（$installed\cordis.patch.yml）—— 这个包不完整，重克隆一次仓库" }
if (Test-Path (Join-Path $installed 'entry.js')) { Ok "entry.js 可读" }
else { Bad "entry.js 不在 —— 这个包不完整" }
if (Test-Path (Join-Path $installed 'model\c_0120.moc3')) { Ok "模型文件在位" }
else { Warn "模型没找到，桌宠会是空白。可以在插件配置里设 modelDir 指向你自己的模型。" }

Write-Host ""
if ($script:problems -gt 0) {
    Write-Host "装完了，但上面还有 $($script:problems) 项问题（[] 标出的）。" -ForegroundColor Yellow
} else {
    Write-Host "装好了。" -ForegroundColor Green
}
Write-Host ""
Say "下一步："
Say "  1) 完全退出 DSH 再启动（bundle 列表只在启动时读）"
Say "  2) 桌宠应该自己出现在桌面右下角"
Say "  3) 没出现就跑 ./install.ps1 -Doctor，或看 %TEMP%\dsh-live2d-pet.log"
Write-Host ""
Say "关掉桌宠：插件配置里设 desktopPet: 'off'"
Say "换自己的模型：插件配置里设 modelDir（Cubism 3/4 格式）"
Write-Host ""
