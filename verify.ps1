<#
.SYNOPSIS
    Check a dsh-photoshop-toolkit checkout / installation.

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File .\verify.ps1
    powershell -ExecutionPolicy Bypass -File .\verify.ps1 -Live
#>
param(
    [string] $ProfileName = "",
    [switch] $Live
)

$ErrorActionPreference = 'Stop'
$RepoDir = $PSScriptRoot
$PackageName = 'dsh-photoshop-toolkit'
$failed = 0

function Check($name, [bool] $ok, $detail = '') {
    if ($ok) { Write-Host ("  PASS  {0}{1}" -f $name, $(if ($detail) { "  ($detail)" } else { '' })) -ForegroundColor Green }
    else { Write-Host ("  FAIL  {0}{1}" -f $name, $(if ($detail) { "  ($detail)" } else { '' })) -ForegroundColor Red; $script:failed++ }
}

Write-Host "repo: $RepoDir`n" -ForegroundColor Cyan

# ------------------------------------------------------------------- files
$required = @(
    'package.json', 'cordis.patch.yml.tmpl', 'ps-toolkit-server.py', 'install.ps1',
    'toolkit\lib.jsx', 'toolkit\ps.ps1', 'toolkit\analyze.py', 'scripts\win-ocr.ps1'
)
$missing = @($required | Where-Object { -not (Test-Path -LiteralPath (Join-Path $RepoDir $_)) })
Check 'required files' ($missing.Count -eq 0) ($missing -join ', ')

$recipes = @(Get-ChildItem (Join-Path $RepoDir 'toolkit\recipes') -Filter *.json -ErrorAction SilentlyContinue)
# README tells users to add their own recipe; "7" is the shipped floor, not a cap.
Check 'recipes' ($recipes.Count -ge 7) "$($recipes.Count) found"

# lib.jsx command count (server parses the same pattern)
$lib = Get-Content -LiteralPath (Join-Path $RepoDir 'toolkit\lib.jsx') -Raw
$cmdCount = ([regex]::Matches($lib, 'DSH\.cmd\.([A-Za-z]+)\s*=\s*function')).Count
Check 'lib.jsx commands' ($cmdCount -ge 41) "$cmdCount found"

# ------------------------------------------------------------- placeholders
$patchPath = Join-Path $RepoDir 'cordis.patch.yml'
$patched = if (Test-Path -LiteralPath $patchPath) { Get-Content -LiteralPath $patchPath -Raw } else { '' }
if ($patched) {
    $left = [regex]::Matches($patched, '\{\{[A-Z_]+\}\}') | ForEach-Object { $_.Value } | Select-Object -Unique
    Check 'paths rendered' ($left.Count -eq 0) ($(if ($left.Count) { 'unrendered: ' + ($left -join ', ') } else { 'no placeholders left' }))
} else {
    Write-Host '  SKIP  paths rendered  (cordis.patch.yml not rendered yet; install.ps1 writes it, gitignored)' -ForegroundColor Yellow
}

# ------------------------------------------------------------------ python
$py = $env:DSH_PS_PYTHON
if (-not $py) { $py = (Get-Command python -ErrorAction SilentlyContinue).Source }
if (-not $py) {
    $dshHome = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
    $py = Get-ChildItem (Join-Path $dshHome 'dsh-runtimes') -Directory -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'dependencies\python\python.exe' } |
        Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
}
Check 'python available' ([bool]$py) $py
if ($patched -match "command:\s*'([^']+)'") {
    $patchPy = $Matches[1]
    Check 'patch python exists' (Test-Path -LiteralPath $patchPy) $patchPy
}

# ----------------------------------------------------------------- profile
$dshHome = if ($env:DSH_HOME) { $env:DSH_HOME } else { Join-Path $env:USERPROFILE '.dsh' }
if (-not $ProfileName) { $ProfileName = if ($env:DSH_PROFILE) { $env:DSH_PROFILE } else { 'desktop' } }
$profilePkg = Join-Path $dshHome (Join-Path 'profiles' (Join-Path $ProfileName 'package.json'))
if (Test-Path -LiteralPath $profilePkg) {
    $pkg = Get-Content -LiteralPath $profilePkg -Raw | ConvertFrom-Json
    $bundles = @($pkg.dsh.profile.bundles) | Where-Object { $_ }
    $dep = $pkg.dependencies.$PackageName
    if ($dep) {
        Check 'profile dependency' $true $dep
        Check 'profile bundle' ($bundles -contains $PackageName) ($bundles -join ', ')
    } else {
        # A fresh checkout is not installed yet; that is not a defect.
        Write-Host "  SKIP  profile registration  (not installed in profile '$ProfileName' yet; install.ps1 registers it)" -ForegroundColor Yellow
    }
} else {
    Check 'profile package.json' $false $profilePkg
}

# -------------------------------------------------------------------- live
if ($Live) {
    Write-Host "`nlive MCP smoke test:" -ForegroundColor Cyan
    $init = '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"1.0"}}}'
    $list = '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
    $stdinFile = Join-Path $env:TEMP 'dsh-ps-verify-in.jsonl'
    $errFile = Join-Path $env:TEMP 'dsh-ps-verify-err.txt'
    # WriteAllText, not Set-Content -Encoding utf8: PS 5.1 prepends a BOM, the
    # server's json.loads then fails on the first line and initialize is dropped.
    [IO.File]::WriteAllText($stdinFile, (($init, $list) -join "`n") + "`n", (New-Object Text.UTF8Encoding($false)))
    $out = Get-Content -LiteralPath $stdinFile -Raw | & $py (Join-Path $RepoDir 'ps-toolkit-server.py') 2>$errFile
    $outText = ($out | Out-String)
    $toolCount = ([regex]::Matches($outText, '"name"\s*:\s*"ps_')).Count
    Check 'tools/list' ($toolCount -ge 10) "$toolCount tools"
    if ($toolCount -lt 10) { Write-Host $outText -ForegroundColor DarkGray }
}

Write-Host ""
if ($failed -gt 0) { Write-Host "$failed check(s) failed" -ForegroundColor Red; exit 1 }
Write-Host "all checks passed" -ForegroundColor Green
