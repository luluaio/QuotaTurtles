#if canImport(AppKit)
import AppKit
import QuotaTurtlesCore

/// Nest position, turtles the user sent home by hand, and who is inside. Persisted in UserDefaults.
@MainActor
final class NestStore {
    private let defaults = UserDefaults.standard
    private let xKey = "QuotaTurtles.nest.x"
    private let yKey = "QuotaTurtles.nest.y"
    private let manualKey = "QuotaTurtles.nest.manual"
    private let insideKey = "QuotaTurtles.nest.inside"
    private var cachedManual: Set<String>?
    var onManualChange: (() -> Void)?

    var center: CGPoint? {
        get {
            guard defaults.object(forKey: xKey) != nil else { return nil }
            return CGPoint(x: defaults.double(forKey: xKey), y: defaults.double(forKey: yKey))
        }
        set {
            if let newValue {
                defaults.set(Double(newValue.x), forKey: xKey)
                defaults.set(Double(newValue.y), forKey: yKey)
            } else {
                defaults.removeObject(forKey: xKey)
                defaults.removeObject(forKey: yKey)
            }
        }
    }

    var manual: Set<String> {
        get {
            if let cachedManual { return cachedManual }
            let value = Set(defaults.stringArray(forKey: manualKey) ?? [])
            cachedManual = value
            return value
        }
        set {
            guard newValue != manual else { return }
            cachedManual = newValue
            defaults.set(Array(newValue).sorted(), forKey: manualKey)
            onManualChange?()
        }
    }

    var eggs: Set<String> {
        get { Set(defaults.stringArray(forKey: "QuotaTurtles.nest.eggs") ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: "QuotaTurtles.nest.eggs") }
    }

    var inside: Set<String> {
        get { Set(defaults.stringArray(forKey: insideKey) ?? []) }
        set { defaults.set(Array(newValue).sorted(), forKey: insideKey) }
    }
}

/// Where a turtle is relative to the nest.
enum NestPhase: Equatable {
    case outside
    case queuedIn            // walking to / waiting in the line in front of the entrance
    case entering(Date)      // squeezing through the entrance
    case inside
    case queuedOut           // inside, waiting for the entrance to be free
    case exiting(Date)       // emerging from the entrance
    case hatching(Date)      // egg cracks open inside the nest once quota is back
}

/// Two turtles meeting for a rich choreographed interaction: approach → action (handoff / high-five / peek) → talk → celebrate → part.
struct Meeting {
    enum Stage { case approach, action, talk, celebrate, part }
    var kind: InteractionKind
    var speaker: String
    var listener: String
    var text: String
    var reply: String
    var stage: Stage = .approach
    var stageStart: Date
    var leftID: String = ""
    var meetY: Double = 0
    var meetX: Double = 0
}

struct PendingMeeting {
    var cue: InteractionCue
    var expiresAt: Date
}

struct InteractionFX {
    enum Kind { case parcel, confetti, heart }
    var kind: Kind
    var from: Vec2
    var to: Vec2
    var progress: CGFloat
    var seed: Int
}

/// Per-turtle gait / behaviour state that only matters for the animation.
struct Gait {
    var phase: Double = 0          // leg cycle, radians
    var pauseUntil = Date.distantPast
    var nextPause = Date().addingTimeInterval(Double.random(in: 4...10))
    var seed = Double.random(in: 0...100)
}

@MainActor
final class OverlayController {
    private let model: AppModel
    private var windows: [String: ClickThroughWindow] = [:]
    private var bodies: [String: [TurtleBody]] = [:]
    private var happyUntil: [String: Date] = [:]
    private var lastRemaining: [String: Double] = [:]
    private var gaits: [String: Gait] = [:]
    private var facings: [String: FacingState] = [:]
    private var timer: Timer?
    private var timerPace: TimerPace = .idle
    private var lastTick = Date()
    let nest = NestStore()
    private var phases: [String: NestPhase] = [:]
    private var queue: [String] = []           // FIFO through the single entrance
    private var gateFreeAt = Date.distantPast
    private var draggingID: String?
    private var draggingNest = false
    private var seenIDs: Set<String> = []
    private var meetings: [Meeting] = []
    private var pendingMeetings: [PendingMeeting] = []
    private var meetingBubbles: [String: String] = [:]
    private var activeFX: [InteractionFX] = []
    private var lastPeekAt = Date.distantPast
    private var demoHatch: (id: String, start: Date)?
    private var lastDemoCheck = Date.distantPast
    private weak var previewMenu: NSMenu?
    static let hatchSeconds: TimeInterval = 2.8

    static let portalSeconds: TimeInterval = 1.3

    /// Where the user is typing: turtles, labels and bubbles stay out of it.
    private var focusGuard: FocusGuard { model.focusGuard }

    /// No-go zone in "turtle centre" space: the field plus a 60 pt margin (120 px on Retina), grown by the
    /// turtle's footprint (its body, name plate and speech bubble sit above the centre).
    private func noGoZone() -> CGRect? {
        guard let field = focusGuard.field else { return nil }
        let zone = field.insetBy(dx: -60, dy: -60)
        let k = CGFloat(model.config.turtleScale)
        return CGRect(x: zone.minX - 70 * k, y: zone.minY - 150 * k, width: zone.width + 140 * k, height: zone.height + 180 * k)
    }

    private func clampedInner(_ bounds: ScreenRect, _ padding: EdgePadding) -> (minX: Double, maxX: Double, minY: Double, maxY: Double) {
        var minX = bounds.x + padding.left
        var maxX = bounds.x + bounds.width - padding.right
        var minY = bounds.y + padding.bottom
        var maxY = bounds.y + bounds.height - padding.top
        if maxX < minX {
            let mid = bounds.x + bounds.width / 2
            minX = mid
            maxX = mid
        }
        if maxY < minY {
            let mid = bounds.y + bounds.height / 2
            minY = mid
            maxY = mid
        }
        return (minX, maxX, minY, maxY)
    }

    /// Nearest point outside the no-go zone that lies inside the simulation's safe inner bounds (never fights EdgePadding).
    private func exitPoint(from p: Vec2, zone: CGRect, bounds: ScreenRect, padding: EdgePadding) -> Vec2? {
        let inner = clampedInner(bounds, padding)
        let candidates = [
            Vec2(x: Double(zone.minX) - 8, y: p.y), Vec2(x: Double(zone.maxX) + 8, y: p.y),
            Vec2(x: p.x, y: Double(zone.minY) - 8), Vec2(x: p.x, y: Double(zone.maxY) + 8),
        ]
        let ok = candidates.filter { c in
            c.x >= inner.minX && c.x <= inner.maxX && c.y >= inner.minY && c.y <= inner.maxY
        }
        if let best = ok.min(by: { hypot($0.x - p.x, $0.y - p.y) < hypot($1.x - p.x, $1.y - p.y) }) {
            return best
        }
        return Vec2(
            x: min(max(p.x, inner.minX), inner.maxX),
            y: min(max(Double(zone.maxY) + 8, inner.minY), inner.maxY)
        )
    }

    /// Push a body out of the no-go zone: it turns cleanly toward a safe inner exit without vertical heading snap.
    private func avoidField(_ body: TurtleBody, dt: Double, bounds: ScreenRect, padding: EdgePadding) -> (TurtleBody, Bool) {
        guard let zone = noGoZone(), zone.contains(CGPoint(x: body.position.x, y: body.position.y)),
              let exit = exitPoint(from: body.position, zone: zone, bounds: bounds, padding: padding) else { return (body, false) }
        var b = body
        let inner = clampedInner(bounds, padding)
        let dx = exit.x - b.position.x, dy = exit.y - b.position.y
        let d = hypot(dx, dy)
        if d < 2 { return (body, false) }
        let step = min(d, 140 * dt)
        b.position = Vec2(
            x: min(max(b.position.x + dx / d * step, inner.minX), inner.maxX),
            y: min(max(b.position.y + dy / d * step, inner.minY), inner.maxY)
        )
        if abs(dx) < abs(dy) * 0.45 {
            let horizSign: Double = cos(body.heading) < 0 ? -1 : 1
            b.heading = atan2(dy, horizSign * max(abs(dx), abs(dy) * 0.45))
        } else {
            b.heading = atan2(dy, dx)
        }
        return (b, true)
    }

