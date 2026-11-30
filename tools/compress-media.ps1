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
$ignoreNames = @("desktop.ini", "thumbs.db", ".ds_store")

# Dateinamen für Supabase Storage: nur a-z, 0-9, Bindestrich
function Get-SafeName([string]$name) {
  $n = $name.ToLower()
  $n = $n -replace "ä", "ae" -replace "ö", "oe" -replace "ü", "ue" -replace "ß", "ss"
  $n = $n -replace "[^a-z0-9]+", "-"
  return $n.Trim("-")
}

# Ausgabe neu erzeugen? Wenn sie fehlt, älter als die Rohdatei ist oder sich das
# "Rezept" (Zuschnitt, Skriptversion) geändert hat – gemerkt in out/_build/day-XX.json.
# Die Versionsnummer erhöhen, wenn sich die Verarbeitung im Skript ändert.
$recipeVersion = "2"

function Test-NeedsBuild([string[]]$outputs, $source, [string]$recipe, $oldBuild) {
  if ($Force) { return $true }
  if ($oldBuild[$source.Name] -ne $recipe) { return $true }
  foreach ($o in $outputs) {
    if (-not (Test-Path -LiteralPath $o)) { return $true }
    if ((Get-Item -LiteralPath $o).LastWriteTime -lt $source.LastWriteTime) { return $true }
  }
  return $false
}

# Poster: repräsentatives Bild ab Sekunde 1 (die ersten Frames sind oft verwackelt
# oder der Finger ist noch auf der Linse). Sehr kurze Videos: erstes Bild.
function New-Poster([string]$video, [string]$poster) {
  ffmpeg -y -loglevel error -ss 1 -i $video -vf "thumbnail=90" -frames:v 1 -q:v 3 $poster
  if ($LASTEXITCODE -ne 0 -or -not (Test-Path -LiteralPath $poster)) {
    ffmpeg -y -loglevel error -i $video -frames:v 1 -q:v 3 $poster
  }
}

# ---------------------------------------------------------
# Zuschnitt
#   automatisch: schwarze Balken von Screenshots entfernen (nur Fotos)
#   manuell:     crop.txt im Tagesordner, eine Zeile pro Datei, Angaben in Prozent:
#                  01-intro.mov: oben=10 unten=0 links=0 rechts=0
#                  03-foto.jpeg: aus        ← automatische Randerkennung abschalten
#                Eine manuelle Angabe ersetzt die automatische Erkennung.
# ---------------------------------------------------------
$inv = [cultureinfo]::InvariantCulture
$profileTmp = Join-Path ([IO.Path]::GetTempPath()) "advent-profile.gray"

function Read-CropRules([string]$dayPath) {
  $rules = @{}
  $file = Join-Path $dayPath "crop.txt"
  if (-not (Test-Path -LiteralPath $file)) { return $rules }

  foreach ($line in Get-Content -LiteralPath $file -Encoding utf8) {
    $l = ($line -replace '#.*$', '').Trim()
    if (-not $l) { continue }
    if ($l -notmatch '^(.+?)\s*:\s*(.+)$') { throw "crop.txt in ${dayPath}: Zeile nicht verstanden: '$line'" }
    $name = $Matches[1].Trim().ToLower()
    $spec = $Matches[2].Trim().ToLower()

    if ($spec -eq "aus") { $rules[$name] = "aus"; continue }

    $p = @{ oben = 0.0; unten = 0.0; links = 0.0; rechts = 0.0 }
    foreach ($part in $spec -split '\s+') {
      if ($part -notmatch '^(oben|unten|links|rechts)=(\d+(?:[.,]\d+)?)%?$') {
        throw "crop.txt in ${dayPath}: '$part' nicht verstanden (erlaubt: oben=10 unten=5 links=0 rechts=0)"
      }
      $p[$Matches[1]] = [double]::Parse(($Matches[2] -replace ',', '.'), $inv) / 100
    }
    if ($p.oben + $p.unten -ge 0.9 -or $p.links + $p.rechts -ge 0.9) { throw "crop.txt in ${dayPath}: Zuschnitt für '$name' ist zu groß" }

    $rules[$name] = [string]::Format($inv,
      "crop=trunc(iw*{0}/2)*2:trunc(ih*{1}/2)*2:trunc(iw*{2}):trunc(ih*{3})",
      1 - $p.links - $p.rechts, 1 - $p.oben - $p.unten, $p.links, $p.oben)
  }
  return $rules
}

