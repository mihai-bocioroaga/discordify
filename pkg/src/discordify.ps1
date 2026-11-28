param(
    [Parameter(Mandatory=$true)]
    [string]$inputFile,

    # Output folder. Defaults to the folder the input video is in.
    [string]$outputDir = "",

    # Discord's free upload limit is 10 MB (10,000,000 bytes). Aim a bit under it.
    [long]$targetBytes = 9500000,
    [long]$limitBytes  = 10000000
)

$ErrorActionPreference = 'Stop'

function Fail([string]$msg) {
    Write-Host ""
    Write-Host "Discordify failed: $msg" -ForegroundColor Red
    exit 1
}

# --- Tools -------------------------------------------------------------------
$ffmpeg = (Get-Command ffmpeg -ErrorAction SilentlyContinue).Source
if (-not $ffmpeg) { Fail "ffmpeg not found on PATH. Install it with: winget install ffmpeg" }
$ffprobe = Join-Path (Split-Path $ffmpeg) 'ffprobe.exe'
if (-not (Test-Path $ffprobe)) { $ffprobe = (Get-Command ffprobe -ErrorAction SilentlyContinue).Source }
if (-not $ffprobe) { Fail "ffprobe not found (it normally ships next to ffmpeg)." }

if (-not (Test-Path -LiteralPath $inputFile)) { Fail "Input file does not exist: $inputFile" }
$inputItem = Get-Item -LiteralPath $inputFile
$inputFile = $inputItem.FullName

if (-not $outputDir) { $outputDir = $inputItem.DirectoryName }
if (-not (Test-Path -LiteralPath $outputDir)) { New-Item -ItemType Directory -Path $outputDir | Out-Null }
$outputFile = Join-Path $outputDir ($inputItem.BaseName + '_discord.mp4')

if ($inputItem.Length -lt $limitBytes -and $inputItem.Extension -eq '.mp4') {
    Write-Host "This file is already under 10 MB ($([math]::Round($inputItem.Length/1MB,2)) MB). Nothing to do."
    exit 0
}

# --- Probe -------------------------------------------------------------------
$durationStr = & $ffprobe -v error -show_entries format=duration -of default=nw=1:nk=1 $inputFile
$duration = 0.0
if (-not [double]::TryParse(($durationStr | Select-Object -First 1), [System.Globalization.NumberStyles]::Float, [System.Globalization.CultureInfo]::InvariantCulture, [ref]$duration) -or $duration -le 0) {
    Fail "Could not read the video's duration."
}
$hasAudio = [bool](& $ffprobe -v error -select_streams a -show_entries stream=index -of csv=p=0 $inputFile)
$sourceFps = 0.0
$rate = (& $ffprobe -v error -select_streams v:0 -show_entries stream=avg_frame_rate -of default=nw=1:nk=1 $inputFile | Select-Object -First 1)
if ($rate -match '^(\d+)/(\d+)$' -and [double]$Matches[2] -gt 0) { $sourceFps = [double]$Matches[1] / [double]$Matches[2] }

# --- Bitrate budget ----------------------------------------------------------
$totalKbps = ($targetBytes * 8 / $duration) / 1000 * 0.97   # ~3% container overhead
$audioKbps = 0
if ($hasAudio) { $audioKbps = if ($totalKbps -lt 300) { 48 } elseif ($totalKbps -lt 800) { 64 } else { 96 } }
$videoKbps = [math]::Floor($totalKbps - $audioKbps)
if ($videoKbps -lt 50) {
    Fail ("The video is too long ({0:N0} s) to fit under 10 MB at any watchable quality." -f $duration)
}

# Lower bitrate -> lower resolution / frame rate, so it stays watchable.
function Get-Filters([double]$kbps) {
    $h = if ($kbps -ge 3000) { 1080 } elseif ($kbps -ge 1500) { 720 } elseif ($kbps -ge 700) { 540 } elseif ($kbps -ge 300) { 480 } else { 360 }
    $f = "scale=-2:'min($h,ih)'"
    if ($kbps -lt 4000 -and $sourceFps -gt 31) { $f += ",fps=30" }
    return $f
}

# --- Encode (two-pass libx264, retries until under the limit) ----------------
$passLog = Join-Path $env:TEMP ("discordify_" + [guid]::NewGuid().ToString('N'))
$tempFile = $outputFile + '.part.mp4'

try {
    for ($attempt = 1; $attempt -le 4; $attempt++) {
        $vf = Get-Filters $videoKbps
        Write-Host ("Attempt {0}: video {1} kbps, audio {2} kbps, filters {3}" -f $attempt, $videoKbps, $audioKbps, $vf)

        $common = @('-hide_banner', '-loglevel', 'error', '-stats', '-y', '-i', $inputFile,
                    '-vf', $vf, '-c:v', 'libx264', '-preset', 'medium', '-b:v', "${videoKbps}k",
                    '-pix_fmt', 'yuv420p', '-passlogfile', $passLog)

        Write-Host "Pass 1/2..."
        & $ffmpeg @common -pass 1 -an -f null NUL
        if ($LASTEXITCODE -ne 0) { Fail "ffmpeg pass 1 failed (exit code $LASTEXITCODE)." }

        Write-Host "Pass 2/2..."
        $audioArgs = if ($hasAudio) { @('-c:a', 'aac', '-b:a', "${audioKbps}k") } else { @('-an') }
        & $ffmpeg @common -pass 2 @audioArgs -movflags +faststart $tempFile
        if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $tempFile)) { Fail "ffmpeg pass 2 failed (exit code $LASTEXITCODE)." }

        $size = (Get-Item -LiteralPath $tempFile).Length
        Write-Host ("Result: {0:N2} MB" -f ($size / 1e6))
        if ($size -gt 0 -and $size -lt $limitBytes) {
            Move-Item -LiteralPath $tempFile -Destination $outputFile -Force
            Write-Host ""
            Write-Host "Done! Saved as $outputFile" -ForegroundColor Green
            exit 0
        }

        # Too big: scale the bitrate down by how far over we landed, plus a margin.
        $videoKbps = [math]::Floor($videoKbps * ($targetBytes / [double]$size) * 0.95)
        Write-Host "Still too large, retrying with a lower bitrate..."
    }
    Fail "Could not get the file under 10 MB after 4 attempts."
}
finally {
    Remove-Item -LiteralPath $tempFile -ErrorAction SilentlyContinue
    Get-ChildItem -Path ($passLog + '*') -ErrorAction SilentlyContinue | Remove-Item -ErrorAction SilentlyContinue
}