    init(model: AppModel) {
        self.model = model
        model.isManuallyNested = { [weak self] id in self?.nest.manual.contains(id) ?? false }
        nest.onManualChange = { [weak model] in model?.lockScreen.scheduleSync() }
        model.onInteraction = { [weak self] cue in
            self?.enqueueOrStartInteraction(cue)
        }
        model.onDemoCollab = { [weak self] in
            self?.playDemoCollab()
        }
        NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.sync()
            }
        }
    }

    // MARK: nest geometry (global screen coordinates)

    private func nestCenter() -> CGPoint {
        if let saved = nest.center, NSScreen.screens.contains(where: { $0.frame.insetBy(dx: -4, dy: -4).contains(saved) }) {
            return saved
        }
        let frame = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame ?? .zero
        return CGPoint(x: frame.maxX - 150, y: frame.minY + 60)
    }

    private var s: Double { model.config.turtleScale }

    /// Spot on the bed just inside the rim.
    private func insideSpot() -> Vec2 {
        let c = nestCenter()
        return Vec2(x: Double(c.x) + NestGeometry.insideOffset.x * s, y: Double(c.y) + NestGeometry.insideOffset.y * s)
    }

    /// Climb path: queue spot → up over the rim (with a little hop) → down onto the bed. p in 0…1.
    private func rimPath(_ p: Double) -> Vec2 {
        let a = queueSlot(0), r = hole(), b = insideSpot()
        if p < 0.5 {
            let t = p / 0.5
            let lift = sin(t * .pi / 2) * 10 * s
            return Vec2(x: a.x + (r.x - a.x) * t, y: a.y + (r.y - a.y) * t + lift)
        }
        let t = (p - 0.5) / 0.5
        let lift = cos(t * .pi / 2) * 10 * s
        return Vec2(x: r.x + (b.x - r.x) * t, y: r.y + (b.y - r.y) * t + lift)
    }

    /// The rim entry point.
    private func hole() -> Vec2 {
        let c = nestCenter()
        return Vec2(x: Double(c.x) + NestGeometry.holeOffset.x * s, y: Double(c.y) + NestGeometry.holeOffset.y * s)
    }

    /// Spot right in front of the hole; queue slot k is further out to the left.
    private func queueSlot(_ k: Int) -> Vec2 {
        let h = hole()
        return Vec2(x: h.x - (34 + 44 * Double(k)) * s, y: h.y - 10 * s)
    }

    private func nestScreenIndex(_ screens: [NSScreen]) -> Int {
        let center = nestCenter()
        return screens.firstIndex { $0.frame.contains(center) } ?? 0
    }

    private func wantsHome(_ spec: TurtleSpec) -> Bool {
        spec.tucked || nest.manual.contains(spec.id) || model.isAsleep(specID: spec.id, now: Date())
    }

    private func phase(_ id: String) -> NestPhase { phases[id] ?? .outside }

    private func atNest(_ spec: TurtleSpec) -> Bool {
        wantsHome(spec) || phase(spec.id) != .outside
    }

    /// Advance the nest state machine for every known turtle: join / leave the FIFO, let the head of the
    /// line through the entrance when it is free.
    private func advanceNest(specs: [TurtleSpec], positions: [String: Vec2], now: Date) {
        // Restore "inside" per turtle the first time it shows up (accounts arrive with the first refresh).
        let saved = nest.inside
        for spec in specs where !seenIDs.contains(spec.id) {
            seenIDs.insert(spec.id)
            if saved.contains(spec.id), phases[spec.id] == nil {
                phases[spec.id] = .inside
            }
        }
        let ids = Set(specs.map(\.id))
        phases = phases.filter { ids.contains($0.key) }
        queue.removeAll { !ids.contains($0) }
        var eggs = nest.eggs
        let eggsBefore = eggs
        for spec in specs where spec.id != draggingID {
            let id = spec.id
            let wants = wantsHome(spec)
            if spec.tucked, phase(id) == .inside { eggs.insert(id) }
            switch phase(id) {
            case .inside where !wants && eggs.contains(id):
                // Quota is back: the egg hatches first, then the turtle lines up to leave.
                eggs.remove(id)
                phases[id] = .hatching(now)
                persistInside()
            case let .hatching(start) where now.timeIntervalSince(start) >= Self.hatchSeconds:
                if wants {
                    phases[id] = .inside
                } else {
                    phases[id] = .queuedOut
                    queue.append(id)
                }
            case .outside where wants:
                phases[id] = .queuedIn
                queue.append(id)
            case .queuedIn where !wants:
                phases[id] = .outside
                queue.removeAll { $0 == id }
            case .inside where !wants:
                phases[id] = .queuedOut
                queue.append(id)
            case .queuedOut where wants:
                phases[id] = .inside
                queue.removeAll { $0 == id }
            case let .entering(start) where now.timeIntervalSince(start) >= Self.portalSeconds:
                phases[id] = .inside
                persistInside()
            case let .exiting(start) where now.timeIntervalSince(start) >= Self.portalSeconds:
                phases[id] = .outside
                persistInside()
            default:
                break
            }
        }
        if eggs != eggsBefore { nest.eggs = eggs }
        guard now >= gateFreeAt, let head = queue.first else { return }
        switch phase(head) {
        case .queuedIn:
            if let p = positions[head], hypot(p.x - queueSlot(0).x, p.y - queueSlot(0).y) < 3, head != draggingID {
                queue.removeFirst()
                phases[head] = .entering(now)
                gateFreeAt = now.addingTimeInterval(Self.portalSeconds + 0.25)
            }
        case .queuedOut:
            queue.removeFirst()
            phases[head] = .exiting(now)
            gateFreeAt = now.addingTimeInterval(Self.portalSeconds + 0.25)
            persistInside()
        default:
            queue.removeFirst()
        }
    }

    private var reminderCache: (at: Date, value: [UseItReminder])?

    /// Reminder evaluation is not free; once a second is plenty for the overlay.
    private func reminders(_ now: Date) -> [UseItReminder] {
        if let cache = reminderCache, now.timeIntervalSince(cache.at) < 1 { return cache.value }
        let value = model.currentReminders(now: now)
        reminderCache = (now, value)
        return value
    }

    private func persistInside() {
        // Keep entries for turtles that have not shown up yet in this session.
        let unseen = nest.inside.subtracting(seenIDs)
        nest.inside = unseen.union(phases.compactMap { id, phase in
            switch phase {
            case .inside, .queuedOut, .entering, .hatching: return id
            default: return nil
            }
        })
    }

    private func portalProgress(_ phase: NestPhase, now: Date) -> Double? {
        switch phase {
        case let .entering(start): return min(1, now.timeIntervalSince(start) / Self.portalSeconds)
        case let .exiting(start): return min(1, now.timeIntervalSince(start) / Self.portalSeconds)
        default: return nil
        }
    }

    func sync() {
        let sharing: NSWindow.SharingType = model.config.hideFromScreenSharing ? .none : .readOnly
        for window in windows.values where window.sharingType != sharing { window.sharingType = sharing }
        guard model.config.showTurtles else {
            timer?.invalidate()
            timer = nil
            for window in windows.values { window.orderOut(nil) }
            return
        }
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let specs = model.turtleSpecs(now: Date())
        let now = Date()
        let still = Set(specs.map(\.id))
        for spec in specs {
            if quotaRecovered(previous: lastRemaining[spec.id], current: spec.remainingPercent) {
                happyUntil[spec.id] = now.addingTimeInterval(2.6)
            }
            if let remaining = spec.remainingPercent {
                lastRemaining[spec.id] = remaining
            }
        }
        lastRemaining = lastRemaining.filter { still.contains($0.key) }
        happyUntil = happyUntil.filter { still.contains($0.key) }
        gaits = gaits.filter { still.contains($0.key) }
        facings = facings.filter { still.contains($0.key) }

        let nestScreen = nestScreenIndex(screens)
        var buckets = Array(repeating: [TurtleSpec](), count: screens.count)
        for spec in specs {
            let index = atNest(spec) ? nestScreen : Int(stableHash(spec.id) % UInt64(screens.count))
            buckets[index].append(spec)
        }
        let scale = model.config.turtleScale
        let padding = EdgePadding(left: 70 * scale, right: 70 * scale, top: 150 * scale, bottom: 46 * scale)
        var alive: Set<String> = []
        for (index, screen) in screens.enumerated() {
            let key = screenKey(screen)
            alive.insert(key)
            let frame = screen.visibleFrame
            let bounds = ScreenRect(x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height)
            // Keep a body that moved screens (e.g. sent to the nest) instead of respawning it.
            var known: [TurtleBody] = bodies[key] ?? []
            for (otherKey, list) in bodies where otherKey != key {
                for body in list where buckets[index].contains(where: { $0.id == body.id }) && !known.contains(where: { $0.id == body.id }) {
                    known.append(body)
                }
            }
            var reconciled = TurtleSim.reconcile(existing: known, ids: buckets[index].map(\.id), bounds: bounds, padding: padding)
            // Turtles restored as "inside" start at the hole, not at a random spot.
            for i in reconciled.indices where nest.inside.contains(reconciled[i].id) && !known.contains(where: { $0.id == reconciled[i].id }) {
                reconciled[i].position = hole()
            }
            bodies[key] = reconciled
            let window = windows[key] ?? makeWindow(screen: screen)
            windows[key] = window
            window.setFrame(frame, display: false)
            let view = window.turtleView
            view.scale = CGFloat(scale)
            view.showCountdown = model.config.showResetCountdown
            view.origin = frame.origin
            view.nestCenter = index == nestScreen ? nestCenter() : nil
            let before = view.items
            view.items = zip(bodies[key] ?? [], buckets[index]).map { body, spec in
                self.decorate(DrawTurtle(body: body, spec: spec, happy: (happyUntil[spec.id] ?? .distantPast) > now), now: now)
            }
            wire(view)
            window.orderFrontRegardless()
            view.invalidate(old: before, new: view.items, force: before.isEmpty)
        }
        for key in windows.keys where !alive.contains(key) {
            windows[key]?.orderOut(nil)
            windows[key] = nil
            bodies[key] = nil
        }
        ensureTimer(.crawl)
    }

    private var lastSocial = Date.distantPast
    private var lastReminder = Date.distantPast

    private func tick() {
        let now = Date()
        let dt = min(TurtleSim.maxDeltaTime, max(0, now.timeIntervalSince(lastTick)))
        lastTick = now
        guard model.config.showTurtles else { return }
        let scale = model.config.turtleScale
        let padding = EdgePadding(left: 70 * scale, right: 70 * scale, top: 150 * scale, bottom: 46 * scale)
        model.advanceBoard(to: now)
        if now.timeIntervalSince(lastReminder) > 20 {
            lastReminder = now
            model.deliverReminders(now: now)
        }
        if model.config.idleInteractions, now.timeIntervalSince(lastSocial) > 18 {
            lastSocial = now
            considerIdle(now: now)
        }
        let allItems = windows.values.flatMap(\.turtleView.items)
        var allPositions: [String: Vec2] = [:]
        for item in allItems { allPositions[item.spec.id] = item.body.position }
        advanceNest(specs: allItems.map(\.spec), positions: allPositions, now: now)
        let inLine = queue.filter { phase($0) == .queuedIn }
        drainPendingMeetings(now: now)
        advanceMeetings(positions: allPositions, now: now)
        considerWaitingPeek(now: now)
        checkDemoTrigger(now: now)

        let mouse = NSEvent.mouseLocation
        var anyMotion = false
        var interactive = draggingID != nil || draggingNest || !meetings.isEmpty
        for (key, window) in windows {
            let view = window.turtleView
            // Click-through everywhere except on a turtle or the nest.
            let overSomething = draggingID != nil || draggingNest || view.hitTurtle(global: mouse) != nil || view.hitNest(global: mouse)
            if window.ignoresMouseEvents == overSomething {
                window.ignoresMouseEvents = !overSomething
            }
            let frame = window.frame
            let bounds = ScreenRect(x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height)
            var positions: [String: Vec2] = [:]
            for item in view.items {
                positions[item.spec.id] = item.body.position
            }
            // Compute optional squad formation slots when >= 2 outside turtles are working together.
            let squadTargets = computeSquadTargets(items: view.items, positions: positions, scale: scale, bounds: bounds, padding: padding)
            var free: [TurtleBody] = []
            var speeds: [String: Double] = [:]
            var steered: [String: TurtleBody] = [:]
            var movingFlags: [String: Bool] = [:]
            var looking: [String: Bool] = [:]
            let reminders = reminders(now)
            var activitiesByID: [String: AgentActivity] = [:]
            for item in view.items {
                let id = item.spec.id
                let activity = model.activity(for: item.spec, now: now)
                activitiesByID[id] = activity
                if activity.isWorking { anyMotion = true }
                var gait = gaits[id] ?? Gait()
                defer { gaits[id] = gait }
                if id == draggingID {
                    steered[id] = item.body
                    movingFlags[id] = true
                    gait.phase += dt * 2 * .pi * 2.2   // legs paddle in the air while carried
                    anyMotion = true
                    continue
                }
                switch phase(id) {
                case .queuedIn:
                    let k = inLine.firstIndex(of: id) ?? inLine.count
                    let slot = queueSlot(k)
                    let before = item.body.position
                    var body = steerTurtle(item.body, toward: slot, pointsPerSecond: 60 * scale, dt: dt)
                    let walking = before != body.position
                    if !walking { body.heading = 0 }          // wait facing the entrance
                    steered[id] = body
                    movingFlags[id] = walking
                    looking[id] = !walking
                    if walking { gait.phase += dt * 2 * .pi * 1.3 }
                    anyMotion = true
                    continue
                case let .entering(start):
                    interactive = true
                    let p = min(1, now.timeIntervalSince(start) / Self.portalSeconds)
                    var body = item.body
                    body.position = rimPath(p)
                    body.heading = 0
                    steered[id] = body
                    movingFlags[id] = true
                    gait.phase += dt * 2 * .pi * 1.4
                    anyMotion = true
                    continue
                case let .exiting(start):
                    interactive = true
                    let p = min(1, now.timeIntervalSince(start) / Self.portalSeconds)
                    var body = item.body
                    body.position = rimPath(1 - p)
                    body.heading = .pi               // climb back out over the rim, heading left
                    steered[id] = body
                    movingFlags[id] = true
                    gait.phase += dt * 2 * .pi * 1.4
                    anyMotion = true
                    continue
                case .inside, .queuedOut, .hatching:
                    if case .hatching = phase(id) { interactive = true }
                    var body = item.body
                    body.position = insideSpot()
                    steered[id] = body
                    continue
                case .outside:
                    break
                }
                if let index = meetings.firstIndex(where: { $0.speaker == id || $0.listener == id }) {
                    let meeting = meetings[index]
                    let isLeft = meeting.leftID == id
                    var body = item.body
                    let gap: Double = meeting.kind == .peek ? 52 : 36
                    switch meeting.stage {
                    case .approach:
                        let target = Vec2(x: meeting.meetX + (isLeft ? -gap : gap) * scale, y: meeting.meetY)
                        let before = body.position
                        body = steerTurtle(body, toward: target, pointsPerSecond: 105 * scale, dt: dt)
                        let walking = before != body.position
                        if !walking { body.heading = isLeft ? 0 : .pi }
                        movingFlags[id] = walking
                        if walking { gait.phase += dt * 2 * .pi * 1.55 }
                    case .action:
                        let elapsed = now.timeIntervalSince(meeting.stageStart)
                        if meeting.kind == .reportSuccess || meeting.kind == .celebrate {
                            // Lean in for high-five!
                            let lean = sin(min(1, elapsed / 0.85) * .pi) * 14 * scale
                            body.position.x = meeting.meetX + (isLeft ? -gap * scale + lean : gap * scale - lean)
                        }
                        body.heading = isLeft ? 0 : .pi
                        movingFlags[id] = false
                    case .talk, .celebrate:
                        // Head to head: the left one faces right, the right one faces left.
                        body.heading = isLeft ? 0 : .pi
                        movingFlags[id] = false
                    case .part:
                        body.heading = isLeft ? .pi + 0.25 : -0.25
                        body.position.x += cos(body.heading) * 58 * scale * dt
                        body.position.y += sin(body.heading) * 58 * scale * dt
                        movingFlags[id] = true
                        gait.phase += dt * 2 * .pi * 1.45
                    }
                    steered[id] = body
                    anyMotion = true
                    continue
                }
                if let squadTarget = squadTargets[id] {
                    let before = item.body.position
                    let body = steerTurtle(item.body, toward: squadTarget, pointsPerSecond: 95 * scale * (1.0 + 0.7 * activity.intensity), dt: dt)
                    let walking = before != body.position
                    steered[id] = body
                    movingFlags[id] = true
                    if walking {
                        gait.phase += dt * 2 * .pi * (1.2 + 0.9 * activity.intensity)
                    } else {
                        gait.phase += dt * 2 * .pi * 1.1
                    }
                    anyMotion = true
                    continue
                }
                if let target = model.board.steerTarget(for: id, positions: positions) {
                    steered[id] = steerTurtle(item.body, toward: target, pointsPerSecond: 115 * scale, dt: dt)
                    movingFlags[id] = true
                    gait.phase += dt * 2 * .pi * 1.55
                    anyMotion = true
                    continue
                }
                var speed = crawlSpeed(remainingPercent: item.spec.remainingPercent, stale: item.spec.stale)
                if activity.isWorking {
                    speed *= (1.0 + 1.15 * activity.intensity)
                }
                let urgent = reminders.contains { reminder in
                    reminder.tier == .urgent && (reminder.specID == id || reminder.specID.hasPrefix(id + "|"))
                }
                if (happyUntil[id] ?? .distantPast) > now || urgent {
                    speed *= 1.35
                }
                // Natural rhythm: idle turtles pause occasionally to look around; working turtles keep hustling!
                let paused: Bool
                if activity.isWorking || item.body.isPassing {
                    paused = false
                } else {
                    if now >= gait.nextPause {
                        gait.pauseUntil = now.addingTimeInterval(Double.random(in: 1.2...2.6))
                        gait.nextPause = gait.pauseUntil.addingTimeInterval(Double.random(in: 5...12))
                    }
                    paused = now < gait.pauseUntil
                }
                let t = now.timeIntervalSinceReferenceDate
                let surge = activity.isWorking
                    ? (0.9 + 0.14 * sin(t * 1.6 + gait.seed))
                    : (0.75 + 0.25 * sin(t * 0.9 + gait.seed) + 0.08 * sin(t * 2.3 + gait.seed * 2))
                speed = paused ? 0 : speed * max(0.4, surge)
                if speed > 0 {
                    let freq = 1.0 + (activity.isWorking ? 1.15 * activity.intensity : 0.5 * min(1, speed / 70))
                    gait.phase += dt * 2 * .pi * freq
                }
                movingFlags[id] = speed > 0
                looking[id] = paused
                anyMotion = true
                speeds[id] = speed
                free.append(item.body)
            }
            let stepped = TurtleSim.step(bodies: free, speeds: speeds, bounds: bounds, padding: padding, dt: dt, minSeparation: 84 * scale)
            var byID = Dictionary(stepped.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            for body in stepped where body.isPassing {
                let walking = positions[body.id] != body.position
                movingFlags[body.id] = walking
                looking[body.id] = !walking
            }
            for (id, body) in steered {
                var steeredBody = body
                steeredBody.cancelPass()
                byID[id] = steeredBody
            }
            // Keep clear of the text field the user is typing in (nest traffic may pass through).
            for item in view.items where phase(item.spec.id) == .outside && item.spec.id != draggingID {
                let id = item.spec.id
                guard let body = byID[id] else { continue }
                let (moved, pushed) = avoidField(body, dt: dt, bounds: bounds, padding: padding)
                if pushed {
                    var adjusted = moved
                    adjusted.cancelPass()
                    byID[id] = adjusted
                    movingFlags[id] = true
                    looking[id] = false
                    gaits[id]?.phase += dt * 2 * .pi * 1.6
                    anyMotion = true
                }
            }
            bodies[key] = view.items.compactMap { byID[$0.spec.id] }
            let before = view.items
            view.items = view.items.map { item in
                var copy = item
                let id = item.spec.id
                if let body = byID[id] { copy.body = body }
                copy.happy = (happyUntil[id] ?? .distantPast) > now
                let ph = phase(id)
                if case .hatching = ph {
                    copy.hidden = true
                } else {
                    copy.hidden = ph == .inside || ph == .queuedOut
                }
                if case let .hatching(start) = ph {
                    copy.hatch = min(1, now.timeIntervalSince(start) / Self.hatchSeconds)
                } else if let demo = demoHatch, demo.id == id, now.timeIntervalSince(demo.start) < Self.hatchSeconds + 0.6 {
                    copy.hatch = min(1, now.timeIntervalSince(demo.start) / Self.hatchSeconds)
                } else {
                    copy.hatch = nil
                }
                copy.queuedOut = ph == .queuedOut
                if case .entering = ph {
                    copy.portal = 1 - (portalProgress(ph, now: now) ?? 0)
                } else if case .exiting = ph {
                    copy.portal = portalProgress(ph, now: now) ?? 1
                } else {
                    copy.portal = nil
                }
                copy.queuePosition = inLine.firstIndex(of: id)
                copy.exitPosition = queue.filter { phase($0) == .queuedOut }.firstIndex(of: id)
                copy.moving = movingFlags[id] ?? false
                copy.looking = looking[id] ?? false
                copy.gait = gaits[id]?.phase ?? 0
                copy.seed = gaits[id]?.seed ?? 0
                copy.carried = id == draggingID
                let act = activitiesByID[id] ?? model.activity(for: item.spec, now: now)
                copy.drowsy = !item.spec.tucked && model.isAsleep(spec: item.spec, activity: act, now: now, manuallyInNest: nest.manual.contains(id))
                copy = decorate(copy, activity: act, now: now)
                let activeMeeting = meetings.first { $0.speaker == id || $0.listener == id }
                var forcedLeft: Bool? = nil
                if let activeMeeting, activeMeeting.stage != .approach && activeMeeting.stage != .part {
                    forcedLeft = (activeMeeting.leftID != id)
                } else if case .entering = ph {
                    forcedLeft = false
                } else if case .exiting = ph {
                    forcedLeft = true
                } else if case .queuedIn = ph, !copy.moving {
                    forcedLeft = false
                }
                let facing = TurtleFacing.resolve(current: facings[id], heading: copy.body.heading, now: now, forcedLeft: forcedLeft)
                facings[id] = facing
                copy.facingLeft = facing.facingLeft
                copy.talking = activeMeeting.map { $0.stage == .talk || $0.stage == .action || $0.stage == .celebrate } ?? false
                copy.peeking = activeMeeting.map { $0.kind == .peek && $0.speaker == id && ($0.stage == .talk || $0.stage == .action) } ?? false
                copy.celebrating = activeMeeting.map {
                    ($0.kind == .reportSuccess || $0.kind == .celebrate) && ($0.stage == .action || $0.stage == .talk || $0.stage == .celebrate)
                } ?? false
                copy.carryingParcel = activeMeeting.map {
                    $0.kind == .handoff && (($0.speaker == id && $0.stage == .approach) || ($0.listener == id && $0.stage == .talk))
                } ?? false
                copy.carryingScroll = activeMeeting.map {
                    $0.kind == .reportSuccess && $0.speaker == id && ($0.stage == .approach || $0.stage == .action)
                } ?? false
                if let line = meetingBubbles[id] {
                    copy.bubble = line
                    copy.urgent = false
                } else if copy.talking {
                    copy.bubble = nil
                }
                return copy
            }
            if view.nestCenter != nil { view.nestCenter = nestCenter() }
            view.sky = model.weather.sky
            view.interactionFX = activeFX
            view.invalidate(old: before, new: view.items)
        }
        let wet: Set<SkyWeather> = [.rain, .snow, .thunder]
        if model.config.weatherEnabled, wet.contains(model.weather.sky.weather), model.weather.sky.known { anyMotion = true }
        if demoWeatherUntil > now { anyMotion = true }
        let pace: TimerPace = interactive ? .interactive : (anyMotion ? .crawl : .live)
        if pace != timerPace {
            ensureTimer(pace)
        }
    }

    private func computeSquadTargets(items: [DrawTurtle], positions: [String: Vec2], scale: Double, bounds: ScreenRect, padding: EdgePadding) -> [String: Vec2] {
        guard model.config.squadModeEnabled else { return [:] }
        let eligible = items.filter { item in
            let id = item.spec.id
            guard phase(id) == .outside,
                  id != draggingID,
                  !item.spec.tucked,
                  !meetings.contains(where: { $0.speaker == id || $0.listener == id }),
                  model.board.steerTarget(for: id, positions: positions) == nil else { return false }
            return model.activity(for: item.spec).intensity >= 0.25
        }
        guard eligible.count >= 2 else { return [:] }
        let ordered = eligible.sorted {
            let a = model.activity(for: $0.spec).intensity
            let b = model.activity(for: $1.spec).intensity
            if abs(a - b) > 0.05 { return a > b }
            return $0.spec.id < $1.spec.id
        }
        let leader = ordered[0]
        let heading = leader.body.heading
        let backX = -cos(heading), backY = -sin(heading)
        let perpX = -sin(heading), perpY = cos(heading)
        var targets: [String: Vec2] = [:]
        for (slotIdx, follower) in ordered.dropFirst().enumerated() {
            let rank = Double(slotIdx + 1)
            let side = slotIdx % 2 == 0 ? 1.0 : -1.0
            let dist = 108.0 * scale * ((rank + 1) / 2.0).rounded(.down)
            let lateral = 42.0 * scale * side
            var tx = leader.body.position.x + backX * dist + perpX * lateral
            var ty = leader.body.position.y + backY * dist + perpY * lateral
            tx = min(max(tx, bounds.x + padding.left), bounds.x + bounds.width - padding.right)
            ty = min(max(ty, bounds.y + padding.bottom), bounds.y + bounds.height - padding.top)
            targets[follower.spec.id] = Vec2(x: tx, y: ty)
        }
        return targets
    }

    // MARK: meetings

    func startMeeting(speaker: String, listener: String, text: String, reply: String, kind: InteractionKind = .chat) {
        enqueueOrStartInteraction(InteractionCue(kind: kind, fromID: speaker, toID: listener, text: text, reply: reply))
    }

    private func enqueueOrStartInteraction(_ cue: InteractionCue) {
        guard cue.fromID != cue.toID else { return }
        let manuallyNested = nest.manual
        if manuallyNested.contains(cue.fromID) || manuallyNested.contains(cue.toID) {
            let until = Date().addingTimeInterval(4)
            model.board.say(specID: cue.fromID, text: cue.text, until: until)
            model.board.say(specID: cue.toID, text: cue.reply, until: until)
            return
        }
        if meetings.contains(where: { [$0.speaker, $0.listener].contains(cue.fromID) || [$0.speaker, $0.listener].contains(cue.toID) }) {
            pendingMeetings.append(PendingMeeting(cue: cue, expiresAt: Date().addingTimeInterval(7.0)))
            return
        }
        let specs = model.turtleSpecs(now: Date())
        for id in [cue.fromID, cue.toID] {
            let ph = phase(id)
            if ph != .outside {
                if let spec = specs.first(where: { $0.id == id }), !spec.tucked {
                    model.markActive(specID: id)
                    pendingMeetings.append(PendingMeeting(cue: cue, expiresAt: Date().addingTimeInterval(7.0)))
                }
                return
            }
        }
        meetings.append(Meeting(
            kind: cue.kind,
            speaker: cue.fromID,
            listener: cue.toID,
            text: cue.text.isEmpty ? "交给你了" : cue.text,
            reply: cue.reply,
            stageStart: Date()
        ))
    }

    private func drainPendingMeetings(now: Date) {
        pendingMeetings.removeAll { $0.expiresAt <= now }
        guard !pendingMeetings.isEmpty else { return }
        var remaining: [PendingMeeting] = []
        for item in pendingMeetings {
            let cue = item.cue
            if nest.manual.contains(cue.fromID) || nest.manual.contains(cue.toID) { continue }
            let busy = meetings.contains { [$0.speaker, $0.listener].contains(cue.fromID) || [$0.speaker, $0.listener].contains(cue.toID) }
            if !busy && phase(cue.fromID) == .outside && phase(cue.toID) == .outside && draggingID != cue.fromID && draggingID != cue.toID {
                meetings.append(Meeting(
                    kind: cue.kind,
                    speaker: cue.fromID,
                    listener: cue.toID,
                    text: cue.text.isEmpty ? "交给你了" : cue.text,
                    reply: cue.reply,
                    stageStart: now
                ))
            } else {
                remaining.append(item)
            }
        }
        pendingMeetings = remaining
    }

    private func considerWaitingPeek(now: Date) {
        guard now.timeIntervalSince(lastPeekAt) >= 20 else { return }
        for job in model.board.workingJobs() {
            guard let boss = job.bossSpecID, boss != job.workerSpecID,
                  phase(boss) == .outside, phase(job.workerSpecID) == .outside,
                  !meetings.contains(where: { [$0.speaker, $0.listener].contains(boss) || [$0.speaker, $0.listener].contains(job.workerSpecID) }) else {
                continue
            }
            lastPeekAt = now
            startMeeting(speaker: boss, listener: job.workerSpecID, text: "👀 进展如何？", reply: "正在猛猛干！", kind: .peek)
            return
        }
    }

    private func advanceMeetings(positions: [String: Vec2], now: Date) {
        meetingBubbles = [:]
        activeFX = []
        let scale = model.config.turtleScale
        meetings = meetings.compactMap { meeting in
            var m = meeting
            // Only turtles that are out and about can meet.
            guard let a = positions[m.speaker], let b = positions[m.listener],
                  phase(m.speaker) == .outside, phase(m.listener) == .outside,
                  draggingID != m.speaker, draggingID != m.listener else {
                if m.stage == .approach { model.board.say(specID: m.speaker, text: m.text, until: now.addingTimeInterval(4)) }
                return nil
            }
            let elapsed = now.timeIntervalSince(m.stageStart)
            let gap: Double = m.kind == .peek ? 52 : 36
            switch m.stage {
            case .approach:
                if m.leftID.isEmpty {
                    m.leftID = a.x <= b.x ? m.speaker : m.listener
                    var x = (a.x + b.x) / 2, y = (a.y + b.y) / 2
                    let screenFrame = NSScreen.screens.first(where: { $0.frame.contains(CGPoint(x: x, y: y)) })?.visibleFrame
                        ?? (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
                    if let frame = screenFrame {
                        x = min(max(x, Double(frame.minX) + 125 * scale), Double(frame.maxX) - 125 * scale)
                        y = min(max(y, Double(frame.minY) + 60 * scale), Double(frame.maxY) - 175 * scale)
                        if let zone = noGoZone(), zone.contains(CGPoint(x: x, y: y)),
                           let out = exitPoint(
                               from: Vec2(x: x, y: y),
                               zone: zone.insetBy(dx: -40, dy: -10),
                               bounds: ScreenRect(x: frame.origin.x, y: frame.origin.y, width: frame.width, height: frame.height),
                               padding: EdgePadding(left: 70 * scale, right: 70 * scale, top: 150 * scale, bottom: 46 * scale)
                           ) {
                            x = out.x; y = out.y
                        }
                    }
                    m.meetX = x
                    m.meetY = y
                }
                let leftTarget = Vec2(x: m.meetX - gap * scale, y: m.meetY)
                let rightTarget = Vec2(x: m.meetX + gap * scale, y: m.meetY)
                let (l, r) = m.leftID == m.speaker ? (a, b) : (b, a)
                let arrived = hypot(l.x - leftTarget.x, l.y - leftTarget.y) < 1.5 && hypot(r.x - rightTarget.x, r.y - rightTarget.y) < 1.5
                if arrived || elapsed > 8 {
                    m.stageStart = now
                    switch m.kind {
                    case .handoff, .reportSuccess, .celebrate:
                        m.stage = .action
                    case .reportFailure, .peek, .chat:
                        m.stage = .talk
                    }
                }
            case .action:
                let p = CGFloat(min(1, elapsed / 0.9))
                if m.kind == .handoff {
                    activeFX.append(InteractionFX(kind: .parcel, from: a, to: b, progress: p, seed: m.speaker.hashValue))
                } else if m.kind == .reportSuccess || m.kind == .celebrate {
                    let mid = Vec2(x: m.meetX, y: m.meetY + 14 * scale)
                    activeFX.append(InteractionFX(kind: .confetti, from: mid, to: mid, progress: p, seed: m.speaker.hashValue))
                }
                if elapsed >= 0.9 {
                    m.stage = .talk
                    m.stageStart = now
                }
            case .talk:
                if elapsed < 2.6 { meetingBubbles[m.speaker] = m.text }
                if elapsed > 1.7 { meetingBubbles[m.listener] = m.reply }
                if m.kind == .reportFailure {
                    let mid = Vec2(x: m.meetX, y: m.meetY + 20 * scale)
                    activeFX.append(InteractionFX(kind: .heart, from: mid, to: mid, progress: CGFloat(min(1, elapsed / 3.8)), seed: m.speaker.hashValue))
                }
                let talkDur: TimeInterval = m.kind == .peek ? 3.4 : 4.2
                if elapsed > talkDur {
                    if m.kind == .reportSuccess || m.kind == .celebrate {
                        m.stage = .celebrate
                        m.stageStart = now
                    } else {
                        m.stage = .part
                        m.stageStart = now
                    }
                }
            case .celebrate:
                let p = CGFloat(min(1, elapsed / 1.5))
                let mid = Vec2(x: m.meetX, y: m.meetY + 18 * scale)
                activeFX.append(InteractionFX(kind: .confetti, from: mid, to: mid, progress: p, seed: m.listener.hashValue))
                meetingBubbles[m.listener] = m.reply
                if elapsed >= 1.5 {
                    m.stage = .part
                    m.stageStart = now
                }
            case .part:
                if elapsed > 1.6 { return nil }
            }
            return m
        }
    }

    func playDemoCollab() {
        let now = Date()
        let items = windows.values.flatMap(\.turtleView.items)
        var candidates = items.filter { !$0.spec.tucked && phase($0.spec.id) == .outside }.map(\.spec)
        if candidates.count < 2 {
            // Wake sleeping non-egg turtles or inject a guest turtle so demo always works!
            let nonEggs = items.filter { !$0.spec.tucked }.map(\.spec)
            for s in nonEggs where !candidates.contains(where: { $0.id == s.id }) {
                setNested(s.id, false)
                candidates.append(s)
            }
        }
        if candidates.count < 2 {
            model.receive(TurtleEvent(type: .chat, from: TurtleActor(provider: "codex", account: "collab"), text: "我来帮忙啦！", timestamp: now))
        }
        let specs = model.turtleSpecs(now: now).filter { !$0.tucked }
        guard specs.count >= 2 else { return }
        let boss = specs[0]
        let worker = specs[1]
        let bossActor = TurtleActor(provider: boss.providerID, account: boss.accountLabel)
        let workerActor = TurtleActor(provider: worker.providerID, account: worker.accountLabel)

        model.receive(TurtleEvent(
            type: .delegate,
            from: bossActor,
            to: workerActor,
            text: "把锁屏和互动都做上！",
            reply: "收到，全力冲刺！🔥",
            timestamp: now
        ))
        model.onDemoBusy?()

        DispatchQueue.main.asyncAfter(deadline: .now() + 7.5) { [weak self] in
            guard let self else { return }
            self.model.receive(TurtleEvent(
                type: .peek,
                from: bossActor,
                to: workerActor,
                text: "👀 进展如何？",
                reply: "快写完啦！🔨",
                timestamp: Date()
            ))
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 14.5) { [weak self] in
            guard let self else { return }
            self.model.receive(TurtleEvent(
                type: .done,
                from: bossActor,
                to: workerActor,
                text: "搞定啦，全部通过！",
                reply: "太棒了！击掌🙌",
                timestamp: Date()
            ))
        }
    }

    // MARK: hatching preview

    /// 「演示破壳」: play the hatch animation on an egg (or any turtle) in the nest without changing state.
    private var demoWeatherUntil = Date.distantPast

    func previewHatch() {
        let items = windows.values.flatMap(\.turtleView.items)
        let inside = items.filter { item in
            switch phase(item.spec.id) {
            case .inside, .queuedOut: return true
            default: return false
            }
        }
        guard let pick = inside.first(where: { $0.spec.tucked }) ?? inside.first else { return }
        demoHatch = (pick.spec.id, Date())
    }

    /// Debug hook: `touch ~/Library/Application\ Support/QuotaTurtles/demo-hatch` plays the preview.
    private func checkDemoTrigger(now: Date) {
        guard now.timeIntervalSince(lastDemoCheck) > 1 else { return }
        lastDemoCheck = now
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/QuotaTurtles/demo-hatch")
        if FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.removeItem(at: url)
            previewHatch()
        }
        let collabURL = url.deletingLastPathComponent().appendingPathComponent("demo-collab")
        if FileManager.default.fileExists(atPath: collabURL.path) {
            try? FileManager.default.removeItem(at: collabURL)
            DispatchQueue.main.async { [weak self] in self?.playDemoCollab() }
        }
        let weatherURL = url.deletingLastPathComponent().appendingPathComponent("demo-weather")
        if let text = try? String(contentsOf: weatherURL, encoding: .utf8) {
            try? FileManager.default.removeItem(at: weatherURL)
            let words = text.lowercased().split(whereSeparator: { !$0.isLetter })
            let kind = words.compactMap { SkyWeather(rawValue: String($0)) }.first ?? .clear
            let demo = (weather: kind, night: words.contains("night"), until: now.addingTimeInterval(30))
            for window in windows.values { window.turtleView.demoSky = demo }
            demoWeatherUntil = demo.until
        }
        // One-shot: open the 「登录 Cursor」 window (window only; nothing is typed into it).
        let cursorURL = url.deletingLastPathComponent().appendingPathComponent("open-cursor-login")
        if FileManager.default.fileExists(atPath: cursorURL.path) {
            try? FileManager.default.removeItem(at: cursorURL)
            DispatchQueue.main.async { [weak self] in self?.model.beginCursorLogin() }
        }
        // One-shot: `echo en > demo-language` (zh / en / system) switches the UI language like the nest menu.
        let languageURL = url.deletingLastPathComponent().appendingPathComponent("demo-language")
        if let text = try? String(contentsOf: languageURL, encoding: .utf8) {
            try? FileManager.default.removeItem(at: languageURL)
            if let lang = UILanguage(rawValue: text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
                DispatchQueue.main.async { [weak self] in self?.model.setLanguage(lang) }
            }
        }
        let menuURL = url.deletingLastPathComponent().appendingPathComponent("demo-nestmenu")
        if FileManager.default.fileExists(atPath: menuURL.path) {
            try? FileManager.default.removeItem(at: menuURL)
            DispatchQueue.main.async { [weak self] in self?.previewNestMenu() }
        }
    }

    // MARK: mouse

    private func wire(_ view: TurtleOverlayView) {
        view.onDragTurtle = { [weak self] id, point in self?.dragTurtle(id, to: point) }
        view.onDropTurtle = { [weak self] id, point in self?.dropTurtle(id, at: point) }
        view.onClickTurtle = { [weak self] id, event, view in self?.showMenu(for: id, event: event, in: view) }
        view.onDragNest = { [weak self] point in self?.dragNest(to: point) }
        view.onDropNest = { [weak self] in self?.dropNest() }
        view.onClickNest = { [weak self] event, view in self?.showNestMenu(event: event, in: view) }
    }

    private func dragTurtle(_ id: String, to point: CGPoint) {
        draggingID = id
        for window in windows.values {
            let view = window.turtleView
            if let index = view.items.firstIndex(where: { $0.spec.id == id }) {
                view.items[index].body.cancelPass()
                view.items[index].body.position = Vec2(x: Double(point.x), y: Double(point.y))
                view.invalidate(old: view.items, new: view.items)
            }
        }
    }

    private func dropTurtle(_ id: String, at point: CGPoint) {
        draggingID = nil
        let inside = windows.values.contains { $0.turtleView.nestCenter != nil && $0.turtleView.hitNest(global: point, margin: 18) }
        var manual = nest.manual
        if inside {
            manual.insert(id)
        } else {
            manual.remove(id)
            model.markActive(specID: id)
        }
        nest.manual = manual
        // Keep crawling from where it was dropped.
        for (key, window) in windows {
            if let index = window.turtleView.items.firstIndex(where: { $0.spec.id == id }) {
                let body = window.turtleView.items[index].body
                bodies[key] = (bodies[key] ?? []).map { $0.id == id ? body : $0 }
            }
        }
        sync()
    }

    private func dragNest(to point: CGPoint) {
        draggingNest = true
        nest.center = point
        for window in windows.values where window.turtleView.nestCenter != nil {
            window.turtleView.nestCenter = point
            window.turtleView.invalidate(old: window.turtleView.items, new: window.turtleView.items, force: true)
        }
    }

    private func dropNest() {
        draggingNest = false
        sync()
    }

    private func setNested(_ id: String, _ nested: Bool) {
        var manual = nest.manual
        if nested { manual.insert(id) } else { manual.remove(id); model.markActive(specID: id) }
        nest.manual = manual
        sync()
    }

    private func info(_ menu: NSMenu, _ text: String) {
        let entry = NSMenuItem(title: text, action: nil, keyEquivalent: "")
        entry.isEnabled = false
        menu.addItem(entry)
    }

    private func statusLine(_ spec: TurtleSpec) -> String {
        if spec.unconfigured { return "未配置" }
        if spec.remainingPercent == nil, let note = spec.statusNote, !note.isEmpty {
            return note
        }
        var line = spec.remainingPercent.map { "剩余 \(ChineseFormat.percent($0)) · \(spec.windowName)" } ?? "暂无额度数据"
        if let resets = spec.resetsAt {
            line += " · \(ChineseFormat.countdown(until: resets, now: Date()))"
        }
        return line
    }

    private func showMenu(for id: String, event: NSEvent, in view: NSView) {
        guard let item = windows.values.flatMap(\.turtleView.items).first(where: { $0.spec.id == id }) else { return }
        let spec = item.spec
        let menu = NSMenu()
        menu.autoenablesItems = false
        info(menu, spec.title)
        info(menu, statusLine(spec))
        let act = model.activity(for: spec)
        if let activeSlice = spec.modelSlices.first(where: \.isActive) {
            let modelLabel = activeSlice.activeModelName.map { "\($0)（\(activeSlice.name)）" } ?? activeSlice.name
            info(menu, "✦ 当前使用模型：\(modelLabel)")
        }
        if act.isWorking {
            var workStr = "状态：\(nest.manual.contains(id) ? "🏠 居家干活 · " : "")\(act.level.emoji) \(act.level.label)"
            if act.cpuPercent >= 6 {
                workStr += String(format: " · CPU %.0f%%", act.cpuPercent)
            }
            if let started = act.startedAt {
                let mins = max(0, Int(Date().timeIntervalSince(started) / 60))
                if mins > 0 { workStr += " · 已持续 \(mins) 分钟" }
            }
            info(menu, workStr)
        } else if !spec.tucked {
            info(menu, model.isAsleep(specID: id, now: Date()) ? "状态：💤 睡觉中" : "状态：闲置")
        }
        // Other windows of the same pool (e.g. 5小时 next to 每周) and notes such as the signed-in account.
        if let account = model.accounts.first(where: { $0.id == spec.accountID }) {
            let activePoolID = spec.modelSlices.first(where: \.isActive)?.id
            for w in account.windows where w.usageKnown && w.remainingPercent != nil
                && !(spec.modelSlices.isEmpty && w.name == spec.windowName && w.resetsAt == spec.resetsAt) {
                let isActiveWin = activePoolID != nil && account.providerID == "antigravity" && AntigravityPools.poolID(of: w) == activePoolID
                var line = "   \(isActiveWin ? "✦ " : "")\(w.name)：剩余 \(ChineseFormat.percent(w.remainingPercent ?? 0))"
                if let r = w.resetsAt { line += " · \(ChineseFormat.compactDuration(until: r, now: Date()))后重生" }
                if isActiveWin { line += " · 使用中" }
                info(menu, line)
            }
            for d in account.details { info(menu, "   \(d.label)：\(d.value)") }
        }
        if let resets = spec.resetsAt {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: L10n.isEnglish ? "en_US" : "zh_CN")
            formatter.dateFormat = L10n.isEnglish ? "MMM d HH:mm" : "M月d日 HH:mm"
            info(menu, "重生时间：\(formatter.string(from: resets))")
        }
        menu.addItem(.separator())
        switch phase(id) {
        case .outside:
            menu.addItem(ClosureMenuItem(title: "一键回巢") { [weak self] in self?.setNested(id, true) })
        case .queuedIn:
            info(menu, "正在排队回巢")
            if spec.tucked {
                info(menu, "出巢（额度重生后自动出巢）")
            } else {
                menu.addItem(ClosureMenuItem(title: "出巢") { [weak self] in self?.setNested(id, false) })
            }
        default:
            if spec.tucked {
                info(menu, "出巢（额度重生后自动出巢）")
            } else {
                menu.addItem(ClosureMenuItem(title: "出巢") { [weak self] in self?.setNested(id, false) })
            }
        }
        menu.addItem(.separator())
        if ProviderID.normalize(spec.providerID) == "gemini" {
            info(menu, model.geminiAppReader.statusLine)
            if !AXIsProcessTrusted() {
                menu.addItem(ClosureMenuItem(title: "授权辅助功能以读取 Gemini 用量…") { [weak self] in
                    self?.model.focusGuard.requestPermission()
                })
                menu.addItem(ClosureMenuItem(title: "在访达中定位 QuotaTurtles.app（便于拖入辅助功能）") { [weak self] in
                    self?.model.focusGuard.revealAppInFinder()
                })
                info(menu, "   若列表已有旧项请点「-」移除后再「+」添加")
            } else {
                menu.addItem(ClosureMenuItem(title: "立即读取 Gemini 用量页") { [weak self] in
                    self?.model.geminiAppReader.scanNow()
                })
            }
            menu.addItem(ClosureMenuItem(title: "打开 Gemini App") { [weak self] in
                self?.model.geminiAppReader.openGeminiApp()
            })
            menu.addItem(ClosureMenuItem(title: "隐藏 Gemini App 乌龟") { [weak self] in
                self?.model.setGeminiAppAccessibilityEnabled(false)
            })
            menu.addItem(.separator())
        }
        if phase(id) == .outside {
            menu.addItem(ClosureMenuItem(title: "找伙伴打招呼") { [weak self] in
                self?.greetNearestPartner(from: id)
            })
        }
        menu.addItem(ClosureMenuItem(title: "立即刷新额度") { [weak self] in self?.model.refreshNow() })
        MenuL10n.localize(menu)
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    private func greetNearestPartner(from id: String) {
        let outside = windows.values.flatMap(\.turtleView.items).filter { !$0.spec.tucked && phase($0.spec.id) == .outside }
        guard let me = outside.first(where: { $0.spec.id == id }),
              let partner = outside.filter({ $0.spec.id != id })
                .min(by: { hypot($0.body.position.x - me.body.position.x, $0.body.position.y - me.body.position.y) < hypot($1.body.position.x - me.body.position.x, $1.body.position.y - me.body.position.y) })
        else { return }
        startMeeting(speaker: id, listener: partner.spec.id, text: "嗨，来聊天呀～", reply: "好呀好呀！", kind: .chat)
    }

    /// Clicking the nest lists who is inside, each with 「出巢」.
    private func showNestMenu(event: NSEvent, in view: NSView) {
        let menu = buildNestMenu()
        MenuL10n.localize(menu)
        NSMenu.popUpContextMenu(menu, with: event, for: view)
    }

    /// Debug/screenshot hook: pops the nest menu next to the nest for a few seconds, then closes it.
    private func previewNestMenu() {
        let c = nestCenter()
        guard let window = windows.values.first(where: { $0.frame.contains(c) }), let view = window.contentView else { return }
        let menu = buildNestMenu()
        MenuL10n.localize(menu)
        previewMenu = menu
        let timer = Timer(timeInterval: 6, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.previewMenu?.cancelTracking() }
        }
        RunLoop.main.add(timer, forMode: .common)
        let local = NSPoint(x: c.x - window.frame.minX - 120, y: c.y - window.frame.minY + 300)
        menu.popUp(positioning: nil, at: local, in: view)
    }

    private func buildNestMenu() -> NSMenu {
        let items = windows.values.flatMap(\.turtleView.items)
        let menu = NSMenu()
        menu.autoenablesItems = false
        let inside = items.filter { item in
            switch phase(item.spec.id) {
            case .inside, .queuedOut, .entering, .hatching: return true
            default: return false
            }
        }
        info(menu, inside.isEmpty ? "乌龟窝里没有乌龟" : "乌龟窝里的乌龟（\(inside.count)）")
        for item in inside {
            let spec = item.spec
            menu.addItem(.separator())
            info(menu, spec.title)
            info(menu, "   " + statusLine(spec))
            if item.working, !spec.tucked {
                info(menu, "   🏠 居家干活 · \(item.workLevel.label)")
            } else if item.drowsy, !spec.tucked {
                info(menu, "   💤 睡觉中")
            }
            if phase(spec.id) == .queuedOut {
                info(menu, "   正在排队出巢")
            } else if spec.tucked {
                info(menu, "   出巢（额度重生后自动出巢）")
            } else {
                let id = spec.id
                menu.addItem(ClosureMenuItem(title: "   出巢") { [weak self] in self?.setNested(id, false) })
            }
        }
        let waiting = items.filter { phase($0.spec.id) == .queuedIn }
        if !waiting.isEmpty {
            menu.addItem(.separator())
            info(menu, "窝边排队：" + waiting.map { $0.spec.title }.joined(separator: "、"))
        }
        menu.addItem(.separator())
        menu.addItem(AddAccountMenu.item(model: model))
        menu.addItem(FocusGuardMenu.item(model: model))
        menu.addItem(MenuL10n.languageItem(model: model))
        let lockItem = NSMenuItem(title: "锁屏显示", action: nil, keyEquivalent: "")
        let lockSub = NSMenu()
        lockSub.autoenablesItems = false
        lockSub.addItem(ClosureMenuItem(title: "安装并打开屏保设置…") { [weak self] in
            _ = self?.model.lockScreen.installScreenSaver(openSettings: true)
        })
        lockSub.addItem(ClosureMenuItem(title: "预览屏保") { [weak self] in
            self?.model.lockScreen.previewScreenSaver()
        })
        let notifToggle = ClosureMenuItem(title: "锁屏时显示额度通知摘要") { [weak self] in
            guard let self else { return }
            self.model.config.lockScreenNotificationEnabled.toggle()
            self.model.persistConfig()
            self.model.lockScreen.handleNotificationToggleChanged()
        }
        notifToggle.state = model.config.lockScreenNotificationEnabled ? .on : .off
        lockSub.addItem(notifToggle)
        lockItem.submenu = lockSub
        menu.addItem(lockItem)

        let hideTitle = model.config.hideHotkey.isEmpty ? "一键隐藏" : "一键隐藏（\(GlobalHotKey.display(model.config.hideHotkey))）"
        menu.addItem(ClosureMenuItem(title: hideTitle) { [weak self] in self?.model.setHidden(true) })
        menu.addItem(.separator())

        let demoRoot = NSMenuItem(title: "演示", action: nil, keyEquivalent: "")
        let demoSub = NSMenu()
        demoSub.autoenablesItems = false
        demoSub.addItem(ClosureMenuItem(title: "演示互动协作") { [weak self] in self?.playDemoCollab() })
        demoSub.addItem(ClosureMenuItem(title: "演示猛猛干活") { [weak self] in self?.model.onDemoBusy?() })
        let demoHatchItem = ClosureMenuItem(title: "演示破壳") { [weak self] in self?.previewHatch() }
        demoHatchItem.isEnabled = !inside.isEmpty
        demoSub.addItem(demoHatchItem)
        demoRoot.submenu = demoSub
        menu.addItem(demoRoot)
        let canLeave = inside.filter { !$0.spec.tucked && phase($0.spec.id) == .inside }
        if canLeave.count > 1 {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem(title: "全部出巢") { [weak self] in
                guard let self else { return }
                var manual = self.nest.manual
                for item in canLeave { manual.remove(item.spec.id); self.model.markActive(specID: item.spec.id) }
                self.nest.manual = manual
                self.sync()
            })
        }
        return menu
    }

    private func considerIdle(now: Date) {
        let manuallyNested = nest.manual
        let turtles = windows.values.flatMap(\.turtleView.items).filter { item in
            item.spec.tucked || (
                phase(item.spec.id) == .outside && !manuallyNested.contains(item.spec.id)
                    && !model.activity(for: item.spec, now: now).isWorking
            )
        }.map { item in
            (id: item.spec.id, x: item.body.position.x, y: item.body.position.y, tucked: item.spec.tucked)
        }
        guard let moment = IdleSocial.consider(turtles: turtles, now: now, last: lastSocial == now ? nil : lastSocial.addingTimeInterval(-20), enabled: true) else {
            return
        }
        if moment.kind == .cheer {
            // Comfort the exhausted egg sitting in the nest via bubble + floating heart at the friend's spot.
            model.board.say(specID: moment.leftID, text: "💛 " + moment.text, until: now.addingTimeInterval(4.5))
            return
        }
        startMeeting(speaker: moment.leftID, listener: moment.rightID, text: moment.text, reply: moment.reply, kind: .chat)
    }

    private func decorate(_ item: DrawTurtle, activity precomputed: AgentActivity? = nil, now: Date) -> DrawTurtle {
        var copy = item
        if item.spec.tucked, let resets = item.spec.resetsAt {
            copy.recovery = ChineseFormat.recoveryCountdown(until: resets, now: now)
        } else {
            copy.recovery = nil
        }
        let act = precomputed ?? model.activity(for: item.spec, now: now)
        copy.workIntensity = act.intensity
        copy.workLevel = act.level
        copy.workReason = act.reason
        copy.workDuration = act.startedAt.map { max(0, now.timeIntervalSince($0)) } ?? 0
        copy.displayedSliceIndex = AntigravityActiveModelDetector.activeSliceIndex(count: item.spec.modelSlices.count, at: now, cycleSeconds: 3.5)
        copy.facingLeft = facings[item.spec.id]?.facingLeft ?? (cos(item.body.heading) < 0)
        copy.bubble = model.board.bubble(for: item.spec.id, now: now)
        copy.working = act.isWorking || model.board.isWorking(item.spec.id)
        copy.drowsy = !item.spec.tucked && model.isAsleep(spec: item.spec, activity: act, now: now, manuallyInNest: nest.manual.contains(item.spec.id))
        copy.outcome = model.board.outcome(for: item.spec.id)
        if copy.bubble == nil, let reminder = reminders(now).first(where: { reminder in
            reminder.specID == item.spec.id || reminder.specID.hasPrefix(item.spec.id + "|")
        }) {
            copy.bubble = reminder.message
            copy.urgent = true
        } else {
            copy.urgent = false
        }
        return copy
    }

    private func ensureTimer(_ pace: TimerPace) {
        if timer != nil, timerPace == pace { return }
        timer?.invalidate()
        timerPace = pace
        lastTick = Date()
        let timer = Timer(timeInterval: pace.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tick()
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func makeWindow(screen: NSScreen) -> ClickThroughWindow {
        let window = ClickThroughWindow(
            contentRect: screen.visibleFrame,
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = false
        window.ignoresMouseEvents = true
        window.level = .floating
        // 「共享屏幕时不显示」: excluded from screen sharing / recording where macOS honours sharingType.
        window.sharingType = model.config.hideFromScreenSharing ? .none : .readOnly
        window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        window.isReleasedWhenClosed = false
        window.hidesOnDeactivate = false
        let view = TurtleOverlayView(frame: screen.visibleFrame)
        view.autoresizingMask = [.width, .height]
        // Layer-backed + redraw only on setNeedsDisplay(rect): only the small dirty areas around turtles are repainted.
        view.wantsLayer = true
        view.layerContentsRedrawPolicy = .onSetNeedsDisplay
        window.contentView = view
        return window
    }

    private func screenKey(_ screen: NSScreen) -> String {
        let frame = screen.frame
        return "\(screen.localizedName)|\(frame.origin.x)|\(frame.origin.y)|\(frame.size.width)|\(frame.size.height)"
    }
}


final class ClickThroughWindow: NSWindow {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
    var turtleView: TurtleOverlayView {
        contentView as! TurtleOverlayView
    }
}

/// Status line for the "keep away from the text field" feature; clickable to grant Accessibility.
@MainActor
enum FocusGuardMenu {
    static func item(model: AppModel) -> NSMenuItem {
        let guardian = model.focusGuard
        if guardian.trusted {
            let entry = NSMenuItem(title: guardian.menuLine, action: nil, keyEquivalent: "")
            entry.isEnabled = false
            return entry
        }
        return ClosureMenuItem(title: guardian.menuLine) { guardian.requestPermission() }
    }
}

/// 「添加账号」 submenu shared by the nest menu and the menu-bar menu; opens the same flows as Settings.
@MainActor
enum AddAccountMenu {
    static func item(model: AppModel) -> NSMenuItem {
        let root = NSMenuItem(title: "添加账号", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        sub.autoenablesItems = false
        sub.addItem(ClosureMenuItem(title: model.secrets.cursor == nil ? "登录 Cursor（Grok Bot 额度）…" : "重新登录 Cursor（Grok Bot 额度）…") { model.beginCursorLogin() })
        let cursorInfo = NSMenuItem(title: "   " + model.cursorStatusLine, action: nil, keyEquivalent: "")
        cursorInfo.isEnabled = false
        sub.addItem(cursorInfo)
        sub.addItem(.separator())
        sub.addItem(ClosureMenuItem(title: "Antigravity：登录另一个 Google 账号…") { model.beginAntigravityLogin() })
        sub.addItem(ClosureMenuItem(title: "Codex：添加 CODEX_HOME…") {
            NSApp.activate(ignoringOtherApps: true)
            if let path = model.chooseDirectory() { model.addCodexHome(path) }
        })
        sub.addItem(ClosureMenuItem(title: "Gemini：添加 GEMINI_CLI_HOME…") {
            NSApp.activate(ignoringOtherApps: true)
            if let path = model.chooseDirectory() { model.addGeminiHome(path) }
        })
        sub.addItem(ClosureMenuItem(title: "Grok：添加 GROK_HOME…") {
            NSApp.activate(ignoringOtherApps: true)
            if let path = model.chooseDirectory() { model.addGrokHome(path) }
        })
        sub.addItem(ClosureMenuItem(title: "Grok：粘贴 SuperGrok 令牌…（在设置里填写）") { model.openSettings?() })
        sub.addItem(ClosureMenuItem(title: "xAI：添加 Management 密钥…（在设置里填写）") { model.openSettings?() })
        sub.addItem(ClosureMenuItem(title: "Grok Bot / 自定义 JSON：打开 manual 目录") { model.revealManualFolder() })
        sub.addItem(.separator())
        sub.addItem(ClosureMenuItem(title: "打开设置…") { model.openSettings?() })
        root.submenu = sub
        return root
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
        isEnabled = true
    }

    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func fire() {
        handler()
    }
}

enum TimerPace: Equatable {
    case interactive
    case crawl
    case live
    case idle

    var interval: TimeInterval {
        switch self {
        case .interactive: return 1.0 / 12.0
        case .crawl: return 1.0 / 6.0
        case .live: return 0.5
        case .idle: return 1.0
        }
    }
}

struct DrawTurtle {
    var body: TurtleBody
    var spec: TurtleSpec
    var happy: Bool
    var recovery: String? = nil
    var bubble: String? = nil
    var urgent = false
    var working = false
    var workIntensity: Double = 0
    var workLevel: WorkLevel = .idle
    var workReason: String = ""
    var workDuration: TimeInterval = 0
    var outcome: JobPhase? = nil
    var hidden = false            // inside the nest
    var queuedOut = false
    var portal: Double? = nil     // 0…1 visibility while passing through the entrance
    var queuePosition: Int? = nil
    var exitPosition: Int? = nil
    var moving = false
    var looking = false
    var carried = false
    var gait: Double = 0
    var seed: Double = 0
    var sleeping = false
    var sizeFactor: CGFloat = 1
    var talking = false
    var peeking = false
    var celebrating = false
    var carryingParcel = false
    var carryingScroll = false
    var drowsy = false            // idle agent: crawling home / sleeping in the nest
    var hatch: Double? = nil      // 0…1 progress of the hatching animation
    var displayedSliceIndex = 0
    var facingLeft = false

    var nestPresentation: TurtleNestPresentation {
        TurtleNestPresentation.resolve(tucked: spec.tucked, isWorking: working, isAsleep: drowsy)
    }
}

/// A small transparent layer-backed view that paints part of the overlay in overlay coordinates.
final class SpriteView: NSView {
    var painter: (() -> Void)?
    override var isOpaque: Bool { false }
    override var isFlipped: Bool { false }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // Mouse handling stays with the overlay view.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func draw(_ dirtyRect: NSRect) {
        guard let painter else { return }
        NSGraphicsContext.saveGraphicsState()
        let shift = NSAffineTransform()
        shift.translateX(by: -frame.origin.x, yBy: -frame.origin.y)
        shift.concat()
        painter()
        NSGraphicsContext.restoreGraphicsState()
    }
}

enum NestGeometry {
    /// Hole centre relative to the nest centre, in points at scale 1.
    /// Where turtles climb over the rim (left edge of the ring) and where they settle inside.
    static let holeOffset = (x: -98.0, y: 4.0)
    static let insideOffset = (x: -46.0, y: 6.0)
    static let halfWidth: CGFloat = 112
    static let height: CGFloat = 92
    // Woven ring (ellipse) relative to the nest centre.
    static let ringCenter = (x: 6.0, y: 8.0)
    static let outer = (rx: 110.0, ry: 46.0)
    static let inner = (rx: 82.0, ry: 27.0)
}

final class TurtleOverlayView: NSView {
    var items: [DrawTurtle] = []
    var interactionFX: [InteractionFX] = []
    var origin: CGPoint = .zero
    var scale: CGFloat = 1
    var showCountdown = true
    var sky = SkyState()
    /// Debug preview of a weather / night (demo-weather file), shown until `until`.
    var demoSky: (weather: SkyWeather, night: Bool, until: Date)?
    var nestCenter: CGPoint? {
        didSet {}
    }

    var onDragTurtle: ((String, CGPoint) -> Void)?
    var onDropTurtle: ((String, CGPoint) -> Void)?
    var onClickTurtle: ((String, NSEvent, NSView) -> Void)?
    var onDragNest: ((CGPoint) -> Void)?
    var onDropNest: (() -> Void)?
    var onClickNest: ((NSEvent, NSView) -> Void)?

    private enum Grab {
        case turtle(String, offset: CGPoint)
        case nest(offset: CGPoint)
    }
    private var grab: Grab?
    private var lastNestPaint = Date.distantPast
    private var downAt: CGPoint = .zero
    private var dragged = false

    override var isOpaque: Bool { false }
    override var isFlipped: Bool { false }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    // MARK: hit testing (global screen coordinates)

    func hitTurtle(global p: CGPoint) -> DrawTurtle? {
        for item in items.reversed() where !item.hidden && item.portal == nil {
            let rect = CGRect(x: item.body.position.x - 28 * scale, y: item.body.position.y - 20 * scale, width: 56 * scale, height: 44 * scale)
            if rect.contains(p) { return item }
        }
        let fallbackBox = CGRect(x: -76 * scale, y: 28 * scale, width: 152 * scale, height: 68 * scale)
        for item in items.reversed() where !item.hidden && item.portal == nil {
            let boxes = labelHitBoxes[item.spec.id] ?? [fallbackBox]
            for rel in boxes {
                let globalBox = CGRect(
                    x: item.body.position.x + rel.minX,
                    y: item.body.position.y + rel.minY,
                    width: rel.width,
                    height: rel.height
                ).insetBy(dx: -2 * scale, dy: -2 * scale)
                if globalBox.contains(p) { return item }
            }
        }
        return nil
    }

    func hitNest(global p: CGPoint, margin: CGFloat = 0) -> Bool {
        guard let c = nestCenter else { return false }
        let rect = CGRect(
            x: c.x - (NestGeometry.halfWidth + margin) * scale,
            y: c.y - (46 + margin) * scale,
            width: 2 * (NestGeometry.halfWidth + margin) * scale,
            height: (106 + 2 * margin) * scale
        )
        return rect.contains(p)
    }

    /// Movement and hit testing advance independently of the cached body poses.
    private var sprites: [String: CALayer] = [:]
    private var lastBodyPaint: [String: Date] = [:]
    private var labels: [String: CALayer] = [:]
    private var labelState: [String: (key: LabelKey, at: Date)] = [:]
    private var labelHitBoxes: [String: [CGRect]] = [:]

    private struct LabelKey: Equatable {
        let spec: TurtleSpec
        let sliceIndex: Int
        let bubble: String?
        let recovery: String?
        let urgent: Bool
        let workLevel: WorkLevel
        let queuePosition: Int?
        let queueMoving: Bool
        let queueDrowsy: Bool
        let talking: Bool
        let talkingFacingLeft: Bool
        let english: Bool
        let showCountdown: Bool
        let scale: CGFloat
    }
    private lazy var nestSprite: SpriteView = {
        let sprite = SpriteView(frame: .zero)
        sprite.painter = { [weak self] in self?.paintNest() }
        addSubview(sprite, positioned: .below, relativeTo: nil)
        return sprite
    }()
    /// Sky, sun/moon, clouds, weather and the palm tree: behind the nest, repainted at a low rate.
    private lazy var sceneSprite: SpriteView = {
        let sprite = SpriteView(frame: .zero)
        sprite.painter = { [weak self] in self?.paintScene() }
        addSubview(sprite, positioned: .below, relativeTo: nil)
        return sprite
    }()
    private lazy var fxSprite: SpriteView = {
        let sprite = SpriteView(frame: .zero)
        sprite.painter = { [weak self] in self?.paintInteractionFX() }
        addSubview(sprite)
        sprite.layer?.zPosition = 2
        return sprite
    }()
    private var lastScenePaint = Date.distantPast

    func invalidate(old: [DrawTurtle], new: [DrawTurtle], force: Bool = false) {
        let oldByID = Dictionary(old.map { ($0.spec.id, $0) }, uniquingKeysWith: { first, _ in first })
        let now = Date()
        let backingScale = window?.backingScaleFactor ?? 1
        let outsideCount = new.lazy.filter { !$0.hidden && $0.portal == nil }.count
        let normalPoseInterval = max(0.32, Double(outsideCount) / 5)
        var alive = Set<String>()
        var drewNormalPose = false
        for item in new where !item.hidden && item.portal == nil {
            let id = item.spec.id
            alive.insert(id)
            let prev = oldByID[id]
            let sprite: CALayer
            if let existing = sprites[id] {
                sprite = existing
            } else {
                sprite = makeSpriteLayer(zPosition: 0.5)
                sprites[id] = sprite
            }
            let frame = bodyRect(for: item)
            let interactivePose = item.carried || item.talking || item.celebrating
                || item.carryingParcel || item.carryingScroll || item.hatch != nil
            let animated = interactivePose || item.moving || item.working || item.happy
                || item.looking || item.peeking || item.urgent
            let poseInterval = interactivePose ? 1.0 / 14 : normalPoseInterval
            let poseDue = animated && (interactivePose || !drewNormalPose)
                && now.timeIntervalSince(lastBodyPaint[id] ?? .distantPast) >= poseInterval
            if force || sprite.contents == nil || sprite.frame.size != frame.size
                || sprite.contentsScale != backingScale || bodyAppearanceChanged(from: prev, to: item) || poseDue {
                if let image = renderSprite(item, frame: frame, backingScale: backingScale, draw: drawTurtle) {
                    sprite.contentsScale = backingScale
                    sprite.contents = image
                    lastBodyPaint[id] = now
                    if !interactivePose { drewNormalPose = true }
                }
            }
            if sprite.frame != frame { sprite.frame = frame }

            let label: CALayer
            if let existing = labels[id] {
                label = existing
            } else {
                label = makeSpriteLayer(zPosition: 1)
                labels[id] = label
            }
            let labelFrame = dirtyRect(for: item)
            let key = labelKey(item)
            let state = labelState[id]
            let soonReset = (item.spec.resetsAt?.timeIntervalSince(now) ?? 9999) < 90
            let timedRefreshInterval: TimeInterval = soonReset ? 1.0 : 30.0
            if force || label.frame.size != labelFrame.size || label.contentsScale != backingScale
                || state?.key != key || state.map({ now.timeIntervalSince($0.at) >= timedRefreshInterval }) == true {
                if let image = renderSprite(item, frame: labelFrame, backingScale: backingScale, draw: drawTurtleLabel) {
                    label.contentsScale = backingScale
                    label.contents = image
                    labelState[id] = (key, now)
                }
            }
            if label.frame != labelFrame { label.frame = labelFrame }
        }
        for (id, sprite) in sprites where !alive.contains(id) {
            sprite.removeFromSuperlayer()
            sprites[id] = nil
            lastBodyPaint[id] = nil
        }
        for (id, label) in labels where !alive.contains(id) {
            label.removeFromSuperlayer()
            labels[id] = nil
            labelState[id] = nil
            labelHitBoxes[id] = nil
        }
        // The nest + badge only change when someone passes the entrance, or once a second for the countdown.
        let nestBusy = force || new.contains { $0.portal != nil || $0.hatch != nil } || old.map(\.hidden) != new.map(\.hidden)
            || old.map { $0.hatch != nil } != new.map { $0.hatch != nil }
        let homeWorking = new.contains { $0.hidden && $0.working && !$0.spec.tucked }
        let nestInterval: TimeInterval = homeWorking ? 0.32 : ((nestBusy || new.contains(where: { $0.hidden })) ? 1.0 : 15.0)
        if let rect = nestDirtyRect() {
            nestSprite.isHidden = false
            let frame = rect.intersection(bounds).integral
            if nestSprite.frame != frame {
                nestSprite.frame = frame
                nestSprite.needsDisplay = true
            }
            if nestBusy || now.timeIntervalSince(lastNestPaint) >= nestInterval {
                lastNestPaint = now
                nestSprite.needsDisplay = true
            }
        } else if sprites.isEmpty == false || !nestSprite.isHidden {
            nestSprite.isHidden = true
        }
        if let c = nestCenter {
            _ = nestSprite   // make sure the nest sprite exists first so the scene sits behind it
            let local = CGPoint(x: c.x - origin.x, y: c.y - origin.y)
            let rect = NSRect(x: local.x - 320 * scale, y: local.y - 50 * scale, width: 520 * scale, height: 390 * scale)
            let frame = rect.intersection(bounds).integral
            sceneSprite.isHidden = frame.isEmpty
            if sceneSprite.frame != frame {
                sceneSprite.frame = frame
                sceneSprite.needsDisplay = true
            }
            let w = (demoSky.flatMap { $0.until > now ? $0.weather : nil }) ?? (sky.known ? sky.weather : .partly)
            let wet = w == .rain || w == .snow || w == .thunder
            if now.timeIntervalSince(lastScenePaint) >= (wet ? 0.32 : 4.0) {
                lastScenePaint = now
                sceneSprite.needsDisplay = true
            }
        } else {
            sceneSprite.isHidden = true
        }
        if interactionFX.isEmpty {
            fxSprite.isHidden = true
        } else {
            fxSprite.isHidden = false
            fxSprite.frame = bounds
            fxSprite.needsDisplay = true
        }
    }

    private func makeSpriteLayer(zPosition: CGFloat) -> CALayer {
        let sprite = CALayer()
        sprite.zPosition = zPosition
        sprite.actions = ["bounds": NSNull(), "position": NSNull(), "contents": NSNull()]
        layer?.addSublayer(sprite)
        return sprite
    }

    private func bodyAppearanceChanged(from previous: DrawTurtle?, to item: DrawTurtle) -> Bool {
        guard let previous else { return true }
        return previous.facingLeft != item.facingLeft || previous.spec.tucked != item.spec.tucked
            || previous.spec.stale != item.spec.stale || previous.spec.unconfigured != item.spec.unconfigured
            || previous.spec.shell != item.spec.shell || previous.working != item.working
            || previous.workLevel != item.workLevel || previous.outcome != item.outcome
            || previous.moving != item.moving || previous.sleeping != item.sleeping
            || previous.carried != item.carried || previous.happy != item.happy
            || previous.looking != item.looking || previous.urgent != item.urgent
            || previous.talking != item.talking || previous.peeking != item.peeking
            || previous.celebrating != item.celebrating || previous.sizeFactor != item.sizeFactor
            || previous.carryingParcel != item.carryingParcel || previous.carryingScroll != item.carryingScroll
    }

    private func renderSprite(
        _ item: DrawTurtle, frame: CGRect, backingScale: CGFloat, draw: (DrawTurtle, CGPoint) -> Void
    ) -> CGImage? {
        guard let context = CGContext(
            data: nil, width: Int(ceil(frame.width * backingScale)), height: Int(ceil(frame.height * backingScale)),
            bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.scaleBy(x: backingScale, y: backingScale)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
        draw(item, CGPoint(
            x: item.body.position.x - origin.x - frame.minX,
            y: item.body.position.y - origin.y - frame.minY
        ))
        return context.makeImage()
    }

    private func labelKey(_ item: DrawTurtle) -> LabelKey {
        LabelKey(spec: item.spec, sliceIndex: item.displayedSliceIndex, bubble: item.bubble,
                 recovery: item.recovery, urgent: item.urgent, workLevel: item.workLevel,
                 queuePosition: item.queuePosition, queueMoving: item.queuePosition == 0 && item.moving,
                 queueDrowsy: item.queuePosition == 0 && item.drowsy, talking: item.talking,
                 talkingFacingLeft: item.talking && item.facingLeft, english: L10n.isEnglish,
                 showCountdown: showCountdown, scale: scale)
    }

    // MARK: scene (sky, sun/moon, clouds, weather, palm tree)

    private func paintScene() {
        guard let cg = nestCenter else { return }
        let c = CGPoint(x: cg.x - origin.x, y: cg.y - origin.y)
        let s = scale
        let now = Date()
        let t = CGFloat(now.timeIntervalSinceReferenceDate)
        let cal = Calendar.current
        let today = cal.startOfDay(for: now)
        let sunrise = sky.sunrise ?? today.addingTimeInterval(6.5 * 3600)
        let sunset = sky.sunset ?? today.addingTimeInterval(17.5 * 3600)
        let demo = demoSky.flatMap { $0.until > now ? $0 : nil }
        let weather: SkyWeather = demo?.weather ?? (sky.known ? sky.weather : .partly)
        let isDay = demo.map { !$0.night } ?? (now >= sunrise && now < sunset)
        // 0…1 progress of the sun (day) or moon (night) across the sky
        var progress: CGFloat
        if demo != nil {
            progress = 0.35
        } else if isDay {
            progress = CGFloat(now.timeIntervalSince(sunrise) / sunset.timeIntervalSince(sunrise))
        } else {
            let night = 86400 - sunset.timeIntervalSince(sunrise)
            let since = now >= sunset ? now.timeIntervalSince(sunset) : now.timeIntervalSince(sunset.addingTimeInterval(-86400))
            progress = CGFloat(max(0, min(1, since / night)))
        }
        let gloomy = weather == .cloudy || weather == .rain || weather == .thunder || weather == .fog || weather == .snow

        // 2) stars at night
        if !isDay && !gloomy {
            for k in 0..<16 {
                let fx = CGFloat((k * 73) % 100) / 100, fy = CGFloat((k * 37 + 11) % 100) / 100
                let p = NSPoint(x: c.x - 270 * s + fx * 430 * s, y: c.y + 120 * s + fy * 150 * s)
                let tw = 0.5 + 0.5 * sin(t * 2 + CGFloat(k))
                NSColor(calibratedWhite: 1, alpha: 0.35 + 0.5 * tw).setFill()
                let r = (k % 3 == 0 ? 1.6 : 1.0) * s
                NSBezierPath(ovalIn: NSRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)).fill()
            }
        }

        // 3) sun or moon on an arc over the nest
        let left = NSPoint(x: c.x - 250 * s, y: c.y + 150 * s), right = NSPoint(x: c.x + 95 * s, y: c.y + 150 * s)
        let body = NSPoint(x: left.x + (right.x - left.x) * progress, y: left.y + 125 * s * sin(.pi * progress))
        // 4) drifting clouds
        let cloudCount: Int
        switch weather {
        case .clear: cloudCount = 1
        case .partly: cloudCount = 2
        case .fog: cloudCount = 4
        case .cloudy, .rain, .snow, .thunder: cloudCount = 5
        }
        let dark = weather == .rain || weather == .thunder || weather == .cloudy || weather == .snow
        let span = 560 * s
        var cloudCenters: [NSPoint] = []
        for k in 0..<cloudCount {
            let speed = (4 + CGFloat(k % 3) * 2.5) * s
            let phase0 = CGFloat(k) * 0.37 * span
            let x = c.x - 330 * s + ((t * speed + phase0).truncatingRemainder(dividingBy: span))
            let y = c.y + (190 + CGFloat((k * 47) % 100)) * s
            let size = (0.8 + CGFloat(k % 2) * 0.35) * s
            cloudCenters.append(NSPoint(x: x, y: y))
            var color: NSColor = isDay ? NSColor(calibratedWhite: 1, alpha: 0.92) : NSColor(calibratedRed: 0.72, green: 0.76, blue: 0.88, alpha: 0.75)
            if dark { color = isDay ? NSColor(calibratedRed: 0.58, green: 0.62, blue: 0.68, alpha: 0.95) : NSColor(calibratedRed: 0.32, green: 0.35, blue: 0.44, alpha: 0.9) }
            drawCloud(at: NSPoint(x: x, y: y), size: size, color: color)
        }

        // sun / moon drawn over the drifting clouds so its face stays visible
        if isDay {
            let shy = weather == .rain || weather == .thunder || weather == .cloudy || weather == .snow || weather == .fog
            drawKawaiiSun(at: body, radius: 17 * s, time: t, shy: shy)
            if shy {
                // peeking out from behind a cloud
                drawCloud(at: NSPoint(x: body.x - 14 * s, y: body.y - 19 * s), size: 0.85 * s,
                          color: weather == .rain || weather == .thunder ? NSColor(calibratedRed: 0.78, green: 0.81, blue: 0.86, alpha: 0.98) : NSColor(calibratedWhite: 0.97, alpha: 0.98))
            }
        } else {
            // moon phase from a known new moon (2000-01-06 18:14 UTC), synodic month 29.53 days
            let age = (now.timeIntervalSince1970 - 947_182_440) / 86400
            let phase = CGFloat((age.truncatingRemainder(dividingBy: 29.530588) + 29.530588).truncatingRemainder(dividingBy: 29.530588) / 29.530588)
            drawKawaiiMoon(at: body, radius: 15 * s, phase: phase)
        }

        // 5) precipitation / lightning
        let fallTop = c.y + 230 * s, fallBottom = c.y - 20 * s
        let height = fallTop - fallBottom
        if weather == .rain || weather == .thunder {
            NSColor(calibratedRed: 0.62, green: 0.78, blue: 1, alpha: 0.75).setStroke()
            for k in 0..<46 {
                let fx = CGFloat((k * 61) % 97) / 97
                let x0 = c.x - 300 * s + fx * 480 * s
                let y = fallTop - ((t * 260 * s + CGFloat(k) * 37 * s).truncatingRemainder(dividingBy: height))
                let drop = NSBezierPath()
                drop.lineWidth = 1.3 * s
                drop.lineCapStyle = .round
                drop.move(to: NSPoint(x: x0, y: y))
                drop.line(to: NSPoint(x: x0 - 2.5 * s, y: y - 9 * s))
                drop.stroke()
            }
        }
        if weather == .snow {
            NSColor(calibratedWhite: 1, alpha: 0.92).setFill()
            for k in 0..<40 {
                let fx = CGFloat((k * 61) % 97) / 97
                let y = fallTop - ((t * 28 * s + CGFloat(k) * 23 * s).truncatingRemainder(dividingBy: height))
                let x = c.x - 300 * s + fx * 480 * s + sin(t * 1.3 + CGFloat(k)) * 6 * s
                let r = (k % 3 == 0 ? 2.6 : 1.8) * s
                NSBezierPath(ovalIn: NSRect(x: x - r, y: y - r, width: 2 * r, height: 2 * r)).fill()
            }
        }
        if weather == .thunder {
            let cycle = t.truncatingRemainder(dividingBy: 9)
            if cycle < 0.35, let cloud = cloudCenters.first {
                let flash = cycle < 0.12 || (cycle > 0.2 && cycle < 0.28)
                if flash {
                    let bolt = NSBezierPath()
                    bolt.move(to: NSPoint(x: cloud.x, y: cloud.y - 8 * s))
                    bolt.line(to: NSPoint(x: cloud.x - 9 * s, y: cloud.y - 38 * s))
                    bolt.line(to: NSPoint(x: cloud.x + 2 * s, y: cloud.y - 40 * s))
                    bolt.line(to: NSPoint(x: cloud.x - 8 * s, y: cloud.y - 75 * s))
                    bolt.lineWidth = 3 * s
                    bolt.lineJoinStyle = .miter
                    NSColor(calibratedRed: 1, green: 0.95, blue: 0.55, alpha: 1).setStroke()
                    bolt.stroke()
                }
            }
        }
        if weather == .fog {
            NSColor(calibratedWhite: 0.9, alpha: 0.18).setFill()
            for k in 0..<3 {
                NSBezierPath(roundedRect: NSRect(x: c.x - 280 * s + sin(t * 0.2 + CGFloat(k)) * 20 * s, y: c.y + (40 + CGFloat(k) * 40) * s, width: 420 * s, height: 16 * s), xRadius: 8 * s, yRadius: 8 * s).fill()
            }
        }

        // 6) coconut palm on the right side of the nest
        drawPalm(base: NSPoint(x: c.x + 118 * s, y: c.y - 18 * s), time: t, night: !isDay)
    }

    /// Cute sun: soft rounded rays turning slowly, warm disc, ^ ^ eyes, blush and a smile.
    private func drawKawaiiSun(at c: NSPoint, radius r: CGFloat, time t: CGFloat, shy: Bool) {
        let rayColor = NSColor(calibratedRed: 1.0, green: 0.70, blue: 0.26, alpha: 1)
        rayColor.setFill()
        rayColor.setStroke()
        for k in 0..<10 {
            let a = CGFloat(k) / 10 * 2 * .pi + t * 0.25
            let half: CGFloat = 0.2
            let ray = NSBezierPath()
            ray.move(to: NSPoint(x: c.x + cos(a - half) * r * 1.08, y: c.y + sin(a - half) * r * 1.08))
            ray.line(to: NSPoint(x: c.x + cos(a) * r * 1.55, y: c.y + sin(a) * r * 1.55))
            ray.line(to: NSPoint(x: c.x + cos(a + half) * r * 1.08, y: c.y + sin(a + half) * r * 1.08))
            ray.close()
            ray.lineJoinStyle = .round
            ray.lineWidth = r * 0.16
            ray.fill()
            ray.stroke()
        }
        let disc = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        NSGradient(starting: NSColor(calibratedRed: 1.0, green: 0.93, blue: 0.42, alpha: 1),
                   ending: NSColor(calibratedRed: 1.0, green: 0.76, blue: 0.24, alpha: 1))?.draw(in: disc, relativeCenterPosition: NSPoint(x: -0.3, y: 0.35))
        drawFace(center: c, size: r, sleepy: false, smile: shy ? 0.6 : 1)
    }

    /// Cute moon: cream crescent that follows the phase, with a sleepy smiling face (round face near full).
    private func drawKawaiiMoon(at c: NSPoint, radius r: CGFloat, phase: CGFloat) {
        var lit = phase < 0.5 ? phase * 2 : (1 - phase) * 2      // 0 new … 1 full
        lit = max(lit, 0.38)                                      // always leave room for the face
        let waxing = phase < 0.5                                   // lit on the right while waxing
        let dir: CGFloat = waxing ? 1 : -1
        let disc = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        let shape: NSBezierPath
        if lit > 0.92 {
            shape = disc
        } else {
            let d = 2 * r * lit
            shape = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
            shape.append(NSBezierPath(ovalIn: NSRect(x: c.x - r - dir * d, y: c.y - r + r * 0.08, width: 2 * r, height: 2 * r)))
            shape.windingRule = .evenOdd
        }
        NSGraphicsContext.saveGraphicsState()
        shape.addClip()
        disc.addClip()
        NSGradient(starting: NSColor(calibratedRed: 1.0, green: 0.97, blue: 0.80, alpha: 1),
                   ending: NSColor(calibratedRed: 0.99, green: 0.88, blue: 0.56, alpha: 1))?.draw(in: disc, relativeCenterPosition: NSPoint(x: dir * 0.4, y: 0.3))
        // face sits on the lit part
        let faceX = c.x + dir * r * (1 - lit) * 0.62
        drawFace(center: NSPoint(x: faceX, y: c.y - r * 0.05), size: r * (0.62 + 0.38 * lit), sleepy: true, smile: 0.8)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Shared kawaii face. sleepy = closed "‿" eyes, otherwise happy "^" eyes.
    private func drawFace(center c: NSPoint, size r: CGFloat, sleepy: Bool, smile: CGFloat) {
        let ink = NSColor(calibratedRed: 0.42, green: 0.24, blue: 0.12, alpha: 1)
        ink.setStroke()
        for side in [-1.0, 1.0] as [CGFloat] {
            let e = NSPoint(x: c.x + side * r * 0.36, y: c.y + r * 0.12)
            let eye = NSBezierPath()
            eye.lineWidth = r * 0.1
            eye.lineCapStyle = .round
            if sleepy {
                eye.move(to: NSPoint(x: e.x - r * 0.14, y: e.y + r * 0.03))
                eye.curve(to: NSPoint(x: e.x + r * 0.14, y: e.y + r * 0.03), controlPoint1: NSPoint(x: e.x - r * 0.08, y: e.y - r * 0.1), controlPoint2: NSPoint(x: e.x + r * 0.08, y: e.y - r * 0.1))
            } else {
                eye.move(to: NSPoint(x: e.x - r * 0.14, y: e.y - r * 0.04))
                eye.curve(to: NSPoint(x: e.x + r * 0.14, y: e.y - r * 0.04), controlPoint1: NSPoint(x: e.x - r * 0.08, y: e.y + r * 0.12), controlPoint2: NSPoint(x: e.x + r * 0.08, y: e.y + r * 0.12))
            }
            eye.stroke()
            NSColor(calibratedRed: 1.0, green: 0.52, blue: 0.58, alpha: 0.55).setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x + side * r * 0.56 - r * 0.15, y: c.y - r * 0.2, width: r * 0.3, height: r * 0.17)).fill()
            ink.setStroke()
        }
        let w = r * 0.2 * smile
        let mouth = NSBezierPath()
        mouth.lineWidth = r * 0.09
        mouth.lineCapStyle = .round
        mouth.move(to: NSPoint(x: c.x - w, y: c.y - r * 0.16))
        mouth.curve(to: NSPoint(x: c.x + w, y: c.y - r * 0.16), controlPoint1: NSPoint(x: c.x - w * 0.5, y: c.y - r * 0.16 - w * 0.9), controlPoint2: NSPoint(x: c.x + w * 0.5, y: c.y - r * 0.16 - w * 0.9))
        mouth.stroke()
    }

    private func drawCloud(at p: NSPoint, size k: CGFloat, color: NSColor) {
        let puffs: [(CGFloat, CGFloat, CGFloat)] = [(-22, 0, 14), (-6, 8, 18), (14, 4, 15), (28, -2, 11), (4, -6, 14)]
        let path = NSBezierPath()
        for (dx, dy, r) in puffs {
            path.append(NSBezierPath(ovalIn: NSRect(x: p.x + (dx - r) * k, y: p.y + (dy - r) * k, width: 2 * r * k, height: 2 * r * k)))
        }
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.12)
        shadow.shadowBlurRadius = 6 * k
        shadow.shadowOffset = NSSize(width: 0, height: -3 * k)
        shadow.set()
        color.setFill()
        path.windingRule = .nonZero
        path.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor(calibratedWhite: 1, alpha: 0.35).setFill()
        NSBezierPath(ovalIn: NSRect(x: p.x - 14 * k, y: p.y + 10 * k, width: 16 * k, height: 8 * k)).fill()
    }

    private func drawPalm(base: NSPoint, time t: CGFloat, night: Bool) {
        let s = scale
        let sway = sin(t * 0.7) * 0.05
        let top = NSPoint(x: base.x - 26 * s + sway * 60 * s, y: base.y + 158 * s)
        // trunk: a gently curved, tapering band with ring marks
        let trunk = NSBezierPath()
        let c1 = NSPoint(x: base.x + 10 * s, y: base.y + 70 * s), c2 = NSPoint(x: top.x + 4 * s, y: top.y - 50 * s)
        func point(_ u: CGFloat) -> NSPoint {
            let a = 1 - u
            return NSPoint(x: a * a * a * base.x + 3 * a * a * u * c1.x + 3 * a * u * u * c2.x + u * u * u * top.x,
                           y: a * a * a * base.y + 3 * a * a * u * c1.y + 3 * a * u * u * c2.y + u * u * u * top.y)
        }
        var leftSide: [NSPoint] = [], rightSide: [NSPoint] = []
        for i in 0...20 {
            let u = CGFloat(i) / 20
            let p = point(u)
            let w = (8 - 3.5 * u) * s
            leftSide.append(NSPoint(x: p.x - w, y: p.y))
            rightSide.append(NSPoint(x: p.x + w, y: p.y))
        }
        trunk.move(to: leftSide[0])
        for p in leftSide.dropFirst() { trunk.line(to: p) }
        for p in rightSide.reversed() { trunk.line(to: p) }
        trunk.close()
        let bark = night ? NSColor(calibratedRed: 0.42, green: 0.32, blue: 0.24, alpha: 1) : NSColor(calibratedRed: 0.66, green: 0.48, blue: 0.3, alpha: 1)
        NSGradient(starting: bark.blended(withFraction: 0.25, of: .black)!, ending: bark.blended(withFraction: 0.2, of: .white)!)?.draw(in: trunk, angle: 0)
        bark.blended(withFraction: 0.45, of: .black)?.setStroke()
        for i in 1..<14 {
            let u = CGFloat(i) / 14
            let p = point(u)
            let w = (8 - 3.5 * u) * s
            let ring = NSBezierPath()
            ring.lineWidth = 1 * s
            ring.move(to: NSPoint(x: p.x - w, y: p.y + 1.5 * s))
            ring.curve(to: NSPoint(x: p.x + w, y: p.y + 1.5 * s), controlPoint1: NSPoint(x: p.x - w / 2, y: p.y - 2 * s), controlPoint2: NSPoint(x: p.x + w / 2, y: p.y - 2 * s))
            ring.stroke()
        }
        // fronds
        let leaf = night ? NSColor(calibratedRed: 0.18, green: 0.42, blue: 0.3, alpha: 1) : NSColor(calibratedRed: 0.24, green: 0.66, blue: 0.32, alpha: 1)
        let fronds: [(CGFloat, CGFloat)] = [(2.9, 74), (2.4, 70), (1.85, 60), (1.25, 62), (0.6, 70), (0.15, 72), (-0.35, 58), (3.45, 60)]
        for (i, (angle, length)) in fronds.enumerated() {
            let a = angle + sway * (i % 2 == 0 ? 1.4 : -1)
            let L = length * s
            let tip = NSPoint(x: top.x + cos(a) * L, y: top.y + sin(a) * L * 0.55 - L * 0.32)
            let mid = NSPoint(x: top.x + cos(a) * L * 0.5, y: top.y + sin(a) * L * 0.5 + 10 * s)
            let rib = NSBezierPath()
            rib.move(to: top)
            rib.curve(to: tip, controlPoint1: mid, controlPoint2: NSPoint(x: (mid.x + tip.x) / 2, y: mid.y))
            // leaflets along the rib
            leaf.setStroke()
            for j in 1..<12 {
                let u = CGFloat(j) / 12
                let a1 = 1 - u
                let cp1 = mid, cp2 = NSPoint(x: (mid.x + tip.x) / 2, y: mid.y)
                let p = NSPoint(x: a1 * a1 * a1 * top.x + 3 * a1 * a1 * u * cp1.x + 3 * a1 * u * u * cp2.x + u * u * u * tip.x,
                                y: a1 * a1 * a1 * top.y + 3 * a1 * a1 * u * cp1.y + 3 * a1 * u * u * cp2.y + u * u * u * tip.y)
                let len = (13 - 8 * u) * s
                for side in [-1.0, 1.0] as [CGFloat] {
                    let l = NSBezierPath()
                    l.lineWidth = (3.2 - 1.6 * u) * s
                    l.lineCapStyle = .round
                    l.move(to: p)
                    l.line(to: NSPoint(x: p.x + side * len * 0.35, y: p.y - len))
                    l.stroke()
                }
            }
            leaf.blended(withFraction: 0.3, of: .black)?.setStroke()
            rib.lineWidth = 2.4 * s
            rib.lineCapStyle = .round
            rib.stroke()
        }
        // coconuts
        for (dx, dy) in [(-6.0, -6.0), (5.0, -8.0), (-1.0, -14.0)] as [(CGFloat, CGFloat)] {
            let r = 6 * s
            let p = NSPoint(x: top.x + dx * s, y: top.y + dy * s)
            NSGradient(starting: NSColor(calibratedRed: 0.36, green: 0.22, blue: 0.1, alpha: 1), ending: NSColor(calibratedRed: 0.58, green: 0.4, blue: 0.2, alpha: 1))?
                .draw(in: NSBezierPath(ovalIn: NSRect(x: p.x - r, y: p.y - r, width: 2 * r, height: 2 * r)), relativeCenterPosition: NSPoint(x: -0.3, y: 0.4))
        }
    }

    private func paintNest() {
        guard let c = nestCenter else { return }
        let local = CGPoint(x: c.x - origin.x, y: c.y - origin.y)
        drawNest(at: local)
        drawSleepers(items.filter { $0.hidden || $0.hatch != nil }, at: local)
        drawNestFront(at: local)
        // Turtles passing through the doorway are drawn over it.
        for item in items where !item.hidden && item.portal != nil {
            drawTurtle(item, at: CGPoint(x: item.body.position.x - origin.x, y: item.body.position.y - origin.y))
        }
        drawNestRoster(items.filter(\.hidden), at: local)
    }

    private func bodyRect(for item: DrawTurtle) -> NSRect {
        let x = item.body.position.x - origin.x
        let y = item.body.position.y - origin.y
        return NSRect(x: floor(x - 72 * scale), y: floor(y - 42 * scale), width: ceil(144 * scale), height: ceil(116 * scale))
    }

    private func dirtyRect(for item: DrawTurtle) -> NSRect {
        let x = item.body.position.x - origin.x
        let y = item.body.position.y - origin.y
        return NSRect(x: floor(x - 165 * scale), y: floor(y - 50 * scale), width: ceil(470 * scale), height: ceil(255 * scale))
    }

    private func nestDirtyRect() -> NSRect? {
        guard let c = nestCenter else { return nil }
        let local = CGPoint(x: c.x - origin.x, y: c.y - origin.y)
        let rows = CGFloat(items.filter { $0.hidden }.count)
        return NSRect(x: local.x - 420 * scale, y: local.y - 64 * scale, width: 670 * scale, height: (196 + rows * 18) * scale)
    }

    private func global(_ event: NSEvent) -> CGPoint {
        let local = convert(event.locationInWindow, from: nil)
        return CGPoint(x: local.x + origin.x, y: local.y + origin.y)
    }

    override func mouseDown(with event: NSEvent) {
        let p = global(event)
        downAt = p
        dragged = false
        if let item = hitTurtle(global: p) {
            grab = .turtle(item.spec.id, offset: CGPoint(x: item.body.position.x - p.x, y: item.body.position.y - p.y))
        } else if hitNest(global: p), let c = nestCenter {
            grab = .nest(offset: CGPoint(x: c.x - p.x, y: c.y - p.y))
        } else {
            grab = nil
        }
    }

    override func mouseDragged(with event: NSEvent) {
        let p = global(event)
        if !dragged && hypot(p.x - downAt.x, p.y - downAt.y) < 4 { return }
        dragged = true
        switch grab {
        case let .turtle(id, offset):
            onDragTurtle?(id, CGPoint(x: p.x + offset.x, y: p.y + offset.y))
        case let .nest(offset):
            onDragNest?(CGPoint(x: p.x + offset.x, y: p.y + offset.y))
        case nil:
            break
        }
    }

    override func mouseUp(with event: NSEvent) {
        let p = global(event)
        let wasDragged = dragged
        let current = grab
        grab = nil
        dragged = false
        switch current {
        case let .turtle(id, offset):
            if wasDragged {
                onDropTurtle?(id, CGPoint(x: p.x + offset.x, y: p.y + offset.y))
            } else {
                onClickTurtle?(id, event, self)
            }
        case .nest:
            if wasDragged { onDropNest?() } else { onClickNest?(event, self) }
        case nil:
            break
        }
    }

    override func rightMouseDown(with event: NSEvent) {
        let p = global(event)
        if let item = hitTurtle(global: p) {
            onClickTurtle?(item.spec.id, event, self)
        } else if hitNest(global: p) {
            onClickNest?(event, self)
        }
    }

    // MARK: drawing

    override func draw(_ dirtyRect: NSRect) {
        // Everything is drawn by the sprite subviews.
    }

    // MARK: nest drawing — a woven straw ring nest with a twig-arch doorway

    private func ringRect(_ c: CGPoint, _ r: (rx: Double, ry: Double), dy: CGFloat = 0) -> NSRect {
        let s = scale
        let cx = c.x + CGFloat(NestGeometry.ringCenter.x) * s
        let cy = c.y + CGFloat(NestGeometry.ringCenter.y) * s + dy * s
        return NSRect(x: cx - CGFloat(r.rx) * s, y: cy - CGFloat(r.ry) * s, width: CGFloat(r.rx) * 2 * s, height: CGFloat(r.ry) * 2 * s)
    }

    private func leaf(at p: NSPoint, angle: CGFloat, length: CGFloat, color: NSColor) {
        NSGraphicsContext.saveGraphicsState()
        let t = NSAffineTransform()
        t.translateX(by: p.x, yBy: p.y)
        t.rotate(byRadians: angle)
        t.concat()
        let path = NSBezierPath()
        path.move(to: .zero)
        path.curve(to: NSPoint(x: length, y: 0), controlPoint1: NSPoint(x: length * 0.3, y: length * 0.38), controlPoint2: NSPoint(x: length * 0.75, y: length * 0.3))
        path.curve(to: .zero, controlPoint1: NSPoint(x: length * 0.75, y: -length * 0.3), controlPoint2: NSPoint(x: length * 0.3, y: -length * 0.38))
        color.setFill()
        path.fill()
        color.blended(withFraction: 0.35, of: .black)?.setStroke()
        let vein = NSBezierPath()
        vein.lineWidth = 0.6 * scale
        vein.move(to: NSPoint(x: length * 0.1, y: 0))
        vein.line(to: NSPoint(x: length * 0.85, y: 0))
        vein.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Back part: leaves, the straw ring and the soft sandy bed inside.
    private func drawNest(at c: CGPoint) {
        let s = scale
        let outer = ringRect(c, NestGeometry.outer)
        let inner = ringRect(c, NestGeometry.inner, dy: 4)
        // soft shadow on the desktop
        NSColor(calibratedWhite: 0, alpha: 0.18).setFill()
        NSBezierPath(ovalIn: outer.insetBy(dx: -6 * s, dy: -2 * s).offsetBy(dx: 2 * s, dy: -7 * s)).fill()
        // leaves and grass poking out all around the rim
        let leafColors = [NSColor(calibratedRed: 0.42, green: 0.70, blue: 0.30, alpha: 1),
                          NSColor(calibratedRed: 0.55, green: 0.78, blue: 0.34, alpha: 1),
                          NSColor(calibratedRed: 0.33, green: 0.60, blue: 0.26, alpha: 1)]
        for k in 0..<22 {
            let a = CGFloat(k) / 22 * 2 * .pi + 0.13
            let p = NSPoint(x: outer.midX + cos(a) * outer.width / 2 * 0.93, y: outer.midY + sin(a) * outer.height / 2 * 0.9)
            leaf(at: p, angle: a + CGFloat(k % 3 - 1) * 0.35, length: (15 + CGFloat(k % 4) * 3) * s, color: leafColors[k % 3])
        }
        // straw ring
        let ring = NSBezierPath(ovalIn: outer)
        ring.append(NSBezierPath(ovalIn: inner).reversed)
        NSGradient(starting: NSColor(calibratedRed: 0.80, green: 0.58, blue: 0.28, alpha: 1),
                   ending: NSColor(calibratedRed: 0.97, green: 0.82, blue: 0.50, alpha: 1))?.draw(in: ring, angle: 90)
        weave(outer: outer, inner: inner, front: false)
        // sandy bed with a soft inner shadow
        let bed = NSBezierPath(ovalIn: inner)
        NSGradient(starting: NSColor(calibratedRed: 0.93, green: 0.80, blue: 0.58, alpha: 1),
                   ending: NSColor(calibratedRed: 0.99, green: 0.91, blue: 0.74, alpha: 1))?.draw(in: bed, angle: -90)
        NSGraphicsContext.saveGraphicsState()
        bed.addClip()
        NSColor(calibratedRed: 0.62, green: 0.43, blue: 0.2, alpha: 0.28).setFill()
        NSBezierPath(ovalIn: inner.offsetBy(dx: 0, dy: inner.height * 0.55)).fill()
        // a few soft straw bits lying in the bed
        NSColor(calibratedRed: 0.88, green: 0.70, blue: 0.38, alpha: 0.9).setStroke()
        for i in 0..<10 {
            let x = inner.minX + inner.width * (0.12 + 0.08 * CGFloat(i))
            let y = inner.minY + inner.height * (0.25 + 0.05 * CGFloat(i % 3))
            let straw = NSBezierPath()
            straw.lineWidth = 1.1 * s
            straw.move(to: NSPoint(x: x - 5 * s, y: y))
            straw.line(to: NSPoint(x: x + 5 * s, y: y + CGFloat(i % 2 == 0 ? 2 : -2) * s))
            straw.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
    }

    /// Short curved strokes along the ring so it reads as woven twigs/straw.
    private func weave(outer: NSRect, inner: NSRect, front: Bool) {
        let s = scale
        let dark = NSColor(calibratedRed: 0.62, green: 0.40, blue: 0.16, alpha: 0.9)
        let light = NSColor(calibratedRed: 1.0, green: 0.90, blue: 0.62, alpha: 0.9)
        for layer in 0..<3 {
            let t = (CGFloat(layer) + 0.5) / 3
            let rx = inner.width / 2 + (outer.width - inner.width) / 2 * t
            let ry = inner.height / 2 + (outer.height - inner.height) / 2 * t
            let cy = inner.midY + (outer.midY - inner.midY) * t
            for k in 0..<34 {
                let a = CGFloat(k) / 34 * 2 * .pi + CGFloat(layer) * 0.09
                let isFront = sin(a) < 0
                if isFront != front { continue }
                let p = NSPoint(x: outer.midX + cos(a) * rx, y: cy + sin(a) * ry)
                let tangent = NSPoint(x: -sin(a) * rx, y: cos(a) * ry)
                let len = hypot(tangent.x, tangent.y)
                let ux = tangent.x / len, uy = tangent.y / len
                let stroke = NSBezierPath()
                stroke.lineWidth = 2.1 * s
                stroke.lineCapStyle = .round
                stroke.move(to: NSPoint(x: p.x - ux * 7 * s, y: p.y - uy * 7 * s))
                stroke.curve(to: NSPoint(x: p.x + ux * 7 * s, y: p.y + uy * 7 * s),
                             controlPoint1: NSPoint(x: p.x - ux * 2 * s + uy * 2.5 * s, y: p.y - uy * 2 * s - ux * 2.5 * s),
                             controlPoint2: NSPoint(x: p.x + ux * 2 * s + uy * 2.5 * s, y: p.y + uy * 2 * s - ux * 2.5 * s))
                ((k + layer) % 2 == 0 ? dark : light).setStroke()
                stroke.stroke()
            }
        }
    }

    /// Front part of the ring (drawn over the nest's inhabitants) plus the arched twig doorway and the sign.
    private func drawNestFront(at c: CGPoint) {
        let s = scale
        let outer = ringRect(c, NestGeometry.outer)
        let inner = ringRect(c, NestGeometry.inner, dy: 4)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: NSRect(x: outer.minX - 20 * s, y: outer.minY - 20 * s, width: outer.width + 40 * s, height: inner.midY - outer.minY + 20 * s)).addClip()
        let ring = NSBezierPath(ovalIn: outer)
        ring.append(NSBezierPath(ovalIn: inner).reversed)
        NSGradient(starting: NSColor(calibratedRed: 0.80, green: 0.58, blue: 0.28, alpha: 1),
                   ending: NSColor(calibratedRed: 0.97, green: 0.82, blue: 0.50, alpha: 1))?.draw(in: ring, angle: 90)
        weave(outer: outer, inner: inner, front: true)
        NSGraphicsContext.restoreGraphicsState()

        // (no door: turtles climb over the rim on the left; a few soft leaves mark that spot)
        let rim = NSPoint(x: c.x + CGFloat(NestGeometry.holeOffset.x) * s, y: c.y + CGFloat(NestGeometry.holeOffset.y) * s)
        NSColor(calibratedRed: 1, green: 0.62, blue: 0.72, alpha: 1).setFill()
        let flower = NSPoint(x: rim.x + 6 * s, y: rim.y + 30 * s)
        for k in 0..<5 {
            let a = CGFloat(k) * 2 * .pi / 5
            NSBezierPath(ovalIn: NSRect(x: flower.x + cos(a) * 3 * s - 2.4 * s, y: flower.y + sin(a) * 3 * s - 2.4 * s, width: 4.8 * s, height: 4.8 * s)).fill()
        }
        NSColor(calibratedRed: 1, green: 0.85, blue: 0.3, alpha: 1).setFill()
        NSBezierPath(ovalIn: NSRect(x: flower.x - 1.8 * s, y: flower.y - 1.8 * s, width: 3.6 * s, height: 3.6 * s)).fill()
    }

    /// Where the inhabitants sit: the sandy bed, away from the doorway.
    private func chamberRect(_ c: CGPoint) -> NSRect {
        let s = scale
        return NSRect(x: c.x - 36 * s, y: c.y - 6 * s, width: 122 * s, height: 40 * s)
    }

    /// Manual nest residents can work here; only idle residents sleep. Exhausted turtles stay eggs.
    private func drawSleepers(_ inside: [DrawTurtle], at c: CGPoint) {
        guard !inside.isEmpty else { return }
        let chamber = chamberRect(c)
        let perRow = 3
        let rows = (inside.count + perRow - 1) / perRow
        let mini: CGFloat = rows > 1 ? 0.45 : 0.58
        // back row first so the front row overlaps it
        for (i, item) in inside.enumerated().reversed() {
            let row = i / perRow, col = i % perRow
            let inRow = min(perRow, inside.count - row * perRow)
            let x = chamber.minX + chamber.width * (CGFloat(col) + 0.5) / CGFloat(inRow)
            let y = chamber.minY + 8 * scale + CGFloat(row) * 15 * scale
            let p = CGPoint(x: x, y: y)
            if let h = item.hatch {
                drawHatch(item, at: p, mini: mini, progress: CGFloat(h))
                continue
            }
            if item.spec.tucked {
                drawEgg(item, bottom: p, mini: mini, tagLift: CGFloat(i % 2) * 13)
                continue
            }
            var copy = item
            copy.hidden = false
            copy.portal = nil
            let presentation = item.nestPresentation
            copy.sleeping = presentation == .sleeping
            copy.urgent = false
            copy.moving = false
            copy.outcome = nil
            copy.happy = false
            copy.sizeFactor = mini
            copy.body.heading = 0
            drawTurtle(copy, at: CGPoint(x: x, y: y + 9 * scale))
            if presentation == .sleeping {
                let float = CGFloat((Date().timeIntervalSinceReferenceDate + Double(i)).truncatingRemainder(dividingBy: 3) / 3)
                ("💤" as NSString).draw(at: NSPoint(x: x + 8 * scale + float * 3 * scale, y: y + 17 * scale + float * 7 * scale),
                                       withAttributes: [.font: NSFont.systemFont(ofSize: 10 * scale)])
            } else if presentation == .workingAtHome {
                ("💻" as NSString).draw(at: NSPoint(x: x + 6 * scale, y: y + 3 * scale),
                                       withAttributes: [.font: NSFont.systemFont(ofSize: 10 * scale)])
            }
        }
    }

    /// Upright egg: long axis vertical, wider at the bottom, sitting on the bed.
    private func eggPath(bottom p: CGPoint, width w: CGFloat, height h: CGFloat) -> NSBezierPath {
        let path = NSBezierPath()
        path.move(to: NSPoint(x: p.x, y: p.y))
        path.curve(to: NSPoint(x: p.x + w / 2, y: p.y + h * 0.4),
                   controlPoint1: NSPoint(x: p.x + w * 0.38, y: p.y), controlPoint2: NSPoint(x: p.x + w / 2, y: p.y + h * 0.16))
        path.curve(to: NSPoint(x: p.x, y: p.y + h),
                   controlPoint1: NSPoint(x: p.x + w / 2, y: p.y + h * 0.74), controlPoint2: NSPoint(x: p.x + w * 0.26, y: p.y + h))
        path.curve(to: NSPoint(x: p.x - w / 2, y: p.y + h * 0.4),
                   controlPoint1: NSPoint(x: p.x - w * 0.26, y: p.y + h), controlPoint2: NSPoint(x: p.x - w / 2, y: p.y + h * 0.74))
        path.curve(to: NSPoint(x: p.x, y: p.y),
                   controlPoint1: NSPoint(x: p.x - w / 2, y: p.y + h * 0.16), controlPoint2: NSPoint(x: p.x - w * 0.38, y: p.y))
        path.close()
        return path
    }

    private func eggSize(_ mini: CGFloat) -> (w: CGFloat, h: CGFloat) {
        let k = scale * mini / 0.58
        return (20 * k, 27 * k)
    }

    private func paintEgg(_ spec: TurtleSpec, bottom p: CGPoint, mini: CGFloat) {
        let (w, h) = eggSize(mini)
        let path = eggPath(bottom: p, width: w, height: h)
        NSGradient(starting: NSColor(calibratedRed: 0.95, green: 0.91, blue: 0.80, alpha: 1),
                   ending: NSColor(calibratedRed: 1, green: 0.99, blue: 0.95, alpha: 1))?.draw(in: path, angle: 65)
        NSGraphicsContext.saveGraphicsState()
        path.addClip()
        NSColor(calibratedRed: spec.shell.red, green: spec.shell.green, blue: spec.shell.blue, alpha: 0.85).setFill()
        for (dx, dy, r) in [(-0.28, 0.25, 0.16), (0.26, 0.52, 0.13), (-0.12, 0.72, 0.1), (0.3, 0.12, 0.1)] {
            let rr = CGFloat(r) * w
            NSBezierPath(ovalIn: NSRect(x: p.x + CGFloat(dx) * w - rr / 2, y: p.y + CGFloat(dy) * h - rr / 2, width: rr, height: rr)).fill()
        }
        NSColor(calibratedWhite: 1, alpha: 0.55).setFill()
        NSBezierPath(ovalIn: NSRect(x: p.x - w * 0.22, y: p.y + h * 0.58, width: w * 0.16, height: h * 0.22)).fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor(calibratedRed: 0.6, green: 0.5, blue: 0.38, alpha: 0.8).setStroke()
        path.lineWidth = 0.9 * scale
        path.stroke()
        // the app badge on the egg so you can tell whose it is
        NSGraphicsContext.saveGraphicsState()
        let t = NSAffineTransform()
        t.translateX(by: p.x, yBy: p.y + h * 0.42)
        t.scale(by: w / 20)
        t.concat()
        drawBadge(spec.providerID, center: .zero, radius: 5.5)
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawEgg(_ item: DrawTurtle, bottom p: CGPoint, mini: CGFloat, tagLift: CGFloat = 0) {
        let spec = item.spec
        NSColor(calibratedRed: 0.55, green: 0.4, blue: 0.2, alpha: 0.3).setFill()
        let (w, h) = eggSize(mini)
        NSBezierPath(ovalIn: NSRect(x: p.x - w * 0.55, y: p.y - 2.5 * scale, width: w * 1.1, height: 5 * scale)).fill()
        paintEgg(spec, bottom: p, mini: mini)
        let text: String
        if let resets = spec.resetsAt {
            text = ChineseFormat.compactDuration(until: resets, now: Date()) + "后重生"
        } else {
            text = "等待重生"
        }
        let font = NSFont.systemFont(ofSize: 8.5 * scale, weight: .semibold)
        let size = (L10n.render(text) as NSString).size(withAttributes: [.font: font])
        let tag = NSRect(x: p.x - size.width / 2 - 3 * scale, y: p.y + h + 2 * scale + tagLift * scale, width: size.width + 6 * scale, height: size.height + 1 * scale)
        NSColor(calibratedRed: 0.4, green: 0.25, blue: 0.1, alpha: 0.8).setFill()
        NSBezierPath(roundedRect: tag, xRadius: 3 * scale, yRadius: 3 * scale).fill()
        (L10n.render(text) as NSString).draw(at: NSPoint(x: tag.minX + 3 * scale, y: tag.minY + 0.5 * scale), withAttributes: [.font: font, .foregroundColor: NSColor.white])
    }

    /// Hatching: wobble → cracks → top pops off → turtle climbs out → shell bits fade.
    private func drawHatch(_ item: DrawTurtle, at p: CGPoint, mini: CGFloat, progress t: CGFloat) {
        let spec = item.spec
        let (w, h) = eggSize(mini)
        let crackY = p.y + h * 0.58
        let wobble = t < 0.5 ? sin(t * 2.8 * 26) * 0.2 * min(1, t / 0.12) : 0
        // 1) turtle climbing out (behind the lower shell)
        if t > 0.5 {
            let rise = min(1, (t - 0.5) / 0.32)
            var copy = item
            copy.hidden = false
            copy.portal = nil
            copy.hatch = nil
            copy.sleeping = false
            copy.moving = true
            copy.gait = Double(t) * 40
            copy.looking = t > 0.85
            copy.urgent = false
            copy.working = false
            copy.outcome = nil
            copy.happy = t > 0.8
            copy.sizeFactor = mini
            copy.body.heading = 0
            copy.spec.tucked = false
            drawTurtle(copy, at: CGPoint(x: p.x, y: p.y + (2 + 12 * rise) * scale))
        }
        // 2) lower half of the shell (fragments drift apart and fade at the end)
        let fade = t < 0.8 ? 1 : max(0, 1 - (t - 0.8) / 0.2)
        if fade > 0 {
            for side in [-1.0, 1.0] {
                NSGraphicsContext.saveGraphicsState()
                NSGraphicsContext.current?.cgContext.setAlpha(fade)
                let drift = t > 0.8 ? CGFloat(side) * (t - 0.8) / 0.2 * 10 * scale : 0
                let tilt = t > 0.8 ? CGFloat(side) * -(t - 0.8) / 0.2 * 0.5 : 0
                let tr = NSAffineTransform()
                tr.translateX(by: p.x + drift, yBy: p.y)
                tr.rotate(byRadians: tilt + wobble)
                tr.translateX(by: -p.x, yBy: -p.y)
                tr.concat()
                // clip to this half, below a zig-zag crack line
                let clip = NSBezierPath()
                clip.move(to: NSPoint(x: p.x, y: p.y - 4 * scale))
                clip.line(to: NSPoint(x: p.x + CGFloat(side) * w, y: p.y - 4 * scale))
                if t > 0.45 || t > 0.2 {
                    var x = p.x + CGFloat(side) * w
                    clip.line(to: NSPoint(x: x, y: crackY))
                    var up = true
                    while (side > 0 ? x > p.x : x < p.x) {
                        x -= CGFloat(side) * w / 6
                        clip.line(to: NSPoint(x: x, y: crackY + (up ? 2.5 : -2.5) * scale))
                        up.toggle()
                    }
                }
                clip.line(to: NSPoint(x: p.x, y: p.y + h * 2))
                clip.close()
                if t > 0.45 { clip.addClip() } else { NSBezierPath(rect: NSRect(x: side < 0 ? p.x - w : p.x, y: p.y - 5 * scale, width: w, height: h * 2)).addClip() }
                paintEgg(spec, bottom: p, mini: mini)
                NSGraphicsContext.restoreGraphicsState()
            }
        }
        // 3) cracks appear on the whole egg (before the top pops)
        if t > 0.2 && t <= 0.45 {
            let grow = min(1, (t - 0.2) / 0.2)
            NSGraphicsContext.saveGraphicsState()
            let tr = NSAffineTransform()
            tr.translateX(by: p.x, yBy: p.y)
            tr.rotate(byRadians: wobble)
            tr.translateX(by: -p.x, yBy: -p.y)
            tr.concat()
            let crack = NSBezierPath()
            crack.lineWidth = 1.1 * scale
            crack.lineJoinStyle = .miter
            var x = p.x - w / 2
            crack.move(to: NSPoint(x: x, y: crackY))
            var up = true
            while x < p.x - w / 2 + w * grow {
                x += w / 6
                crack.line(to: NSPoint(x: x, y: crackY + (up ? 2.5 : -2.5) * scale))
                up.toggle()
            }
            NSColor(calibratedRed: 0.35, green: 0.25, blue: 0.15, alpha: 0.9).setStroke()
            crack.stroke()
            NSGraphicsContext.restoreGraphicsState()
        }
        // 4) top cap (above the crack): pops up, spins and fades away
        if t <= 0.78 {
            let pop = t > 0.45 ? (t - 0.45) / 0.33 : 0
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current?.cgContext.setAlpha(1 - pop)
            let tr = NSAffineTransform()
            tr.translateX(by: p.x + 8 * scale * pop, yBy: crackY + 20 * scale * pop)
            tr.rotate(byRadians: wobble + 1.2 * pop)
            tr.translateX(by: -p.x, yBy: -crackY)
            tr.concat()
            if t > 0.45 {
                NSBezierPath(rect: NSRect(x: p.x - w, y: crackY, width: w * 2, height: h)).addClip()
            } else {
                NSBezierPath(rect: NSRect(x: p.x - w, y: crackY - 0.5, width: w * 2, height: h)).addClip()
            }
            paintEgg(spec, bottom: p, mini: mini)
            NSGraphicsContext.restoreGraphicsState()
        }
        if t > 0.55 && t < 0.95 {
            ("✨" as NSString).draw(at: NSPoint(x: p.x + 9 * scale, y: p.y + h * 0.9),
                                   withAttributes: [.font: NSFont.systemFont(ofSize: 10 * scale)])
        }
    }

    /// Badge list above the nest: who is inside, their health bar and when they come back out.
    private func drawNestRoster(_ inside: [DrawTurtle], at c: CGPoint) {
        guard !inside.isEmpty else { return }
        let s = scale
        let font = NSFont.systemFont(ofSize: 10.5 * s, weight: .medium)
        let small = NSFont.systemFont(ofSize: 9.5 * s, weight: .regular)
        struct Row { var color: NSColor; var title: String; var percent: Double?; var status: String; var bar: NSColor }
        let rows: [Row] = inside.map { item in
            let spec = item.spec
            let color = NSColor(calibratedRed: spec.shell.red, green: spec.shell.green, blue: spec.shell.blue, alpha: 1)
            var status: String
            if spec.unconfigured {
                status = "未配置"
            } else if spec.tucked, let resets = spec.resetsAt {
                status = ChineseFormat.recoveryCountdown(until: resets, now: Date())
            } else if item.working {
                status = "🏠 居家干活 · \(item.workLevel.label)"
            } else if item.drowsy {
                status = "💤 睡觉中" + (spec.remainingPercent.map { " · " + ChineseFormat.percent($0) } ?? "")
            } else if let remaining = spec.remainingPercent {
                status = "休息中 · " + ChineseFormat.percent(remaining)
            } else {
                status = "休息中"
            }
            if let k = item.exitPosition {
                status += k == 0 ? " · 准备出巢" : " · 排队出巢第\(k + 1)位"
            }
            return Row(color: color, title: spec.title, percent: spec.remainingPercent, status: status, bar: barColor(spec))
        }
        let titleW = rows.map { (L10n.render($0.title) as NSString).size(withAttributes: [.font: font]).width }.max() ?? 0
        let statusW = rows.map { (L10n.render($0.status) as NSString).size(withAttributes: [.font: small]).width }.max() ?? 0
        let barW = 54 * s
        let rowH = 17 * s
        let width = 20 * s + titleW + 8 * s + barW + 8 * s + statusW + 10 * s
        var rect = NSRect(x: c.x - width / 2, y: c.y + 62 * s, width: width, height: rowH * CGFloat(rows.count) + 22 * s)
        // Keep the badge on screen even when the nest sits in a corner.
        rect.origin.x = min(max(rect.minX, bounds.minX + 6), bounds.maxX - rect.width - 6)
        rect.origin.y = min(rect.minY, bounds.maxY - rect.height - 6)
        NSColor(calibratedWhite: 0.05, alpha: 0.85).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 8 * s, yRadius: 8 * s).fill()
        (L10n.render("窝里 \(rows.count) 只（点窝可出巢）") as NSString).draw(
            at: NSPoint(x: rect.minX + 8 * s, y: rect.maxY - 16 * s),
            withAttributes: [.font: small, .foregroundColor: NSColor(calibratedWhite: 0.8, alpha: 1)])
        for (i, row) in rows.enumerated() {
            let y = rect.maxY - 20 * s - rowH * CGFloat(i + 1)
            row.color.setFill()
            NSBezierPath(ovalIn: NSRect(x: rect.minX + 8 * s, y: y + 5 * s, width: 8 * s, height: 8 * s)).fill()
            (L10n.render(row.title) as NSString).draw(at: NSPoint(x: rect.minX + 20 * s, y: y + 2 * s), withAttributes: [.font: font, .foregroundColor: NSColor.white])
            let bar = NSRect(x: rect.minX + 20 * s + titleW + 8 * s, y: y + 5 * s, width: barW, height: 7 * s)
            NSColor(calibratedWhite: 1, alpha: 0.22).setFill()
            NSBezierPath(roundedRect: bar, xRadius: 3.5 * s, yRadius: 3.5 * s).fill()
            if let p = row.percent {
                var fill = bar
                fill.size.width = bar.width * CGFloat(clampPercent(p) / 100)
                row.bar.setFill()
                NSBezierPath(roundedRect: fill, xRadius: 3.5 * s, yRadius: 3.5 * s).fill()
            }
            (L10n.render(row.status) as NSString).draw(at: NSPoint(x: bar.maxX + 8 * s, y: y + 2.5 * s), withAttributes: [.font: small, .foregroundColor: NSColor(calibratedWhite: 0.92, alpha: 1)])
        }
    }

    private func barColor(_ spec: TurtleSpec) -> NSColor {
        switch HealthBand.band(remainingPercent: spec.remainingPercent) {
        case .green: return NSColor(calibratedRed: 0.35, green: 0.86, blue: 0.48, alpha: 1)
        case .yellow: return NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.28, alpha: 1)
        case .red: return NSColor(calibratedRed: 0.95, green: 0.38, blue: 0.34, alpha: 1)
        case .unknown: return NSColor(calibratedWhite: 0.8, alpha: 1)
        }
    }

    private func drawTurtle(_ item: DrawTurtle, at point: CGPoint) {
        let spec = item.spec
        let time = CGFloat(Date().timeIntervalSinceReferenceDate)
        let g = CGFloat(item.gait)
        let resting = item.sleeping || spec.tucked && !item.moving && !item.carried && item.queuePosition == nil && item.portal == nil
        let walking = item.moving && !resting
        let portal = item.portal.map { CGFloat($0) }
        let size = scale * item.sizeFactor * (portal.map { 0.6 + 0.4 * min(1, $0 * 2) } ?? 1)
        if let portal {
            NSGraphicsContext.current?.cgContext.saveGState()
            NSGraphicsContext.current?.cgContext.setAlpha(max(0, min(1, portal * 3)))
        }
        defer { if portal != nil { NSGraphicsContext.current?.cgContext.restoreGState() } }
        let happyBounce = (item.happy || item.celebrating) ? 1 + 0.08 * sin(time * 14) : 1
        let hop: CGFloat = item.urgent ? sin(time * 12) * 5 * size : (item.celebrating ? abs(sin(time * 9)) * 7 * size : 0)
        // Shell rises a touch with every footfall (twice per gait cycle).
        let stepBob = walking ? abs(sin(g)) * 1.6 * size : (resting ? 0 : sin(time * 1.3 + CGFloat(item.seed)) * 0.4 * size)
        let lift: CGFloat = item.carried ? 6 * size : 0
        let bob = stepBob + hop + lift
        if item.urgent {
            NSColor(calibratedRed: 1, green: 0.78, blue: 0.15, alpha: 0.35 + 0.15 * sin(time * 8)).setFill()
            NSBezierPath(ovalIn: NSRect(x: point.x - 28 * size, y: point.y - 16 * size + bob, width: 56 * size, height: 36 * size)).fill()
        }

        // Intensity-graded work aura & dust/speed lines behind the turtle.
        let level = item.working ? max(item.workLevel, .light) : item.workLevel
        let facingLeft = item.facingLeft
        if !resting && level != .idle {
            drawWorkAuraAndTrail(level: level, intensity: CGFloat(item.workIntensity), at: point, bob: bob, size: size, facingLeft: facingLeft, walking: walking, time: time)
        }

        // Ground shadow stays on the ground.
        NSColor(calibratedWhite: 0, alpha: item.carried ? 0.10 : 0.18).setFill()
        NSBezierPath(ovalIn: NSRect(x: point.x - 16 * size, y: point.y - 18 * size, width: 32 * size, height: 8 * size)).fill()

        NSGraphicsContext.saveGraphicsState()
        // Always upright: face left/right with a horizontal flip, tilt only slightly.
        let heading = CGFloat(item.body.heading)
        let tilt = resting ? 0 : atan2(sin(heading), abs(cos(heading))) * 0.25
        let sway = walking ? sin(g) * (level >= .busy ? 0.055 : 0.035) : 0
        let transform = NSAffineTransform()
        transform.translateX(by: point.x, yBy: point.y + bob)
        transform.rotate(byRadians: (facingLeft ? -tilt : tilt) + sway)
        transform.scaleX(by: size * happyBounce * (facingLeft ? -1 : 1), yBy: size * happyBounce)
        transform.concat()

        var shell = NSColor(calibratedRed: spec.shell.red, green: spec.shell.green, blue: spec.shell.blue, alpha: 1)
        if spec.stale {
            shell = shell.blended(withFraction: 0.3, of: NSColor(calibratedWhite: 0.62, alpha: 1)) ?? shell
        } else if spec.unconfigured {
            shell = shell.blended(withFraction: 0.2, of: NSColor(calibratedWhite: 0.75, alpha: 1)) ?? shell
        }
        let skin = shell.blended(withFraction: 0.45, of: NSColor(calibratedRed: 0.98, green: 0.95, blue: 0.86, alpha: 1)) ?? shell
        let skinDark = skin.blended(withFraction: 0.18, of: .black) ?? skin

        if resting {
            // Head, legs and tail pulled in: just the shell (and a peeking nose).
            skinDark.setFill()
            NSBezierPath(ovalIn: NSRect(x: 12, y: -4, width: 7, height: 7)).fill()
            let shellRect = NSRect(x: -18, y: -9, width: 36, height: 26)
            NSGradient(starting: shell.blended(withFraction: 0.22, of: .white) ?? shell,
                       ending: shell.blended(withFraction: 0.18, of: .black) ?? shell)?
                .draw(in: NSBezierPath(ovalIn: shellRect), angle: -90)
            drawShellMark(spec.providerID)
            NSColor(calibratedWhite: 1, alpha: 0.25).setFill()
            NSBezierPath(ovalIn: NSRect(x: -6, y: 7, width: 10, height: 6)).fill()
        } else {
            // Diagonal gait: front-left + back-right together, then front-right + back-left.
            let a = walking ? g : 0
            let b = walking ? g + .pi : 0
            let paddle: CGFloat = item.carried ? 0.7 : (level == .overdrive ? 0.62 : 0.45)
            // Far-side legs first (behind the shell).
            drawLeg(x: 9, y: 3, phase: a, amplitude: paddle, walking: walking || item.carried, skin: skinDark)    // front-left (far)
            drawLeg(x: -10, y: 3, phase: b, amplitude: paddle, walking: walking || item.carried, skin: skinDark)  // back-left (far)
            // Tail wiggles.
            NSGraphicsContext.saveGraphicsState()
            let tail = NSAffineTransform()
            tail.translateX(by: -15, yBy: 0)
            tail.rotate(byRadians: walking ? sin(g * 2) * 0.35 : sin(time * 2 + CGFloat(item.seed)) * 0.12)
            tail.concat()
            skin.setFill()
            let tailPath = NSBezierPath()
            tailPath.move(to: NSPoint(x: 0, y: 3))
            tailPath.line(to: NSPoint(x: -8, y: 0))
            tailPath.line(to: NSPoint(x: 0, y: -2))
            tailPath.close()
            tailPath.fill()
            NSGraphicsContext.restoreGraphicsState()
            // Plastron + 3D shaded shell.
            NSColor(calibratedRed: 0.96, green: 0.91, blue: 0.78, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: -15, y: -8, width: 30, height: 16)).fill()
            let shellPath = NSBezierPath(ovalIn: NSRect(x: -16, y: -6, width: 32, height: 24))
            NSGradient(starting: shell.blended(withFraction: 0.24, of: .white) ?? shell,
                       ending: shell.blended(withFraction: 0.20, of: .black) ?? shell)?
                .draw(in: shellPath, angle: -85)
            // Subtle shell rim highlight
            shell.blended(withFraction: 0.32, of: .black)?.setStroke()
            shellPath.lineWidth = 0.9
            shellPath.stroke()
            drawShellMark(spec.providerID)
            NSColor(calibratedWhite: 1, alpha: 0.30).setFill()
            NSBezierPath(ovalIn: NSRect(x: -7, y: 7, width: 11, height: 5.5)).fill()
            // Near-side legs in front of the shell.
            drawLeg(x: 9, y: -8, phase: b, amplitude: paddle, walking: walking || item.carried, skin: skin)     // front-right (near)
            drawLeg(x: -10, y: -8, phase: a, amplitude: paddle, walking: walking || item.carried, skin: skin)   // back-right (near)
            drawHead(item, gait: g, time: time, walking: walking, skin: skin, level: level)
            if item.carryingParcel {
                drawParcel(at: NSPoint(x: 19, y: -1), scaleFactor: 1.0)
            } else if item.carryingScroll {
                drawScroll(at: NSPoint(x: 18, y: 0))
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        if !resting && level != .idle {
            drawWorkForeground(level: level, at: point, bob: bob, size: size, time: time, facingLeft: facingLeft)
        }
        if item.outcome == .failed {
            drawMark("✗", at: point, bob: bob, color: NSColor(calibratedRed: 0.9, green: 0.25, blue: 0.22, alpha: 1))
        } else if item.outcome == .succeeded {
            drawMark("✓", at: point, bob: bob, color: NSColor(calibratedRed: 0.25, green: 0.75, blue: 0.35, alpha: 1))
        }
    }

    private func drawWorkAuraAndTrail(level: WorkLevel, intensity: CGFloat, at point: CGPoint, bob: CGFloat, size: CGFloat, facingLeft: Bool, walking: Bool, time: CGFloat) {
        let dir: CGFloat = facingLeft ? 1 : -1

        switch level {
        case .idle:
            break
        case .light:
            let pulse = 0.20 + 0.08 * sin(time * 4)
            NSColor(calibratedRed: 0.26, green: 0.80, blue: 1.0, alpha: pulse).setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: point.x - 24 * size, y: point.y - 13 * size + bob, width: 48 * size, height: 32 * size))
            ring.lineWidth = 1.6 * size
            ring.stroke()
        case .busy:
            // Rotating segmented progress halo
            let haloRect = NSRect(x: point.x - 27 * size, y: point.y - 15 * size + bob, width: 54 * size, height: 35 * size)
            NSColor(calibratedRed: 0.28, green: 0.78, blue: 1.0, alpha: 0.16).setFill()
            NSBezierPath(ovalIn: haloRect).fill()
            let cx = haloRect.midX, cy = haloRect.midY
            for k in 0..<4 {
                let a0 = time * 2.4 + CGFloat(k) * (.pi / 2)
                let arc = NSBezierPath()
                arc.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: 26 * size, startAngle: a0 * 180 / .pi, endAngle: (a0 + 0.9) * 180 / .pi)
                NSColor(calibratedRed: 0.25, green: 0.82, blue: 1.0, alpha: 0.72).setStroke()
                arc.lineWidth = 2.0 * size
                arc.lineCapStyle = .round
                arc.stroke()
            }
        case .overdrive:
            // Fiery golden-orange turbo aura + trailing speed lines + ground dust puffs!
            let glowAlpha = 0.28 + 0.12 * sin(time * 10)
            NSColor(calibratedRed: 1.0, green: 0.56, blue: 0.12, alpha: glowAlpha).setFill()
            NSBezierPath(ovalIn: NSRect(x: point.x - 31 * size, y: point.y - 17 * size + bob, width: 62 * size, height: 40 * size)).fill()
            let cx = point.x, cy = point.y + bob + 2 * size
            for k in 0..<5 {
                let a0 = time * 4.5 + CGFloat(k) * (2 * .pi / 5)
                let arc = NSBezierPath()
                arc.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: 29 * size, startAngle: a0 * 180 / .pi, endAngle: (a0 + 0.75) * 180 / .pi)
                NSColor(calibratedRed: 1.0, green: 0.76, blue: 0.22, alpha: 0.88).setStroke()
                arc.lineWidth = 2.3 * size
                arc.lineCapStyle = .round
                arc.stroke()
            }
            if walking {
                // Speed lines trailing behind
                NSColor(calibratedWhite: 1, alpha: 0.55).setStroke()
                for row in 0..<3 {
                    let y = point.y + bob + CGFloat(row - 1) * 7 * size
                    let shift = ((time * 40 + CGFloat(row) * 7).truncatingRemainder(dividingBy: 12)) * size
                    let line = NSBezierPath()
                    line.lineWidth = 1.4 * size
                    line.lineCapStyle = .round
                    line.move(to: NSPoint(x: point.x + dir * (22 * size + shift), y: y))
                    line.line(to: NSPoint(x: point.x + dir * (34 * size + shift), y: y))
                    line.stroke()
                }
                // Ground dust puffs behind back feet
                for p in 0..<3 {
                    let age = (time * 2.2 + CGFloat(p) * 0.33).truncatingRemainder(dividingBy: 1.0)
                    let dx = dir * (16 + age * 22) * size
                    let dy = (-14 + age * 8) * size
                    let r = (3.5 + age * 3.5) * size
                    NSColor(calibratedRed: 0.92, green: 0.88, blue: 0.78, alpha: 0.55 * (1 - age)).setFill()
                    NSBezierPath(ovalIn: NSRect(x: point.x + dx - r, y: point.y + dy - r, width: 2 * r, height: 1.6 * r)).fill()
                }
            }
        }
        _ = intensity
    }

    private func drawWorkForeground(level: WorkLevel, at point: CGPoint, bob: CGFloat, size: CGFloat, time: CGFloat, facingLeft: Bool) {
        let dir: CGFloat = facingLeft ? -1 : 1
        switch level {
        case .idle:
            break
        case .light:
            // Orbiting little cyan work sparkle
            let angle = time * 2.8
            let sx = point.x + cos(angle) * 20 * size
            let sy = point.y + bob + 17 * size + sin(angle) * 5 * size
            NSColor(calibratedRed: 0.35, green: 0.88, blue: 1.0, alpha: 0.9).setFill()
            NSBezierPath(ovalIn: NSRect(x: sx - 2.4 * size, y: sy - 2.4 * size, width: 4.8 * size, height: 4.8 * size)).fill()
        case .busy:
            drawSweat(at: point, bob: bob, time: time, count: 2, facingLeft: facingLeft)
            drawMiniHammer(at: NSPoint(x: point.x + dir * 20 * size, y: point.y + bob + 13 * size), size: size, time: time, speed: 7.5, sparks: false)
        case .overdrive:
            drawSweat(at: point, bob: bob, time: time, count: 3, facingLeft: facingLeft)
            drawMiniHammer(at: NSPoint(x: point.x + dir * 21 * size, y: point.y + bob + 14 * size), size: size * 1.15, time: time, speed: 14.0, sparks: true)
            // Rising steam puffs from top of shell!
            for k in 0..<3 {
                let phase = (time * 1.6 + CGFloat(k) * 0.33).truncatingRemainder(dividingBy: 1.0)
                let sx = point.x + sin(time * 4 + CGFloat(k) * 2) * 5 * size + CGFloat(k - 1) * 5 * size
                let sy = point.y + bob + 19 * size + phase * 18 * size
                let r = (3.2 + phase * 4.2) * size
                NSColor(calibratedWhite: 1, alpha: 0.72 * (1 - phase)).setFill()
                NSBezierPath(ovalIn: NSRect(x: sx - r, y: sy - r, width: 2 * r, height: 2 * r)).fill()
            }
        }
    }

    private func drawMiniHammer(at p: NSPoint, size: CGFloat, time: CGFloat, speed: CGFloat, sparks: Bool) {
        let swing = sin(time * speed) * 0.65 - 0.25
        NSGraphicsContext.saveGraphicsState()
        let tr = NSAffineTransform()
        tr.translateX(by: p.x, yBy: p.y)
        tr.rotate(byRadians: swing)
        tr.concat()
        // Wooden handle
        NSColor(calibratedRed: 0.64, green: 0.40, blue: 0.18, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: -1.5 * size, y: 0, width: 3 * size, height: 12 * size), xRadius: 1.2 * size, yRadius: 1.2 * size).fill()
        // Steel head
        NSColor(calibratedRed: 0.78, green: 0.84, blue: 0.90, alpha: 1).setFill()
        NSBezierPath(roundedRect: NSRect(x: -5.5 * size, y: 10 * size, width: 11 * size, height: 5 * size), xRadius: 1.5 * size, yRadius: 1.5 * size).fill()
        NSColor(calibratedWhite: 0.25, alpha: 0.6).setStroke()
        let border = NSBezierPath(roundedRect: NSRect(x: -5.5 * size, y: 10 * size, width: 11 * size, height: 5 * size), xRadius: 1.5 * size, yRadius: 1.5 * size)
        border.lineWidth = 0.8 * size
        border.stroke()
        NSGraphicsContext.restoreGraphicsState()

        if sparks && sin(time * speed) < -0.55 {
            NSColor(calibratedRed: 1.0, green: 0.86, blue: 0.22, alpha: 0.95).setStroke()
            for a in [-0.7, 0.0, 0.7] as [CGFloat] {
                let sp = NSBezierPath()
                sp.lineWidth = 1.3 * size
                sp.lineCapStyle = .round
                sp.move(to: NSPoint(x: p.x + cos(a) * 4 * size, y: p.y + 4 * size + sin(a) * 4 * size))
                sp.line(to: NSPoint(x: p.x + cos(a) * 9 * size, y: p.y + 4 * size + sin(a) * 9 * size))
                sp.stroke()
            }
        }
    }

    private func drawParcel(at p: NSPoint, scaleFactor k: CGFloat) {
        NSGraphicsContext.saveGraphicsState()
        let tr = NSAffineTransform()
        tr.translateX(by: p.x, yBy: p.y)
        tr.scale(by: k)
        tr.concat()
        let box = NSRect(x: -6, y: -5, width: 12, height: 10)
        NSColor(calibratedRed: 0.82, green: 0.62, blue: 0.36, alpha: 1).setFill()
        NSBezierPath(roundedRect: box, xRadius: 2, yRadius: 2).fill()
        NSColor(calibratedRed: 0.55, green: 0.36, blue: 0.16, alpha: 1).setStroke()
        let b = NSBezierPath(roundedRect: box, xRadius: 2, yRadius: 2)
        b.lineWidth = 0.8
        b.stroke()
        // Red ribbon
        NSColor(calibratedRed: 0.92, green: 0.26, blue: 0.28, alpha: 1).setFill()
        NSBezierPath(rect: NSRect(x: -1.2, y: -5, width: 2.4, height: 10)).fill()
        NSBezierPath(rect: NSRect(x: -6, y: -1.2, width: 12, height: 2.4)).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawScroll(at p: NSPoint) {
        let roll = NSRect(x: p.x - 5, y: p.y - 3, width: 10, height: 6)
        NSColor(calibratedRed: 0.98, green: 0.93, blue: 0.78, alpha: 1).setFill()
        NSBezierPath(roundedRect: roll, xRadius: 2.5, yRadius: 2.5).fill()
        NSColor(calibratedRed: 0.85, green: 0.65, blue: 0.18, alpha: 1).setFill()
        NSBezierPath(rect: NSRect(x: p.x - 1.2, y: p.y - 3, width: 2.4, height: 6)).fill()
    }

    private func paintInteractionFX() {
        let time = CGFloat(Date().timeIntervalSinceReferenceDate)
        for fx in interactionFX {
            switch fx.kind {
            case .parcel:
                let p = fx.progress
                let x = (fx.from.x + (fx.to.x - fx.from.x) * Double(p)) - Double(origin.x)
                let arcLift = sin(Double(p) * .pi) * 44.0 * Double(scale)
                let y = (fx.from.y + (fx.to.y - fx.from.y) * Double(p)) - Double(origin.y) + arcLift + 10 * Double(scale)
                drawParcel(at: NSPoint(x: x, y: y), scaleFactor: scale * 1.25)
            case .confetti:
                let cx = CGFloat(fx.from.x) - origin.x
                let cy = CGFloat(fx.from.y) - origin.y
                let colors = [
                    NSColor(calibratedRed: 1.0, green: 0.36, blue: 0.42, alpha: 1),
                    NSColor(calibratedRed: 1.0, green: 0.82, blue: 0.22, alpha: 1),
                    NSColor(calibratedRed: 0.30, green: 0.86, blue: 0.56, alpha: 1),
                    NSColor(calibratedRed: 0.32, green: 0.74, blue: 1.0, alpha: 1),
                    NSColor(calibratedRed: 0.78, green: 0.45, blue: 0.98, alpha: 1),
                ]
                for k in 0..<14 {
                    let angle = CGFloat(k) / 14.0 * 2 * .pi + CGFloat(fx.seed % 7) * 0.2
                    let dist = (10 + fx.progress * 54) * scale
                    let drop = fx.progress * fx.progress * 26 * scale
                    let px = cx + cos(angle) * dist
                    let py = cy + sin(angle) * dist * 0.75 - drop + 18 * scale
                    let alpha = max(0, 1 - fx.progress * 0.85)
                    colors[k % colors.count].withAlphaComponent(alpha).setFill()
                    let r = (k % 3 == 0 ? 3.5 : 2.5) * scale
                    NSBezierPath(ovalIn: NSRect(x: px - r, y: py - r, width: 2 * r, height: 2 * r)).fill()
                }
            case .heart:
                let cx = CGFloat(fx.from.x) - origin.x
                let cy = CGFloat(fx.from.y) - origin.y + 18 * scale + sin(time * 4) * 4 * scale
                let alpha = max(0.2, 1.0 - fx.progress * 0.6)
                NSColor(calibratedRed: 1.0, green: 0.45, blue: 0.58, alpha: alpha).setFill()
                ("💛" as NSString).draw(at: NSPoint(x: cx - 8 * scale, y: cy),
                                       withAttributes: [.font: NSFont.systemFont(ofSize: 15 * scale)])
            }
        }
    }

    /// Name plate, health bar, countdown, bubbles: painted into a separate sprite that is only repainted
    /// when its content may have changed (not every animation frame).
    private func drawTurtleLabel(_ item: DrawTurtle, at point: CGPoint) {
        guard item.portal == nil, !item.hidden else { return }
        var rects = drawLabel(item, at: point, bob: 0)
        if let k = item.queuePosition {
            let tag = k == 0 ? (item.drowsy ? (item.moving ? "困了，回窝睡觉" : "等翻进窝睡觉") : (item.moving ? "回巢中" : "等翻进窝")) : "排队回巢第\(k + 1)位"
            let font = NSFont.systemFont(ofSize: 9.5 * scale, weight: .semibold)
            let size = (L10n.render(tag) as NSString).size(withAttributes: [.font: font])
            let r = NSRect(x: point.x - size.width / 2 - 5 * scale, y: point.y - 34 * scale, width: size.width + 10 * scale, height: size.height + 3 * scale)
            NSColor(calibratedRed: 0.45, green: 0.3, blue: 0.15, alpha: 0.9).setFill()
            NSBezierPath(roundedRect: r, xRadius: 5 * scale, yRadius: 5 * scale).fill()
            (L10n.render(tag) as NSString).draw(at: NSPoint(x: r.minX + 5 * scale, y: r.minY + 1.5 * scale), withAttributes: [.font: font, .foregroundColor: NSColor.white])
            rects.append(r)
        }
        labelHitBoxes[item.spec.id] = rects.map {
            CGRect(x: $0.minX - point.x, y: $0.minY - point.y, width: $0.width, height: $0.height)
        }
    }

    /// Head pokes forward with each step, bobs, and turns to look around when the turtle pauses.
    private func drawHead(_ item: DrawTurtle, gait g: CGFloat, time: CGFloat, walking: Bool, skin: NSColor, level: WorkLevel = .idle) {
        let seed = CGFloat(item.seed)
        let poke = (walking ? 2.2 * sin(g) : 0.6 * sin(time * 0.8 + seed)) + (item.peeking ? 4.2 : 0)
        let nod = walking ? 0.9 * sin(g * 2) : 0.5 * sin(time * 1.1 + seed)
        var turn: CGFloat = walking ? 0.06 * sin(g) : 0
        if item.looking {
            turn = 0.38 * sin(time * 2.2 + seed)          // look up/down & around
        } else if item.peeking {
            turn = 0.22 * sin(time * 3.0)
        }
        NSGraphicsContext.saveGraphicsState()
        let neck = NSAffineTransform()
        neck.translateX(by: 12 + poke, yBy: 3 + nod)
        neck.rotate(byRadians: turn)
        neck.concat()
        skin.setFill()
        NSBezierPath(roundedRect: NSRect(x: -4, y: -4, width: item.peeking ? 11 : 8, height: 8), xRadius: 3, yRadius: 3).fill()  // neck
        NSBezierPath(ovalIn: NSRect(x: 0, y: -5, width: 15, height: 13)).fill()
        if item.celebrating {
            // Happy "^" eyes during high-five celebrations
            NSColor(calibratedWhite: 0.12, alpha: 1).setStroke()
            let eye = NSBezierPath()
            eye.lineWidth = 1.4
            eye.lineCapStyle = .round
            eye.move(to: NSPoint(x: 7, y: 2.5))
            eye.curve(to: NSPoint(x: 12, y: 2.5), controlPoint1: NSPoint(x: 8.5, y: 5.5), controlPoint2: NSPoint(x: 10.5, y: 5.5))
            eye.stroke()
        } else {
            // Eye: blinks every few seconds.
            let blink = sin(time * 0.9 + seed * 3) > 0.985
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: 7, y: 1, width: 5, height: blink ? 1 : 5)).fill()
            if !blink {
                NSColor(calibratedWhite: 0.1, alpha: 1).setFill()
                NSBezierPath(ovalIn: NSRect(x: 9, y: 2.2, width: 2.2, height: 2.2)).fill()
            }
            if level >= .busy {
                // Determined brow
                NSColor(calibratedWhite: 0.12, alpha: 0.85).setStroke()
                let brow = NSBezierPath()
                brow.lineWidth = 1.1
                brow.lineCapStyle = .round
                brow.move(to: NSPoint(x: 6.8, y: 6.8))
                brow.line(to: NSPoint(x: 12.2, y: 5.6))
                brow.stroke()
            }
        }
        if item.happy || item.celebrating || level == .overdrive {
            NSColor(calibratedRed: 0.96, green: 0.42, blue: 0.50, alpha: 0.85).setFill()
            NSBezierPath(ovalIn: NSRect(x: 3, y: -3, width: 3.8, height: 2.5)).fill()
        }
        NSColor(calibratedWhite: 0.15, alpha: 0.8).setStroke()
        let smile = NSBezierPath()
        smile.lineWidth = 0.8
        smile.move(to: NSPoint(x: 6, y: -2))
        smile.curve(to: NSPoint(x: 12, y: -2), controlPoint1: NSPoint(x: 8, y: -4), controlPoint2: NSPoint(x: 10, y: -4))
        smile.stroke()
        NSGraphicsContext.restoreGraphicsState()
    }

    /// One leg: swings forward/back on a sine, lifts while it swings forward.
    private func drawLeg(x: CGFloat, y: CGFloat, phase: CGFloat, amplitude: CGFloat, walking: Bool, skin: NSColor) {
        NSGraphicsContext.saveGraphicsState()
        let swing = walking ? sin(phase) * amplitude : 0
        let lift = walking ? max(0, cos(phase)) * 2.2 : 0
        let transform = NSAffineTransform()
        transform.translateX(by: x, yBy: y + lift)
        transform.rotate(byRadians: -swing)
        transform.concat()
        skin.setFill()
        NSBezierPath(roundedRect: NSRect(x: -3, y: -9, width: 6.5, height: 12), xRadius: 3, yRadius: 3).fill()
        // little foot
        NSBezierPath(ovalIn: NSRect(x: -3.5, y: -10.5, width: 8, height: 4)).fill()
        NSGraphicsContext.restoreGraphicsState()
    }

    private func drawShellMark(_ providerID: String) {
        drawBadge(providerID, center: NSPoint(x: 0, y: 7), radius: 7.5)
    }

    /// The app icon as a little vector badge (own simple drawings, no copied artwork).
    private func drawBadge(_ providerID: String, center c: NSPoint, radius r: CGFloat) {
        let id = ProviderID.normalize(providerID)
        let disc = NSBezierPath(ovalIn: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r))
        func stroke(_ path: NSBezierPath, _ color: NSColor, _ width: CGFloat) {
            color.setStroke()
            path.lineWidth = width
            path.lineCapStyle = .round
            path.lineJoinStyle = .round
            path.stroke()
        }
        switch id {
        case "grok", "xai":
            // dark circle with a smiley face
            NSColor(calibratedWhite: 0.1, alpha: 1).setFill()
            disc.fill()
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - r * 0.45, y: c.y + r * 0.1, width: r * 0.28, height: r * 0.34)).fill()
            NSBezierPath(ovalIn: NSRect(x: c.x + r * 0.17, y: c.y + r * 0.1, width: r * 0.28, height: r * 0.34)).fill()
            let smile = NSBezierPath()
            smile.move(to: NSPoint(x: c.x - r * 0.5, y: c.y - r * 0.15))
            smile.curve(to: NSPoint(x: c.x + r * 0.5, y: c.y - r * 0.15), controlPoint1: NSPoint(x: c.x - r * 0.35, y: c.y - r * 0.7), controlPoint2: NSPoint(x: c.x + r * 0.35, y: c.y - r * 0.7))
            stroke(smile, .white, r * 0.16)
        case "grok-bot":
            // White round face on a dark disc, two thick dark eye dashes up-right, blue dot on the bottom-right rim.
            // The shell may be drawn mirrored (turtle facing left/right); keep this logo un-mirrored.
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            if let ctm = NSGraphicsContext.current?.cgContext.ctm, ctm.a * ctm.d - ctm.b * ctm.c < 0 {
                let un = NSAffineTransform()
                un.translateX(by: c.x, yBy: c.y)
                un.scaleX(by: -1, yBy: 1)
                un.translateX(by: -c.x, yBy: -c.y)
                un.concat()
            }
            NSColor(calibratedWhite: 0.08, alpha: 1).setFill()
            disc.fill()
            let fr = r * 0.86                       // face radius
            NSColor.white.setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - fr, y: c.y - fr, width: 2 * fr, height: 2 * fr)).fill()
            // Eyes (measured from the reference icon): two thick rounded dashes in the upper right, the right
            // one higher, each leaning with its top to the left (like "\\"), about 0.44·R long.
            let eyeLen = fr * 0.50, eyeW = fr * 0.27
            for (dx, dy) in [(0.10, 0.30), (0.55, 0.52)] as [(CGFloat, CGFloat)] {
                NSGraphicsContext.saveGraphicsState()
                let t = NSAffineTransform()
                t.translateX(by: c.x + dx * fr, yBy: c.y + dy * fr)
                t.rotate(byDegrees: 32)
                t.concat()
                NSColor(calibratedWhite: 0.04, alpha: 1).setFill()
                NSBezierPath(roundedRect: NSRect(x: -eyeW / 2, y: -eyeLen / 2, width: eyeW, height: eyeLen), xRadius: eyeW / 2, yRadius: eyeW / 2).fill()
                NSGraphicsContext.restoreGraphicsState()
            }
            // Blue dot over the bottom-right rim, with a thin dark gap around it.
            let dc = NSPoint(x: c.x + fr * 0.80, y: c.y - fr * 0.80)
            let gapR = fr * 0.30, dotR = fr * 0.21
            NSColor(calibratedWhite: 0.07, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: dc.x - gapR, y: dc.y - gapR, width: 2 * gapR, height: 2 * gapR)).fill()
            NSColor(calibratedRed: 0x4A / 255.0, green: 0x8C / 255.0, blue: 0xF0 / 255.0, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: dc.x - dotR, y: dc.y - dotR, width: 2 * dotR, height: 2 * dotR)).fill()
            return
        case "codex":
            // white disc with a simple three-loop knot
            NSColor.white.setFill()
            disc.fill()
            for k in 0..<3 {
                NSGraphicsContext.saveGraphicsState()
                let t = NSAffineTransform()
                t.translateX(by: c.x, yBy: c.y)
                t.rotate(byRadians: CGFloat(k) * .pi / 3)
                t.concat()
                let loop = NSBezierPath(roundedRect: NSRect(x: -r * 0.66, y: -r * 0.3, width: r * 1.32, height: r * 0.6), xRadius: r * 0.3, yRadius: r * 0.3)
                stroke(loop, NSColor(calibratedWhite: 0.12, alpha: 1), r * 0.13)
                NSGraphicsContext.restoreGraphicsState()
            }
        case "antigravity":
            // White rounded tile with a soft rainbow bell-shaped arch (vector re-drawing of the app icon).
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            if let ctm = NSGraphicsContext.current?.cgContext.ctm, ctm.a * ctm.d - ctm.b * ctm.c < 0 {
                let un = NSAffineTransform()
                un.translateX(by: c.x, yBy: c.y)
                un.scaleX(by: -1, yBy: 1)
                un.translateX(by: -c.x, yBy: -c.y)
                un.concat()
            }
            let tile = NSBezierPath(roundedRect: NSRect(x: c.x - r, y: c.y - r, width: 2 * r, height: 2 * r), xRadius: r * 0.45, yRadius: r * 0.45)
            NSColor.white.setFill()
            tile.fill()
            NSColor(calibratedWhite: 0.82, alpha: 1).setStroke()
            tile.lineWidth = r * 0.08
            tile.stroke()
            func q(_ x: CGFloat, _ y: CGFloat) -> NSPoint { NSPoint(x: c.x + x * r, y: c.y + y * r) }
            let arch = NSBezierPath()
            arch.move(to: q(-0.80, -0.60))
            // outer silhouette: left foot → peak → right foot (gaussian hump)
            arch.curve(to: q(0, 0.70), controlPoint1: q(-0.36, -0.44), controlPoint2: q(-0.26, 0.70))
            arch.curve(to: q(0.80, -0.60), controlPoint1: q(0.26, 0.70), controlPoint2: q(0.36, -0.44))
            // rounded toe, then the hollow inside of the arch back to the left toe
            arch.curve(to: q(0.66, -0.68), controlPoint1: q(0.84, -0.66), controlPoint2: q(0.74, -0.72))
            arch.curve(to: q(0, 0.06), controlPoint1: q(0.32, -0.48), controlPoint2: q(0.22, 0.06))
            arch.curve(to: q(-0.66, -0.68), controlPoint1: q(-0.22, 0.06), controlPoint2: q(-0.32, -0.48))
            arch.curve(to: q(-0.80, -0.60), controlPoint1: q(-0.74, -0.72), controlPoint2: q(-0.84, -0.66))
            arch.close()
            let colors = [
                NSColor(calibratedRed: 0.95, green: 0.33, blue: 0.27, alpha: 1),   // red
                NSColor(calibratedRed: 0.98, green: 0.60, blue: 0.22, alpha: 1),   // orange
                NSColor(calibratedRed: 0.98, green: 0.84, blue: 0.30, alpha: 1),   // yellow
                NSColor(calibratedRed: 0.40, green: 0.78, blue: 0.42, alpha: 1),   // green
                NSColor(calibratedRed: 0.25, green: 0.75, blue: 0.75, alpha: 1),   // teal
                NSColor(calibratedRed: 0.35, green: 0.70, blue: 0.95, alpha: 1),   // cyan-blue
                NSColor(calibratedRed: 0.40, green: 0.58, blue: 0.98, alpha: 1),   // blue
                NSColor(calibratedRed: 0.58, green: 0.60, blue: 0.98, alpha: 1),   // soft blue-violet
            ]
            let locations: [CGFloat] = [0, 0.12, 0.24, 0.38, 0.50, 0.66, 0.84, 1]
            // soft, slightly blurred edge: a faint glow of the same shape underneath
            NSGraphicsContext.saveGraphicsState()
            let glow = NSShadow()
            glow.shadowColor = NSColor(calibratedRed: 0.45, green: 0.6, blue: 0.98, alpha: 0.55)
            glow.shadowBlurRadius = r * 0.14
            glow.shadowOffset = .zero
            glow.set()
            NSColor(calibratedRed: 0.6, green: 0.75, blue: 0.98, alpha: 0.6).setFill()
            arch.fill()
            NSGraphicsContext.restoreGraphicsState()
            // vertical rainbow (top red/orange/yellow → green/teal shoulders → cyan/blue legs → blue-violet toes),
            // tilted a little so the warm colours sit to the upper right like the original.
            if let gradient = NSGradient(colors: colors, atLocations: locations, colorSpace: .deviceRGB) {
                gradient.draw(in: arch, angle: -105)
            }
            return
        case "gemini":
            // four-point sparkle
            NSColor.white.setFill()
            disc.fill()
            let star = NSBezierPath()
            let k = r * 0.82, q = r * 0.1
            star.move(to: NSPoint(x: c.x, y: c.y + k))
            star.curve(to: NSPoint(x: c.x + k, y: c.y), controlPoint1: NSPoint(x: c.x + q, y: c.y + q), controlPoint2: NSPoint(x: c.x + q, y: c.y + q))
            star.curve(to: NSPoint(x: c.x, y: c.y - k), controlPoint1: NSPoint(x: c.x + q, y: c.y - q), controlPoint2: NSPoint(x: c.x + q, y: c.y - q))
            star.curve(to: NSPoint(x: c.x - k, y: c.y), controlPoint1: NSPoint(x: c.x - q, y: c.y - q), controlPoint2: NSPoint(x: c.x - q, y: c.y - q))
            star.curve(to: NSPoint(x: c.x, y: c.y + k), controlPoint1: NSPoint(x: c.x - q, y: c.y + q), controlPoint2: NSPoint(x: c.x - q, y: c.y + q))
            star.close()
            NSGradient(starting: NSColor(calibratedRed: 0.26, green: 0.52, blue: 0.96, alpha: 1),
                       ending: NSColor(calibratedRed: 0.62, green: 0.4, blue: 0.95, alpha: 1))?.draw(in: star, angle: -45)
        case "claude":
            // orange starburst
            NSColor(calibratedRed: 0.98, green: 0.95, blue: 0.9, alpha: 1).setFill()
            disc.fill()
            for k in 0..<10 {
                let a = CGFloat(k) / 10 * 2 * .pi
                let ray = NSBezierPath()
                ray.move(to: NSPoint(x: c.x + cos(a) * r * 0.18, y: c.y + sin(a) * r * 0.18))
                ray.line(to: NSPoint(x: c.x + cos(a) * r * (k % 2 == 0 ? 0.8 : 0.62), y: c.y + sin(a) * r * (k % 2 == 0 ? 0.8 : 0.62)))
                stroke(ray, NSColor(calibratedRed: 0.85, green: 0.45, blue: 0.27, alpha: 1), r * 0.17)
            }
        default:
            NSColor.white.setFill()
            disc.fill()
            NSColor(calibratedRed: 0.3, green: 0.6, blue: 0.3, alpha: 1).setFill()
            NSBezierPath(ovalIn: NSRect(x: c.x - r * 0.4, y: c.y - r * 0.4, width: r * 0.8, height: r * 0.8)).fill()
            return
        }
        NSColor(calibratedWhite: 1, alpha: 0.9).setStroke()
        disc.lineWidth = r * 0.14
        disc.stroke()
    }

    private func drawSweat(at point: CGPoint, bob: CGFloat, time: CGFloat, count: Int = 2, facingLeft: Bool = false) {
        let drop = NSColor(calibratedRed: 0.45, green: 0.78, blue: 0.98, alpha: 0.92)
        drop.setFill()
        let dir: CGFloat = facingLeft ? -1 : 1
        let wobble = sin(time * 10) * 3 * scale
        NSBezierPath(ovalIn: NSRect(x: point.x + dir * 16 * scale - 2 * scale, y: point.y + bob + 14 * scale + wobble, width: 4 * scale, height: 6 * scale)).fill()
        NSBezierPath(ovalIn: NSRect(x: point.x + dir * 22 * scale - 1.5 * scale, y: point.y + bob + 8 * scale - wobble, width: 3 * scale, height: 5 * scale)).fill()
        if count >= 3 {
            NSBezierPath(ovalIn: NSRect(x: point.x + dir * 11 * scale - 1.5 * scale, y: point.y + bob + 19 * scale - wobble * 0.7, width: 3.2 * scale, height: 5 * scale)).fill()
        }
    }

    private func drawMark(_ text: String, at point: CGPoint, bob: CGFloat, color: NSColor) {
        let font = NSFont.boldSystemFont(ofSize: 18 * scale)
        (L10n.render(text) as NSString).draw(
            at: NSPoint(x: point.x - 28 * scale, y: point.y + bob + 8 * scale),
            withAttributes: [.font: font, .foregroundColor: color]
        )
    }

    @discardableResult
    private func drawLabel(_ item: DrawTurtle, at point: CGPoint, bob: CGFloat) -> [CGRect] {
        let spec = item.spec
        if item.talking {
            // Face to face: just a short name tag below and the speech bubble above the head.
            let facingRight = !item.facingLeft
            let tagFont = NSFont.systemFont(ofSize: 9.5 * scale, weight: .semibold)
            let name = fitted(spec.title, font: tagFont, max: 90 * scale)
            let size = (L10n.render(name) as NSString).size(withAttributes: [.font: tagFont])
            let tagW = size.width + 8 * scale
            // push the two name tags apart (each towards its own tail side) so they never overlap
            let tagX = facingRight ? point.x + 18 * scale - tagW : point.x - 18 * scale
            let tag = NSRect(x: tagX, y: point.y - 34 * scale, width: size.width + 8 * scale, height: size.height + 2 * scale)
            NSColor(calibratedWhite: 0.05, alpha: 0.6).setFill()
            NSBezierPath(roundedRect: tag, xRadius: 4 * scale, yRadius: 4 * scale).fill()
            (L10n.render(name) as NSString).draw(at: NSPoint(x: tag.minX + 4 * scale, y: tag.minY + 1 * scale), withAttributes: [.font: tagFont, .foregroundColor: NSColor.white])
            var hitRects: [CGRect] = [tag]
            if let bubble = item.bubble, !bubble.isEmpty {
                let head = NSPoint(x: point.x + (facingRight ? 16 : -16) * scale, y: point.y + 16 * scale)
                hitRects.append(drawSpeech(bubble, tip: head, side: facingRight ? -1 : 1, urgent: false))
            }
            return hitRects
        }
        let titleFont = NSFont.systemFont(ofSize: 12 * scale, weight: .semibold)
        let subFont = NSFont.systemFont(ofSize: 10 * scale, weight: .regular)
        let badgeFont = NSFont.systemFont(ofSize: 9.2 * scale, weight: .bold)
        let chipFont = NSFont.systemFont(ofSize: 9.0 * scale, weight: .semibold)
        let slices = spec.modelSlices
        let hasSlices = !slices.isEmpty
        let displayedIndex = hasSlices ? min(max(0, item.displayedSliceIndex), slices.count - 1) : 0
        let displayedSlice = hasSlices ? slices[displayedIndex] : nil
        var displaySpec = spec
        if let displayedSlice {
            displaySpec.windowName = displayedSlice.windowName
            displaySpec.remainingPercent = displayedSlice.remainingPercent
            displaySpec.resetsAt = displayedSlice.resetsAt
            displaySpec.limitWindowSeconds = displayedSlice.limitWindowSeconds
        }

        let title = fitted(spec.title, font: titleFont, max: 210 * scale)
        let titleSize = (L10n.render(title) as NSString).size(withAttributes: [.font: titleFont])
        let meter = meterText(displaySpec)
        let meterSize = (L10n.render(meter) as NSString).size(withAttributes: [.font: subFont])
        let reset = resetText(displaySpec)
        let compactNoMeter = !displaySpec.unconfigured && displaySpec.remainingPercent == nil && displaySpec.meter == .percent
        let compactSub: String? = compactNoMeter ? (displaySpec.statusNote?.isEmpty == false ? displaySpec.statusNote : nil) : nil
        let compactSubSize = compactSub.map { (L10n.render(fitted($0, font: subFont, max: 210 * scale)) as NSString).size(withAttributes: [.font: subFont]) }
        let workBadge: String? = item.workLevel != .idle ? "\(item.workLevel.emoji) \(item.workLevel.label)" : nil
        let badgeSize = workBadge.map { (L10n.render($0) as NSString).size(withAttributes: [.font: badgeFont]) }
        let badgeW = badgeSize.map { $0.width + 12 * scale } ?? 0
        let extraBadgeH: CGFloat = workBadge == nil ? 0 : 18 * scale

        let singleChipText: String? = displayedSlice.map { s in
            s.isActive ? "\(s.name) · 使用中" : s.name
        }
        let chipWidth: CGFloat = {
            guard let displayedSlice, let singleChipText else { return 0 }
            let rendered = L10n.render(singleChipText) as NSString
            let textW = rendered.size(withAttributes: [.font: chipFont]).width
            let dotW: CGFloat = displayedSlice.isActive ? 8 * scale : 0
            return textW + dotW + 12 * scale
        }()
        let extraChipsH: CGFloat = displayedSlice != nil ? 19 * scale : 0
        let resetWidth: CGFloat = reset.map { (L10n.render($0) as NSString).size(withAttributes: [.font: subFont]).width + 18 * scale } ?? 0

        let width: CGFloat
        let height: CGFloat
        if compactNoMeter {
            width = max(max(titleSize.width, max(badgeW, max(chipWidth, compactSubSize?.width ?? 0))), 96 * scale) + 20 * scale
            height = (compactSub == nil ? 26 * scale : 42 * scale) + extraBadgeH + extraChipsH
        } else {
            width = max(max(max(titleSize.width, badgeW), max(chipWidth, resetWidth)), 132 * scale) + 20 * scale
            height = (reset == nil ? 46 * scale : 60 * scale) + extraBadgeH + extraChipsH
        }
        let rect = NSRect(
            x: point.x - width / 2,
            y: point.y + bob + 30 * scale,
            width: width,
            height: height
        )
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.28)
        shadow.shadowBlurRadius = 8 * scale
        shadow.shadowOffset = NSSize(width: 0, height: -2 * scale)
        shadow.set()
        NSColor(calibratedWhite: 0.06, alpha: 0.72).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 10 * scale, yRadius: 10 * scale).fill()
        NSGraphicsContext.restoreGraphicsState()

        let activeHighlighted = displayedSlice?.isActive == true
        let borderColor = activeHighlighted
            ? NSColor(calibratedRed: 0.78, green: 0.46, blue: 1.0, alpha: 0.94)
            : NSColor(calibratedWhite: 1, alpha: 0.22)
        borderColor.setStroke()
        let border = NSBezierPath(roundedRect: rect, xRadius: 10 * scale, yRadius: 10 * scale)
        border.lineWidth = (activeHighlighted ? 1.6 : 0.9) * scale
        border.stroke()

        let titleAttrs: [NSAttributedString.Key: Any] = [
            .font: titleFont,
            .foregroundColor: NSColor.white,
        ]
        (L10n.render(title) as NSString).draw(
            at: NSPoint(x: rect.midX - titleSize.width / 2, y: rect.maxY - titleSize.height - 6 * scale),
            withAttributes: titleAttrs
        )
        if let workBadge, let bSize = badgeSize {
            let pill = NSRect(x: rect.midX - (bSize.width + 10 * scale) / 2, y: rect.maxY - titleSize.height - 23 * scale, width: bSize.width + 10 * scale, height: bSize.height + 3 * scale)
            let pillColor: NSColor
            switch item.workLevel {
            case .idle: pillColor = .clear
            case .light: pillColor = NSColor(calibratedRed: 0.14, green: 0.56, blue: 0.88, alpha: 0.90)
            case .busy: pillColor = NSColor(calibratedRed: 0.18, green: 0.48, blue: 0.95, alpha: 0.95)
            case .overdrive: pillColor = NSColor(calibratedRed: 0.94, green: 0.42, blue: 0.14, alpha: 0.96)
            }
            pillColor.setFill()
            NSBezierPath(roundedRect: pill, xRadius: 5 * scale, yRadius: 5 * scale).fill()
            (L10n.render(workBadge) as NSString).draw(
                at: NSPoint(x: pill.minX + 5 * scale, y: pill.minY + 1.5 * scale),
                withAttributes: [.font: badgeFont, .foregroundColor: NSColor.white]
            )
        }
        if let displayedSlice, let singleChipText {
            let chipH: CGFloat = 15 * scale
            let chipY = rect.maxY - titleSize.height - 8 * scale - extraBadgeH - chipH
            let chipRect = NSRect(x: rect.midX - chipWidth / 2, y: chipY, width: chipWidth, height: chipH)
            if displayedSlice.isActive {
                NSColor(calibratedRed: 0.62, green: 0.24, blue: 0.96, alpha: 0.98).setFill()
                NSBezierPath(roundedRect: chipRect, xRadius: 5 * scale, yRadius: 5 * scale).fill()
                NSColor(calibratedRed: 0.90, green: 0.78, blue: 1.0, alpha: 0.95).setStroke()
                let rim = NSBezierPath(roundedRect: chipRect, xRadius: 5 * scale, yRadius: 5 * scale)
                rim.lineWidth = 1.1 * scale
                rim.stroke()
                NSColor(calibratedRed: 0.36, green: 0.96, blue: 1.0, alpha: 1).setFill()
                let dotR = 2.6 * scale
                NSBezierPath(ovalIn: NSRect(x: chipRect.minX + 5.5 * scale, y: chipRect.midY - dotR, width: dotR * 2, height: dotR * 2)).fill()
                (L10n.render(singleChipText) as NSString).draw(
                    at: NSPoint(x: chipRect.minX + 13 * scale, y: chipRect.minY + 1.8 * scale),
                    withAttributes: [.font: chipFont, .foregroundColor: NSColor.white]
                )
            } else {
                NSColor(calibratedWhite: 1, alpha: 0.22).setFill()
                NSBezierPath(roundedRect: chipRect, xRadius: 5 * scale, yRadius: 5 * scale).fill()
                NSColor(calibratedWhite: 1, alpha: 0.55).setStroke()
                let rim = NSBezierPath(roundedRect: chipRect, xRadius: 5 * scale, yRadius: 5 * scale)
                rim.lineWidth = 0.9 * scale
                rim.stroke()
                (L10n.render(singleChipText) as NSString).draw(
                    at: NSPoint(x: chipRect.minX + 6 * scale, y: chipRect.minY + 1.8 * scale),
                    withAttributes: [.font: chipFont, .foregroundColor: NSColor.white]
                )
            }
        }
        if compactNoMeter {
            if let compactSub, let subSize = compactSubSize {
                let text = fitted(compactSub, font: subFont, max: 210 * scale)
                (L10n.render(text) as NSString).draw(
                    at: NSPoint(x: rect.midX - subSize.width / 2, y: rect.minY + 5 * scale),
                    withAttributes: [
                        .font: subFont,
                        .foregroundColor: NSColor(calibratedWhite: 0.88, alpha: 0.92),
                    ]
                )
            }
        } else {
            let barY = rect.minY + (reset == nil ? 8 * scale : 20 * scale)
            let bar = NSRect(x: rect.minX + 9 * scale, y: barY, width: rect.width - meterSize.width - 22 * scale, height: 8 * scale)
            let trackColor = activeHighlighted
                ? NSColor(calibratedRed: 0.68, green: 0.36, blue: 1.0, alpha: 0.28)
                : NSColor(calibratedWhite: 1, alpha: 0.20)
            trackColor.setFill()
            NSBezierPath(roundedRect: bar, xRadius: 4 * scale, yRadius: 4 * scale).fill()
            let fraction = CGFloat(clampPercent(displaySpec.remainingPercent ?? 0) / 100)
            if let remaining = displaySpec.remainingPercent {
                var fill = bar
                fill.size.width = max(0, bar.width * CGFloat(clampPercent(remaining) / 100))
                let c = healthColor(displaySpec)
                NSGradient(starting: c.blended(withFraction: 0.2, of: .white) ?? c, ending: c)?
                    .draw(in: NSBezierPath(roundedRect: fill, xRadius: 4 * scale, yRadius: 4 * scale), angle: 0)
            } else {
                _ = fraction
            }
            (L10n.render(meter) as NSString).draw(
                at: NSPoint(x: bar.maxX + 6 * scale, y: barY - 2 * scale),
                withAttributes: [
                    .font: subFont,
                    .foregroundColor: healthColor(displaySpec),
                ]
            )
            if let reset {
                (L10n.render(reset) as NSString).draw(
                    at: NSPoint(x: rect.minX + 9 * scale, y: rect.minY + 4 * scale),
                    withAttributes: [
                        .font: subFont,
                        .foregroundColor: activeHighlighted
                            ? NSColor(calibratedRed: 0.88, green: 0.84, blue: 1.0, alpha: 0.96)
                            : NSColor(calibratedWhite: 0.92, alpha: 0.9),
                    ]
                )
            }
        }
        var hitRects: [CGRect] = [rect]
        if let recovery = item.recovery {
            let font = NSFont.boldSystemFont(ofSize: 15 * scale)
            let size = (L10n.render(recovery) as NSString).size(withAttributes: [.font: font])
            let banner = NSRect(x: point.x - size.width / 2 - 10 * scale, y: rect.maxY + 6 * scale, width: size.width + 20 * scale, height: size.height + 8 * scale)
            NSColor(calibratedRed: 0.55, green: 0.16, blue: 0.12, alpha: 0.92).setFill()
            NSBezierPath(roundedRect: banner, xRadius: 8 * scale, yRadius: 8 * scale).fill()
            (L10n.render(recovery) as NSString).draw(
                at: NSPoint(x: banner.midX - size.width / 2, y: banner.minY + 4 * scale),
                withAttributes: [.font: font, .foregroundColor: NSColor.white]
            )
            hitRects.append(banner)
        }
        if let bubble = item.bubble, !bubble.isEmpty {
            // Above the name plate, with the tail pointing down at this turtle.
            hitRects.append(drawSpeech(bubble, tip: NSPoint(x: point.x, y: rect.maxY + 2 * scale), side: 0, urgent: item.urgent))
        } else if spec.unconfigured {
            // no "?" — the label already says 未配置
        } else if spec.stale {
            drawBubble("?", at: NSPoint(x: point.x + 18 * scale, y: point.y + bob + 8 * scale))
        } else if spec.tucked {
            ("💤" as NSString).draw(
                at: NSPoint(x: point.x + 16 * scale, y: point.y + bob + 10 * scale),
                withAttributes: [.font: NSFont.systemFont(ofSize: 16 * scale)]
            )
        }
        return hitRects
    }

    /// Speech bubble whose tail points at `tip` (the speaker). side -1: bubble extends to the left of the
    /// tip, +1: to the right, 0: centred.
    @discardableResult
    private func drawSpeech(_ text: String, tip: NSPoint, side: CGFloat, urgent: Bool) -> NSRect {
        let font = NSFont.systemFont(ofSize: 11 * scale, weight: .medium)
        let fittedText = fitted(text, font: font, max: 200 * scale)
        let size = (L10n.render(fittedText) as NSString).size(withAttributes: [.font: font])
        let w = size.width + 16 * scale, h = size.height + 10 * scale
        let x: CGFloat
        switch side {
        case ..<0: x = tip.x - w + 16 * scale
        case 0: x = tip.x - w / 2
        default: x = tip.x - 16 * scale
        }
        let rect = NSRect(x: x, y: tip.y + 9 * scale, width: w, height: h)
        let tailX = min(max(tip.x, rect.minX + 10 * scale), rect.maxX - 10 * scale)
        let shape = NSBezierPath(roundedRect: rect, xRadius: 9 * scale, yRadius: 9 * scale)
        let tail = NSBezierPath()
        tail.move(to: NSPoint(x: tailX - 6 * scale, y: rect.minY + 1))
        tail.line(to: NSPoint(x: tip.x, y: tip.y))
        tail.line(to: NSPoint(x: tailX + 6 * scale, y: rect.minY + 1))
        tail.close()
        shape.append(tail)
        let fill = urgent
            ? NSColor(calibratedRed: 0.98, green: 0.62, blue: 0.12, alpha: 0.96)
            : NSColor(calibratedWhite: 0.99, alpha: 0.98)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(calibratedWhite: 0, alpha: 0.22)
        shadow.shadowBlurRadius = 6 * scale
        shadow.shadowOffset = NSSize(width: 0, height: -2 * scale)
        shadow.set()
        fill.setFill()
        shape.fill()
        NSGraphicsContext.restoreGraphicsState()
        NSColor(calibratedWhite: 0.15, alpha: 0.28).setStroke()
        shape.lineWidth = 1
        shape.stroke()
        fill.setFill()
        NSBezierPath(rect: NSRect(x: tailX - 5 * scale, y: rect.minY, width: 10 * scale, height: 2.5)).fill()
        (L10n.render(fittedText) as NSString).draw(
            at: NSPoint(x: rect.minX + 8 * scale, y: rect.minY + 5 * scale),
            withAttributes: [.font: font, .foregroundColor: NSColor.black]
        )
        return rect
    }

    private func drawBubble(_ text: String, at point: NSPoint) {
        let rect = NSRect(x: point.x, y: point.y, width: 18 * scale, height: 18 * scale)
        NSColor.white.setFill()
        NSBezierPath(ovalIn: rect).fill()
        NSColor.darkGray.setStroke()
        let outline = NSBezierPath(ovalIn: rect)
        outline.lineWidth = 1
        outline.stroke()
        let font = NSFont.boldSystemFont(ofSize: 12 * scale)
        let size = (L10n.render(text) as NSString).size(withAttributes: [.font: font])
        (L10n.render(text) as NSString).draw(
            at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2),
            withAttributes: [.font: font, .foregroundColor: NSColor.darkGray]
        )
    }

    private func meterText(_ spec: TurtleSpec) -> String {
        if spec.unconfigured { return "未配置" }
        if spec.meter == .usd, let credits = spec.credits { return ChineseFormat.usd(credits) }
        if let remaining = spec.remainingPercent { return ChineseFormat.percent(remaining) }
        return "—"
    }

    private func resetText(_ spec: TurtleSpec) -> String? {
        if spec.unconfigured { return "未配置 · 填写 manual JSON" }
        if spec.stale { return "数据未更新" }
        if spec.tucked { return nil }
        guard showCountdown, let resets = spec.resetsAt else { return nil }
        let text = ChineseFormat.countdown(until: resets, now: Date())
        // Say which window the bar is (每周 / 5小时), since one turtle can have several.
        let name = spec.windowName
        if name.isEmpty || name == "额度" || name.contains("协作") || name.count > 8 { return text }
        return "\(name) · \(text)"
    }

    private func healthColor(_ spec: TurtleSpec) -> NSColor {
        if spec.stale || spec.unconfigured { return NSColor(calibratedWhite: 0.78, alpha: 1) }
        switch HealthBand.band(remainingPercent: spec.remainingPercent) {
        case .green:
            return NSColor(calibratedRed: 0.35, green: 0.86, blue: 0.48, alpha: 1)
        case .yellow:
            return NSColor(calibratedRed: 0.98, green: 0.78, blue: 0.28, alpha: 1)
        case .red:
            return NSColor(calibratedRed: 0.95, green: 0.38, blue: 0.34, alpha: 1)
        case .unknown:
            return NSColor(calibratedWhite: 0.8, alpha: 1)
        }
    }

    private func fitted(_ text: String, font: NSFont, max: CGFloat) -> String {
        let rendered = L10n.render(text)
        if (rendered as NSString).size(withAttributes: [.font: font]).width <= max { return rendered }
        var value = rendered
        while value.count > 1 && ((value + "…") as NSString).size(withAttributes: [.font: font]).width > max {
            value.removeLast()
        }
        return value + "…"
    }
}
#endif
