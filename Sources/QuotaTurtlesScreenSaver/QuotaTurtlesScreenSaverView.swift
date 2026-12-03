import AppKit
import Foundation
import ScreenSaver

private struct SaverModelSlice: Codable {
    var id: String
    var name: String
    var windowName: String
    var remainingPercent: Double?
    var resetsAt: Date?
    var limitWindowSeconds: Int?
    var isActive: Bool
    var activeModelName: String?
}

private struct SaverTurtle: Codable {
    var id: String
    var providerID: String
    var title: String
    var windowName: String
    var remainingPercent: Double?
    var resetsAt: Date?
    var stale: Bool
    var tucked: Bool
    var unconfigured: Bool
    var shellRed: Double
    var shellGreen: Double
    var shellBlue: Double
    var workLevel: Int
    var workIntensity: Double
    var workLabel: String
    var asleep: Bool
    var workingAtHome: Bool? = nil
    var insideNest: Bool { tucked || asleep || workingAtHome == true }
    var activeTask: String?
    var modelSlices: [SaverModelSlice]?
}

private struct SaverSky: Codable {
    var weather: String
    var temperature: Double?
    var place: String
    var isDay: Bool
    var known: Bool
}

private struct SaverState: Codable {
    var updatedAt: Date
    var uiLanguage: String
    var isEnglish: Bool
    var turtles: [SaverTurtle]
    var sky: SaverSky
}

private struct SaverWalker {
    var id: String
    var x: CGFloat
    var y: CGFloat
    var vx: CGFloat
    var vy: CGFloat
    var phase: CGFloat
}

@objc(QuotaTurtlesScreenSaverView)
final class QuotaTurtlesScreenSaverView: ScreenSaverView {
    private var state: SaverState?
    private var walkers: [String: SaverWalker] = [:]
    private var lastReload = Date.distantPast
    private var lastFrame = Date()

    override init?(frame: NSRect, isPreview: Bool) {
        super.init(frame: frame, isPreview: isPreview)
        animationTimeInterval = 1.0 / 30.0
        reloadState(force: true)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        animationTimeInterval = 1.0 / 30.0
        reloadState(force: true)
    }

    override var hasConfigureSheet: Bool { false }
    override var configureSheet: NSWindow? { nil }

    override func startAnimation() {
        super.startAnimation()
        lastFrame = Date()
        reloadState(force: true)
    }

    override func animateOneFrame() {
        let now = Date()
        let dt = CGFloat(min(0.1, max(0.005, now.timeIntervalSince(lastFrame))))
        lastFrame = now
        if now.timeIntervalSince(lastReload) >= 3.0 {
            reloadState(force: false)
        }
        stepWalkers(dt: dt)
        needsDisplay = true
    }

    private func reloadState(force: Bool) {
        lastReload = Date()
        let fm = FileManager.default
        var candidates: [URL] = []
        if let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            candidates.append(appSupport.appendingPathComponent("QuotaTurtles/live-state.json"))
        }
        candidates.append(fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/QuotaTurtles/live-state.json"))

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        for url in candidates {
            if let data = try? Data(contentsOf: url),
               let decoded = try? decoder.decode(SaverState.self, from: data) {
                state = decoded
                return
            }
        }
        if force && state == nil {
            state = nil
        }
    }

    private func currentTurtles() -> (turtles: [SaverTurtle], sky: SaverSky, isEnglish: Bool) {
        if let state {
            return (state.turtles, state.sky, state.isEnglish)
        }
        let isEnglish = !(Locale.preferredLanguages.first ?? "zh").lowercased().hasPrefix("zh")
        let hour = Calendar.current.component(.hour, from: Date())
        let isDay = hour >= 6 && hour < 18
        return ([], SaverSky(weather: "partly", temperature: nil, place: "", isDay: isDay, known: false), isEnglish)
    }

