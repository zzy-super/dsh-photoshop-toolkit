# win-ocr.ps1 - OCR a PNG/JPG with the OS engine (Windows.Media.Ocr). No model.
#
# Layer L1 of the eye: screenshot -> text, deterministic, ~150 ms, offline.
# Must run under Windows PowerShell 5.1 (powershell.exe): PowerShell 7 dropped
# the WinRT projection, so [Windows.Media.Ocr.*] fails to load there.
#
# Usage:
#   powershell -ExecutionPolicy Bypass -File scripts\win-ocr.ps1 -Path shot.png
#   ... -Path shot.png -Json           # emit {file,width,height,lines:[{text,words:[{text,x,y,w,h}]}]}
#   ... -Path shot.png -Json -JsonOut out.json
#
# Exit codes: 0 ok, 2 no text found, 3 engine unavailable, 4 file unreadable.

param(
    [Parameter(Mandatory = $true)][string]$Path,
    [switch]$Json,
    [string]$JsonOut,
    [string]$Language = ''
)

$ErrorActionPreference = 'Stop'

if ($PSVersionTable.PSEdition -eq 'Core') {
    Write-Error 'run this under powershell.exe (5.1); PS7 has no WinRT projection'
    exit 3
}
if (-not (Test-Path -LiteralPath $Path)) {
    Write-Error "no such file: $Path"
    exit 4
}

Add-Type -AssemblyName System.Runtime.WindowsRuntime | Out-Null

$null = [Windows.Storage.StorageFile, Windows.Storage, ContentType = WindowsRuntime]
$null = [Windows.Graphics.Imaging.BitmapDecoder, Windows.Graphics, ContentType = WindowsRuntime]
$null = [Windows.Media.Ocr.OcrEngine, Windows.Foundation, ContentType = WindowsRuntime]
$null = [Windows.Globalization.Language, Windows.Globalization, ContentType = WindowsRuntime]

# --- await an IAsyncOperation<T> from PowerShell -----------------------------
$asTask = ([System.WindowsRuntimeSystemExtensions].GetMethods() | Where-Object {
        $_.Name -eq 'AsTask' -and $_.GetParameters().Count -eq 1 -and
        $_.GetParameters()[0].ParameterType.Name -eq 'IAsyncOperation`1'
    })[0]

function Await($op, [Type]$type) {
    $task = $asTask.MakeGenericMethod($type).Invoke($null, @($op))
    $task.Wait(-1) | Out-Null
    $task.Result
}

$engine = $null
if ($Language) {
    $lang = [Windows.Globalization.Language]::new($Language)
    if ([Windows.Media.Ocr.OcrEngine]::IsLanguageSupported($lang)) {
        $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromLanguage($lang)
    }
}
if (-not $engine) {
    $engine = [Windows.Media.Ocr.OcrEngine]::TryCreateFromUserProfileLanguages()
}
if (-not $engine) {
    Write-Error 'no OCR engine for the installed language packs'
    exit 3
}

$full = (Resolve-Path -LiteralPath $Path).ProviderPath
$file = Await ([Windows.Storage.StorageFile]::GetFileFromPathAsync($full)) ([Windows.Storage.StorageFile])
$stream = Await ($file.OpenAsync([Windows.Storage.FileAccessMode]::Read)) ([Windows.Storage.Streams.IRandomAccessStream])
$decoder = Await ([Windows.Graphics.Imaging.BitmapDecoder]::CreateAsync($stream)) ([Windows.Graphics.Imaging.BitmapDecoder])
$bitmap = Await ($decoder.GetSoftwareBitmapAsync()) ([Windows.Graphics.Imaging.SoftwareBitmap])

$sw = [System.Diagnostics.Stopwatch]::StartNew()
$result = Await ($engine.RecognizeAsync($bitmap)) ([Windows.Media.Ocr.OcrResult])
$sw.Stop()
$stream.Dispose()

$lines = @()
foreach ($line in $result.Lines) {
    $words = @()
    foreach ($w in $line.Words) {
        $words += [ordered]@{
            text = $w.Text
            x    = [math]::Round($w.BoundingRect.X, 1)
            y    = [math]::Round($w.BoundingRect.Y, 1)
            w    = [math]::Round($w.BoundingRect.Width, 1)
            h    = [math]::Round($w.BoundingRect.Height, 1)
        }
    }
    $lines += [ordered]@{ text = $line.Text; words = $words }
}

$payload = [ordered]@{
    file    = $full
    width   = $bitmap.PixelWidth
    height  = $bitmap.PixelHeight
    ms      = $sw.ElapsedMilliseconds
    engine  = $engine.RecognizerLanguage.LanguageTag
    count   = $lines.Count
    lines   = $lines
}

if ($Json -or $JsonOut) {
    $text = $payload | ConvertTo-Json -Depth 6
    if ($JsonOut) {
        [IO.File]::WriteAllText($JsonOut, $text, [Text.UTF8Encoding]::new($false))
        Write-Output "saved: $JsonOut"
    }
    if ($Json) { Write-Output $text }
} else {
    Write-Output ("{0}  {1}x{2}  {3} ms  {4}" -f (Split-Path $full -Leaf), $payload.width,
        $payload.height, $payload.ms, $payload.engine)
    foreach ($l in $lines) { Write-Output $l.text }
}

if ($lines.Count -eq 0) { exit 2 }
exit 0
