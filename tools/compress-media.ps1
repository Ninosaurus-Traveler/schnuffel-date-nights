# =========================================================
# Medien + Texte für den Adventskalender vorbereiten
#
# Voraussetzung: ffmpeg installiert (winget install Gyan.FFmpeg)
#
# Eingabe:  _media/raw/day-01/..., _media/raw/day-02/..., ...
#           pro Tag: Fotos/Videos + genau eine .txt (Name egal) im Format
#             Titel: ...
#             Von: ...
#             Text:
#             Nachricht, gern mehrzeilig ...
#           (Titel/Von in beliebiger Reihenfolge, alles nach "Text:" ist die Nachricht)
#
# Ausgabe:  _media/out/day-XX/...   komprimierte Medien (+ Poster-JPGs für Videos)
#           _media/out/fill.sql     fertige Updates für den Supabase SQL Editor
#           _media/out/doors.json   für die lokale Vorschau (index.html?demo=24&local)
#
# Aufruf (im Repo-Ordner):  pwsh tools/compress-media.ps1          (nur Neues komprimieren)
#                           pwsh tools/compress-media.ps1 -Force   (alles neu komprimieren)
# _media/ steht in .gitignore und wird NIE committed.
# =========================================================

param([switch]$Force)

$ErrorActionPreference = "Stop"

$root = Split-Path -Parent $PSScriptRoot
$rawDir = Join-Path $root "_media/raw"
$outDir = Join-Path $root "_media/out"

if (-not (Get-Command ffmpeg -ErrorAction SilentlyContinue)) {
  throw "ffmpeg nicht gefunden. Installieren mit: winget install Gyan.FFmpeg"
}
if (-not (Test-Path $rawDir)) {
  throw "Ordner $rawDir fehlt. Lege dort day-01, day-02, ... mit den Rohdateien an."
}

$videoExt = @(".mov", ".mp4", ".m4v")
$imageExt = @(".jpg", ".jpeg", ".png", ".webp")

# Dateinamen für Supabase Storage: nur a-z, 0-9, Bindestrich
function Get-SafeName([string]$name) {
  $n = $name.ToLower()
  $n = $n -replace "ä", "ae" -replace "ö", "oe" -replace "ü", "ue" -replace "ß", "ss"
  $n = $n -replace "[^a-z0-9]+", "-"
  return $n.Trim("-")
}

# Ausgabe neu erzeugen? (fehlt oder älter als die Rohdatei)
function Test-NeedsBuild([string[]]$outputs, $source) {
  if ($Force) { return $true }
  foreach ($o in $outputs) {
    if (-not (Test-Path -LiteralPath $o)) { return $true }
    if ((Get-Item -LiteralPath $o).LastWriteTime -lt $source.LastWriteTime) { return $true }
  }
  return $false
}

# Textdatei lesen: Titel/Von in beliebiger Reihenfolge, Rest nach "Text:" = Nachricht
function Read-DoorText([string]$path) {
  $result = [ordered]@{ title = $null; sender = $null; message = $null; warnings = @() }
  $body = @()
  $inText = $false

  foreach ($line in Get-Content -LiteralPath $path -Encoding utf8) {
    $l = $line.TrimEnd()
    if ($inText) { $body += $l; continue }

    if ($l -match '^\s*Titel\s*:(.*)$') { $result.title = $Matches[1].Trim() }
    elseif ($l -match '^\s*Von\s*:(.*)$') { $result.sender = $Matches[1].Trim() }
    elseif ($l -match '^\s*Text\s*:(.*)$') {
      $inText = $true
      if ($Matches[1].Trim()) { $body += $Matches[1].Trim() }
    }
    elseif ($l.Trim()) { $result.warnings += "Zeile vor 'Text:' nicht erkannt: '$l'" }
  }

  if (-not $inText) { $result.warnings += "Keine Zeile 'Text:' gefunden" }

  $message = ($body -join "`n") -replace '^\s+', '' -replace '\s+$', ''
  $result.message = if ($message) { $message } else { $null }

  if (-not $result.title -or $result.title -eq "-") { $result.title = $null; $result.warnings += "Titel fehlt" }
  if (-not $result.sender -or $result.sender -eq "-") { $result.sender = $null; $result.warnings += "Von fehlt" }
  if (-not $result.message) { $result.warnings += "Nachricht ist leer" }

  return $result
}

