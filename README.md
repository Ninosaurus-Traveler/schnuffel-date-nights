# Schnuffels Adventskalender 🎄

Reines HTML/CSS/JS ohne Build-Step, gehostet auf GitHub Pages, Inhalte in Supabase.
Die alte Geburtstags-/Date-Nights-App ist gesichert als Tag `v1-geburtstag` und Branch `archive/geburtstag`.

## Aufbau

| Datei | Zweck |
|---|---|
| `index.html` | Die App (einzige echte Seite) |
| `css/advent.css` | Design, Raster-Anordnung der 24 Türchen, Animationen |
| `js/calendar.js` | Raster, Status, Countdown, Antippen |
| `js/door.js` | Türchen-Ansicht: Galerie, Brief, Wischen, Konfetti |
| `js/supabase.js` | Supabase-Client + Datenzugriff |
| `js/demo.js` | Demo-Modus mit Platzhaltern |
| `supabase/schema.sql` | Tabelle, Sperre (RLS), Storage-Bucket |
| `tools/compress-media.ps1` | Videos/Fotos komprimieren |
| alte `*.html` | Nur noch Weiterleitungen auf `index.html` (falls das Homescreen-Icon auf eine Unterseite zeigt) |

## Die Sperre

Jedes Türchen öffnet um **00:00 Uhr Sri-Lanka-Zeit** (= 19:30 Uhr deutsche Zeit am Vorabend).
Supabase liefert Texte und Signed URLs für Medien erst ab diesem Zeitpunkt aus (Row Level Security).
Im Code des (öffentlichen) Repos stehen keine Inhalte.

## Einrichtung (einmalig)

1. Supabase Dashboard → SQL Editor → Inhalt von `supabase/schema.sql` ausführen.
2. Kontrolle: Storage → Bucket `advent` existiert und ist **nicht** public.

## Inhalte vorbereiten

1. Rohdateien ablegen: `_media/raw/day-01/`, `_media/raw/day-02/`, …
   - Fotos (JPG/PNG/WebP) und Videos (MOV/MP4). iPhone-HDR wird automatisch in normale Farben umgerechnet.
   - **Reihenfolge in der Galerie = alphabetische Dateinamen**, also `01-…`, `02-…` davorsetzen.
   - Genau **eine `.txt`** pro Tag (Name egal), UTF-8:

     ```
     Titel: Grüße aus der Heimat
     Von: Mama & Papa
     Text:
     Wir vermissen dich! ☀️
     Gern mehrzeilig.
     ```

     `Titel`/`Von` dürfen in beliebiger Reihenfolge stehen. Alles nach `Text:` ist der Brief. Ein Titel `-` zählt als leer.
   - Optional `crop.txt` für manuellen Zuschnitt (Prozent):

     ```
     01-intro.mov: oben=10
     04-foto.jpeg: oben=16 unten=22 links=9 rechts=9
     05-foto.jpeg: aus     # automatische Randerkennung abschalten
     ```
2. `pwsh tools/compress-media.ps1` ausführen (braucht `winget install Gyan.FFmpeg`).
   - Bereits komprimierte Dateien werden übersprungen. Sie werden neu erzeugt, wenn sich die Rohdatei oder ihr Eintrag in `crop.txt` ändert (gemerkt in `_media/out/_build/`). Mit `-Force` wird alles neu komprimiert.
   - Schwarze Balken von Screenshots werden automatisch abgeschnitten, inklusive iPhone-Home-Balken und Statusleiste. Das steht dann als ✂️ in der Ausgabe.
   - Als Video-Poster nimmt das Skript ein repräsentatives Bild ab Sekunde 1, nicht das allererste Bild.
   - Am Ende steht ein **Prüfbericht**: pro Tag Von, Titel, Textlänge, Medien und Größe, dazu Warnungen (z. B. „Titel fehlt“) und die freien Türchen.
3. Lokal prüfen: `python -m http.server 8000`, dann `http://localhost:8000/?demo=24&local`.
   Das zeigt die echten Inhalte aus `_media/out/` statt der Platzhalter.
4. Supabase → Storage → `advent`: Ordner `day-XX` anlegen und die Dateien aus `_media/out/day-XX/` hochladen (ohne `media.json`).
5. Supabase → SQL Editor: Inhalt von `_media/out/fill.sql` einfügen und ausführen.
   - Das kann beliebig oft wiederholt werden.
   - Geschlossene Türchen bleiben trotzdem gesperrt.

## Testen

- **Lokal:** `python -m http.server 8000` im Repo-Ordner starten, dann `http://localhost:8000/`.
  Auf dem iPhone (gleiches WLAN): `http://<PC-IP>:8000/`.
- **Demo-Modus** (ohne Supabase, mit Platzhaltern): `?demo` (= 8. Dezember), `?demo=17`, `?demo=24`, `?demo=0` (vor dem Start).
- **Echte Sperre testen:** siehe Abschnitt „TESTEN“ am Ende von `supabase/schema.sql`.
  Danach die Termine unbedingt wieder zurücksetzen!

## Supabase wach halten

Der Free-Plan pausiert Projekte nach etwa einer Woche ohne Aktivität.
`.github/workflows/keepalive.yml` fragt deshalb einmal täglich (06:17 UTC) den Türchen-Status ab, nur mit dem öffentlichen Schlüssel.
Manuell starten: GitHub → Actions → „Supabase wach halten“ → Run workflow.
Falls das Projekt doch pausiert ist: Supabase Dashboard → Projekt → „Restore“.

## Go-Live (30.11.)

```bash
git switch main
git merge advent
git push origin main
```

Danach 1–5 Minuten warten, bis GitHub Pages deployt hat, und auf dem eigenen iPhone prüfen.
Vorher kontrollieren, dass das Supabase-Projekt nicht pausiert ist.
