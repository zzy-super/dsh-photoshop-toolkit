<#
.SYNOPSIS
    Drive Adobe Photoshop from PowerShell over COM + ExtendScript.

.DESCRIPTION
    Wraps the COM automation interface with:
      - auto-launch / attach with retry (Photoshop returns RPC_E_SERVERCALL_RETRYLATER
        while a modal dialog is up or while it is still starting)
      - a command library (lib.jsx) so callers do not hand-write JSX
      - structured JSON results instead of parsing log strings

.EXAMPLE
    .\ps.ps1 -Command state
    .\ps.ps1 -Command new   -Params @{ width = 1080; height = 1080; name = 'card' }
    .\ps.ps1 -Command text  -Params @{ contents = 'HELLO'; size = 96; x = 80; y = 600 }
    .\ps.ps1 -Command eval  -Params @{ jsx = 'app.documents.length' }
#>
param(
    # command name; when omitted, the first -Set token is used (handy from cmd.exe)
    [string] $Command = "",

    # key=value pairs, e.g. -Set width=640 height=480 name=card
    [string[]] $Set = @(),

    [hashtable] $Params = @{},

    # JSON object string, alternative to -Params
    [string] $ArgsJson = "",

    # path to a UTF-8 JSON file with the parameters; use this from native callers
    [string] $ArgsFile = "",

    # empty = discover (env DSH_PS_PHOTOSHOP, then the usual Adobe install roots)
    [string] $PhotoshopPath = "",

    [int] $TimeoutSeconds = 120,

    [string] $ToolkitDir = "",

    [string] $BridgeUrl = "http://127.0.0.1:9412",

    [int] $SessionPort = 9413,

    [switch] $NoSession,

    [switch] $NoUxp,

    # force the UXP panel path even for commands that default to COM
    [switch] $UseUxp,

    # empty = discover (env DSH_PS_PYTHON, then PATH)
    [string] $PythonPath = "",

    # emit the result as one compressed JSON line (for MCP servers and other
    # non-PowerShell callers, whose console host would otherwise format a table)
    [switch] $Json,

    [switch] $Quiet
)

$ErrorActionPreference = 'Stop'

# Every JSON caller parses one line. The default console encoding here is the
# OEM code page (cp936 on this box), which mangles CJK layer/text names beyond
# recovery and forces the MCP server to guess between utf-8 and gbk.
if ($Json) { try { [Console]::OutputEncoding = New-Object Text.UTF8Encoding $false } catch { } }

# Advisory text must never share stdout with the JSON: Write-Warning does, so
# route it to stderr instead when a machine is reading the result.
function Write-Note($message) {
    if ($Json) { [Console]::Error.WriteLine("NOTE: $message") }
    else { Write-Warning $message }
}

# ---- resolve interpreter and Photoshop ---------------------------------------
# install.ps1 renders absolute paths, but a plain git clone should work too:
# fall back to environment variables, PATH, and the usual Adobe install roots.
if (-not $PythonPath) { $PythonPath = $env:DSH_PS_PYTHON }
if (-not $PythonPath) { $PythonPath = 'python' }
if (-not (Test-Path -LiteralPath $PythonPath)) {
    $pyCmd = Get-Command $PythonPath -ErrorAction SilentlyContinue
    if ($pyCmd) { $PythonPath = $pyCmd.Source }
}
if (-not $PhotoshopPath) { $PhotoshopPath = $env:DSH_PS_PHOTOSHOP }
if (-not $PhotoshopPath) {
    # App Paths is the authoritative registration; a baked-in drive letter is the
    # one thing that breaks on another machine (this box keeps PS on D:).
    try {
        $appPath = (Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\App Paths\Photoshop.exe' -ErrorAction SilentlyContinue).'(default)'
        if ($appPath -and (Test-Path -LiteralPath $appPath)) { $PhotoshopPath = $appPath }
    } catch { }
}
if (-not $PhotoshopPath) {
    $roots = @("$env:ProgramFiles\Adobe", "$env:ProgramW6432\Adobe", "$env:LOCALAPPDATA\Adobe")
    foreach ($letter in 'CDEFGH') {
        $roots += "${letter}:\Program Files\Adobe"
        $roots += "${letter}:\Program Files\photoshop"
    }
    $roots = $roots | Where-Object { $_ } | Select-Object -Unique
    foreach ($root in $roots) {
        if (-not (Test-Path -LiteralPath $root)) { continue }
        $exe = Get-ChildItem -LiteralPath $root -Filter 'Photoshop.exe' -Recurse -Depth 3 -ErrorAction SilentlyContinue |
            Select-Object -First 1
        if ($exe) { $PhotoshopPath = $exe.FullName; break }
    }
}

if (-not $ToolkitDir) {
    if ($PSScriptRoot) { $ToolkitDir = $PSScriptRoot }
    elseif ($MyInvocation.MyCommand.Path) { $ToolkitDir = Split-Path -Parent $MyInvocation.MyCommand.Path }
    else { $ToolkitDir = (Get-Location).Path }
}

# -Set mode: split on whitespace so cmd.exe can pass the whole tail as one argument
$tokens = @()
foreach ($s in $Set) {
    if (-not $s) { continue }
    $tokens += ($s -split '\s+' | Where-Object { $_ })
}
if (-not $Command -and $tokens.Count -gt 0) {
    $Command = $tokens[0]
    $tokens = @($tokens | Select-Object -Skip 1)
}

foreach ($pair in $tokens) {
    if (-not $pair) { continue }
    $eq = $pair.IndexOf('=')
    if ($eq -lt 1) { throw "expected key=value, got '$pair'" }
    $key = $pair.Substring(0, $eq).Trim()
    $raw = $pair.Substring($eq + 1).Trim()
    if ($raw -match '^-?\d+$') { $Params[$key] = [int] $raw }
    elseif ($raw -match '^-?\d+\.\d+$') { $Params[$key] = [double] $raw }
    elseif ($raw -eq 'true') { $Params[$key] = $true }
    elseif ($raw -eq 'false') { $Params[$key] = $false }
    else { $Params[$key] = $raw }
}

if (-not $Command) { throw "no command given (use -Command state, or -Set state)" }
$LibPath = Join-Path $ToolkitDir 'lib.jsx'

if ($ArgsFile) {
    # Preferred for native callers (MCP servers, Node): Windows strips the double
    # quotes out of a JSON literal passed on the command line, so the parameters
    # travel in a UTF-8 file instead.
    if (-not (Test-Path -LiteralPath $ArgsFile)) { throw "args file not found: $ArgsFile" }
    $ArgsJson = Get-Content -LiteralPath $ArgsFile -Raw -Encoding UTF8
}

if ($ArgsJson) {
    $parsed = $ArgsJson | ConvertFrom-Json
    foreach ($prop in $parsed.PSObject.Properties) { $Params[$prop.Name] = $prop.Value }
}

# ExtendScript resolves relative paths against Photoshop's own working directory,
# not ours, so "toolkit/out/x.png" silently lands under the app folder (or dies
# on an ACL). Make every path-shaped parameter absolute before anything runs.
function Resolve-PathLike([string] $value) {
    $v = [string] $value
    if (-not $v) { return $value }
    if ([IO.Path]::IsPathRooted($v)) { return $v }
    if ($v -match '[\\/]' -or $v -match '\.(png|jpe?g|psd|psb|tiff?|json|txt)$') {
        return [IO.Path]::GetFullPath((Join-Path (Get-Location).Path $v))
    }
    return $value
}

$PathKeys = @('path', 'file', 'files', 'psd', 'out', 'outDir', 'dir', 'dest',
    'destination', 'from', 'to', 'a', 'b', 'before', 'after', 'baseline')
foreach ($k in @($Params.Keys)) {
    if ($PathKeys -notcontains [string] $k) { continue }
    $v = $Params[$k]
    if ($null -eq $v) { continue }
    if ($v -is [System.Array]) {
        $Params[$k] = @($v | ForEach-Object { Resolve-PathLike ([string] $_) })
    } elseif ($v -is [string]) {
        $Params[$k] = Resolve-PathLike $v
    }
}

# ---- bridge mode -------------------------------------------------------------
# Some Photoshop commands (notably layer masks) are only accepted inside a modal
# execution context, which ExtendScript does not have. Those route through the
# UXP panel instead of COM.
if ($Command -in @("uxp", "mask", "live")) {
    if ($Command -eq "live") {
        # read state through the panel: works even when COM is busy with a modal
        $body = @{ op = "state" }
    }
    else {
        $body = @{ op = "batchPlay" }
        if ($Command -eq "uxp") {
            if (-not $Params.ContainsKey("descriptors")) { throw "uxp needs -Params @{ descriptors = @(...) }" }
            $body.descriptors = $Params["descriptors"]
            if ($Params.ContainsKey("modal")) { $body.modal = [bool] $Params["modal"] }
            if ($Params.ContainsKey("commandName")) { $body.commandName = $Params["commandName"] }
        }
        else {
            $mode = if ($Params.ContainsKey("mode")) { [string] $Params["mode"] } else { "revealAll" }
            $body.descriptors = @(@{
                    _obj  = "make"
                    new   = @{ _class = "channel" }
                    at    = @{ _ref = "channel"; _enum = "channel"; _value = "mask" }
                    using = @{ _enum = "userMaskEnabled"; _value = $mode }
                })
            $body.commandName = "DSH Add Layer Mask"
        }
    }

    $json = $body | ConvertTo-Json -Depth 20 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    try {
        $res = Invoke-RestMethod -Uri "$BridgeUrl/exec" -Method Post -Body $bytes -ContentType "application/json; charset=utf-8" -TimeoutSec 60
    }
    catch {
        throw "bridge unreachable at $BridgeUrl ($($_.Exception.Message)). Start it with: node bridge\bridge-server.js"
    }
    if (-not $Quiet) { $res }
    return
}
if (-not (Test-Path $LibPath)) { throw "lib.jsx not found next to ps.ps1: $LibPath" }

function Get-PsProcess {
    Get-Process Photoshop -ErrorAction SilentlyContinue | Select-Object -First 1
}

function Ensure-Photoshop {
    $p = Get-PsProcess
    if ($p) { return }
    if (-not $PhotoshopPath -or -not (Test-Path -LiteralPath $PhotoshopPath)) {
        throw "Photoshop not found; set DSH_PS_PHOTOSHOP or pass -PhotoshopPath (looked: '$PhotoshopPath')"
    }
    Start-Process $PhotoshopPath
    $deadline = (Get-Date).AddSeconds($TimeoutSeconds)
    do {
        Start-Sleep -Milliseconds 800
        $p = Get-PsProcess
    } while ((-not $p -or $p.MainWindowTitle -eq '') -and (Get-Date) -lt $deadline)
    if (-not $p) { throw "Photoshop did not start within $TimeoutSeconds s" }
    # give the scripting object time to register
    Start-Sleep -Seconds 2
}

function Escape-NonAscii {
    param([string] $Text)
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $Text.ToCharArray()) {
        $code = [int] $ch
        if ($code -gt 127) { [void] $sb.Append(('\u{0:x4}' -f $code)) }
        else { [void] $sb.Append($ch) }
    }
    return $sb.ToString()
}

