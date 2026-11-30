<#
.SYNOPSIS
    Control the DSH <-> Photoshop bridge relay.

.DESCRIPTION
    start / stop / restart / status for the relay. Manual escape hatch only: in
    normal use the composer switch (关 | Blender 5.3 | UE 5.9 | Photoshop 2026)
    starts and stops the relay, so nothing runs at boot.

.EXAMPLE
    .\bridge.ps1 status
    .\bridge.ps1 start
#>
param(
    [Parameter(Mandatory = $true)]
    [ValidateSet('start', 'stop', 'restart', 'status')]
    [string] $Action,

    [int] $Port = 9412,

    [string] $NodePath = "",

    # resolves automatically when run as a file; pass it when invoked as a scriptblock
    [string] $ToolkitDir = ""
)

$ErrorActionPreference = 'Stop'

# empty NodePath = env DSH_PS_NODE, then PATH
if (-not $NodePath) { $NodePath = $env:DSH_PS_NODE }
if (-not $NodePath) { $NodePath = 'node' }
if (-not (Test-Path -LiteralPath $NodePath)) {
    $nodeCmd = Get-Command $NodePath -ErrorAction SilentlyContinue
    if ($nodeCmd) { $NodePath = $nodeCmd.Source }
}

if (-not $ToolkitDir) {
    if ($PSScriptRoot) { $ToolkitDir = $PSScriptRoot }
    elseif ($MyInvocation.MyCommand.Path) { $ToolkitDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
    else { $ToolkitDir = (Get-Location).Path }
}

$BridgeDir = Join-Path $ToolkitDir 'bridge'
$ServerJs = Join-Path $BridgeDir 'bridge-server.js'
$Launcher = Join-Path $BridgeDir 'start-hidden.vbs'
$LogFile = Join-Path $BridgeDir 'server.log'
$BaseUrl = "http://127.0.0.1:$Port"

function Get-RelayProcess {
    $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $conn) { return $null }
    Get-Process -Id $conn.OwningProcess -ErrorAction SilentlyContinue
}

function Test-Relay {
    try { Invoke-RestMethod "$BaseUrl/health" -TimeoutSec 3 | Out-Null; return $true } catch { return $false }
}

function Write-Launcher {
    $body = @(
        'Set sh = CreateObject("WScript.Shell")',
        ('sh.CurrentDirectory = "' + $BridgeDir + '"'),
        ('sh.Run """' + $NodePath + '"" ""' + $ServerJs + '""", 0, False')
    ) -join "`r`n"
    # Unicode, not ASCII: the paths are interpolated into the launcher, and an
    # ASCII write turns C:\Users\<non-ASCII>\... into "?" and wscript fails.
    $body | Set-Content -LiteralPath $Launcher -Encoding Unicode
}

switch ($Action) {
    'start' {
        if (Test-Relay) { Write-Output "already running on :$Port"; break }
        Write-Launcher
        Start-Process -FilePath "wscript.exe" -ArgumentList @("`"$Launcher`"") -WindowStyle Hidden
        $deadline = (Get-Date).AddSeconds(15)
        do { Start-Sleep -Milliseconds 400 } while (-not (Test-Relay) -and (Get-Date) -lt $deadline)
        if (Test-Relay) { Write-Output "started on :$Port" } else { throw "relay did not come up on :$Port (see $LogFile)" }
    }
    'stop' {
        $p = Get-RelayProcess
        if (-not $p) { Write-Output "not running"; break }
        Stop-Process -Id $p.Id -Force
        Start-Sleep -Milliseconds 500
        Write-Output ("stopped pid " + $p.Id)
    }
    'restart' {
        $p = Get-RelayProcess
        if ($p) { Stop-Process -Id $p.Id -Force; Start-Sleep -Milliseconds 600 }
        Write-Launcher
        Start-Process -FilePath "wscript.exe" -ArgumentList @("`"$Launcher`"") -WindowStyle Hidden
        $deadline = (Get-Date).AddSeconds(15)
        do { Start-Sleep -Milliseconds 400 } while (-not (Test-Relay) -and (Get-Date) -lt $deadline)
        if (Test-Relay) { Write-Output "restarted on :$Port" } else { throw "relay did not come up" }
    }
    'status' {
        if (-not (Test-Relay)) { Write-Output "relay: DOWN (:$Port)"; break }
        $h = Invoke-RestMethod "$BaseUrl/health" -TimeoutSec 5
        $q = Invoke-RestMethod "$BaseUrl/queue" -TimeoutSec 5
        Write-Output ("relay   : UP on :$Port")
        Write-Output ("panel   : " + ($(if ($h.panel) { "connected" } else { "none" })))
        foreach ($c in $h.clients) { Write-Output ("          " + $c.id + "  up=" + [math]::Round($c.connectedMs / 1000, 1) + "s  idle=" + [math]::Round($c.lastSeenMs / 1000, 1) + "s") }
        Write-Output ("queue   : " + $h.queue + " pending, " + $h.pending + " awaiting result")
        foreach ($item in $q.queue) { Write-Output ("          #" + $item.id + " " + $item.op + " age=" + [math]::Round($item.ageMs / 1000, 1) + "s") }
        $mode = $null
        $sess = $null
        try {
            $st = Invoke-RestMethod "http://127.0.0.1:8713/state" -TimeoutSec 3
            $mode = $st.mode
            $sess = [bool] $st.session.alive
        }
        catch { $mode = "standalone (no switch service)" }
        Write-Output ("switch  : mode=$mode")
        Write-Output ("session : " + $(if ($sess) { "UP on :9413 (resident COM)" } else { "down" }))
    }
}

