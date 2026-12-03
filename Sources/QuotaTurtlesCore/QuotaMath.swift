import Foundation

public enum HealthBand: String, Equatable, Sendable {
    case green
    case yellow
    case red
    case unknown

    public static func band(remainingPercent: Double?) -> HealthBand {
        guard let remaining = remainingPercent else { return .unknown }
        if remaining > 50 { return .green }
        if remaining >= 20 { return .yellow }
        return .red
    }
}

public func clampPercent(_ value: Double) -> Double {
    min(100, max(0, value))
}

public func remainingFromUsed(_ usedPercent: Double) -> Double {
    clampPercent(100 - usedPercent)
}

public func isExhausted(_ remainingPercent: Double?) -> Bool {
    guard let remainingPercent else { return false }
    return remainingPercent.rounded() <= 0
}

public func crawlSpeed(remainingPercent: Double?, stale: Bool, basePointsPerSecond: Double = 70) -> Double {
    // Stale / no-data turtles still wander, just slowly, so the desktop never looks frozen.
    if stale { return basePointsPerSecond * 0.28 }
    guard let remainingPercent else { return basePointsPerSecond * 0.28 }
    if isExhausted(remainingPercent) { return 0 }
    let clamped = clampPercent(remainingPercent)
    return basePointsPerSecond * (0.15 + 0.85 * clamped / 100)
}

public func quotaRecovered(previous: Double?, current: Double?) -> Bool {
    guard let previous, let current else { return false }
    if previous.rounded() <= 1 && current >= 15 { return true }
    if current >= previous + 25 { return true }
    return false
}

public func tightestWindow(_ windows: [QuotaWindow]) -> QuotaWindow? {
    let known = windows.filter { $0.usageKnown && $0.remainingPercent != nil }
    return known.min { lhs, rhs in
        let left = lhs.remainingPercent ?? 100
        let right = rhs.remainingPercent ?? 100
        if abs(left - right) > 0.05 { return left < right }
        let leftDuration = lhs.limitWindowSeconds ?? Int.max
        let rightDuration = rhs.limitWindowSeconds ?? Int.max
        if leftDuration != rightDuration { return leftDuration < rightDuration }
        return lhs.name < rhs.name
    }
}

public struct TurtleSpec: Equatable, Sendable {
    public var id: String
    public var accountID: String
    public var providerID: String
    public var title: String
    public var windowName: String
    public var remainingPercent: Double?
    public var resetsAt: Date?
    public var stale: Bool
    public var tucked: Bool
    public var shell: ShellColor
    public var meter: MeterKind
    public var credits: Double?
    public var limitWindowSeconds: Int?
    public var accountLabel: String
    /// No credentials / nothing filled in yet: drawn as 「未配置」 instead of a broken "?" turtle.
    public var unconfigured: Bool = false
    public var statusNote: String? = nil
    public var modelSlices: [ModelQuotaSlice] = []

    public init(
        id: String,
        accountID: String,
        providerID: String,
        title: String,
        windowName: String,
        remainingPercent: Double?,
        resetsAt: Date?,
        stale: Bool,
        tucked: Bool,
        shell: ShellColor,
        meter: MeterKind,
        credits: Double?,
        limitWindowSeconds: Int? = nil,
        accountLabel: String = ""
    ) {
        self.id = id
        self.accountID = accountID
        self.providerID = providerID
        self.title = title
        self.windowName = windowName
        self.remainingPercent = remainingPercent
        self.resetsAt = resetsAt
        self.stale = stale
        self.tucked = tucked
        self.shell = shell
        self.meter = meter
        self.credits = credits
        self.limitWindowSeconds = limitWindowSeconds
        self.accountLabel = accountLabel
    }
}