function Invoke-PsJsxCommand {
    param([string] $Cmd, [hashtable] $P)

    Ensure-Photoshop
    $null = Restore-PhotoshopWindow

    $payload = @{ cmd = $Cmd; args = $P } | ConvertTo-Json -Depth 12 -Compress
    $payload = Escape-NonAscii $payload
    $outFile = Join-Path $env:TEMP ("dsh-ps-" + [guid]::NewGuid().ToString('N') + ".json")
    $jsxFile = Join-Path $env:TEMP ("dsh-ps-" + [guid]::NewGuid().ToString('N') + ".jsx")

    $lib = Get-Content -LiteralPath $LibPath -Raw -Encoding UTF8
    $bootstrap = "var DSH_ARGS = $payload;`r`nvar DSH_OUT = '$($outFile -replace '\\', '/')';`r`n"
    [System.IO.File]::WriteAllText($jsxFile, $bootstrap + $lib, (New-Object System.Text.UTF8Encoding($false)))

    $ps = $null
    $lastErr = $null
    for ($attempt = 1; $attempt -le 5; $attempt++) {
        try { $ps = New-Object -ComObject Photoshop.Application; break }
        catch { $lastErr = $_; Start-Sleep -Milliseconds (400 * $attempt) }
    }
    if (-not $ps) {
        # A modal alert blocks COM entirely. Clear it and try once more before
        # reporting failure - otherwise every later call fails the same way.
        $d = Dismiss-PhotoshopDialogs
        if ($d.dismissed -gt 0) {
            for ($attempt = 1; $attempt -le 3; $attempt++) {
                try { $ps = New-Object -ComObject Photoshop.Application; break }
                catch { Start-Sleep -Milliseconds 400 }
            }
        }
    }
    if (-not $ps) { throw "could not attach to Photoshop: $($lastErr.Exception.Message)" }

    try {
        try { $null = $ps.DoJavaScriptFile($jsxFile) }
        catch {
            $msg = $_.Exception.Message
            $d = Dismiss-PhotoshopDialogs
            if ($d.dismissed -gt 0) {
                try { $null = $ps.DoJavaScriptFile($jsxFile) }
                catch { throw "Photoshop rejected the script: $($_.Exception.Message)" }
            }
            else { throw "Photoshop rejected the script: $msg" }
        }
    }
    finally {
        try { [System.Runtime.InteropServices.Marshal]::ReleaseComObject($ps) | Out-Null } catch {}
        Remove-Item $jsxFile -ErrorAction SilentlyContinue
    }

    if (-not (Test-Path $outFile)) { throw "no result file produced by Photoshop" }
    $json = Get-Content -LiteralPath $outFile -Raw -Encoding UTF8
    Remove-Item $outFile -ErrorAction SilentlyContinue
    $json | ConvertFrom-Json
}

function Invoke-Analyze {
    param([string[]] $ImagePaths)
    if (-not (Test-Path $PythonPath)) { throw "python not found: $PythonPath" }
    $script = Join-Path $ToolkitDir 'analyze.py'
    $out = & $PythonPath $script @ImagePaths 2>&1
    if ($LASTEXITCODE -ne 0) { throw "analyze.py failed: $out" }
    ($out | Out-String) | ConvertFrom-Json
}

# --- window inspection -------------------------------------------------------
# Photoshop can sit behind a modal dialog, which blocks COM entirely. Enumerating
# the windows is how we tell "busy doing work" from "waiting for a human".
if (-not ("DshPs.Win" -as [type])) {
    Add-Type -ReferencedAssemblies System.Drawing -ErrorAction Stop -TypeDefinition @"
using System;
using System.Text;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
namespace DshPs {
  public class Win {
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr l);
    [DllImport("user32.dll")] public static extern int GetWindowText(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, out uint pid);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int cmd);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern int GetClassName(IntPtr h, StringBuilder s, int n);
    [DllImport("user32.dll")] public static extern int GetWindowLong(IntPtr h, int index);
    [DllImport("user32.dll")] public static extern bool PostMessage(IntPtr h, uint msg, IntPtr w, IntPtr l);
    public struct RECT { public int Left; public int Top; public int Right; public int Bottom; }
    // A modal alert in Photoshop blocks COM completely ("could not attach").
    // Photoshop does not use the standard #32770 dialog class, and its palettes
    // are also top-level windows - but the palettes carry WS_EX_NOACTIVATE
    // (0x08000000), so a dialog is "visible, not the main window, activatable".
    const int WS_EX_NOACTIVATE = 0x08000000;
    static bool IsDialogWindow(IntPtr h, uint pid, IntPtr main) {
      if (h == main) return false;
      uint p; GetWindowThreadProcessId(h, out p);
      if (p != pid || !IsWindowVisible(h)) return false;
      return (GetWindowLong(h, -20) & WS_EX_NOACTIVATE) == 0;
    }
    public static int DismissDialogs(uint target, IntPtr main) {
      int n = 0;
      EnumWindows(delegate(IntPtr h, IntPtr l) {
        if (!IsDialogWindow(h, target, main)) return true;
        SetForegroundWindow(h);
        PostMessage(h, 0x0100, (IntPtr)0x0D, IntPtr.Zero);   // WM_KEYDOWN Return
        PostMessage(h, 0x0101, (IntPtr)0x0D, IntPtr.Zero);   // WM_KEYUP   Return
        n++;
        return true;
      }, IntPtr.Zero);
      return n;
    }
    public static int CountDialogs(uint target, IntPtr main) {
      int n = 0;
      EnumWindows(delegate(IntPtr h, IntPtr l) {
        if (IsDialogWindow(h, target, main)) n++;
        return true;
      }, IntPtr.Zero);
      return n;
    }
    public static string ListWindows(uint target) {
      var sb = new StringBuilder();
      EnumWindows(delegate(IntPtr h, IntPtr l) {
        uint pid; GetWindowThreadProcessId(h, out pid);
        if (pid != target || !IsWindowVisible(h)) return true;
        var t = new StringBuilder(512); GetWindowText(h, t, 512);
        if (t.Length > 0) sb.AppendLine(t.ToString());
        return true;
      }, IntPtr.Zero);
      return sb.ToString();
    }
    public static string Capture(IntPtr h, string path) {
      RECT r; if (!GetWindowRect(h, out r)) return "no-rect";
      int w = r.Right - r.Left, hh = r.Bottom - r.Top;
      if (w <= 0 || hh <= 0) return "bad-rect";
      using (var bmp = new Bitmap(w, hh))
      using (var g = Graphics.FromImage(bmp)) {
        g.CopyFromScreen(r.Left, r.Top, 0, 0, bmp.Size);
        bmp.Save(path, ImageFormat.Png);
      }
      return "ok";
    }
  }
}
"@
}

function Get-PsWindowTitles {
    $p = Get-Process Photoshop -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $p) { return @() }
    $txt = [DshPs.Win]::ListWindows([uint32] $p.Id)
    return @($txt -split "`r?`n" | Where-Object { $_ })
}