# Helligkeitsprofil: ein Byte pro Zeile (scale=1:ih) bzw. pro Spalte (scale=iw:1)
function Get-BrightnessProfile([string]$path, [string]$vf) {
  ffmpeg -y -loglevel error -i $path -vf "$vf,format=gray" -frames:v 1 -f rawvideo $profileTmp
  if ($LASTEXITCODE -ne 0) { return $null }
  return [IO.File]::ReadAllBytes($profileTmp)
}

# Bereich ohne schwarze Ränder. Kleine helle Inseln im Rand (iPhone-Home-Balken,
# Statusleiste) werden mit abgeschnitten. Liefert @(start, ende) oder $null.
function Get-ContentRange([byte[]]$profile) {
  $n = $profile.Length
  $runs = [System.Collections.Generic.List[object]]::new()
  $i = 0
  while ($i -lt $n) {
    $dark = $profile[$i] -le 2
    $j = $i
    while ($j -lt $n -and (($profile[$j] -le 2) -eq $dark)) { $j++ }
    $runs.Add(@{ start = $i; len = $j - $i; dark = $dark })
    $i = $j
  }

  $island = [math]::Max(2, [int]($n * 0.03))
  $a = 0
  while ($a -lt $runs.Count -and ($runs[$a].dark -or ($runs[$a].len -lt $island -and $a + 1 -lt $runs.Count -and $runs[$a + 1].dark))) { $a++ }
  if ($a -ge $runs.Count) { return $null }
  $b = $runs.Count - 1
  while ($b -gt $a -and ($runs[$b].dark -or ($runs[$b].len -lt $island -and $runs[$b - 1].dark))) { $b-- }

  $start = $runs[$a].start
  $end = $runs[$b].start + $runs[$b].len
  # Nur zuschneiden, wenn wirklich ein Rand da ist (≥ 3 %)
  $min = [int]($n * 0.03)
  if ($start -lt $min -and ($n - $end) -lt $min) { return @(0, $n) }
  return @($start, $end)
}