public enum TurtlePlanner {
    public static func specs(
        accounts: [AccountQuota],
        showAllWindows: Bool,
        now: Date,
        staleAfter: TimeInterval,
        antigravityActiveModel: AntigravityActiveModel? = nil,
        localAntigravityEmail: String? = nil
    ) -> [TurtleSpec] {
        var perProvider: [String: Int] = [:]
        let antigravityCount = accounts.filter { $0.providerID == "antigravity" && !$0.isHint }.count
        return accounts.compactMap { account -> [TurtleSpec]? in
            // Providers without any credentials (Gemini/Grok/xAI not logged in…) stay in the menu only.
            if account.isHint && !keepsUnconfiguredTurtle(account.providerID) { return nil }
            let shade = perProvider[account.providerID, default: 0]
            perProvider[account.providerID] = shade + 1
            let isAntigravity = account.providerID == "antigravity"
            let title = isAntigravity && antigravityCount == 1
                ? account.providerName
                : ChineseFormat.turtleTitle(providerName: account.providerName, accountLabel: account.accountLabel)

            if isAntigravity {
                let normalizedLocal = localAntigravityEmail?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                let isLocal = account.source == "agy"
                    || account.origin == "local"
                    || (normalizedLocal != nil && account.id == "antigravity:\(normalizedLocal!)")
                    || (antigravityCount == 1 && !account.isHint)
                let slices = AntigravityPools.slices(
                    from: account,
                    activePoolID: isLocal ? antigravityActiveModel?.poolID : nil,
                    activeModelName: isLocal ? antigravityActiveModel?.displayName : nil
                )
                if !slices.isEmpty {
                    let allExhausted = slices.allSatisfy { isExhausted($0.remainingPercent) }
                    let primarySlice: ModelQuotaSlice
                    if allExhausted {
                        primarySlice = slices.min { lhs, rhs in
                            (lhs.resetsAt ?? .distantFuture) < (rhs.resetsAt ?? .distantFuture)
                        } ?? slices[0]
                    } else if let active = slices.first(where: { $0.isActive && !isExhausted($0.remainingPercent) }) {
                        primarySlice = active
                    } else {
                        primarySlice = slices.max { ($0.remainingPercent ?? 0) < ($1.remainingPercent ?? 0) } ?? slices[0]
                    }
                    let primaryWindow = QuotaWindow(
                        id: primarySlice.id,
                        name: primarySlice.windowName,
                        remainingPercent: primarySlice.remainingPercent,
                        resetsAt: primarySlice.resetsAt,
                        limitWindowSeconds: primarySlice.limitWindowSeconds,
                        usageKnown: true
                    )
                    var made = spec(
                        account: account,
                        title: title,
                        window: primaryWindow,
                        now: now,
                        staleAfter: staleAfter,
                        showAllWindows: false
                    )
                    made.shell = ShellPalette.shaded(made.shell, index: shade)
                    made.tucked = !made.stale && allExhausted
                    made.modelSlices = slices
                    return [made]
                }
            }

            return windowsForDisplay(account, showAllWindows: showAllWindows).map { window in
                var made = spec(account: account, title: title, window: window, now: now, staleAfter: staleAfter, showAllWindows: showAllWindows)
                made.shell = ShellPalette.shaded(made.shell, index: shade)
                return made
            }
        }
        .flatMap { $0 }
    }

    public static func keepsUnconfiguredTurtle(_ providerID: String) -> Bool {
        providerID == "grok-bot"
    }

    public static func isUnconfigured(_ account: AccountQuota) -> Bool {
        if account.isHint { return true }
        return account.origin.hasPrefix("unconfigured")
    }

    private static func windowsForDisplay(_ account: AccountQuota, showAllWindows: Bool) -> [QuotaWindow?] {
        let known = account.windows.filter { $0.usageKnown && $0.remainingPercent != nil }
        if showAllWindows {
            if !known.isEmpty { return known.map { Optional($0) } }
            return [nil]
        }
        return [tightestWindow(known)]
    }

    private static func spec(
        account: AccountQuota,
        title: String,
        window: QuotaWindow?,
        now: Date,
        staleAfter: TimeInterval,
        showAllWindows: Bool
    ) -> TurtleSpec {
        // Manual JSON, Gemini AX, and Grok Bot local cache carry their own freshness rule (manualStaleAfterSeconds, default 6 h) in account.stale.
        let aged = account.source != "manual" && account.source != "gemini-ax" && account.source != "grok-bot-app" && now.timeIntervalSince(account.updatedAt) > staleAfter
        let unconfigured = isUnconfigured(account)
        let stale = !unconfigured && (account.stale || account.errorMessage != nil || aged)
        let remaining = window?.remainingPercent
        let tucked = !stale && isExhausted(remaining)
        let id = showAllWindows ? "\(account.id)|\(window?.id ?? "none")" : account.id
        var result = TurtleSpec(
            id: id,
            accountID: account.id,
            providerID: account.providerID,
            title: title,
            windowName: window?.name ?? "额度",
            remainingPercent: remaining,
            resetsAt: window?.resetsAt,
            stale: stale,
            tucked: tucked,
            shell: ShellPalette.color(providerID: account.providerID, providerName: account.providerName),
            meter: window?.meter ?? .percent,
            credits: window?.credits,
            limitWindowSeconds: window?.limitWindowSeconds,
            accountLabel: account.accountLabel
        )
        result.unconfigured = unconfigured
        result.statusNote = account.errorMessage
        return result
    }
}