function Dismiss-PhotoshopDialogs {
    # Clear modal alerts left behind by a failed action. Without this, one bad
    # call blocks every later COM call ("could not attach to Photoshop").
    $p = Get-Process Photoshop -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $p) { return [pscustomobject]@{ dismissed = 0; dialogs = 0; reason = "photoshop not running" } }
    try {
        $main = $p.MainWindowHandle
        $before = [DshPs.Win]::CountDialogs([uint32] $p.Id, $main)
        $n = 0
        if ($before -gt 0) {
            # PostMessage does not move Photoshop's default button: the dialog
            # only reacts to the real input queue, so drive it with SendKeys.
            try {
                $w = New-Object -ComObject WScript.Shell
                $null = $w.AppActivate($p.Id)
                Start-Sleep -Milliseconds 350
                for ($i = 0; $i -lt $before; $i++) {
                    $w.SendKeys("{ENTER}")
                    Start-Sleep -Milliseconds 450
                    $n++
                }
            }
            catch {
                $n = [DshPs.Win]::DismissDialogs([uint32] $p.Id, $main)
            }
        }
        $after = [DshPs.Win]::CountDialogs([uint32] $p.Id, $main)
        return [pscustomobject]@{ dismissed = $n; dialogs = $after; before = $before }
    }
    catch {
        return [pscustomobject]@{ dismissed = 0; dialogs = -1; reason = $_.Exception.Message }
    }
}

function Restore-PhotoshopWindow {
    # A minimised window has no room to dock a new document, so `new` fails with
    # "not enough space to dock". Restore before talking to COM.
    param([switch] $Quiet)
    $p = Get-Process Photoshop -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $p) { return $false }
    try {
        $h = $p.MainWindowHandle
        if ([DshPs.Win]::IsIconic($h)) {
            $null = [DshPs.Win]::ShowWindow($h, 9)   # SW_RESTORE
            Start-Sleep -Milliseconds 600
            return $true
        }
        $r = New-Object DshPs+RECT
        $null = [DshPs.Win]::GetWindowRect($h, [ref] $r)
        $w = $r.Right - $r.Left
        $ht = $r.Bottom - $r.Top
        # Photoshop refuses to dock a new document when the window is smaller than
        # roughly 1500x900, even though that is a perfectly usable size
        if ($r.Left -lt -500 -or $r.Top -lt -500 -or $w -lt 1650 -or $ht -lt 1000) {
            $null = [DshPs.Win]::ShowWindow($h, 3)   # SW_MAXIMIZE
            Start-Sleep -Milliseconds 300
            $null = [DshPs.Win]::MoveWindow($h, 0, 0, 2432, 1520, $true)
            Start-Sleep -Milliseconds 600
            return $true
        }
    }
    catch {}
    return $false
}

function Save-PhotoshopWindow {
    param([string] $Path)
    $p = Get-Process Photoshop -ErrorAction SilentlyContinue | Select-Object -First 1
    if (-not $p) { return @{ ok = $false; error = "photoshop is not running" } }
    try {
        # a minimised window sits at -32000 and would capture garbage (and makes
        # `new` fail with "not enough room to dock the document")
        if ([DshPs.Win]::IsIconic($p.MainWindowHandle)) {
            $null = [DshPs.Win]::ShowWindow($p.MainWindowHandle, 9)   # SW_RESTORE
            Start-Sleep -Milliseconds 700
        }
        $null = [DshPs.Win]::SetForegroundWindow($p.MainWindowHandle)
        Start-Sleep -Milliseconds 700
        $res = [DshPs.Win]::Capture($p.MainWindowHandle, $Path)
        if ($res -ne 'ok') { return @{ ok = $false; error = $res } }
        return @{ ok = $true; path = $Path; bytes = (Get-Item $Path).Length; title = $p.MainWindowTitle }
    }
    catch { return @{ ok = $false; error = $_.Exception.Message } }
}

function Invoke-PsSession {
    <#  Sends one command to the resident session (ps-session.ps1).
        Returns $null when the session is not running, so callers can fall back. #>
    param([string] $Cmd, [hashtable] $P)
    $client = New-Object System.Net.Sockets.TcpClient
    # $null means "not listening" and is the only answer that lets a caller fall
    # back to COM. Once the request is on the wire it may already have been
    # applied, so a lost reply must surface as an error instead of a silent retry
    # (that used to run undo/text/fill twice).
    $sent = $false
    try {
        $iar = $client.BeginConnect('127.0.0.1', $SessionPort, $null, $null)
        if (-not $iar.AsyncWaitHandle.WaitOne(500)) { return $null }
        $client.EndConnect($iar)
        $client.ReceiveTimeout = 180000
        $stream = $client.GetStream()
        $payload = @{ cmd = $Cmd; params = $P } | ConvertTo-Json -Depth 12 -Compress
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($payload + "`n")
        $stream.Write($bytes, 0, $bytes.Length)
        $stream.Flush()
        $sent = $true
        $reader = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $line = $reader.ReadLine()
        if (-not $line) { return @{ ok = $false; sent = $true; error = 'resident session closed without a reply; the command may have run' } }
        return ($line | ConvertFrom-Json)
    }
    catch {
        if ($sent) { return @{ ok = $false; sent = $true; error = ("resident session reply lost: " + $_.Exception.Message) } }
        return $null
    }
    finally { try { $client.Close() } catch {} }
}

function Invoke-PsUxpCommand {
    <#  Runs a command inside the UXP panel, whose JS context is persistent.
        Returns $null only when the transport fails (panel/bridge down). #>
    param([string] $Name, [hashtable] $P)
    $body = @{ op = 'cmd'; name = $Name; params = $P }
    $json = $body | ConvertTo-Json -Depth 15 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    try {
        return Invoke-RestMethod -Uri "$BridgeUrl/exec" -Method Post -Body $bytes -ContentType "application/json; charset=utf-8" -TimeoutSec 90
    }
    catch { return $null }
}

function Invoke-PsUxpBatchPlay {
    param($Descriptors)
    $body = @{ op = 'batchPlay'; descriptors = $Descriptors; commandName = 'DSH select' }
    $json = $body | ConvertTo-Json -Depth 15 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    try {
        return Invoke-RestMethod -Uri "$BridgeUrl/exec" -Method Post -Body $bytes -ContentType "application/json; charset=utf-8" -TimeoutSec 90
    }
    catch { return $null }
}

# Commands the panel implements natively. Measured: only the read-only ones are
# actually faster there (each mutation pays for its own executeAsModal, which
# costs more than the ExtendScript re-parse it replaces), so the router sends
# reads to UXP and leaves writes on the COM/session path. -UseUxp forces it.
# Commands the panel implements natively. `state` is deliberately NOT here: the
# panel returns a reduced shape ({host,documents,active}) while the documented
# one ({app,prefs,color,tool,documents,active,selection,history}) comes from
# lib.jsx, and callers cannot tell which channel answered. Reads go to COM.
$UxpReadCommands = @('layers')
$UxpCapable = @('state', 'layers', 'select', 'fill', 'filter', 'mask', 'flatten', 'undo', 'close')

function Test-UxpBatch {
    param($P)
    if (-not $P -or -not $P.ContainsKey('ops')) { return $false }
    $ops = @($P['ops'])
    if ($ops.Count -eq 0) { return $false }
    foreach ($op in $ops) {
        $c = if ($op -is [hashtable]) { $op['cmd'] } else { $op.cmd }
        if ($UxpCapable -notcontains $c) { return $false }
    }
    return $true
}

function ConvertTo-OcrKey {
    # OCR confuses easily: 0/O, 1/I/l, 5/S, 8/B. Compare in a normalised space.
    param([string] $Text)
    if (-not $Text) { return '' }
    $t = ($Text -replace '\s', '').ToUpperInvariant()
    $t = $t -replace '0', 'O' -replace '1', 'I' -replace '5', 'S' -replace '8', 'B' -replace '|', 'I'
    return $t
}

function Invoke-Ocr {
    param([string] $Path)
    $ocrScript = Join-Path (Split-Path -Parent $ToolkitDir) 'scripts\win-ocr.ps1'
    if (-not (Test-Path $ocrScript)) { throw "win-ocr.ps1 not found: $ocrScript" }
    $raw = & powershell -NoProfile -ExecutionPolicy Bypass -File $ocrScript -Path $Path -Json 2>&1
    $code = $LASTEXITCODE
    if ($code -ne 0 -and $code -ne 2) { throw "ocr failed (exit $code): $raw" }
    return ((($raw | Out-String).Trim()) | ConvertFrom-Json)
}

function ConvertTo-Hashtable {
    # Parameters that arrive through -ArgsFile/-ArgsJson are PSCustomObjects, and
    # a [hashtable] parameter binding rejects them.
    param($Value)
    if ($null -eq $Value) { return @{} }
    if ($Value -is [hashtable]) { return $Value }
    if ($Value -is [System.Collections.IDictionary]) {
        $copy = @{}
        foreach ($k in $Value.Keys) { $copy[$k] = $Value[$k] }
        return $copy
    }
    $hash = @{}
    if ($Value -is [System.Management.Automation.PSCustomObject]) {
        foreach ($prop in $Value.PSObject.Properties) { $hash[$prop.Name] = $prop.Value }
    }
    return $hash
}

