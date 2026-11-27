<#
.SYNOPSIS
    Resident Photoshop session for the DSH toolkit.

.DESCRIPTION
    Holds one COM attachment to Photoshop and serves commands over a loopback TCP
    socket, so callers stop paying ~0.4s per command for "spawn a process +
    re-attach COM". Started and stopped by the composer switch together with the
    relay - it never runs on its own.

    Protocol: one JSON line per request, one JSON line per response.
        -> {"cmd":"state","params":{}}
        <- {"ok":true,"cmd":"state","data":{...},"error":null}

    Run:  powershell -NoProfile -ExecutionPolicy Bypass -File ps-session.ps1
#>
param(
    [int] $Port = 9413,
    [string] $ToolkitDir = "",
    [string] $PhotoshopPath = ""
)

$ErrorActionPreference = 'Stop'

if (-not $PhotoshopPath) { $PhotoshopPath = $env:DSH_PS_PHOTOSHOP }
if (-not $PhotoshopPath) {
    $roots = @("$env:ProgramFiles\Adobe", "$env:ProgramW6432\Adobe", 'D:\Program Files\photoshop',
        "$env:LOCALAPPDATA\Adobe") | Where-Object { $_ } | Select-Object -Unique
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $exe = Get-ChildItem -LiteralPath $root -Filter 'Photoshop.exe' -Recurse -Depth 3 -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($exe) { $PhotoshopPath = $exe.FullName; break }
    }
}

if (-not $ToolkitDir) {
    if ($PSScriptRoot) { $ToolkitDir = $PSScriptRoot }
    else { $ToolkitDir = (Get-Location).Path }
}

$LibPath = Join-Path $ToolkitDir 'lib.jsx'
$PidFile = Join-Path ($ToolkitDir + '\bridge') 'session.pid'
$LogFile = Join-Path ($ToolkitDir + '\bridge') 'session.log'
if (-not (Test-Path $LibPath)) { throw "lib.jsx not found: $LibPath" }
$script:LibCache = Get-Content -LiteralPath $LibPath -Raw -Encoding UTF8
$script:LibMtime = (Get-Item -LiteralPath $LibPath).LastWriteTimeUtc

function Get-Lib {
    # the library is edited far more often than the session restarts; pick changes up
    $m = (Get-Item -LiteralPath $LibPath).LastWriteTimeUtc
    if ($m -ne $script:LibMtime) {
        $script:LibCache = Get-Content -LiteralPath $LibPath -Raw -Encoding UTF8
        $script:LibMtime = $m
        Write-Log "lib.jsx reloaded (mtime changed)"
    }
    return $script:LibCache
}

function Write-Log {
    param([string] $Message)
    try {
        $dir = Split-Path -Parent $LogFile
        if (-not (Test-Path $dir)) { New-Item -ItemType Directory -Force -Path $dir | Out-Null }
        if ((Test-Path $LogFile) -and (Get-Item $LogFile).Length -gt 2MB) { Set-Content -LiteralPath $LogFile -Value '' }
        Add-Content -LiteralPath $LogFile -Value ("{0:u} {1}" -f (Get-Date), $Message)
    }
    catch { }
}

function Escape-NonAscii {
    param([string] $Text)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int] $ch
        if ($code -gt 127) { [void] $sb.Append(('\u{0:x4}' -f $code)) } else { [void] $sb.Append($ch) }
    }
    return $sb.ToString()
}

function Connect-Photoshop {
    # 60 tries with a capped backoff: enough for a cold Photoshop launch
    for ($i = 1; $i -le 60; $i++) {
        try {
            $app = New-Object -ComObject Photoshop.Application
            $null = $app.DoJavaScript('1+1')
            return $app
        }
        catch {
            Start-Sleep -Milliseconds (300 * [Math]::Min($i, 4))
        }
    }
    throw "could not attach to Photoshop"
}