    private func stepWalkers(dt: CGFloat) {
        let (turtles, _, _) = currentTurtles()
        let active = turtles.filter { !$0.insideNest }
        let activeIDs = Set(active.map(\.id))
        walkers = walkers.filter { activeIDs.contains($0.key) }

        let s = max(0.35, min(1.3, bounds.width / 1280.0))
        let minX = bounds.width * 0.10
        let maxX = bounds.width * 0.88
        let minY = bounds.height * 0.18
        let maxY = bounds.height * 0.62

        for (idx, t) in active.enumerated() {
            var w = walkers[t.id] ?? {
                let angle = CGFloat((idx * 67 + 25) % 360) * .pi / 180
                let fx = CGFloat((idx * 29 + 18) % 70) / 100.0 + 0.15
                let fy = CGFloat((idx * 41 + 22) % 40) / 100.0 + 0.20
                return SaverWalker(
                    id: t.id,
                    x: bounds.width * fx,
                    y: bounds.height * fy,
                    vx: cos(angle),
                    vy: sin(angle),
                    phase: CGFloat(idx) * 1.4
                )
            }()
            let speedMult: CGFloat = 1.0 + CGFloat(t.workIntensity) * 1.25
            let speed = 58 * s * speedMult
            w.x += w.vx * speed * dt
            w.y += w.vy * speed * dt
            if w.x < minX { w.x = minX; w.vx = abs(w.vx) }
            if w.x > maxX { w.x = maxX; w.vx = -abs(w.vx) }
            if w.y < minY { w.y = minY; w.vy = abs(w.vy) }
            if w.y > maxY { w.y = maxY; w.vy = -abs(w.vy) }
            w.phase += dt * 2 * .pi * (1.1 + CGFloat(t.workIntensity) * 1.2)
            walkers[t.id] = w
        }
    }

