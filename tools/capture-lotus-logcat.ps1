<#
.SYNOPSIS
  Capture Lotus Player (YouTube MP3 download) logcat output on the connected Android device.

.DESCRIPTION
  Default mode: clears the logcat buffer, then streams logs for the Lotus Player process
  to both the console and a timestamped file on the Desktop.
  Reproduce the failing MP3 download on the phone, then press Ctrl+C to stop.

  -Analyze mode: searches an already saved log file for the relevant failure lines.

.PARAMETER Package
  Application id to monitor.

.PARAMETER OutFile
  Where the captured log is written. Defaults to Desktop\lotus_logcat_<timestamp>.txt

.PARAMETER Analyze
  Existing log file to scan for download errors instead of capturing live logs.

.EXAMPLE
  .\capture-lotus-logcat.ps1
  .\capture-lotus-logcat.ps1 -Analyze "$env:USERPROFILE\Desktop\lotus_logcat_20261215_010000.txt"

.NOTES
  The detailed "[LotusYT]" diagnostic lines only run in a DEBUG build (they are wrapped
  in kDebugMode). On a release build logcat shows system/WebView noise but not the
  per-candidate download reasons; the red banner inside the app still shows the error text.
#>

[CmdletBinding()]
param(
    [string]$Package = 'com.souljalazian.lotus_player',
    [string]$OutFile = '',
    [string]$Analyze = ''
)

$ErrorActionPreference = 'Continue'

if ($Analyze -ne '') {
    if (-not (Test-Path -LiteralPath $Analyze)) {
        Write-Error "Log file not found: $Analyze"
        exit 1
    }
    $patterns = 'LotusYT|HTTP 403|status=403|statusCode=403|googlevideo|' +
        'DioException|Restricted|FATAL|AndroidRuntime|truncated|probe blocked|' +
        'capture|give up|accepted|download error|explode manifest|playability'
    Write-Host "Scanning $Analyze ..."
    Select-String -LiteralPath $Analyze -Pattern $patterns |
        ForEach-Object { $_.Line }
    exit 0
}

Write-Host '== Connected devices =='
adb devices
Write-Host ''

$pidRaw = (adb shell pidof $Package | Out-String).Trim()
if ($pidRaw) {
    Write-Host "Running $Package with PID(s): $pidRaw"
} else {
    Write-Warning "$Package is not running. Launching it..."
    adb shell monkey -p $Package -c android.intent.category.LAUNCHER 1 | Out-Null
    Start-Sleep -Seconds 5
    $pidRaw = (adb shell pidof $Package | Out-String).Trim()
    Write-Host "PID(s) now: $pidRaw"
}

if ([string]::IsNullOrWhiteSpace($OutFile)) {
    $stamp = Get-Date -Format 'yyyyMMdd_HHmmss'
    $OutFile = Join-Path $env:USERPROFILE "Desktop\lotus_logcat_$stamp.txt"
}

Write-Host 'Clearing previous logcat buffer...'
adb logcat -c

Write-Host ''
Write-Host "Capturing logs to: $OutFile"
Write-Host 'On the phone now:'
Write-Host '  1. Open the song in the YouTube tab and let it play ~5-10 seconds.'
Write-Host '  2. Tap the 320 kbps MP3 tile and let the red error banner appear.'
Write-Host '  3. Return here and press Ctrl+C to stop the capture.'
Write-Host ''

$pidArgs = @()
if ($pidRaw) {
    foreach ($singlePid in $pidRaw -split '\s+') {
        if ($singlePid) { $pidArgs += "--pid=$singlePid" }
    }
}

try {
    if ($pidArgs.Count -gt 0) {
        adb logcat -v threadtime @pidArgs | Tee-Object -FilePath $OutFile
    } else {
        adb logcat -v threadtime | Tee-Object -FilePath $OutFile
    }
} finally {
    Write-Host ''
    Write-Host "Capture stopped. Relevant lines:"
    Select-String -LiteralPath $OutFile -Pattern 'LotusYT|HTTP 403|status=403|googlevideo|' +
        'DioException|Restricted|FATAL|AndroidRuntime|truncated|probe blocked|give up|accepted' |
        ForEach-Object { $_.Line }
}
