# Scanr

Persönliche macOS-Menüleisten-App, die einen Fujitsu ScanSnap iX500 (Dokumente) und einen Canon CanoScan 9000F Mark II (Fotos vom Glas) direkt über USB ansteuert, ohne Hersteller-Software. Nicht sandboxed, IOUSBHost. Lizenz: GPL-3.0-or-later (siehe `LICENSE`).

- Plan: `~/Documents/Doku/02 Projekte/Apps/Scanr/Implementierungsplan.md`
- Protokollreferenz: `Referenz/sane-fujitsu/` (SANE-Backend, nur lesen)
- Protokollreferenz Canon: `Referenz/sane-pixma/` (SANE-Backend pixma, nur lesen, Herkunft in `HERKUNFT.md`)
- Paket: `Package/` (`ScannerKit`, `scanr-cli`)

## Bauen und testen

`swift test --package-path Package`

Liegt das Repo in iCloud (`~/Documents`), scheitert das Signieren des Test-Bundles an Finder-Attributen. Dann einen Build-Ordner außerhalb nutzen: `--scratch-path /tmp/scanr-build`.

Zwei Testsuiten, zwei Befehle. Das Scheme `Scanr` (⌘U, Xcode-MCP `RunAllTests`) fährt nur die
App-Tests `ScanrTests`. Treiber, Bildverarbeitung, OCR und PDF (`ScannerKitTests`, rund 160
Tests) laufen nur mit `swift test`. Ein grünes ⌘U allein sagt über das Paket nichts. Das
Paket-Testziel ins Scheme einzutragen hat `xcodebuild` am 2026-10-23 nicht angenommen.

```
swift test --package-path Package --scratch-path /tmp/scanr-build
xcodebuild test -project Scanr.xcodeproj -scheme Scanr -destination 'platform=macOS'
```

## Regeln

- Kommentare und Texte für Nutzer auf Deutsch, kein Gedankenstrich als Satzzeichen.
- Commit-Messages auf Deutsch, am Ende `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`.
- Direkt auf `main` arbeiten, nach jeder Änderung committen.
- Wissen gehört in den Vault, nicht in diese Datei.

## Jede neue Version

Ansage vom 2026-12-19. Ablauf mit Befehlen: Vault `02 Projekte/Apps/Scanr/Veröffentlichen.md`. Zu jeder veröffentlichten Version gehört ein Eintrag in der
Versionshistorie auf comodin.com, ohne dass der Entwickler daran erinnern muss:

1. Im Repo `Webseiten/comodin.com` in `src/data/scanr-historie.json` den Eintrag anlegen
   (Version, Build, Datum, `veroeffentlicht: true`, Texte DE und EN nach Neu, Geändert, Behoben).
2. Dort auch Download-Knopf und Links auf den neuen Tag umstellen (Projektseite DE und EN,
   `hilfe/index.html`, `help/index.html`), bauen mit Node 24, committen.
3. Der Entwickler deployt selbst. Am Ende ausdrücklich daran erinnern, die comodin-Seiten zu
   deployen, und danach Historie und Download-Links live prüfen.

DMG ab 0.7 mit `scripts/dmg-gestalten.sh` (Hintergrund aus `scripts/dmg-hintergrund.swift`).