    override func draw(_ rect: NSRect) {
        let now = Date()
        let time = CGFloat(now.timeIntervalSinceReferenceDate)
        let (turtles, sky, isEnglish) = currentTurtles()
        let s = max(0.32, min(1.35, bounds.width / 1280.0))

        // 1. Rich sky backdrop (respects macOS Lock Screen clock legibility at top center)
        let topColor = sky.isDay
            ? NSColor(calibratedRed: 0.08, green: 0.16, blue: 0.32, alpha: 1)
            : NSColor(calibratedRed: 0.03, green: 0.05, blue: 0.12, alpha: 1)
        let midColor = sky.isDay
            ? NSColor(calibratedRed: 0.12, green: 0.27, blue: 0.45, alpha: 1)
            : NSColor(calibratedRed: 0.07, green: 0.12, blue: 0.24, alpha: 1)
        let bottomColor = NSColor(calibratedRed: 0.05, green: 0.14, blue: 0.20, alpha: 1)
        NSGradient(colors: [bottomColor, midColor, topColor])?.draw(in: bounds, angle: 90)

        // Subtle starry sky
        for k in 0..<28 {
            let fx = CGFloat((k * 73 + 11) % 97) / 97.0
            let fy = CGFloat((k * 43 + 19) % 55) / 100.0 + 0.42
            let alpha = (sky.isDay ? 0.16 : 0.45) + 0.35 * sin(time * 1.6 + CGFloat(k))
            NSColor(calibratedWhite: 1, alpha: max(0.05, alpha)).setFill()
            let r = (k % 4 == 0 ? 1.8 : 1.1) * s
            NSBezierPath(ovalIn: NSRect(x: bounds.width * fx - r, y: bounds.height * fy - r, width: 2 * r, height: 2 * r)).fill()
        }

        // Kawaii Sun / Moon in upper-right (away from center Lock Screen clock)
        let celestial = NSPoint(x: bounds.width * 0.84, y: bounds.height * 0.78)
        drawCelestial(at: celestial, radius: 28 * s, isDay: sky.isDay, time: time)

        // Precipitation if rainy/snowy
        if sky.weather == "rain" || sky.weather == "thunder" {
            NSColor(calibratedRed: 0.65, green: 0.82, blue: 1, alpha: 0.45).setStroke()
            for k in 0..<45 {
                let fx = CGFloat((k * 61) % 97) / 97.0
                let x = bounds.width * fx
                let y = bounds.height - ((time * 320 * s + CGFloat(k) * 41 * s).truncatingRemainder(dividingBy: bounds.height))
                let drop = NSBezierPath()
                drop.lineWidth = 1.4 * s
                drop.move(to: NSPoint(x: x, y: y))
                drop.line(to: NSPoint(x: x - 4 * s, y: y - 14 * s))
                drop.stroke()
            }
        } else if sky.weather == "snow" {
            NSColor(calibratedWhite: 1, alpha: 0.7).setFill()
            for k in 0..<38 {
                let fx = CGFloat((k * 61) % 97) / 97.0
                let y = bounds.height - ((time * 34 * s + CGFloat(k) * 29 * s).truncatingRemainder(dividingBy: bounds.height))
                let x = bounds.width * fx + sin(time + CGFloat(k)) * 8 * s
                let r: CGFloat = (k % 3 == 0 ? 2.8 : 1.8) * s
                NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)).fill()
            }
        }

        // 2. Woven Nest on the bottom-right with sleepers & eggs
        let nestCenter = NSPoint(x: bounds.width * 0.82, y: bounds.height * 0.22)
        let inside = turtles.filter(\.insideNest)
        drawNest(at: nestCenter, inside: inside, scale: s * 1.15, time: time, isEnglish: isEnglish, now: now)

        // 3. Crawling working/active turtles
        for t in turtles where !t.insideNest {
            guard let w = walkers[t.id] else { continue }
            drawTurtle(t, at: NSPoint(x: w.x, y: w.y), heading: atan2(w.vy, w.vx), phase: w.phase, scale: s * 1.25, time: time, isEnglish: isEnglish)
        }

        // 4. Liquid-Glass Quota HUD Card (bottom-left, clear of top clock & right nest)
        if !isPreview || bounds.width >= 260 {
            drawHUDCard(turtles: turtles, sky: sky, isEnglish: isEnglish, scale: s, now: now)
        }
    }

    private func drawCelestial(at c: NSPoint, radius r: CGFloat, isDay: Bool, time: CGFloat) {
        if isDay {
            let rayColor = NSColor(calibratedRed: 1.0, green: 0.72, blue: 0.28, alpha: 0.9)
            rayColor.setFill()
            for k in 0..<10 {
                let a = CGFloat(k) / 10 * 2 * .pi + time * 0.18
                let ray = NSBezierPath()
                ray.move(to: NSPoint(x: c.x + cos(a - 0.18) * r * 1.08, y: c.y + sin(a - 0.18) * r * 1.08))
                ray.line(to: NSPoint(x: c.x + cos(a) * r * 1.48, y: c.y + sin(a) * r * 1.48))
                ray.line(to: NSPoint(x: c.x + cos(a + 0.18) * r * 1.08, y: c.y + sin(a + 0.18) * r * 1.08))
                ray.close()
                ray.fill()
            }
            let disc = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            NSGradient(starting: NSColor(calibratedRed: 1.0, green: 0.94, blue: 0.45, alpha: 1),
                       ending: NSColor(calibratedRed: 1.0, green: 0.76, blue: 0.24, alpha: 1))?.draw(in: disc, relativeCenterPosition: NSPoint(x: -0.25, y: 0.3))
        } else {
            let disc = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            NSGradient(starting: NSColor(calibratedRed: 1.0, green: 0.97, blue: 0.80, alpha: 1),
                       ending: NSColor(calibratedRed: 0.98, green: 0.86, blue: 0.54, alpha: 1))?.draw(in: disc, relativeCenterPosition: NSPoint(x: 0.25, y: 0.25))
        }
    }

    private func drawNest(at c: NSPoint, inside: [SaverTurtle], scale s: CGFloat, time: CGFloat, isEnglish: Bool, now: Date) {
        let outer = NSRect(x: c.x - 110 * s, y: c.y - 44 * s, width: 220 * s, height: 88 * s)
        let inner = NSRect(x: c.x - 82 * s, y: c.y - 24 * s, width: 164 * s, height: 52 * s)
        NSColor(calibratedWhite: 0, alpha: 0.25).setFill()
        NSBezierPath(ovalIn: outer.offsetBy(dx: 2 * s, dy: -6 * s)).fill()

        let ring = NSBezierPath(ovalIn: outer)
        ring.append(NSBezierPath(ovalIn: inner).reversed)
        NSGradient(starting: NSColor(calibratedRed: 0.74, green: 0.52, blue: 0.24, alpha: 1),
                   ending: NSColor(calibratedRed: 0.94, green: 0.78, blue: 0.46, alpha: 1))?.draw(in: ring, angle: 90)
        NSGradient(starting: NSColor(calibratedRed: 0.90, green: 0.77, blue: 0.54, alpha: 1),
                   ending: NSColor(calibratedRed: 0.97, green: 0.88, blue: 0.70, alpha: 1))?.draw(in: NSBezierPath(ovalIn: inner), angle: -90)

        for (i, item) in inside.prefix(4).enumerated() {
            let x = c.x + (CGFloat(i) - CGFloat(min(inside.count, 4) - 1) / 2.0) * 34 * s
            let y = c.y - 4 * s
            if item.tucked {
                let w = 22 * s, h = 29 * s
                let egg = NSBezierPath(ovalIn: NSRect(x: x - w / 2, y: y, width: w, height: h))
                NSGradient(starting: NSColor(calibratedRed: 0.95, green: 0.91, blue: 0.80, alpha: 1),
                           ending: NSColor(calibratedWhite: 1, alpha: 1))?.draw(in: egg, angle: 65)
                NSColor(calibratedRed: item.shellRed, green: item.shellGreen, blue: item.shellBlue, alpha: 0.85).setFill()
                NSBezierPath(ovalIn: NSRect(x: x - 4 * s, y: y + h * 0.4, width: 8 * s, height: 8 * s)).fill()
            } else if item.workingAtHome == true {
                drawTurtle(item, at: NSPoint(x: x, y: y + 7 * s), heading: 0, phase: 0,
                           scale: s * 0.58, time: time, isEnglish: isEnglish)
                ("💻" as NSString).draw(at: NSPoint(x: x + 9 * s, y: y),
                                        withAttributes: [.font: NSFont.systemFont(ofSize: 9 * s)])
            } else {
                let shell = NSColor(calibratedRed: item.shellRed, green: item.shellGreen, blue: item.shellBlue, alpha: 1)
                shell.setFill()
                NSBezierPath(ovalIn: NSRect(x: x - 12 * s, y: y, width: 24 * s, height: 17 * s)).fill()
                let float = (time + CGFloat(i)).truncatingRemainder(dividingBy: 3) / 3
                ("💤" as NSString).draw(at: NSPoint(x: x + 6 * s + float * 3 * s, y: y + 14 * s + float * 6 * s),
                                       withAttributes: [.font: NSFont.systemFont(ofSize: 10 * s)])
            }
        }
        _ = now
    }

    private func drawTurtle(_ item: SaverTurtle, at point: NSPoint, heading: CGFloat, phase g: CGFloat, scale s: CGFloat, time: CGFloat, isEnglish: Bool) {
        let facingLeft = cos(heading) < 0
        let bob = abs(sin(g)) * 1.5 * s
        let shell = NSColor(calibratedRed: item.shellRed, green: item.shellGreen, blue: item.shellBlue, alpha: 1)
        let skin = shell.blended(withFraction: 0.45, of: NSColor(calibratedRed: 0.98, green: 0.95, blue: 0.86, alpha: 1)) ?? shell

        // Work intensity aura
        if item.workLevel >= 3 {
            NSColor(calibratedRed: 1.0, green: 0.55, blue: 0.12, alpha: 0.26 + 0.1 * sin(time * 10)).setFill()
            NSBezierPath(ovalIn: NSRect(x: point.x - 30 * s, y: point.y - 16 * s + bob, width: 60 * s, height: 38 * s)).fill()
        } else if item.workLevel == 2 {
            NSColor(calibratedRed: 0.28, green: 0.78, blue: 1.0, alpha: 0.22).setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: point.x - 26 * s, y: point.y - 14 * s + bob, width: 52 * s, height: 34 * s))
            ring.lineWidth = 2 * s
            ring.stroke()
        }

        // Shadow
        NSColor(calibratedWhite: 0, alpha: 0.22).setFill()
        NSBezierPath(ovalIn: NSRect(x: point.x - 16 * s, y: point.y - 18 * s, width: 32 * s, height: 8 * s)).fill()

        NSGraphicsContext.saveGraphicsState()
        let tr = NSAffineTransform()
        tr.translateX(by: point.x, yBy: point.y + bob)
        tr.scaleX(by: s * (facingLeft ? -1 : 1), yBy: s)
        tr.concat()

        // Legs
        skin.setFill()
        for (lx, ph) in [(9.0, g), (-10.0, g + .pi)] as [(CGFloat, CGFloat)] {
            let swing = sin(ph) * 0.45
            NSGraphicsContext.saveGraphicsState()
            let lt = NSAffineTransform()
            lt.translateX(by: lx, yBy: -6)
            lt.rotate(byRadians: -swing)
            lt.concat()
            NSBezierPath(roundedRect: NSRect(x: -3, y: -9, width: 6.5, height: 11), xRadius: 3, yRadius: 3).fill()
            NSGraphicsContext.restoreGraphicsState()
        }

        // Shell + Plastron
        NSColor(calibratedRed: 0.96, green: 0.91, blue: 0.78, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: -15, y: -8, width: 30, height: 16)).fill()
        shell.setFill()
        NSBezierPath(ovalIn: NSRect(x: -16, y: -6, width: 32, height: 24)).fill()
        NSColor(calibratedWhite: 1, alpha: 0.28).setFill()
        NSBezierPath(ovalIn: NSRect(x: -6, y: 6, width: 10, height: 6)).fill()

        // Head
        skin.setFill()
        NSBezierPath(ovalIn: NSRect(x: 11, y: -2, width: 14, height: 12)).fill()
        NSColor.white.setFill()
        NSBezierPath(ovalIn: NSRect(x: 17, y: 3, width: 4.5, height: 4.5)).fill()
        NSColor(calibratedWhite: 0.1, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: 18.8, y: 4, width: 2, height: 2)).fill()

        NSGraphicsContext.restoreGraphicsState()

        // Sweat/steam when working
        if item.workLevel >= 2 {
            NSColor(calibratedRed: 0.45, green: 0.80, blue: 1.0, alpha: 0.9).setFill()
            let wob = sin(time * 10) * 3 * s
            NSBezierPath(ovalIn: NSRect(x: point.x + 17 * s, y: point.y + 13 * s + wob, width: 4 * s, height: 6 * s)).fill()
        }
        if item.workLevel >= 3 {
            NSColor(calibratedWhite: 1, alpha: 0.55).setFill()
            let lift = (time * 18).truncatingRemainder(dividingBy: 14) * s
            NSBezierPath(ovalIn: NSRect(x: point.x - 4 * s, y: point.y + 22 * s + lift, width: 7 * s, height: 7 * s)).fill()
        }

        // Compact floating tag
        let font = NSFont.systemFont(ofSize: 10.5 * s, weight: .semibold)
        let displayedSlice = alternatingSlice(for: item)
        var tagParts = [item.title]
        if let displayedSlice {
            let pctText = displayedSlice.remainingPercent.map { "\(Int($0.rounded()))%" } ?? "—"
            tagParts.append("\(displayedSlice.isActive ? "✦ " : "")\(displayedSlice.name) \(pctText)")
        } else if let pct = item.remainingPercent {
            tagParts.append("\(Int(pct.rounded()))%")
        }
        var tag = tagParts.joined(separator: " · ")
        if item.workLevel > 0 {
            tag += " \(workEmoji(item.workLevel))"
        }
        let sz = (tag as NSString).size(withAttributes: [.font: font])
        let rect = NSRect(x: point.x - sz.width / 2 - 7 * s, y: point.y + 25 * s, width: sz.width + 14 * s, height: sz.height + 6 * s)
        NSColor(calibratedWhite: 0.05, alpha: 0.72).setFill()
        let tagPath = NSBezierPath(roundedRect: rect, xRadius: 7 * s, yRadius: 7 * s)
        tagPath.fill()
        if displayedSlice?.isActive == true {
            NSColor(calibratedRed: 0.76, green: 0.46, blue: 1.0, alpha: 0.94).setStroke()
            tagPath.lineWidth = 1.4 * s
            tagPath.stroke()
        }
        (tag as NSString).draw(at: NSPoint(x: rect.minX + 7 * s, y: rect.minY + 3 * s), withAttributes: [.font: font, .foregroundColor: NSColor.white])
        _ = isEnglish
    }

    private func alternatingSlice(for item: SaverTurtle) -> SaverModelSlice? {
        guard let slices = item.modelSlices, !slices.isEmpty else { return nil }
        let slot = Int(floor(Date().timeIntervalSinceReferenceDate / 3.5))
        let idx = ((slot % slices.count) + slices.count) % slices.count
        return slices[idx]
    }

    private func drawHUDCard(turtles: [SaverTurtle], sky: SaverSky, isEnglish: Bool, scale s: CGFloat, now: Date) {
        let rows = max(1, turtles.count)
        let cardW = 530 * s
        let rowH = 34 * s
        let headerH = 44 * s
        let cardH = headerH + CGFloat(rows) * rowH + 18 * s
        let card = NSRect(x: 36 * s, y: 36 * s, width: cardW, height: cardH)

        NSColor(calibratedWhite: 0.06, alpha: 0.72).setFill()
        NSBezierPath(roundedRect: card, xRadius: 18 * s, yRadius: 18 * s).fill()
        NSColor(calibratedWhite: 1, alpha: 0.24).setStroke()
        let border = NSBezierPath(roundedRect: card, xRadius: 18 * s, yRadius: 18 * s)
        border.lineWidth = 1.2 * s
        border.stroke()

        var title = isEnglish ? "🐢 QuotaTurtles · Lock Screen" : "🐢 QuotaTurtles · 锁屏实时额度"
        if sky.known, let temp = sky.temperature {
            title += String(format: "  ·  %.0f°C", temp)
        }
        let hFont = NSFont.systemFont(ofSize: 14 * s, weight: .bold)
        (title as NSString).draw(at: NSPoint(x: card.minX + 16 * s, y: card.maxY - 29 * s),
                                 withAttributes: [.font: hFont, .foregroundColor: NSColor.white])

        let rFont = NSFont.systemFont(ofSize: 12 * s, weight: .medium)
        let mFont = NSFont.systemFont(ofSize: 9.8 * s, weight: .semibold)
        let sFont = NSFont.systemFont(ofSize: 10.8 * s, weight: .regular)
        for (i, t) in turtles.enumerated() {
            let y = card.maxY - headerH - CGFloat(i + 1) * rowH + 6 * s
            let slice = alternatingSlice(for: t)
            let pctValue = slice?.remainingPercent ?? t.remainingPercent
            let resetsValue = slice?.resetsAt ?? t.resetsAt

            NSColor(calibratedRed: t.shellRed, green: t.shellGreen, blue: t.shellBlue, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: card.minX + 16 * s, y: y + 6 * s, width: 11 * s, height: 11 * s)).fill()

            (t.title as NSString).draw(at: NSPoint(x: card.minX + 34 * s, y: y + 4 * s),
                                       withAttributes: [.font: rFont, .foregroundColor: NSColor.white])

            if let slice {
                let chipTitle = slice.isActive ? "✦ \(slice.name)" : slice.name
                let cSize = (chipTitle as NSString).size(withAttributes: [.font: mFont])
                let chipRect = NSRect(x: card.minX + 186 * s, y: y + 3.5 * s, width: cSize.width + 10 * s, height: 16 * s)
                let fill = slice.isActive
                    ? NSColor(calibratedRed: 0.62, green: 0.24, blue: 0.96, alpha: 0.95)
                    : NSColor(calibratedWhite: 1, alpha: 0.16)
                fill.setFill()
                NSBezierPath(roundedRect: chipRect, xRadius: 5 * s, yRadius: 5 * s).fill()
                (chipTitle as NSString).draw(at: NSPoint(x: chipRect.minX + 5 * s, y: chipRect.minY + 1.5 * s),
                                             withAttributes: [.font: mFont, .foregroundColor: NSColor.white])
            }

            let bar = NSRect(x: card.minX + 278 * s, y: y + 7 * s, width: 88 * s, height: 8 * s)
            NSColor(calibratedWhite: 1, alpha: 0.18).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 4 * s, yRadius: 4 * s).fill()
            if let pct = pctValue {
                var fill = bar
                fill.size.width = bar.width * CGFloat(min(100, max(0, pct)) / 100.0)
                let color: NSColor
                if pct > 50 { color = NSColor(calibratedRed: 0.35, green: 0.88, blue: 0.50, alpha: 1) }
                else if pct >= 20 { color = NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.28, alpha: 1) }
                else { color = NSColor(calibratedRed: 0.96, green: 0.38, blue: 0.34, alpha: 1) }
                color.setFill()
                NSBezierPath(roundedRect: fill, xRadius: 4 * s, yRadius: 4 * s).fill()
            }

            let right: String
            if t.tucked, let resets = resetsValue {
                right = "🥚 " + respawnCountdown(until: resets, now: now, isEnglish: isEnglish)
            } else if t.workLevel > 0 {
                let pct = pctValue.map { "\(Int($0.rounded()))%" } ?? "—"
                right = (t.workingAtHome == true ? "🏠 " : "") + "\(workEmoji(t.workLevel)) \(pct)"
            } else if let pct = pctValue {
                right = (t.asleep ? "💤 " : "") + "\(Int(pct.rounded()))%"
            } else {
                right = "—"
            }
            (right as NSString).draw(at: NSPoint(x: bar.maxX + 10 * s, y: y + 4 * s),
                                     withAttributes: [.font: sFont, .foregroundColor: NSColor(calibratedWhite: 0.92, alpha: 1)])
        }
    }

    private func workEmoji(_ level: Int) -> String {
        switch level {
        case 1: return "⚡"
        case 2: return "🔨"
        case 3: return "🔥"
        default: return "🐢"
        }
    }

    private func respawnCountdown(until date: Date, now: Date, isEnglish: Bool) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded(.down))
        if isEnglish {
            if seconds <= 0 { return "Respawning soon" }
            if seconds < 60 { return "Respawns in <1m" }
            let m = seconds / 60, h = m / 60, d = h / 24
            if m < 60 { return "Respawns in \(m)m" }
            if h < 24 { return m % 60 == 0 ? "Respawns in \(h)h" : "Respawns in \(h)h \(m % 60)m" }
            return h % 24 == 0 ? "Respawns in \(d)d" : "Respawns in \(d)d \(h % 24)h"
        }
        if seconds <= 0 { return "即将重生" }
        if seconds < 60 { return "不到 1 分钟后重生" }
        let m = seconds / 60, h = m / 60, d = h / 24
        if m < 60 { return "\(m) 分钟后重生" }
        if h < 24 { return m % 60 == 0 ? "\(h) 小时后重生" : "\(h) 小时 \(m % 60) 分后重生" }
        return h % 24 == 0 ? "\(d) 天后重生" : "\(d) 天 \(h % 24) 小时后重生"
    }
}