public struct Vec2: Equatable, Sendable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public struct ScreenRect: Equatable, Sendable {
    public var x: Double
    public var y: Double
    public var width: Double
    public var height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }
}

public struct EdgePadding: Equatable, Sendable {
    public var left: Double
    public var right: Double
    public var top: Double
    public var bottom: Double

    public init(left: Double, right: Double, top: Double, bottom: Double) {
        self.left = left
        self.right = right
        self.top = top
        self.bottom = bottom
    }
}

public struct TurtleBody: Equatable, Sendable {
    public var id: String
    public var position: Vec2
    public var heading: Double
    public var phase: Double
    fileprivate var pass: TurtlePass?

    public var isPassing: Bool { pass != nil }

    public mutating func cancelPass() { pass = nil }

    public init(id: String, position: Vec2, heading: Double, phase: Double) {
        self.id = id
        self.position = position
        self.heading = heading
        self.phase = phase
    }
}

/// A pair first clears two parallel lanes, then swaps ends before resuming its original headings.
fileprivate struct TurtlePass: Equatable, Sendable {
    var partner: String
    var entry: Vec2
    var exit: Vec2
    var originalHeading: Double
    var timeLeft: Double
    var crossing = false

    var target: Vec2 { crossing ? exit : entry }

    func reached(from position: Vec2) -> Bool {
        hypot(target.x - position.x, target.y - position.y) < 0.001
    }
}

public enum TurtleSim {
    public static let maxDeltaTime = 0.2

    public static func spawn(id: String, bounds: ScreenRect, padding: EdgePadding) -> TurtleBody {
        let inner = innerRect(bounds: bounds, padding: padding)
        let hash = stableHash(id)
        let fx = Double(hash % 1000) / 999.0
        let fy = Double((hash / 1000) % 1000) / 999.0
        let heading = Double(hash % 360) * .pi / 180
        let x = inner.minX + (inner.maxX - inner.minX) * fx
        let y = inner.minY + (inner.maxY - inner.minY) * fy
        return TurtleBody(id: id, position: Vec2(x: x, y: y), heading: heading, phase: Double(hash % 100) / 10)
    }

