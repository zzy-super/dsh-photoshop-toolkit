<#
.SYNOPSIS
    Install the dsh-photoshop-toolkit bundle into a DSH profile.

.DESCRIPTION
    Renders the absolute paths the bundle needs, then registers the package in
    the DSH profile (dependencies + dsh.profile.bundles). Nothing outside the
    repo and that one profile file is touched; the profile file is backed up.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\install.ps1
    powershell -ExecutionPolicy Bypass -File .\install.ps1 -DryRun
#>
param(
    [string] $ProfileName = "",
    [string] $Python = "",
    [string] $Photoshop = "",
    [switch] $DryRun
)

$ErrorActionPreference = 'Stop'
$RepoDir = $PSScriptRoot
$PackageName = 'dsh-photoshop-toolkit'

function Write-Step($m) { Write-Host "`n== $m" -ForegroundColor Cyan }
function Write-Ok($m) { Write-Host "   ok   $m" -ForegroundColor Green }
function Write-Warn2($m) { Write-Host "   warn $m" -ForegroundColor Yellow }
function Write-Info2($m) { Write-Host "   ..   $m" -ForegroundColor Gray }
function Fail($m) { Write-Host "   FAIL $m" -ForegroundColor Red; exit 1 }

function Get-FwdPath([string] $p) { ($p -replace '\\', '/') }

# ------------------------------------------------------------------ 1. profile
Write-Step "1/4 locating the DSH profile"
$dshHome = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
if (-not $ProfileName) { $ProfileName = if ($env:DSH_PROFILE) { $env:DSH_PROFILE } else { 'desktop' } }
$profileDir = Join-Path $dshHome (Join-Path 'profiles' $ProfileName)
$profilePkg = Join-Path $profileDir 'package.json'
if (-not (Test-Path -LiteralPath $profilePkg)) {
    Fail "profile not found: $profilePkg (pass -ProfileName <name>)"
}
Write-Ok "profile: $profileDir"

# ------------------------------------------------------------------ 2. python
Write-Step "2/4 resolving Python"
$py = $null
if ($Python) { $py = $Python }
if (-not $py -and $env:DSH_PS_PYTHON) { $py = $env:DSH_PS_PYTHON }
if (-not $py) {
    $cmd = Get-Command python -ErrorAction SilentlyContinue
    if ($cmd) { $py = $cmd.Source }
}
if (-not $py) {
    $cand = Get-ChildItem (Join-Path $dshHome 'dsh-runtimes') -Directory -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'dependencies\python\python.exe' } |
        Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if ($cand) { $py = $cand }
}
if (-not $py -or -not (Test-Path -LiteralPath $py)) { Fail "Python 3 not found; install it or pass -Python <python.exe>" }
Write-Ok "python: $py"

# --------------------------------------------------------------- 3. photoshop
Write-Step "3/4 resolving Photoshop (optional, warning only)"
$psExe = $null
if ($Photoshop) { $psExe = $Photoshop }
if (-not $psExe -and $env:DSH_PS_PHOTOSHOP) { $psExe = $env:DSH_PS_PHOTOSHOP }
if (-not $psExe) {
    # App Paths is the authoritative registration for a Windows app. A baked-in
    # drive letter is the one thing that breaks on every other machine: this box
    # keeps Photoshop on D:, the next one will not.
    try {
        $appPath = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\Photoshop.exe' -ErrorAction SilentlyContinue).'(default)'
        if ($appPath -and (Test-Path -LiteralPath $appPath)) { $psExe = $appPath }
    } catch { }
}
if (-not $psExe) {
    $roots = @("$env:ProgramFiles\Adobe", "$env:ProgramW6432\Adobe", "$env:LOCALAPPDATA\Adobe")
    foreach ($letter in 'CDEFGH') {
        $roots += "${letter}:\Program Files"
        $roots += "${letter}:\Program Files (x86)"
    }
    $roots = $roots | Where-Object { $_ } | Select-Object -Unique
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $hit = Get-ChildItem -LiteralPath $root -Filter 'Photoshop.exe' -Recurse -Depth 3 -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($hit) { $psExe = $hit.FullName; break }
    }
}
if ($psExe -and (Test-Path -LiteralPath $psExe)) { Write-Ok "photoshop: $psExe" }
else { Write-Warn2 "Photoshop 2026 not found; ps.ps1 will look for it at runtime (env DSH_PS_PHOTOSHOP)" }

# ---------------------------------------------------------------- 4. render
Write-Step "4/4 rendering paths and registering the bundle"
$tokens = @{
    '{{PYTHON}}'      = $py
    '{{INSTALL_DIR}}' = $RepoDir
}
$template = Join-Path $RepoDir 'cordis.patch.yml.tmpl'
$patched = Join-Path $RepoDir 'cordis.patch.yml'
if (-not (Test-Path -LiteralPath $template)) { Fail "template missing: $template" }
$text = [IO.File]::ReadAllText($template)
foreach ($k in $tokens.Keys) { $text = $text.Replace($k, [string] $tokens[$k]) }
if ($text -match '\{\{[A-Z_]+\}\}') { Fail "unrendered placeholder left in $template" }
if ($DryRun) {
    Write-Info2 "would write: $patched"
} else {
    [IO.File]::WriteAllText($patched, $text, (New-Object Text.UTF8Encoding($false)))
    Write-Ok "wrote $patched"
}

