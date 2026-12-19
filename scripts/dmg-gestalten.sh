#!/bin/zsh
# Baut aus einem Staging-Ordner eine komprimierte DMG mit festem Fenster:
# Symbolansicht, Symbolgröße 100, Fensterinhalt 680 × 428 (Bounds mit 32 pt Titelleiste) ohne Symbol- und Statusleiste, Scanr links,
# Programme rechts, dahinter das Bild scripts/dmg-hintergrund.tiff (erzeugt von
# dmg-hintergrund.swift; Positionen dort und hier gehören zusammen).
#
# Aufruf:  scripts/dmg-gestalten.sh <Staging-Ordner> <Ziel.dmg>
# Der Staging-Ordner enthält Scanr.app und die Verknüpfung „Programme“ auf /Applications.
#
# Fenster und Symbole stehen in der .DS_Store im Wurzelordner der DMG. Die schreibt Finder,
# deshalb wird die DMG zuerst beschreibbar angelegt, eingehängt, über AppleScript eingestellt
# und danach nach UDZO umgewandelt. Braucht eine angemeldete Sitzung und beim ersten Lauf die
# Erlaubnis, Finder zu steuern (Systemeinstellungen, Datenschutz, Automation).
#
# Danach die DMG signieren, notarisieren und stempeln wie bisher. Lässt sich auch allein starten,
# um das Fenster ohne Notarisierung anzusehen.

set -euo pipefail

STAGING="${1:?Staging-Ordner fehlt}"
ZIEL="${2:?Ziel-DMG fehlt}"
VOLUME="Scanr"
MOUNT="/Volumes/$VOLUME"

# Finder spricht die DMG über den Namen an. Hängt schon ein Volume „Scanr“, wäre unklar,
# welches gemeint ist.
if [[ -e "$MOUNT" ]]; then
  print -u2 "ABBRUCH: $MOUNT ist schon eingehängt. Bitte erst auswerfen."
  exit 1
fi

HINTERGRUND="${0:A:h}/dmg-hintergrund.tiff"
[[ -f "$HINTERGRUND" ]] || { print -u2 "ABBRUCH: $HINTERGRUND fehlt (swift scripts/dmg-hintergrund.swift)."; exit 1 }
mkdir -p "$STAGING/.background"
cp "$HINTERGRUND" "$STAGING/.background/hintergrund.tiff"


ROH="${ZIEL:r}-roh.dmg"
rm -f "$ROH"

# Beschreibbar anlegen, mit etwas Platz für die .DS_Store
hdiutil create -volname "$VOLUME" -srcfolder "$STAGING" -format UDRW -fs HFS+ -ov "$ROH"

# Ohne -nobrowse, sonst sieht Finder das Volume nicht
hdiutil attach -readwrite -noverify -noautoopen "$ROH" > /dev/null
[[ -d "$MOUNT" ]] || { print -u2 "ABBRUCH: $MOUNT nach dem Einhängen nicht da."; exit 1 }

# Bei einem Fehler das Volume nicht eingehängt liegen lassen
aufraeumen() { [[ -d "$MOUNT" ]] && hdiutil detach "$MOUNT" -force > /dev/null 2>&1 || true }
trap aufraeumen EXIT

osascript <<EOF
tell application "Finder"
  -- Finder kennt ein frisch eingehängtes Volume erst nach einem Moment
  repeat 20 times
    if exists disk "$VOLUME" then exit repeat
    delay 0.5
  end repeat
  tell disk "$VOLUME"
    open
    set current view of container window to icon view
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set bounds of container window to {200, 120, 880, 580}
    set opts to icon view options of container window
    set arrangement of opts to not arranged
    set icon size of opts to 100
    set text size of opts to 12
    set label position of opts to bottom
    set background picture of opts to file ".background:hintergrund.tiff"
    set position of item "Scanr.app" of container window to {345, 215}
    set position of item "Programme" of container window to {565, 215}
    close
    open
    -- Finder setzt die Größe beim erneuten Öffnen sonst zurück; erst danach wird sie gespeichert
    set toolbar visible of container window to false
    set statusbar visible of container window to false
    set bounds of container window to {200, 120, 880, 580}
    update without registering applications
    delay 2
    close
  end tell
end tell
EOF

# Finder schreibt die .DS_Store verzögert
for i in {1..10}; do
  [[ -f "$MOUNT/.DS_Store" ]] && break
  sleep 1
done
[[ -f "$MOUNT/.DS_Store" ]] || { print -u2 "ABBRUCH: Finder hat keine .DS_Store geschrieben."; exit 1 }
rm -rf "$MOUNT/.fseventsd"

sync

hdiutil detach "$MOUNT" > /dev/null
trap - EXIT

rm -f "$ZIEL"
hdiutil convert "$ROH" -format UDZO -imagekey zlib-level=9 -o "$ZIEL" > /dev/null
rm -f "$ROH"