function Get-VideoArgs([string]$path) {
  $vf = "scale='if(gt(iw,ih),-2,min(720,iw))':'if(gt(iw,ih),min(720,ih),-2)'"

  # iPhone-HDR (HLG / PQ) → SDR, sonst wirken die Farben blass
  $transfer = (ffprobe -v error -select_streams v:0 -show_entries stream=color_transfer -of default=nw=1:nk=1 $path | Select-Object -First 1)
  $isHdr = "$transfer".Trim() -in @("arib-std-b67", "smpte2084")
  if ($isHdr) {
    $tin = "$transfer".Trim()
    $vf += ",zscale=tin=${tin}:min=bt2020nc:pin=bt2020:rin=tv:t=linear:npl=100,format=gbrpf32le," +
      "zscale=p=bt709,tonemap=tonemap=hable:desat=0,zscale=t=bt709:m=bt709:r=tv,format=yuv420p"
  }

  # Erste AAC-Tonspur nehmen (iPhones haben zusätzlich 4-Kanal "Spatial Audio")
  $aac = ffprobe -v error -select_streams a -show_entries stream=index,codec_name -of csv=p=0 $path |
    Where-Object { $_ -match '^\d+,aac' } | Select-Object -First 1
  $audioMap = if ($aac) { "0:$(($aac -split ',')[0])" } else { "0:a:0?" }

  return @{ vf = $vf; audioMap = $audioMap; isHdr = $isHdr }
}

function ConvertTo-SqlString($value) {
  if ($null -eq $value) { return "null" }
  return "'" + ($value -replace "'", "''") + "'"
}

$report = @()
$doors = @()
$sql = @(
  "-- Automatisch erzeugt von tools/compress-media.ps1 – $(Get-Date -Format 'yyyy-MM-dd HH:mm')"
  "-- Komplett im Supabase SQL Editor ausführen (kann beliebig oft wiederholt werden)."
  "-- Geschlossene Türchen bleiben durch RLS gesperrt, auch wenn sie schon befüllt sind."
  ""
)

