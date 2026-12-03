#if canImport(AppKit)
import Foundation
import QuotaTurtlesCore

enum AppModelSelfTests {
    @MainActor
    static func run() -> [(Bool, String)] {
        var checks: [(Bool, String)] = []
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("quotaturtles-model-\(UUID().uuidString)")
        let language = L10n.setting
        defer {
            L10n.setting = language
            try? FileManager.default.removeItem(at: home)
        }
        let model = AppModel(files: LocalFileSystem(home: home))
        let now = Date()
        model.config.geminiAppAccessibilityEnabled = false
        model.accounts = ["first", "second"].map { name in
            AccountQuota(id: "codex:\(name)", providerID: "codex", providerName: "Codex", accountLabel: name,
                         windows: [QuotaWindow(id: "weekly", name: "每周", remainingPercent: 72)],
                         updatedAt: now, source: "self-test")
        }
        let specs = model.turtleSpecs(now: now)
        guard let first = specs.first(where: { $0.accountID == "codex:first" }),
              let second = specs.first(where: { $0.accountID == "codex:second" }) else {
            return [(false, "AppModel creates both fixture accounts")]
        }
        let busy = AgentActivity(intensity: 0.9, cpuPercent: 70, startedAt: now, lastSignalAt: now, reason: "self-test")
        model.updateActivities([first.accountID: busy], now: now)
        checks.append((model.activity(for: first, now: now).isWorking && !model.activity(for: second, now: now).isWorking,
                       "AppModel isolates busy activity between two accounts of the same provider"))
        model.isManuallyNested = { _ in true }
        checks.append((!model.isAsleep(spec: first, activity: busy, now: now.addingTimeInterval(7_200))
                       && model.isAsleep(spec: second, activity: .idle, now: now),
                       "AppModel keeps a manually nested working turtle awake and lets its idle neighbor sleep"))
        if let snapshot = model.lockScreen.buildSnapshot(now: now) {
            let one = snapshot.turtles.first { $0.id == first.id }
            let two = snapshot.turtles.first { $0.id == second.id }
            checks.append((one?.asleep == false && one?.workingAtHome == true && one?.workLevel == WorkLevel.overdrive.rawValue
                           && two?.asleep == true && two?.workingAtHome == false && two?.workLevel == WorkLevel.idle.rawValue,
                           "Live snapshot preserves home work intensity and separate sleeping state"))
        } else {
            checks.append((false, "Live snapshot preserves home work intensity and separate sleeping state"))
        }
        var turtle = DrawTurtle(body: TurtleBody(id: first.id, position: Vec2(x: 0, y: 0), heading: 0, phase: 0), spec: first, happy: false)
        turtle.hidden = true
        turtle.working = true
        turtle.drowsy = true
        checks.append((turtle.nestPresentation == .workingAtHome,
                       "Overlay nest presentation draws a working turtle awake even with an old drowsy flag"))
        turtle.working = false
        checks.append((turtle.nestPresentation == .sleeping, "Overlay nest presentation sleeps only when idle"))
        turtle.spec.tucked = true
        turtle.working = true
        checks.append((turtle.nestPresentation == .egg, "Overlay preserves exhausted eggs during work"))

        model.updateActivities(["provider:codex": busy, "codex": busy], now: now)
        checks.append((!model.activity(for: first, now: now).isWorking && !model.activity(for: second, now: now).isWorking,
                       "AppModel never broadcasts legacy provider-level activity across accounts"))
        model.accounts[0].windows[0].remainingPercent = 43
        checks.append((model.turtleSpecs(now: now).first { $0.accountID == first.accountID }?.remainingPercent == 43,
                       "Turtle spec cache invalidates as soon as account quotas change"))
        let webAccount = AccountQuota(id: "antigravity:remote@example.com", providerID: "antigravity",
                                      providerName: "Antigravity", accountLabel: "remote@example.com",
                                      windows: [], updatedAt: now, source: "oauth")
        model.accounts = [webAccount]
        checks.append((model.localAntigravityAccountID() == nil,
                       "Local Antigravity activity is never attributed to an unrelated OAuth account"))
        let local = AccountQuota(id: "antigravity:local", providerID: "antigravity", providerName: "Antigravity",
                                 accountLabel: "Local", windows: [], updatedAt: now, source: "agy", origin: "local")
        model.accounts.append(local)
        let detectedLocal = model.localAntigravityAccountID() == local.id
        model.config.disabledAccountIDs.append(local.id)
        checks.append((detectedLocal && model.localAntigravityAccountID() == nil,
                       "Disabling the local Antigravity account does not transfer its activity"))
        return checks
    }
}
#endif