    public static func reconcile(
        existing: [TurtleBody],
        ids: [String],
        bounds: ScreenRect,
        padding: EdgePadding
    ) -> [TurtleBody] {
        let byID = Dictionary(existing.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.map { id in
            byID[id] ?? spawn(id: id, bounds: bounds, padding: padding)
        }
    }

    public static func step(
        bodies: [TurtleBody],
        speeds: [String: Double],
        bounds: ScreenRect,
        padding: EdgePadding,
        dt: Double,
        minSeparation: Double = 72
    ) -> [TurtleBody] {
        let limited = min(max(0, dt), maxDeltaTime)
        let inner = innerRect(bounds: bounds, padding: padding)
        var next = bodies
        updatePassing(&next, speeds: speeds, inner: inner, dt: limited, separation: minSeparation)
        for index in next.indices {
            let speed = speeds[next[index].id] ?? 0
            if let target = next[index].pass?.target {
                advancePass(&next[index], to: target, distance: max(0, speed) * limited)
            } else {
                integrate(&next[index], speed: speed, inner: inner, dt: limited)
            }
        }
        separate(&next, minSeparation: minSeparation)
        for index in next.indices {
            next[index].position.x = min(max(next[index].position.x, inner.minX), inner.maxX)
            next[index].position.y = min(max(next[index].position.y, inner.minY), inner.maxY)
        }
        return next
    }

    private struct Inner {
        var minX: Double
        var maxX: Double
        var minY: Double
        var maxY: Double
    }

    private static func innerRect(bounds: ScreenRect, padding: EdgePadding) -> Inner {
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
        return Inner(minX: minX, maxX: maxX, minY: minY, maxY: maxY)
    }

    private static func integrate(
        _ body: inout TurtleBody,
        speed: Double,
        inner: Inner,
        dt: Double
    ) {
        let distance = max(0, speed) * dt
        body.position.x += cos(body.heading) * distance
        body.position.y += sin(body.heading) * distance
        body.phase += distance * 0.05
        if body.position.x <= inner.minX {
            body.position.x = inner.minX
            if cos(body.heading) < 0 { body.heading = .pi - body.heading }
        } else if body.position.x >= inner.maxX {
            body.position.x = inner.maxX
            if cos(body.heading) > 0 { body.heading = .pi - body.heading }
        }
        if body.position.y <= inner.minY {
            body.position.y = inner.minY
            if sin(body.heading) < 0 { body.heading = -body.heading }
        } else if body.position.y >= inner.maxY {
            body.position.y = inner.maxY
            if sin(body.heading) > 0 { body.heading = -body.heading }
        }
        body.heading = atan2(sin(body.heading), cos(body.heading))
    }

    private static func updatePassing(
        _ bodies: inout [TurtleBody], speeds: [String: Double], inner: Inner, dt: Double, separation: Double
    ) {
        for i in bodies.indices {
            guard let pass = bodies[i].pass else { continue }
            guard separation > 0, let j = bodies.firstIndex(where: {
                $0.id == pass.partner && $0.pass?.partner == bodies[i].id
            }), let counterpart = bodies[j].pass else {
                bodies[i].heading = pass.originalHeading
                bodies[i].cancelPass()
                continue
            }
            guard i < j else { continue }
            if pass.timeLeft <= dt {
                turnApart(&bodies, i, j)
            } else {
                bodies[i].pass?.timeLeft -= dt
                bodies[j].pass?.timeLeft -= dt
                if pass.reached(from: bodies[i].position), counterpart.reached(from: bodies[j].position) {
                    if pass.crossing {
                        bodies[i].heading = pass.originalHeading
                        bodies[j].heading = counterpart.originalHeading
                        bodies[i].cancelPass()
                        bodies[j].cancelPass()
                    } else {
                        bodies[i].pass?.crossing = true
                        bodies[j].pass?.crossing = true
                    }
                }
            }
        }
        guard separation > 0, dt > 0, bodies.count > 1 else { return }
        for i in 0..<(bodies.count - 1) {
            guard !bodies[i].isPassing, let firstSpeed = speeds[bodies[i].id], firstSpeed > 0 else { continue }
            for j in (i + 1)..<bodies.count {
                guard !bodies[j].isPassing, let secondSpeed = speeds[bodies[j].id], secondSpeed > 0 else { continue }
                let a = bodies[i].position
                let b = bodies[j].position
                let dx = b.x - a.x
                let dy = b.y - a.y
                let range = separation * 1.2 + (firstSpeed + secondSpeed) * dt
                guard dx * dx + dy * dy <= range * range else { continue }
                let gap = hypot(dx, dy)
                guard gap > 0.001 else { continue }
                let axis = atan2(dy, dx)
                guard cos(bodies[i].heading - axis) > 0.65, cos(bodies[j].heading - axis) < -0.65 else { continue }

                // Both keep to their right when there is room. At an edge one lane
                // can stay on the original line while the other moves inward.
                let right = Vec2(x: dy / gap, y: -dx / gap)
                let left = Vec2(x: -right.x, y: -right.y)
                let rightRoom = min(room(from: a, along: right, inside: inner), room(from: b, along: right, inside: inner))
                let leftRoom = min(room(from: a, along: left, inside: inner), room(from: b, along: left, inside: inner))
                let clearance = separation * 1.10
                if rightRoom + leftRoom >= clearance {
                    let firstOffset = min(rightRoom, max(clearance / 2, clearance - leftRoom))
                    let secondOffset = clearance - firstOffset
                    let time = min(30, (gap + max(firstOffset, secondOffset)) / min(firstSpeed, secondSpeed) + 3)
                    bodies[i].pass = TurtlePass(partner: bodies[j].id,
                        entry: Vec2(x: a.x + right.x * firstOffset, y: a.y + right.y * firstOffset),
                        exit: Vec2(x: b.x + right.x * firstOffset, y: b.y + right.y * firstOffset),
                        originalHeading: bodies[i].heading, timeLeft: time)
                    bodies[j].pass = TurtlePass(partner: bodies[i].id,
                        entry: Vec2(x: b.x + left.x * secondOffset, y: b.y + left.y * secondOffset),
                        exit: Vec2(x: a.x + left.x * secondOffset, y: a.y + left.y * secondOffset),
                        originalHeading: bodies[j].heading, timeLeft: time)
                } else {
                    turnApart(&bodies, i, j)
                }
                break
            }
        }
    }

    private static func room(from point: Vec2, along direction: Vec2, inside inner: Inner) -> Double {
        let x = abs(direction.x) < 0.000001 ? .infinity
            : ((direction.x > 0 ? inner.maxX : inner.minX) - point.x) / direction.x
        let y = abs(direction.y) < 0.000001 ? .infinity
            : ((direction.y > 0 ? inner.maxY : inner.minY) - point.y) / direction.y
        return max(0, min(x, y))
    }

    private static func turnApart(_ bodies: inout [TurtleBody], _ i: Int, _ j: Int) {
        let dx = bodies[j].position.x - bodies[i].position.x
        let dy = bodies[j].position.y - bodies[i].position.y
        bodies[i].heading = atan2(-dy, -dx)
        bodies[j].heading = atan2(dy, dx)
        bodies[i].cancelPass()
        bodies[j].cancelPass()
    }

    private static func advancePass(_ body: inout TurtleBody, to target: Vec2, distance: Double) {
        let dx = target.x - body.position.x
        let dy = target.y - body.position.y
        let remaining = hypot(dx, dy)
        guard remaining > 0.001, distance > 0 else { return }
        let fraction = min(1, distance / remaining)
        body.position = Vec2(x: body.position.x + dx * fraction, y: body.position.y + dy * fraction)
        body.heading = atan2(dy, dx)
        body.phase += min(distance, remaining) * 0.05
    }

    private static func separate(_ bodies: inout [TurtleBody], minSeparation: Double) {
        guard minSeparation > 0, bodies.count > 1 else { return }
        for i in 0..<bodies.count {
            for j in (i + 1)..<bodies.count {
                var dx = bodies[j].position.x - bodies[i].position.x
                var dy = bodies[j].position.y - bodies[i].position.y
                var distance = hypot(dx, dy)
                if distance < 0.001 {
                    dx = 1
                    dy = 0
                    distance = 1
                }
                if distance < minSeparation {
                    let push = (minSeparation - distance) / 2
                    let ux = dx / distance
                    let uy = dy / distance
                    bodies[i].position.x -= ux * push
                    bodies[i].position.y -= uy * push
                    bodies[j].position.x += ux * push
                    bodies[j].position.y += uy * push
                }
            }
        }
    }
}

public struct FacingState: Equatable, Sendable {
    public var facingLeft: Bool
    public var changedAt: Date