function Assert-Image {
    <#  Declarative checks over a rendered image. Returns { checks, failed, stats }.
        Shared by `assert` and by `transaction` (which rolls back when checks fail). #>
    param([string] $Path, $C)

    $C = ConvertTo-Hashtable $C

    $stats = Invoke-Analyze @($Path)
    # analyze.py reports failures as {"error":...} with exit 0, so the exit-code
    # guard below never fires; without this every metric check reads $null and
    # "not blank" passes on an image nothing measured.
    if ($stats.error) { throw "analyze failed: $($stats.error)" }
    $checks = New-Object System.Collections.ArrayList
    function Add-Check([string] $name, $expected, $actual, [bool] $pass) {
        [void] $checks.Add([pscustomobject]@{ check = $name; expected = $expected; actual = $actual; pass = $pass })
    }

    if ($C.ContainsKey('minLum')) { Add-Check 'mean_lum >= minLum' $C['minLum'] $stats.mean_lum ($stats.mean_lum -ge [double] $C['minLum']) }
    if ($C.ContainsKey('maxLum')) { Add-Check 'mean_lum <= maxLum' $C['maxLum'] $stats.mean_lum ($stats.mean_lum -le [double] $C['maxLum']) }
    if ($C.ContainsKey('minStd')) { Add-Check 'std_lum >= minStd' $C['minStd'] $stats.std_lum ($stats.std_lum -ge [double] $C['minStd']) }
    if ($C.ContainsKey('minSharpness')) { Add-Check 'sharpness >= minSharpness' $C['minSharpness'] $stats.sharpness ($stats.sharpness -ge [double] $C['minSharpness']) }
    if ($C.ContainsKey('maxShadowClip')) { Add-Check 'shadow clip <= maxShadowClip' $C['maxShadowClip'] $stats.clip_shadows_pct ($stats.clip_shadows_pct -le [double] $C['maxShadowClip']) }
    if ($C.ContainsKey('maxHighlightClip')) { Add-Check 'highlight clip <= maxHighlightClip' $C['maxHighlightClip'] $stats.clip_highlights_pct ($stats.clip_highlights_pct -le [double] $C['maxHighlightClip']) }
    if ($C.ContainsKey('notBlank')) { Add-Check 'not blank' $true (-not $stats.blank) (-not $stats.blank) }
    if ($C.ContainsKey('color')) {
        $want = ([string] $C['color']).ToUpper()
        $hit = @($stats.top_colors | Where-Object { $_.hex -eq $want })
        Add-Check 'color present' $want $(if ($hit.Count) { "yes (" + $hit[0].pct + "%)" } else { 'no' }) ($hit.Count -gt 0)
    }
    if ($C.ContainsKey('before')) {
        # A stale `before` path used to drop the only proof the edit happened,
        # leaving failed=0 and a PASS verdict on an unverified image.
        $before = [string] $C['before']
        if (-not (Test-Path -LiteralPath $before)) { throw "before image not found: $before" }
        $d = Invoke-Analyze @($before, $Path)
        if ($C.ContainsKey('minChangedPct')) { Add-Check 'changed_pct >= minChangedPct' $C['minChangedPct'] $d.changed_pct ($d.changed_pct -ge [double] $C['minChangedPct']) }
        if ($C.ContainsKey('maxChangedPct')) { Add-Check 'changed_pct <= maxChangedPct' $C['maxChangedPct'] $d.changed_pct ($d.changed_pct -le [double] $C['maxChangedPct']) }
    }
    if ($C.ContainsKey('text')) {
        $ocrScript = Join-Path (Split-Path -Parent $ToolkitDir) 'scripts\win-ocr.ps1'
        $raw = & powershell -NoProfile -ExecutionPolicy Bypass -File $ocrScript -Path $Path -Json 2>&1
        $found = $false
        if ($LASTEXITCODE -eq 0 -or $LASTEXITCODE -eq 2) {
            $o = (($raw | Out-String).Trim()) | ConvertFrom-Json
            $hay = (($o.lines | ForEach-Object { $_.text }) -join '') -replace '\s', ''
            $needle = ([string] $C['text']) -replace '\s', ''
            $found = $hay.ToLower().Contains($needle.ToLower())
        }
        Add-Check 'text present' $C['text'] $(if ($found) { 'yes' } else { 'no' }) $found
    }
    if ($C.ContainsKey('point') -and $C.ContainsKey('pixelColor')) {
        $xy = ([string] $C['point']) -split ','
        $script = Join-Path $ToolkitDir 'analyze.py'
        $raw = & $PythonPath $script --point $Path ([int] $xy[0]) ([int] $xy[1]) 2>&1
        $pt = (($raw | Out-String).Trim()) | ConvertFrom-Json
        $want = ([string] $C['pixelColor']).ToUpper()
        $tol = if ($C.ContainsKey('tolerance')) { [int] $C['tolerance'] } else { 24 }
        $pass = $false
        $delta = $null
        if ($pt.hex -and $want.Length -eq 6) {
            $dr = [Math]::Abs([Convert]::ToInt32($want.Substring(0, 2), 16) - [Convert]::ToInt32($pt.hex.Substring(0, 2), 16))
            $dg = [Math]::Abs([Convert]::ToInt32($want.Substring(2, 2), 16) - [Convert]::ToInt32($pt.hex.Substring(2, 2), 16))
            $db = [Math]::Abs([Convert]::ToInt32($want.Substring(4, 2), 16) - [Convert]::ToInt32($pt.hex.Substring(4, 2), 16))
            $delta = "$dr/$dg/$db"
            $pass = ($dr -le $tol -and $dg -le $tol -and $db -le $tol)
        }
        Add-Check "pixel at $($C['point']) +/-$tol" $want $(if ($pt.hex) { "$($pt.hex) (delta $delta)" } else { 'unreadable' }) $pass
    }

    return [pscustomobject]@{
        checks = $checks
        failed = @($checks | Where-Object { -not $_.pass }).Count
        stats  = $stats
    }
}