foreach ($dayDir in Get-ChildItem $rawDir -Directory | Where-Object Name -match "^day-\d{2}$" | Sort-Object Name) {
  $day = $dayDir.Name
  $dayNum = [int]($day -replace "day-", "")
  $target = Join-Path $outDir $day
  New-Item -ItemType Directory -Force $target | Out-Null
  $media = @()
  $warnings = @()
  $keep = @("media.json")
  $images = 0
  $videos = 0

  foreach ($file in Get-ChildItem $dayDir.FullName -File | Sort-Object Name) {
    $ext = $file.Extension.ToLower()
    $base = Get-SafeName $file.BaseName

    if ($videoExt -contains $ext) {
      $out = Join-Path $target "$base.mp4"
      $poster = Join-Path $target "$base.jpg"
      $keep += "$base.mp4", "$base.jpg"
      $videos++

      if (Test-NeedsBuild @($out, $poster) $file) {
        $v = Get-VideoArgs $file.FullName
        Write-Host "🎬 $day/$($file.Name)$(if ($v.isHdr) { '  (HDR → SDR)' })"

        # Kürzere Seite max. 720 px, max. 30 fps, H.264 + AAC, schneller Start beim Streamen
        ffmpeg -y -loglevel error -i $file.FullName -map 0:v:0 -map $v.audioMap `
          -vf $v.vf `
          -fpsmax 30 -c:v libx264 -preset slow -crf 26 -maxrate 2500k -bufsize 5000k `
          -pix_fmt yuv420p -profile:v high `
          -colorspace bt709 -color_primaries bt709 -color_trc bt709 `
          -c:a aac -b:a 128k -ac 2 -movflags +faststart $out
        if ($LASTEXITCODE -ne 0) { throw "ffmpeg-Fehler bei $day/$($file.Name)" }

        ffmpeg -y -loglevel error -ss 0.5 -i $out -frames:v 1 -q:v 3 $poster
      }
      else { Write-Host "⏭️  $day/$($file.Name) (schon komprimiert)" }

      $media += [ordered]@{ type = "video"; path = "$day/$base.mp4"; poster = "$day/$base.jpg" }
    }
    elseif ($imageExt -contains $ext) {
      $out = Join-Path $target "$base.jpg"
      $keep += "$base.jpg"
      $images++

      if (Test-NeedsBuild @($out) $file) {
        Write-Host "🖼️  $day/$($file.Name)"
        ffmpeg -y -loglevel error -i $file.FullName `
          -vf "scale='min(1600,iw)':'min(1600,ih)':force_original_aspect_ratio=decrease" `
          -q:v 4 $out
        if ($LASTEXITCODE -ne 0) { throw "ffmpeg-Fehler bei $day/$($file.Name)" }
      }

      $media += [ordered]@{ type = "image"; path = "$day/$base.jpg" }
    }
    elseif ($ext -ne ".txt") {
      $warnings += "Übersprungen (Format nicht unterstützt): $($file.Name)"
    }
  }

  # Doppelte Zielnamen (z. B. foto.jpg + foto.png) würden sich überschreiben
  $dupes = $media.path | Group-Object | Where-Object Count -gt 1
  foreach ($d in $dupes) { $warnings += "Doppelter Dateiname: $($d.Name)" }

  # Veraltete Ausgaben (umbenannte/entfernte Rohdateien) löschen
  Get-ChildItem $target -File | Where-Object { $keep -notcontains $_.Name } | ForEach-Object {
    Write-Host "🗑️  $day/$($_.Name) (veraltet, gelöscht)"
    Remove-Item -LiteralPath $_.FullName
  }

  $json = ConvertTo-Json @($media) -Compress
  Set-Content -Path (Join-Path $target "media.json") -Value $json -Encoding utf8

  # Text
  $texts = @(Get-ChildItem $dayDir.FullName -File -Filter *.txt)
  $text = [ordered]@{ title = $null; sender = $null; message = $null; warnings = @() }
  if ($texts.Count -gt 1) { throw "$day enthält mehrere .txt-Dateien: $($texts.Name -join ', ')" }
  if ($texts.Count -eq 1) { $text = Read-DoorText $texts[0].FullName }
  else { $warnings += "Keine Textdatei" }
  $warnings += $text.warnings
  if (-not $media.Count) { $warnings += "Keine Fotos/Videos" }

  $doors += [ordered]@{ day = $dayNum; title = $text.title; sender = $text.sender; message = $text.message; media = @($media) }

  $sql += "-- Tag ${dayNum}: $(if ($text.sender) { $text.sender } else { '?' })"
  $sql += "update public.advent_doors set"
  $sql += "  title   = $(ConvertTo-SqlString $text.title),"
  $sql += "  sender  = $(ConvertTo-SqlString $text.sender),"
  $sql += "  message = $(ConvertTo-SqlString $text.message),"
  $sql += "  media   = $(ConvertTo-SqlString $json)::jsonb"
  $sql += "where day = $dayNum;"
  $sql += ""

  $size = (Get-ChildItem $target -File | Where-Object Name -ne "media.json" | Measure-Object Length -Sum).Sum
  $report += [pscustomobject]@{
    Tag      = $dayNum
    Von      = $text.sender
    Titel    = $text.title
    Text     = if ($text.message) { "$($text.message.Length) Z." } else { "-" }
    Fotos    = $images
    Videos   = $videos
    MB       = [math]::Round($size / 1MB, 1)
    Warnungen = $warnings
  }
}

Set-Content -Path (Join-Path $outDir "fill.sql") -Value $sql -Encoding utf8
Set-Content -Path (Join-Path $outDir "doors.json") -Value (ConvertTo-Json @($doors) -Depth 6) -Encoding utf8

Write-Host ""
Write-Host "================ PRÜFBERICHT ================"
$report | Format-Table Tag, Von, Titel, Text, Fotos, Videos, MB -AutoSize | Out-String -Width 200 | Write-Host

$problems = $report | Where-Object { $_.Warnungen.Count }
if ($problems) {
  Write-Host "⚠️  Warnungen:" -ForegroundColor Yellow
  foreach ($p in $problems) {
    foreach ($w in $p.Warnungen) { Write-Host ("  Tag {0,2}: {1}" -f $p.Tag, $w) -ForegroundColor Yellow }
  }
}
else { Write-Host "✅ Keine Warnungen" -ForegroundColor Green }

$total = ($report | Measure-Object MB -Sum).Sum
$free = 1..24 | Where-Object { $report.Tag -notcontains $_ }
Write-Host ""
"GESAMT  {0:N1} MB   (Supabase Free: max. 1024 MB)" -f $total | Write-Host
"Freie Türchen: {0}" -f ($(if ($free) { $free -join ', ' } else { 'keine' })) | Write-Host
Write-Host "→ SQL: _media/out/fill.sql   Vorschau: http://localhost:8000/?demo=24&local"