    public init(facingLeft: Bool, changedAt: Date) {
        self.facingLeft = facingLeft
        self.changedAt = changedAt
    }
}

public enum TurtleFacing {
    public static func resolve(
        current: FacingState?,
        heading: Double,
        now: Date,
        forcedLeft: Bool? = nil,
        deadZone: Double = 0.22,
        minFlipInterval: TimeInterval = 0.45
    ) -> FacingState {
        if let forcedLeft {
            let changedAt = current?.facingLeft == forcedLeft ? (current?.changedAt ?? now) : now
            return FacingState(facingLeft: forcedLeft, changedAt: changedAt)
        }
        let cx = cos(heading)
        guard let current else {
            return FacingState(facingLeft: cx < 0, changedAt: now)
        }
        if abs(cx) < deadZone {
            return current
        }
        let desiredLeft = cx < 0
        if desiredLeft == current.facingLeft {
            return current
        }
        if now.timeIntervalSince(current.changedAt) < minFlipInterval {
            return current
        }
        return FacingState(facingLeft: desiredLeft, changedAt: now)
    }
}

public enum RetryPolicy {
    public static func delay(attempt: Int, retryAfter: TimeInterval?) -> TimeInterval {
        if let retryAfter, retryAfter > 0 {
            return min(retryAfter, 60)
        }
        let exponential = pow(2.0, Double(max(0, attempt)))
        return min(max(1, exponential), 30)
    }
}