# ---- dispatch ---------------------------------------------------------------
# The dispatch is wrapped so `-Json` can serialise whatever it produced. Every
# branch still uses `return`; inside a scriptblock that returns from the block.
$DshOut = & {
switch ($Command) {
    'analyze' {
        $p = [string] $Params['path']
        if (-not $p) { throw "analyze needs -Params @{ path = '...png' }" }
        if (-not $Quiet) { Invoke-Analyze @($p) }
        return
    }
    'diff' {
        $a = [string] $Params['a']; $b = [string] $Params['b']
        if (-not $a -or -not $b) { throw "diff needs -Params @{ a='...'; b='...' }" }
        if (-not $Quiet) { Invoke-Analyze @($a, $b) }
        return
    }
    'convert' {
        # format conversion (e.g. PNG -> WebP) done outside Photoshop
        $src = [string] $Params['from']; $dst = [string] $Params['to']
        if (-not $src -or -not $dst) { throw "convert needs -Params @{ from='a.png'; to='b.webp' }" }
        $q = if ($Params.ContainsKey('quality')) { [int] $Params['quality'] } else { 85 }
        if (-not (Test-Path $PythonPath)) { throw "python not found: $PythonPath" }
        $script = Join-Path $ToolkitDir 'analyze.py'
        $out = & $PythonPath $script --convert $src $dst $q 2>&1
        if ($LASTEXITCODE -ne 0) { throw "convert failed: $out" }
        if (-not $Quiet) { ($out | Out-String) | ConvertFrom-Json }
        return
    }
    'look' {
        # preview the active document and measure it in one step
        $maxSize = if ($Params.ContainsKey('maxSize')) { [int] $Params['maxSize'] } else { 560 }
        $path = if ($Params.ContainsKey('path')) { [string] $Params['path'] } else { Join-Path (Join-Path $ToolkitDir 'out') ('look-' + (Get-Date -Format 'HHmmss') + '.png') }
        $prev = Invoke-PsJsxCommand 'preview' @{ path = $path; maxSize = $maxSize }
        if (-not $prev.ok) { if (-not $Quiet) { $prev }; return }
        $stats = Invoke-Analyze @($prev.data.path)
        if (-not $Quiet) {
            [pscustomobject]@{ ok = $true; cmd = 'look'; data = [pscustomobject]@{ preview = $prev.data; stats = $stats }; error = $null }
        }
        return
    }
    'ocr' {
        # text out of any image (dialog screenshots included) via Windows.Media.Ocr
        $p = [string] $Params['path']
        if (-not $p -or -not (Test-Path $p)) { throw "ocr needs -Params @{ path = '...png' }" }
        $ocrScript = Join-Path (Split-Path -Parent $ToolkitDir) 'scripts\win-ocr.ps1'
        if (-not (Test-Path $ocrScript)) { throw "win-ocr.ps1 not found: $ocrScript" }
        $raw = & powershell -NoProfile -ExecutionPolicy Bypass -File $ocrScript -Path $p -Json 2>&1
        $code = $LASTEXITCODE
        if ($code -ne 0 -and $code -ne 2) { throw "ocr failed (exit $code): $raw" }
        $o = (($raw | Out-String).Trim()) | ConvertFrom-Json
        $o | Add-Member -NotePropertyName text -NotePropertyValue (($o.lines | ForEach-Object { $_.text }) -join "`n") -Force
        if (-not $Quiet) { [pscustomobject]@{ ok = $true; cmd = 'ocr'; data = $o; error = $null } }
        return
    }
    'read' {
        # screenshot the app and read it back as text, in one step
        $path = if ($Params.ContainsKey('path')) { [string] $Params['path'] } else { Join-Path (Join-Path $ToolkitDir 'out') ('read-' + (Get-Date -Format 'HHmmss') + '.png') }
        $shot = Save-PhotoshopWindow -Path $path
        if (-not $shot.ok) {
            if (-not $Quiet) { [pscustomobject]@{ ok = $false; cmd = 'read'; data = $shot; error = $shot.error } }
            return
        }
        $ocrScript = Join-Path (Split-Path -Parent $ToolkitDir) 'scripts\win-ocr.ps1'
        $raw = & powershell -NoProfile -ExecutionPolicy Bypass -File $ocrScript -Path $path -Json 2>&1
        $code = $LASTEXITCODE
        $text = ''
        $lines = @()
        if ($code -eq 0 -or $code -eq 2) {
            $o = (($raw | Out-String).Trim()) | ConvertFrom-Json
            $lines = @($o.lines | ForEach-Object { $_.text })
            $text = ($lines -join "`n")
        }
        else { $text = "(ocr failed: $raw)" }
        if (-not $Quiet) {
            [pscustomobject]@{ ok = $true; cmd = 'read'; error = $null; data = [pscustomobject]@{
                path = $path; title = $shot.title; lineCount = $lines.Count; text = $text
            } }
        }
        return
    }
    'assert' {
        # declarative checks over a rendered image (or a before/after pair)
        $p = [string] $Params['path']
        if (-not $p -or -not (Test-Path $p)) { throw "assert needs -Params @{ path = '...png' }" }
        $r = Assert-Image -Path $p -C $Params
        if (-not $Quiet) {
            [pscustomobject]@{ ok = ($r.failed -eq 0); cmd = 'assert'; error = $(if ($r.failed) { "$($r.failed) check(s) failed" } else { $null }); data = [pscustomobject]@{
                path = $p; checks = $r.checks; failed = $r.failed; stats = $r.stats
            } }
        }
        return
    }
    'colorselect' {
        # select by colour: mask is computed in python, turned into a selection in PS
        $hex = [string] $Params['hex']
        if (-not $hex) { throw "colorselect needs -Params @{ hex = 'RRGGBB' }" }
        $tol = if ($Params.ContainsKey('tolerance')) { [int] $Params['tolerance'] } else { 32 }
        $flat = Join-Path $env:TEMP ('dsh-flat-' + [guid]::NewGuid().ToString('N') + '.png')
        $mask = Join-Path $env:TEMP ('dsh-mask-' + [guid]::NewGuid().ToString('N') + '.png')
        try {
            $e = Invoke-PsJsxCommand 'export' @{ path = $flat; format = 'png' }
            if (-not $e.ok) { throw "export: $($e.error)" }
            if (-not (Test-Path $PythonPath)) { throw "python not found: $PythonPath" }
            $py = & $PythonPath (Join-Path $ToolkitDir 'analyze.py') --mask $flat $mask $hex $tol 2>&1
            if ($LASTEXITCODE -ne 0) { throw "mask: $py" }
            $info = (($py | Out-String).Trim()) | ConvertFrom-Json
            $m = Invoke-PsJsxCommand 'colormask' @{ path = $mask }
            if (-not $m.ok) { throw "colormask: $($m.error)" }
            # the selection-from-transparency `set` only runs inside the UXP modal context
            $setDesc = @(@{
                    _obj      = "set"
                    _target   = @(@{ _ref = "channel"; _property = "selection" })
                    to        = @{ _ref = "channel"; _enum = "channel"; _value = "transparencyEnum" }
                    _options  = @{ makeVisible = $false }
                })
            $bp = Invoke-PsUxpBatchPlay -Descriptors $setDesc
            if ($null -eq $bp -or -not $bp.ok) {
                throw ("selection-from-transparency failed (needs the UXP panel): " + $(if ($bp) { $bp.error } else { 'bridge unreachable' }))
            }
            $b = Invoke-PsJsxCommand 'eval' @{ jsx = 'var out=null; try { var s=app.activeDocument.selection.bounds; out=[s[0].as("px"),s[1].as("px"),s[2].as("px"),s[3].as("px")]; } catch(e) { out=null; } return out ? out.join(",") : "none";' }
            $null = Invoke-PsJsxCommand 'removelayer' @{ name = $m.data.tempLayer }
            $bounds = $null
            if ($b.ok -and $b.data.result -ne 'none') { $bounds = $b.data.result }
            if (-not $Quiet) {
                [pscustomobject]@{ ok = $true; cmd = 'colorselect'; error = $null; data = [pscustomobject]@{
                    hex = $hex; tolerance = $tol; matchedPct = $info.matched_pct; bounds = $bounds
                } }
            }
        }
        finally {
            Remove-Item $flat, $mask -ErrorAction SilentlyContinue
        }
        return
    }
    'adjust' {
        # Adjustment-layer *values* must travel inside the make descriptor, and
        # ExtendScript cannot build that descriptor (the class id for
        # "brightnessEvent" comes out garbled). UXP batchPlay accepts it, so
        # route through the panel whenever values are given.
        $hasValues = $false
        foreach ($k in @('brightness', 'contrast', 'hue', 'saturation', 'lightness', 'colorize')) {
            if ($Params.ContainsKey($k) -and $null -ne $Params[$k]) { $hasValues = $true }
        }
        if ($hasValues -and -not $NoUxp) {
            $kind = if ($Params.ContainsKey('kind')) { [string] $Params['kind'] } else { 'brightnessEvent' }
            $typeName = $kind
            if ($kind -eq 'hueSaturationEvent') { $typeName = 'hueSaturation' }
            $type = @{ _obj = $typeName }
            if ($kind -eq 'hueSaturationEvent') {
                # modern shape: values live in an `adjustment` list, and without
                # presetKindCustom Photoshop silently drops them and resets to default
                $hue = if ($Params.ContainsKey('hue') -and $null -ne $Params['hue']) { [int] $Params['hue'] } else { 0 }
                $sat = if ($Params.ContainsKey('saturation') -and $null -ne $Params['saturation']) { [int] $Params['saturation'] } else { 0 }
                $lig = if ($Params.ContainsKey('lightness') -and $null -ne $Params['lightness']) { [int] $Params['lightness'] } else { 0 }
                $col = [bool] ($Params.ContainsKey('colorize') -and $Params['colorize'])
                $type.presetKind = @{ _enum = 'presetKindType'; _value = 'presetKindCustom' }
                $type.colorize = $col
                $type.adjustment = @(@{
                        _obj       = 'hueSaturationAdjustment'
                        hue        = $hue
                        saturation = $sat
                        lightness  = $lig
                    })
            }
            else {
                foreach ($k in @('brightness', 'contrast')) {
                    if ($Params.ContainsKey($k) -and $null -ne $Params[$k]) { $type[$k] = [int] $Params[$k] }
                }
            }
            $desc = @(@{
                    _obj  = "make"
                    new   = @{ _class = "adjustmentLayer" }
                    using = @{ _obj = "adjustmentLayer"; type = $type }
                })
            $bp = Invoke-PsUxpBatchPlay -Descriptors $desc
            if ($null -ne $bp) {
                $err = $null
                # The relay answers HTTP 200 with {ok:false} when the panel times
                # out, so "got a reply" is not "the command ran".
                if ($bp.ok -eq $false) { $err = [string] $bp.error }
                elseif ($bp.data -and $bp.data.Count -gt 0 -and $bp.data[0]._obj -eq 'error') { $err = $bp.data[0].message }
                if (-not $Quiet) {
                    [pscustomobject]@{ ok = (-not $err); cmd = 'adjust'; error = $err; data = [pscustomobject]@{
                        kind = $kind; values = ($type | ConvertTo-Json -Compress); via = 'uxp'
                    } }
                }
                return
            }
        }
        # no values (or panel unavailable): the ExtendScript path still creates it
        $obj = Invoke-PsJsxCommand 'adjust' $Params
        if (-not $Quiet) {
            if (-not $obj.ok) { Write-Note ("[adjust] {0}" -f $obj.error) }
            $obj
        }
        return
    }
    'ai' {
        # on-device models that do NOT need an Adobe sign-in (verified with the
        # account signed out): subject selection, background removal, content-aware fill
        $op = if ($Params.ContainsKey('op')) { [string] $Params['op'] } else { 'subject' }
        if ($op -eq 'subject' -or $op -eq 'removebg') {
            $jsx = Invoke-PsJsxCommand 'aiop' @{ op = $op }
            if (-not $Quiet) {
                if (-not $jsx.ok) { Write-Note ("[ai] {0}" -f $jsx.error) }
                $jsx
            }
            return
        }
        $desc = switch ($op) {
            'contentfill' {
                @(@{
                        _obj    = 'fill'
                        using   = @{ _enum = 'fillContents'; _value = 'contentAware' }
                        opacity = @{ _unit = 'percentUnit'; _value = 100 }
                        mode    = @{ _enum = 'blendMode'; _value = 'normal' }
                    })
            }
            default { throw "unknown ai op: $op (subject|removebg|contentfill)" }
        }
        $r = Invoke-PsUxpBatchPlay -Descriptors $desc
        if ($null -eq $r) { throw "ai $op failed: bridge unreachable" }
        $err = $null
        if ($r.ok -eq $false) { $err = [string] $r.error }
        elseif ($r.data -and $r.data.Count -gt 0 -and $r.data[0]._obj -eq 'error') { $err = $r.data[0].message }
        $bounds = $null
        if (-not $err) {
            $b = Invoke-PsJsxCommand 'eval' @{ jsx = 'var s=null; try { var b=app.activeDocument.selection.bounds; s=[b[0].as("px"),b[1].as("px"),b[2].as("px"),b[3].as("px")].join(","); } catch(e){} return s ? s : "none";' }
            if ($b.ok -and $b.data.result -ne 'none') { $bounds = $b.data.result }
        }
        if (-not $Quiet) {
            [pscustomobject]@{ ok = (-not $err); cmd = 'ai'; error = $err; data = [pscustomobject]@{
                    op = $op; selection = $bounds; via = 'uxp'
                } }
        }
        return
    }
    'dismiss' {
        # press Return on any modal alert so COM becomes usable again
        $d = Dismiss-PhotoshopDialogs
        if (-not $Quiet) {
            [pscustomobject]@{ ok = ($d.dialogs -eq 0); cmd = 'dismiss'; error = $null; data = $d }
        }
        return
    }
    'recipe' {
        # Named, parameterised command sequences. ${var} placeholders in the JSON
        # are substituted before parsing, so a recipe is just data on disk.
        $name = if ($Params.ContainsKey('name')) { [string] $Params['name'] } else { '' }
        if (-not $name) { throw "recipe needs -Params @{ name = 'cover' }" }
        $dir = Join-Path $ToolkitDir 'recipes'
        $file = Join-Path $dir ($name + '.json')
        if (-not (Test-Path $file)) {
            $avail = (Get-ChildItem $dir -Filter *.json -ErrorAction SilentlyContinue |
                ForEach-Object { $_.BaseName }) -join ', '
            throw "recipe not found: $name (available: $avail)"
        }
        $template = Get-Content -LiteralPath $file -Raw -Encoding UTF8
        $baseDoc = $template | ConvertFrom-Json
        $baseVars = @{}
        if ($baseDoc.PSObject.Properties.Name -contains 'defaults' -and $baseDoc.defaults) {
            foreach ($p in $baseDoc.defaults.PSObject.Properties) { $baseVars[$p.Name] = [string] $p.Value }
        }
        if ($Params.ContainsKey('vars') -and $Params['vars']) {
            $given = ConvertTo-Hashtable $Params['vars']
            foreach ($k in $given.Keys) { $baseVars[$k] = [string] $given[$k] }
        }

        function Expand-RecipeText([string] $text, $vars) {
            foreach ($k in $vars.Keys) {
                # placeholders live inside JSON strings, so backslashes and quotes
                # in the value must be escaped before they touch the document text
                $safe = ([string] $vars[$k]).Replace('\', '\\').Replace('"', '\"')
                $text = $text.Replace('${' + $k + '}', $safe)
            }
            return $text
        }

        # `variants` runs the same recipe once per var set (A/B comparison);
        # `retries` re-runs it after a failed guard, restoring in between.
        $variants = @($null)
        if ($baseDoc.PSObject.Properties.Name -contains 'variants' -and $baseDoc.variants) {
            $variants = @($baseDoc.variants)
        }
        $retries = if ($baseDoc.PSObject.Properties.Name -contains 'retries') { [int] $baseDoc.retries } else { 0 }

        $runs = New-Object System.Collections.ArrayList
        foreach ($variant in $variants) {
            $vars = @{}
            foreach ($k in $baseVars.Keys) { $vars[$k] = $baseVars[$k] }
            if ($variant) {
                $vv = ConvertTo-Hashtable $variant
                foreach ($k in $vv.Keys) { $vars[$k] = [string] $vv[$k] }
            }
            # a variant value may itself contain a placeholder (out uses outDir),
            # so resolve inside the values before touching the template
            for ($pass = 0; $pass -lt 3; $pass++) {
                $changed = $false
                foreach ($k in @($vars.Keys)) {
                    $v = [string] $vars[$k]
                    foreach ($k2 in @($vars.Keys)) {
                        if ($k2 -eq $k) { continue }
                        $token = '${' + $k2 + '}'
                        if ($v.Contains($token)) { $v = $v.Replace($token, [string] $vars[$k2]); $changed = $true }
                    }
                    if ($v -ne [string] $vars[$k]) { $vars[$k] = $v }
                }
                if (-not $changed) { break }
            }
            # recipes ship a relative out dir ("out") so a plain clone works; make
            # it absolute against the toolkit so Photoshop writes where expected
            if ($vars.ContainsKey('outDir') -and $vars['outDir'] -and
                -not [IO.Path]::IsPathRooted([string] $vars['outDir'])) {
                $vars['outDir'] = [IO.Path]::GetFullPath((Join-Path $ToolkitDir ([string] $vars['outDir'])))
            }
            $attempt = 0
            $lastRec = $null
            while ($true) {
                $attempt++
                $doc = (Expand-RecipeText $template $vars) | ConvertFrom-Json
                $ops = @($doc.steps)
                if ($ops.Count -eq 0) { throw "recipe has no steps: $name" }
                $guard = ($doc.PSObject.Properties.Name -contains 'assert') -and $doc.assert
                $rec = [ordered]@{
                    recipe = $name; vars = $vars; attempt = $attempt; steps = $ops.Count
                    failed = 0; exported = $null; checked = $false; checks = @()
                    rolledBack = $false; restoreMode = $null; baseline = $null; error = $null
                }
                $snapPath = $null
                $restoreArgs = $null
                $hadDoc = $false
                # A recipe that creates its own document has nothing to snapshot;
                # failure then closes what it created instead of restoring history.
                $createsDoc = @($ops | Where-Object { $_.cmd -eq 'new' }).Count -gt 0
                if ($guard -and -not $createsDoc) {
                    try {
                        $probeDoc = Invoke-PsJsxCommand 'eval' @{ jsx = 'return app.documents.length;' }
                        $hadDoc = ($probeDoc.ok -and [int] $probeDoc.data.result -gt 0)
                    } catch { $hadDoc = $false }
                    if ($hadDoc) {
                        $snapPath = Join-Path $env:TEMP ('dsh-recipe-' + [guid]::NewGuid().ToString('N') + '.psd')
                        $s = Invoke-PsJsxCommand 'snapshot' @{ path = $snapPath }
                        if (-not $s.ok) { throw "recipe snapshot: $($s.error)" }
                        $restoreArgs = @{ path = $snapPath }
                        if ($null -ne $s.data.historyIndex) { $restoreArgs.historyIndex = $s.data.historyIndex }
                        if ($s.data.historyName) { $restoreArgs.historyName = $s.data.historyName }
                        if ($s.data.document) { $restoreArgs.document = $s.data.document }
                    }
                }

                try {
                    $b = Invoke-PsJsxCommand 'batch' @{ ops = $ops }
                    if (-not $b.ok) { throw "recipe batch: $($b.error)" }
                    $rec.failed = $b.data.failed

                    if ($guard) {
                        $probe = Join-Path $env:TEMP ('dsh-recipe-' + [guid]::NewGuid().ToString('N') + '.png')
                        try {
                            $pv = Invoke-PsJsxCommand 'preview' @{ path = $probe; maxSize = 640 }
                            if (-not $pv.ok) { throw "recipe preview: $($pv.error)" }
                            $a = Assert-Image -Path $probe -C (ConvertTo-Hashtable $doc.assert)
                            $rec.checked = $true
                            $rec.checks = $a.checks
                            if ($a.failed -gt 0) {
                                if ($createsDoc -or -not $hadDoc) {
                                    $cl = Invoke-PsJsxCommand 'close' @{ save = $false }
                                    $rec.rolledBack = [bool] $cl.ok
                                    $rec.restoreMode = "closed-created-doc"
                                }
                                else {
                                    $rs = Invoke-PsJsxCommand 'restore' $restoreArgs
                                    $rec.rolledBack = [bool] $rs.ok
                                    if ($rs.ok -and $rs.data) { $rec.restoreMode = $rs.data.mode }
                                }
                                $rec.error = "$($a.failed) recipe check(s) failed -> rolled back"
                            }
                        }
                        finally { Remove-Item $probe -ErrorAction SilentlyContinue }
                    }

                    if (-not $rec.error -and ($doc.PSObject.Properties.Name -contains 'export') -and $doc.export -and $doc.export.path) {
                        $fmt = if ($doc.export.format) { [string] $doc.export.format } else { 'png' }
                        $ex = Invoke-PsJsxCommand 'export' @{ path = [string] $doc.export.path; format = $fmt }
                        if ($ex.ok) { $rec.exported = $ex.data }
                    }
                    if (-not $rec.error -and ($doc.PSObject.Properties.Name -contains 'baseline') -and $doc.baseline) {
                        $rec.baseline = [string] $doc.baseline
                    }
                }
                finally {
                    if ($snapPath) { Remove-Item $snapPath -ErrorAction SilentlyContinue }
                }

                $lastRec = $rec
                if (-not $rec.error -or $attempt -gt $retries) { break }
            }
            [void] $runs.Add($lastRec)
        }

        $failedRuns = @($runs | Where-Object { $_.error }).Count
        $allOk = ($failedRuns -eq 0)
        $first = $runs[0]
        $data = [ordered]@{
            recipe = $name
            variants = $runs.Count
            retries = $retries
            baseline = $(if ($allOk -and $runs.Count -eq 1) { $first.baseline } else { $null })
            exported = $(if ($runs.Count -eq 1) { $first.exported } else { $null })
            runs = @($runs)
        }
        if (-not $Quiet) {
            [pscustomobject]@{
                ok = $allOk; cmd = 'recipe'
                error = $(if ($allOk) { $null } else { "$failedRuns variant(s) failed" })
                data = [pscustomobject] $data
            }
        }
        return
    }
    'transaction' {
        # snapshot -> ops -> preview -> assert; roll back automatically on failure
        $ops = @($Params['ops'])
        if ($ops.Count -eq 0) { throw "transaction needs -Params @{ ops = @(...) }" }
        $maxSize = if ($Params.ContainsKey('maxSize')) { [int] $Params['maxSize'] } else { 640 }
        $previewPath = if ($Params.ContainsKey('path')) { [string] $Params['path'] } else { Join-Path (Join-Path $ToolkitDir 'out') ('txn-' + (Get-Date -Format 'HHmmss') + '.png') }
        $snapPath = Join-Path $env:TEMP ('dsh-txn-' + [guid]::NewGuid().ToString('N') + '.psd')
        $cond = if ($Params.ContainsKey('assert')) { $Params['assert'] } else { @{} }
        $rec = [ordered]@{
            applied = $false; rolledBack = $false; preview = $previewPath
            failed = 0; checks = @(); error = $null; restoreMode = $null; document = $null
        }
        $restoreArgs = @{ path = $snapPath }
        try {
            $s = Invoke-PsJsxCommand 'snapshot' @{ path = $snapPath }
            if (-not $s.ok) { throw "snapshot: $($s.error)" }
            # carry the history pointer so the rollback can jump back instead of
            # reopening the PSD (which used to leave a dsh-txn-<guid> document)
            if ($s.data) {
                if ($null -ne $s.data.historyIndex) { $restoreArgs.historyIndex = $s.data.historyIndex }
                if ($s.data.historyName) { $restoreArgs.historyName = $s.data.historyName }
                if ($s.data.document) { $restoreArgs.document = $s.data.document }
                $rec.document = $s.data.document
            }
            $b = Invoke-PsJsxCommand 'batch' @{ ops = $ops }
            if (-not $b.ok) { throw "batch: $($b.error)" }
            $rec.applied = $true
            $pv = Invoke-PsJsxCommand 'preview' @{ path = $previewPath; maxSize = $maxSize }
            if (-not $pv.ok) { throw "preview: $($pv.error)" }
            $a = Assert-Image -Path $previewPath -C $cond
            $rec.checks = $a.checks
            $rec.failed = $a.failed
            if ($a.failed -gt 0) {
                $rs = Invoke-PsJsxCommand 'restore' $restoreArgs
                $rec.rolledBack = [bool] $rs.ok
                if ($rs.ok -and $rs.data) { $rec.restoreMode = $rs.data.mode }
                $rec.error = "$($a.failed) check(s) failed -> rolled back"
            }
        }
        catch {
            $rec.error = $_.Exception.Message
            try {
                $rs = Invoke-PsJsxCommand 'restore' $restoreArgs
                $rec.rolledBack = [bool] $rs.ok
                if ($rs.ok -and $rs.data) { $rec.restoreMode = $rs.data.mode }
            } catch {}
        }
        finally { Remove-Item $snapPath -ErrorAction SilentlyContinue }
        if (-not $Quiet) {
            [pscustomobject]@{ ok = ($rec.failed -eq 0 -and -not $rec.error); cmd = 'transaction'; error = $rec.error; data = [pscustomobject] $rec }
        }
        return
    }
    'asset' {
        # procedural image (gradient/rings/grid/noise) placed as a smart object
        $kind = if ($Params.ContainsKey('kind')) { [string] $Params['kind'] } else { 'gradient' }
        $w = if ($Params.ContainsKey('width')) { [int] $Params['width'] } else { 800 }
        $h = if ($Params.ContainsKey('height')) { [int] $Params['height'] } else { 600 }
        $a = if ($Params.ContainsKey('colorA')) { [string] $Params['colorA'] } else { '1B2A3A' }
        $b = if ($Params.ContainsKey('colorB')) { [string] $Params['colorB'] } else { '3D7DFF' }
        $file = if ($Params.ContainsKey('path')) { [string] $Params['path'] } else { Join-Path (Join-Path $ToolkitDir 'out') ('asset-' + $kind + '-' + (Get-Date -Format 'HHmmss') + '.png') }
        $py = & $PythonPath (Join-Path $ToolkitDir 'analyze.py') --gen $file $kind $w $h $a $b 2>&1
        if ($LASTEXITCODE -ne 0) { throw "generate failed: $py" }
        $info = (($py | Out-String).Trim()) | ConvertFrom-Json
        $placed = $null
        if (-not ($Params.ContainsKey('noPlace') -and $Params['noPlace'])) {
            $p = Invoke-PsJsxCommand 'place' @{ path = $file }
            if (-not $p.ok) { throw "place: $($p.error)" }
            $placed = $p.data
        }
        if (-not $Quiet) {
            [pscustomobject]@{ ok = $true; cmd = 'asset'; error = $null; data = [pscustomobject]@{
                file = $info.asset; kind = $kind; size = "$w x $h"; placed = $placed
            } }
        }
        return
    }
    'textfrom' {
        # read text off an image and rebuild it as an editable, colour-matched layer
        $img = if ($Params.ContainsKey('path')) { [string] $Params['path'] } else { $null }
        $temp = $false
        if (-not $img) {
            $img = Join-Path $env:TEMP ('dsh-tf-' + [guid]::NewGuid().ToString('N') + '.png')
            $e = Invoke-PsJsxCommand 'export' @{ path = $img; format = 'png' }
            if (-not $e.ok) { throw "export: $($e.error)" }
            $temp = $true
        }
        try {
            $ocr = Invoke-Ocr $img
            if ($ocr.count -lt 1) { throw "no text found in $img" }
            $want = if ($Params.ContainsKey('text')) { [string] $Params['text'] } else { $null }
            $line = $null
            if ($want) {
                $wantKey = ConvertTo-OcrKey $want
                foreach ($l in $ocr.lines) {
                    if ((ConvertTo-OcrKey $l.text).Contains($wantKey)) { $line = $l; break }
                }
            }
            else { $line = $ocr.lines[0] }
            if (-not $line) { throw "text not found: $want" }

            $x1 = [int] (($line.words | Measure-Object -Property x -Minimum).Minimum)
            $y1 = [int] (($line.words | Measure-Object -Property y -Minimum).Minimum)
            $x2 = [int] (($line.words | ForEach-Object { $_.x + $_.w } | Measure-Object -Maximum).Maximum)
            $y2 = [int] (($line.words | ForEach-Object { $_.y + $_.h } | Measure-Object -Maximum).Maximum)

            $inkRaw = & $PythonPath (Join-Path $ToolkitDir 'analyze.py') --ink $img $x1 $y1 $x2 $y2 2>&1
            $ink = (($inkRaw | Out-String).Trim()) | ConvertFrom-Json
            $targetH = [Math]::Max(6, $y2 - $y1)
            $targetW = [Math]::Max(6, $x2 - $x1)

            # first guess from em~box height, then close the loop by rendering,
            # re-OCR-ing and correcting size/position a couple of times
            $size = [Math]::Round($targetH / 0.97, 0)
            $px = $x1; $py = $y2
            $layerName = if ($Params.ContainsKey('name')) { [string] $Params['name'] } else { 'FromImage' }
            $iterations = @()
            $prevLayer = $null
            for ($iter = 0; $iter -lt 3; $iter++) {
                if ($prevLayer) { $null = Invoke-PsJsxCommand 'removelayer' @{ name = $prevLayer } }
                $t = Invoke-PsJsxCommand 'text' @{
                    contents = $line.text; size = $size; x = $px; y = $py
                    hex = $ink.ink_hex; name = $layerName
                }
                if (-not $t.ok) { throw "text: $($t.error)" }
                $prevLayer = $t.data.layer

                $probe = Join-Path $env:TEMP ('dsh-tfp-' + [guid]::NewGuid().ToString('N') + '.png')
                try {
                    $e2 = Invoke-PsJsxCommand 'export' @{ path = $probe; format = 'png' }
                    if (-not $e2.ok) { break }
                    $o2 = Invoke-Ocr $probe
                    $match = $null
                    foreach ($l in $o2.lines) { if ($l.text -replace '\s', '' -like ('*' + ($line.text -replace '\s', '') + '*')) { $match = $l; break } }
                    if (-not $match) { $iterations += "iter $iter : lost after render"; break }
                    $mx1 = ($match.words | Measure-Object -Property x -Minimum).Minimum
                    $my1 = ($match.words | Measure-Object -Property y -Minimum).Minimum
                    $my2 = ($match.words | ForEach-Object { $_.y + $_.h } | Measure-Object -Maximum).Maximum
                    $mh = [Math]::Max(1, $my2 - $my1)
                    $ratio = $targetH / $mh
                    $iterations += ("iter $iter : size=$size h=$([int]$mh) ratio=$([math]::Round($ratio,3))")
                    $px = $px + ($x1 - [int]$mx1)
                    $py = $py + ($y2 - [int]$my2)
                    if ([Math]::Abs($ratio - 1) -lt 0.06) { break }
                    $size = [Math]::Max(4, [Math]::Round($size * $ratio, 0))
                }
                finally { Remove-Item $probe -ErrorAction SilentlyContinue }
            }

            if (-not $Quiet) {
                [pscustomobject]@{ ok = $true; cmd = 'textfrom'; error = $null; data = [pscustomobject]@{
                    source = $img; text = $line.text; ink = $ink.ink_hex; background = $ink.background_hex
                    size = $size; position = @($px, $py); box = @($x1, $y1, $x2, $y2)
                    layer = $prevLayer; fit = $iterations
                } }
            }
        }
        finally { if ($temp) { Remove-Item $img -ErrorAction SilentlyContinue } }
        return
    }
    'sample' {
        # exact colour at a pixel, or mean colour of a rectangle
        $p = [string] $Params['path']
        if (-not $p -or -not (Test-Path $p)) { throw "sample needs -Params @{ path = '...png'; x=..; y=.. }" }
        $script = Join-Path $ToolkitDir 'analyze.py'
        if ($Params.ContainsKey('x') -and $Params.ContainsKey('y')) {
            $out = & $PythonPath $script --point $p ([int] $Params['x']) ([int] $Params['y']) 2>&1
        }
        elseif ($Params.ContainsKey('x1')) {
            $out = & $PythonPath $script --region $p ([int] $Params['x1']) ([int] $Params['y1']) ([int] $Params['x2']) ([int] $Params['y2']) 2>&1
        }
        else { throw "sample needs x,y or x1,y1,x2,y2" }
        if (-not $Quiet) { [pscustomobject]@{ ok = $true; cmd = 'sample'; data = ((($out | Out-String).Trim()) | ConvertFrom-Json); error = $null } }
        return
    }
    'batchfiles' {
        # open -> ops -> export -> close, over many files
        $files = @()
        if ($Params.ContainsKey('files')) { $files = @($Params['files']) }
        elseif ($Params.ContainsKey('dir') -and $Params.ContainsKey('pattern')) {
            $files = @(Get-ChildItem -Path (Join-Path ([string] $Params['dir']) ([string] $Params['pattern'])) -File -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName)
        }
        if ($files.Count -eq 0) { throw "batchfiles needs -Params @{ files=[...] } or @{ dir=..; pattern='*.psd' }" }
        $ops = if ($Params.ContainsKey('ops')) { @($Params['ops']) } else { @() }
        $fmt = if ($Params.ContainsKey('format')) { [string] $Params['format'] } else { 'png' }
        $outDir = if ($Params.ContainsKey('outDir')) { [string] $Params['outDir'] } else { Join-Path (Join-Path $ToolkitDir 'out') 'batch' }
        New-Item -ItemType Directory -Force -Path $outDir | Out-Null

        $run = {
            param($cmd, $args2)
            $fast = $null
            if (-not $NoSession) { $fast = Invoke-PsSession -Cmd $cmd -P $args2 }
            if ($null -ne $fast) { return $fast }
            return (Invoke-PsJsxCommand $cmd $args2)
        }

        $results = New-Object System.Collections.ArrayList
        foreach ($f in $files) {
            $rec = [ordered]@{ file = [IO.Path]::GetFileName($f); ok = $false; out = $null; error = $null }
            try {
                $o = & $run 'open' @{ path = $f }
                if (-not $o.ok) { throw $o.error }
                if ($ops.Count -gt 0) {
                    $b = & $run 'batch' @{ ops = $ops }
                    if (-not $b.ok -or $b.data.failed -gt 0) { throw ("batch: " + $b.error) }
                }
                $base = [IO.Path]::GetFileNameWithoutExtension($f)
                $dest = Join-Path $outDir ($base + '.' + $fmt)
                $e = & $run 'export' @{ path = $dest; format = $fmt }
                if (-not $e.ok) { throw $e.error }
                $rec.out = $e.data.path
                $null = & $run 'close' @{}
                $rec.ok = $true
            }
            catch {
                $rec.error = $_.Exception.Message
                try { $null = & $run 'close' @{} } catch {}
            }
            [void] $results.Add([pscustomobject] $rec)
        }
        $failed = @($results | Where-Object { -not $_.ok }).Count
        if (-not $Quiet) {
            [pscustomobject]@{ ok = ($failed -eq 0); cmd = 'batchfiles'; error = $(if ($failed) { "$failed file(s) failed" } else { $null }); data = [pscustomobject]@{
                total = $results.Count; failed = $failed; outDir = $outDir; results = $results
            } }
        }
        return
    }
    'shot' {
        # whole-window screenshot: shows dialogs and panels the canvas preview hides
        $path = if ($Params.ContainsKey('path')) { [string] $Params['path'] } else { Join-Path (Join-Path $ToolkitDir 'out') ('shot-' + (Get-Date -Format 'HHmmss') + '.png') }
        $r = Save-PhotoshopWindow -Path $path
        if (-not $Quiet) { [pscustomobject]@{ ok = [bool] $r.ok; cmd = 'shot'; data = $r; error = $(if ($r.ok) { $null } else { $r.error }) } }
        return
    }
    'diag' {
        # which channel is usable right now, and is something modal on screen
        $com = @{ responsive = $false; error = $null }
        $psObj = $null
        try {
            $psObj = New-Object -ComObject Photoshop.Application
            $null = $psObj.DoJavaScript('1+1')
            $com.responsive = $true
        }
        catch { $com.error = $_.Exception.Message }
        finally { if ($psObj) { try { [System.Runtime.InteropServices.Marshal]::ReleaseComObject($psObj) | Out-Null } catch {} } }

        $uxp = @{ panel = $false; error = $null; queue = 0 }
        try {
            $h = Invoke-RestMethod "$BridgeUrl/health" -TimeoutSec 3
            $uxp.panel = [bool] $h.panel
            $uxp.queue = [int] $h.queue
        }
        catch { $uxp.error = $_.Exception.Message }

        $proc = Get-Process Photoshop -ErrorAction SilentlyContinue | Select-Object -First 1
        $switchMode = $null
        try { $switchMode = (Invoke-RestMethod 'http://127.0.0.1:8713/state' -TimeoutSec 3).mode } catch { $switchMode = $null }
        $data = [pscustomobject]@{
            photoshop = [bool] $proc
            title     = if ($proc) { $proc.MainWindowTitle } else { $null }
            com       = [pscustomobject] $com
            uxp       = [pscustomobject] $uxp
            windows   = @(Get-PsWindowTitles)
            mode      = $switchMode
        }
        if (-not $Quiet) { [pscustomobject]@{ ok = $true; cmd = 'diag'; data = $data; error = $null } }
        return
    }
    default {
        # 1) UXP panel: persistent JS context. Reads only by default - see the
        #    $UxpReadCommands note above for why writes stay on COM.
        if (-not $NoUxp) {
            $tryUxp = ($UxpReadCommands -contains $Command) -or $UseUxp
            if (-not $tryUxp -and $Command -eq 'batch' -and $UseUxp) {
                $tryUxp = Test-UxpBatch $Params
            }
            if ($tryUxp) {
                $fast = Invoke-PsUxpCommand -Name $Command -P $Params
                if ($null -ne $fast) {
                    if (-not $Quiet) {
                        if (-not $fast.ok) { Write-Note ("[{0}] {1}" -f $Command, $fast.error) }
                        $fast
                    }
                    return
                }
            }
        }

        # 2) resident session: saves the COM re-attach
        if (-not $NoSession) {
            $fast = Invoke-PsSession -Cmd $Command -P $Params
            if ($null -ne $fast) {
                if (-not $Quiet) {
                    if (-not $fast.ok) { Write-Note ("[{0}] {1}" -f $Command, $fast.error) }
                    $fast
                }
                return
            }
        }
        $obj = Invoke-PsJsxCommand $Command $Params
        if (-not $Quiet) {
            if (-not $obj.ok) { Write-Note ("[{0}] {1}" -f $Command, $obj.error) }
            $obj
        }
    }
}
}
if ($Json) {
    $DshOut | ConvertTo-Json -Depth 14 -Compress
} else {
    $DshOut
}
