// Zeichnet das Hintergrundbild des DMG-Fensters: links ein Feld im Verlauf des App-Symbols mit
// dem iX500 in Weiß, rechts auf hellem Grund Name, Pfeil zwischen den Symbolen und der Hinweis zum
// Installieren.
//
// Aufruf:  swift scripts/dmg-hintergrund.swift
// Ergebnis: scripts/dmg-hintergrund.tiff (1x und 2x in einer Datei, über tiffutil)
//
// Maße in Punkten, passend zu dmg-gestalten.sh: Fenster 680 × 428, Symbolgröße 100,
// Scanr.app bei (345, 215), Programme bei (565, 215). Rechts vom letzten Symbol braucht Finder rund
// 105 pt Platz, sonst zeigt er einen waagerechten Rollbalken. Wer hier etwas verschiebt, zieht die
// Positionen dort nach.

import AppKit

let breite: CGFloat = 680
// 428 statt 400: Wer in Finder die Pfadleiste eingeblendet hat, verliert unten 28 pt.
let hoehe: CGFloat = 428
let feld: CGFloat = 250

let werkzeuge = URL(fileURLWithPath: CommandLine.arguments[0]).deletingLastPathComponent()
let wurzel = werkzeuge.deletingLastPathComponent()
let symbolURL = wurzel.appendingPathComponent("AppIcon.icon/Assets/scanr-ix500.svg")
guard let symbol = NSImage(contentsOf: symbolURL) else { fatalError("Symbol nicht gefunden: \(symbolURL.path)") }

func farbe(_ hex: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: a)
}

// Farben aus icon.json von Scanr: Verlauf von (0, 0.569, 0.575) nach (0, 0.329, 0.575)
let verlaufOben = NSColor(srgbRed: 0.0, green: 0.56905, blue: 0.57462, alpha: 1)
let verlaufUnten = NSColor(srgbRed: 0.0, green: 0.32852, blue: 0.57488, alpha: 1)
let creme = farbe(0xF1F5F6)
let symbolfarbe = farbe(0xFFFFFF)
let tinte = farbe(0x1C2A31)
let grau = farbe(0x5A6870)
let linie = farbe(0xB2BEC4)
let akzent = farbe(0x00918F)

func text(_ s: String, _ schrift: NSFont, _ f: NSColor, abstand: CGFloat = 0) -> NSAttributedString {
    NSAttributedString(string: s, attributes: [.font: schrift, .foregroundColor: f, .kern: abstand])
}

func zeichnen() {
    // Hintergrund rechts
    creme.setFill()
    NSRect(x: 0, y: 0, width: breite, height: hoehe).fill()

    // Feld links im Verlauf des Symbols (oben gelb, unten orange; Kontext ist gespiegelt)
    NSGradient(starting: verlaufOben, ending: verlaufUnten)!
        .draw(in: NSRect(x: 0, y: 0, width: feld, height: hoehe), angle: 90)

    // Symbol, weiß eingefärbt
    let fb: CGFloat = 176
    let fh = fb * symbol.size.height / symbol.size.width
    let symbolRect = NSRect(x: (feld - fb) / 2 - 4, y: (400 - fh) / 2, width: fb, height: fh)
    let getoent = NSImage(size: symbol.size, flipped: false) { r in
        symbol.draw(in: r)
        symbolfarbe.set()
        r.fill(using: .sourceAtop)
        return true
    }
    getoent.draw(in: symbolRect, from: .zero, operation: .sourceOver, fraction: 0.95,
                 respectFlipped: true, hints: nil)

    let links: CGFloat = 300
    let rechts: CGFloat = 630

    // Name
    text("Scanr", .systemFont(ofSize: 40, weight: .bold), tinte).draw(at: NSPoint(x: links - 2, y: 44))

    // Linie mit Raute
    linie.setFill()
    NSRect(x: links, y: 108, width: rechts - links, height: 1).fill()
    let raute = NSBezierPath()
    raute.move(to: NSPoint(x: links, y: 101))
    raute.line(to: NSPoint(x: links + 6, y: 108.5))
    raute.line(to: NSPoint(x: links, y: 116))
    raute.line(to: NSPoint(x: links - 6, y: 108.5))
    raute.close()
    akzent.setFill()
    raute.fill()

    text("Dokumente · Fotos · Texterkennung", .monospacedSystemFont(ofSize: 12, weight: .regular), grau)
        .draw(at: NSPoint(x: links, y: 124))

    // Pfeil zwischen den Symbolen (Mitte 215)
    let y: CGFloat = 215
    var x: CGFloat = 405
    for i in 0..<4 {
        let k = NSRect(x: x, y: y - 6, width: 12, height: 12)
        if i == 3 { akzent.setFill(); k.fill() } else {
            linie.setStroke()
            let p = NSBezierPath(rect: k.insetBy(dx: 0.5, dy: 0.5)); p.lineWidth = 1; p.stroke()
        }
        x += 16
    }
    let schaft = NSBezierPath()
    schaft.move(to: NSPoint(x: x + 4, y: y)); schaft.line(to: NSPoint(x: x + 28, y: y))
    schaft.lineWidth = 2; tinte.setStroke(); schaft.stroke()
    let spitze = NSBezierPath()
    spitze.move(to: NSPoint(x: x + 36, y: y)); spitze.line(to: NSPoint(x: x + 26, y: y - 6))
    spitze.line(to: NSPoint(x: x + 26, y: y + 6)); spitze.close()
    tinte.setFill(); spitze.fill()

    // Hinweis
    linie.setFill()
    NSRect(x: links, y: 318, width: rechts - links, height: 1).fill()
    text("ZUM INSTALLIEREN AUF PROGRAMME ZIEHEN", .systemFont(ofSize: 11, weight: .medium), grau, abstand: 1.6)
        .draw(at: NSPoint(x: links, y: 332))
    text("Drag onto Programme to install", .systemFont(ofSize: 11, weight: .regular), linie.blended(withFraction: 0.3, of: grau)!)
        .draw(at: NSPoint(x: links, y: 352))
}

func bild(skala: CGFloat, nach url: URL) {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(breite * skala), pixelsHigh: Int(hoehe * skala),
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: breite, height: hoehe)
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    // Gespiegelt, damit y wie im Finder-Fenster von oben zählt
    let gespiegelt = NSGraphicsContext(cgContext: ctx.cgContext, flipped: true)
    NSGraphicsContext.current = gespiegelt
    // rep.size in Punkten: der Kontext skaliert schon selbst auf die Pixel
    ctx.cgContext.translateBy(x: 0, y: hoehe)
    ctx.cgContext.scaleBy(x: 1, y: -1)
    zeichnen()
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: url)
}

let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("scanr-dmg-hintergrund")
try? FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
let p1 = tmp.appendingPathComponent("hintergrund.png")
let p2 = tmp.appendingPathComponent("hintergrund@2x.png")
bild(skala: 1, nach: p1)
bild(skala: 2, nach: p2)

let ziel = werkzeuge.appendingPathComponent("dmg-hintergrund.tiff")
let t = Process()
t.executableURL = URL(fileURLWithPath: "/usr/bin/tiffutil")
t.arguments = ["-cathidpicheck", p1.path, p2.path, "-out", ziel.path]
try t.run(); t.waitUntilExit()
guard t.terminationStatus == 0 else { fatalError("tiffutil fehlgeschlagen") }
print("geschrieben: \(ziel.path)")