function Invoke-Command {
    param($App, [string] $Cmd, [hashtable] $P)
    # NOTE: Photoshop gives every DoJavaScript call a fresh global scope (verified:
    # $.global does not survive between calls), so the library cannot be loaded
    # once and reused. Each command still ships the library; the session only
    # saves the process spawn and the COM re-attach.
    $payload = @{ cmd = $Cmd; args = $P } | ConvertTo-Json -Depth 12 -Compress
    $payload = Escape-NonAscii $payload
    $outFile = Join-Path $env:TEMP ("dsh-session-" + [guid]::NewGuid().ToString('N') + ".json")
    $jsxFile = Join-Path $env:TEMP ("dsh-session-" + [guid]::NewGuid().ToString('N') + ".jsx")
    $bootstrap = "var DSH_ARGS = $payload;`r`nvar DSH_OUT = '$($outFile -replace '\\', '/')';`r`n"
    [System.IO.File]::WriteAllText($jsxFile, $bootstrap + (Get-Lib), (New-Object System.Text.UTF8Encoding($false)))
    try {
        $null = $App.DoJavaScriptFile($jsxFile)
        if (-not (Test-Path $outFile)) { throw "no result produced" }
        $json = Get-Content -LiteralPath $outFile -Raw -Encoding UTF8
        return ($json | ConvertFrom-Json)
    }
    finally {
        Remove-Item $jsxFile, $outFile -ErrorAction SilentlyContinue
    }
}

function Initialize-Library {
    <# Loads lib.jsx into Photoshop's JS engine once, with run() stripped so it
       can be invoked per command instead of re-parsing the whole file.
       DoJavaScript evaluates each call in its own scope, so the entry points
       have to be published on $.global explicitly. #>
    param($App)
    $suffix = @'
$.global.DSH = DSH;
$.global.run = run;
'lib-loaded';
'@
    $body = [regex]::Replace($Lib, '(?s)\s*run\(\);\s*$', "`r`n" + $suffix)
    if ($body -eq $Lib) { throw "could not strip the run() call from lib.jsx" }
    $bootJsx = Join-Path $env:TEMP ("dsh-session-boot-" + [guid]::NewGuid().ToString('N') + ".jsx")
    [System.IO.File]::WriteAllText($bootJsx, $body, (New-Object System.Text.UTF8Encoding($false)))
    try { $null = $App.DoJavaScriptFile($bootJsx) }
    finally { Remove-Item $bootJsx -ErrorAction SilentlyContinue }
}

# --- boot --------------------------------------------------------------------
$app = Connect-Photoshop
Write-Log "session up on :$Port (pid $PID)"
$startedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
Set-Content -LiteralPath $PidFile -Value ('{"pid":' + $PID + ',"at":' + $startedAt + '}') -Encoding ASCII

$listener = $null
try {
    $listener = [System.Net.Sockets.TcpListener]::new([System.Net.IPAddress]::Loopback, $Port)
    $listener.Start()
}
catch {
    Write-Log "listen failed: $($_.Exception.Message)"
    throw
}

while ($true) {
    $client = $null
    try {
        $client = $listener.AcceptTcpClient()
        $client.ReceiveTimeout = 120000
        $stream = $client.GetStream()
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $writer = New-Object System.IO.StreamWriter($stream, (New-Object System.Text.UTF8Encoding($false)))
        $writer.AutoFlush = $true

        $line = $reader.ReadLine()
        if ($line) {
            $request = $line | ConvertFrom-Json
            $params = @{}
            if ($request.params) {
                foreach ($prop in $request.params.PSObject.Properties) { $params[$prop.Name] = $prop.Value }
            }
            $response = $null
            try {
                $response = Invoke-Command -App $app -Cmd $request.cmd -P $params
            }
            catch {
                $msg = $_.Exception.Message
                # Photoshop may have been restarted underneath us: re-attach once
                if ($msg -match 'RPC|0x800|COM object|disconnected') {
                    try {
                        $app = Connect-Photoshop
                        $response = Invoke-Command -App $app -Cmd $request.cmd -P $params
                    }
                    catch { $response = [pscustomobject]@{ ok = $false; cmd = $request.cmd; data = $null; error = $_.Exception.Message } }
                }
                else {
                    $response = [pscustomobject]@{ ok = $false; cmd = $request.cmd; data = $null; error = $msg }
                }
            }
            $writer.WriteLine(($response | ConvertTo-Json -Depth 14 -Compress))
            Write-Log ("cmd=" + $request.cmd + " ok=" + $response.ok)
        }
    }
    catch {
        Write-Log ("connection error: " + $_.Exception.Message)
    }
    finally {
        if ($client) { try { $client.Close() } catch { } }
    }
}