function Get-AutoTrim([string]$path) {
  $rows = Get-BrightnessProfile $path "scale=1:ih:flags=area"
  if (-not $rows) { return $null }
  $r = Get-ContentRange $rows
  if (-not $r) { return $null }

  $cols = Get-BrightnessProfile $path "crop=iw:$($r[1] - $r[0]):0:$($r[0]),scale=iw:1:flags=area"
  if (-not $cols) { return $null }
  $c = Get-ContentRange $cols
  if (-not $c) { $c = @(0, $cols.Length) }

  if ($r[0] -eq 0 -and $r[1] -eq $rows.Length -and $c[0] -eq 0 -and $c[1] -eq $cols.Length) { return $null }
  return "crop=$($c[1] - $c[0]):$($r[1] - $r[0]):$($c[0]):$($r[0])"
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

function Get-VideoArgs([string]$path, $crop) {
  $vf = "scale='if(gt(iw,ih),-2,min(720,iw))':'if(gt(iw,ih),min(720,ih),-2)'"
  if ($crop) { $vf = "$crop,$vf" }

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

  $cropRules = Read-CropRules $dayDir.FullName
  $buildFile = Join-Path $outDir "_build/$day.json"
  New-Item -ItemType Directory -Force (Join-Path $outDir "_build") | Out-Null
  $oldBuild = @{}
  if (Test-Path -LiteralPath $buildFile) {
    try { $oldBuild = Get-Content -LiteralPath $buildFile -Raw -Encoding utf8 | ConvertFrom-Json -AsHashtable } catch { $oldBuild = @{} }
  }
  $newBuild = [ordered]@{}
  $seen = @()

  foreach ($file in Get-ChildItem $dayDir.FullName -File | Sort-Object Name) {
    $ext = $file.Extension.ToLower()
    $base = Get-SafeName $file.BaseName
    $rule = $cropRules[$file.Name.ToLower()]
    $seen += $file.Name.ToLower()
    $recipe = "$recipeVersion|$(if ($rule) { $rule } else { 'auto' })"

    if ($ignoreNames -contains $file.Name.ToLower()) { continue }

    if ($videoExt -contains $ext) {
      $out = Join-Path $target "$base.mp4"
      $poster = Join-Path $target "$base.jpg"
      $keep += "$base.mp4", "$base.jpg"
      $videos++
      $newBuild[$file.Name] = $recipe

      if (Test-NeedsBuild @($out, $poster) $file $recipe $oldBuild) {
        $crop = if ($rule -and $rule -ne "aus") { $rule } else { $null }
        $v = Get-VideoArgs $file.FullName $crop
        Write-Host "🎬 $day/$($file.Name)$(if ($v.isHdr) { '  (HDR → SDR)' })$(if ($crop) { '  ✂️ crop.txt' })"

        # Kürzere Seite max. 720 px, max. 30 fps, H.264 + AAC, schneller Start beim Streamen
        ffmpeg -y -loglevel error -i $file.FullName -map 0:v:0 -map $v.audioMap `
          -vf $v.vf `
          -fpsmax 30 -c:v libx264 -preset slow -crf 26 -maxrate 2500k -bufsize 5000k `
          -pix_fmt yuv420p -profile:v high `
          -colorspace bt709 -color_primaries bt709 -color_trc bt709 `
          -c:a aac -b:a 128k -ac 2 -movflags +faststart $out
        if ($LASTEXITCODE -ne 0) { throw "ffmpeg-Fehler bei $day/$($file.Name)" }

        New-Poster $out $poster
      }
      else { Write-Host "⏭️  $day/$($file.Name) (schon komprimiert)" }

      $media += [ordered]@{ type = "video"; path = "$day/$base.mp4"; poster = "$day/$base.jpg" }
    }
    elseif ($imageExt -contains $ext) {
      $out = Join-Path $target "$base.jpg"
      $keep += "$base.jpg"
      $images++
      $newBuild[$file.Name] = $recipe

      if (Test-NeedsBuild @($out) $file $recipe $oldBuild) {
        $crop = $null
        $note = ""
        if ($rule -eq "aus") { $note = "  (Randerkennung aus)" }
        elseif ($rule) { $crop = $rule; $note = "  ✂️ crop.txt" }
        else {
          $crop = Get-AutoTrim $file.FullName
          if ($crop) { $note = "  ✂️ schwarze Ränder entfernt ($crop)" }
        }
        Write-Host "🖼️  $day/$($file.Name)$note"

        $vf = "scale='min(1600,iw)':'min(1600,ih)':force_original_aspect_ratio=decrease"
        if ($crop) { $vf = "$crop,$vf" }
        ffmpeg -y -loglevel error -i $file.FullName -vf $vf -q:v 4 $out
        if ($LASTEXITCODE -ne 0) { throw "ffmpeg-Fehler bei $day/$($file.Name)" }
      }

      $media += [ordered]@{ type = "image"; path = "$day/$base.jpg" }
    }
    elseif ($ext -ne ".txt") {
      $warnings += "Übersprungen (Format nicht unterstützt): $($file.Name)"
    }
  }

  foreach ($name in $cropRules.Keys) {
    if ($seen -notcontains $name) { $warnings += "crop.txt: Datei '$name' gibt es nicht" }
  }

  # Doppelte Zielnamen (z. B. foto.jpg + foto.png) würden sich überschreiben
  $dupes = $media.path | Group-Object | Where-Object Count -gt 1
  foreach ($d in $dupes) { $warnings += "Doppelter Dateiname: $($d.Name)" }

  # Veraltete Ausgaben (umbenannte/entfernte Rohdateien) löschen
  Get-ChildItem $target -File | Where-Object { $keep -notcontains $_.Name } | ForEach-Object {
    Write-Host "🗑️  $day/$($_.Name) (veraltet, gelöscht)"
    Remove-Item -LiteralPath $_.FullName
  }

  Set-Content -LiteralPath $buildFile -Value (ConvertTo-Json $newBuild) -Encoding utf8

  $json = ConvertTo-Json @($media) -Compress
  Set-Content -Path (Join-Path $target "media.json") -Value $json -Encoding utf8

  # Text
  $texts = @(Get-ChildItem $dayDir.FullName -File -Filter *.txt | Where-Object Name -ne "crop.txt")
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