# demo baselines become usable immediately; never overwrite a user's own
$baselineDir = Join-Path $RepoDir 'toolkit\baselines'
$examples = @(Get-ChildItem (Join-Path $RepoDir 'examples') -Filter *.json -ErrorAction SilentlyContinue)
if ($examples.Count -gt 0) {
    if (-not (Test-Path -LiteralPath $baselineDir)) { New-Item -ItemType Directory -Path $baselineDir -Force | Out-Null }
    $copied = 0
    foreach ($f in $examples) {
        $dst = Join-Path $baselineDir $f.Name
        $png = Join-Path $baselineDir ([IO.Path]::GetFileNameWithoutExtension($f.Name) + '.png')
        if ((Test-Path -LiteralPath $dst) -or (Test-Path -LiteralPath $png)) { continue }
        Copy-Item -LiteralPath $f.FullName -Destination $dst -Force
        $srcPng = Join-Path $RepoDir ('examples\' + [IO.Path]::GetFileNameWithoutExtension($f.Name) + '.png')
        if (Test-Path -LiteralPath $srcPng) { Copy-Item -LiteralPath $srcPng -Destination $png -Force }
        $copied++
    }
    if ($copied -gt 0) { Write-Info2 "demo baselines copied: $copied" }
}

# Two bundles claiming one plugin id / MCP serverName make the profile layer
# ambiguous: at best one row silently wins, at worst the layer fails to load and
# every plugin in the profile disappears. Check before writing.
$rowId = 'mcp-ps-toolkit'
$nodeModules = Join-Path (Split-Path $profilePkg -Parent) 'node_modules'
$conflicts = @()
if (Test-Path -LiteralPath $nodeModules) {
    foreach ($dir in Get-ChildItem -LiteralPath $nodeModules -Directory -Recurse -Depth 1 -ErrorAction SilentlyContinue) {
        if ($dir.Name -eq 'node_modules') { continue }
        $other = Join-Path $dir.FullName 'cordis.patch.yml'
        if (-not (Test-Path -LiteralPath $other)) { continue }
        $body = Get-Content -LiteralPath $other -Raw -ErrorAction SilentlyContinue
        if ($body -match "id:\s*$rowId\b" -or $body -match 'serverName:\s*photoshoptoolkit\b') { $conflicts += $dir.FullName }
    }
}
if ($conflicts.Count -gt 0) {
    Write-Warn2 "another bundle already claims id '$rowId' / serverName 'photoshoptoolkit':"
    $conflicts | ForEach-Object { Write-Warn2 "  $_" }
    Fail "remove that bundle from dsh.profile.bundles first - both cannot load in one profile"
}

$linkTarget = 'link:' + (Get-FwdPath $RepoDir)
$pkg = Get-Content -LiteralPath $profilePkg -Raw | ConvertFrom-Json
$deps = $pkg.dependencies
if (-not $deps) { $deps = [pscustomobject]@{} }
$deps | Add-Member -NotePropertyName $PackageName -NotePropertyValue $linkTarget -Force
$pkg | Add-Member -NotePropertyName dependencies -NotePropertyValue $deps -Force

$dsh = $pkg.dsh
if (-not $dsh) { $dsh = [pscustomobject]@{} }
$profile = $dsh.profile
if (-not $profile) { $profile = [pscustomobject]@{} }
$bundles = @($profile.bundles) | Where-Object { $_ }
if ($bundles -notcontains $PackageName) { $bundles = @($bundles) + $PackageName }
$profile | Add-Member -NotePropertyName bundles -NotePropertyValue @($bundles) -Force
$dsh | Add-Member -NotePropertyName profile -NotePropertyValue $profile -Force
$pkg | Add-Member -NotePropertyName dsh -NotePropertyValue $dsh -Force

if ($DryRun) {
    Write-Info2 "would write $PackageName -> $linkTarget into $profilePkg"
} else {
    $stamp = Get-Date -Format 'yyyyMMdd-HHmmss'
    Copy-Item -LiteralPath $profilePkg -Destination "$profilePkg.bak-$stamp" -Force
    $json = $pkg | ConvertTo-Json -Depth 12
    [IO.File]::WriteAllText($profilePkg, $json, (New-Object Text.UTF8Encoding($false)))
    Write-Ok "profile updated (backup: package.json.bak-$stamp)"
}

# A `link:` dependency is only a promise: Node still has to find the package in
# the profile's node_modules. Creating the junction here is what makes the
# bundle actually resolve after the restart (pnpm would do the same, but the
# profile is often pnpm-managed by DSH itself and must not be reinstalled).
$moduleDir = Join-Path (Split-Path $profilePkg -Parent) (Join-Path 'node_modules' $PackageName)
if ($DryRun) {
    Write-Info2 "would link $moduleDir -> $RepoDir"
} elseif (-not (Test-Path -LiteralPath $moduleDir)) {
    New-Item -ItemType Directory -Path (Split-Path $moduleDir) -Force | Out-Null
    cmd /c mklink /J "$moduleDir" "$RepoDir" | Out-Null
    if (Test-Path -LiteralPath $moduleDir) { Write-Ok "linked $moduleDir -> $RepoDir" }
    else { Write-Warn2 "could not create $moduleDir; run Plugin Manager -> Add plugin -> $RepoDir instead" }
}

Write-Host ""
Write-Host "done. next:" -ForegroundColor Cyan
Write-Host "  1. restart DeepSeek Harness (or reload the profile) so the bundle loads"
Write-Host "  2. the tools appear as mcp__photoshoptoolkit__* (ps_status first)"
Write-Host "  3. optional panel: see panel\README.md"
Write-Host ""
Write-Host "reminder: this toolkit can close documents without saving - read DISCLAIMER.md." -ForegroundColor Yellow
