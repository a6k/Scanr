# Scanr

A menu bar app that drives two scanners over USB: the Fujitsu ScanSnap iX500 (documents)
and the Canon CanoScan 9000F Mark II (photos on the glass). Press the scan button, get a
file on your Desktop. Nothing else runs in the background.

Scanr scans into files, nothing more. It talks to the scanners directly, without vendor
software or drivers, and it has no network code. Your scans go
from the USB cable to your Desktop, or a folder you choose, and nowhere else. There is no cloud, no account and
no update service.

## What it does with the ScanSnap iX500

- **Scan button on the device** starts a scan with the active profile. The menu bar
  icon offers the same, plus „Scan abbrechen“ while a scan runs.
- **Duplex**, blank pages removed, pages straightened and cropped to the paper. Receipts
  and business cards keep their real size instead of being padded to A4.
- **Text recognition** with Apple's Vision framework. PDFs get an invisible text layer,
  so you can search and copy text.
- **Reading direction**: a sheet fed upside down or sideways is turned the right way up,
  judged by its text. Pages without text stay as they came.
- **Three profiles** to start with, plus your own:
  - *Rechnungen*: 300 dpi, always black and white (1 bit), PDF. About 25 to 50 KB per
    A4 page.
  - *Auto*: 300 dpi, colour only on pages that have colour, PDF.
  - *Foto*: 600 dpi colour, one JPG per page.
- **File names** from a pattern, by default `2026-10-22 scan 01.pdf`.
- **Output folder** is the Desktop unless you pick another one in the settings. macOS asks
  for access when you change it, not at the first scan.
- If a sheet double-feeds or jams, the pages read so far are saved and the message
  tells you which sheet to put back.

## What it does with the CanoScan 9000F Mark II

- **Auto Scan button on the device** starts a scan of the photos lying on the glass. No
  other button of the scanner starts a scan.
- **Each photo is detected, straightened, cropped and saved as its own JPEG.** On every run
  an overview file (150 dpi) of the whole glass is saved next to them.
- If no photo is found, or the photos overlap, the whole scan is saved instead.
- **Settings**: resolution 300, 600 or 1200 dpi, JPEG quality, and a fixed rotation (none,
  90 degrees left, 90 degrees right, 180 degrees).
- Only one scanner can be connected at a time. At 1200 dpi a scan takes about 100 seconds
  and needs about 1.3 GB of memory.

The user interface is in German.

## Requirements

- macOS 26 or later
- Fujitsu ScanSnap iX500 or Canon CanoScan 9000F Mark II, connected by USB (one at a time)
- Vendor software that holds the scanner must not be running. Scanr shows
  „Von einem anderen Programm belegt“ in that case.

Other models are not supported. The iX500 has quirks (it only delivers colour,
grey and black and white are computed in software; some status queries lock it up) that
Scanr handles specifically.

## Download

Signed and notarized builds are on the
[Releases](https://github.com/a6k/Scanr/releases) page. Open the DMG and drag Scanr
into Programme/Applications.

## Building

```bash
git clone https://github.com/a6k/Scanr.git
cd Scanr
swift test --package-path Package --scratch-path /tmp/scanr-build
```

The driver, image processing, OCR and PDF output live in the Swift package
`Package/` (ScannerKit) and are tested without the scanner. The app target in
`Scanr.xcodeproj` is the menu bar UI on top of it.

To sign with your own team, create `Local.xcconfig` next to `Signing.xcconfig`:

```
DEVELOPMENT_TEAM = <your ten-character team ID>
```

The file is ignored by git. A pre-commit hook in `scripts/githooks` blocks team IDs from
being committed; enable it with `git config core.hooksPath scripts/githooks`.

`scanr-cli` in the package is a command line tool for working on the protocol:
`inquiry`, `caps`, `ghs`, `status --watch`, `scan`, `job`. Do not send MODE SENSE page 0x3D to
an iX500: it locks the device until it is power-cycled.

## Credits and licence

The USB protocol is ported from the `fujitsu` backend of
[SANE](https://gitlab.com/sane-project/backends) (`backend/fujitsu.c`, by Randolph Bentson,
Frederik Ramm, Oliver Schirrmeister, m. allan noah and others), which is licensed under GPL-2.0-or-later. A copy of the backend is kept in
`Referenz/sane-fujitsu/` for reference.

The CanoScan driver is written in Swift after the `pixma` backend of SANE
(`backend/pixma/`, by Wittawat Yamwong, Nicolas Martin, Rolf Bensch and others), also licensed under
GPL-2.0-or-later. The files it follows are kept in `Referenz/sane-pixma/`, with their
origin in `HERKUNFT.md`.

Scanr is licensed under the GNU General Public License, version 3 or later. See
[LICENSE](LICENSE).

Scanr is not affiliated with Fujitsu, PFU, Ricoh or Canon. ScanSnap and CanoScan are the trademarks of their owners.
