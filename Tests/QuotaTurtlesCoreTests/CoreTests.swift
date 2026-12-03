import XCTest
@testable import QuotaTurtlesCore

final class QuotaMathTests: XCTestCase {
    func testHealthBoundaries() {
        XCTAssertEqual(HealthBand.band(remainingPercent: 50.01), .green)
        XCTAssertEqual(HealthBand.band(remainingPercent: 50), .yellow)
        XCTAssertEqual(HealthBand.band(remainingPercent: 20), .yellow)
        XCTAssertEqual(HealthBand.band(remainingPercent: 19.9), .red)
        XCTAssertEqual(HealthBand.band(remainingPercent: nil), .unknown)
    }

    func testSpeedScalesAndStops() {
        let full = crawlSpeed(remainingPercent: 100, stale: false, basePointsPerSecond: 100)
        let half = crawlSpeed(remainingPercent: 50, stale: false, basePointsPerSecond: 100)
        XCTAssertEqual(full, 100, accuracy: 0.001)
        XCTAssertGreaterThan(full, half)
        XCTAssertEqual(crawlSpeed(remainingPercent: 0, stale: false), 0)
        XCTAssertGreaterThan(crawlSpeed(remainingPercent: 40, stale: true), 0)
        XCTAssertGreaterThan(crawlSpeed(remainingPercent: nil, stale: false), 0)
    }

    func testQuotaRecovered() {
        XCTAssertTrue(quotaRecovered(previous: 0, current: 100))
        XCTAssertTrue(quotaRecovered(previous: 10, current: 40))
        XCTAssertFalse(quotaRecovered(previous: 40, current: 50))
        XCTAssertFalse(quotaRecovered(previous: nil, current: 100))
        XCTAssertFalse(quotaRecovered(previous: 80, current: 70))
    }

    func testTightestWindowPrefersLowerRemainingThenShorter() {
        let weekly = QuotaWindow(id: "w", name: "每周", remainingPercent: 40, limitWindowSeconds: 604_800)
        let session = QuotaWindow(id: "s", name: "5小时", remainingPercent: 40, limitWindowSeconds: 18_000)
        let tight = QuotaWindow(id: "t", name: "5小时", remainingPercent: 10, limitWindowSeconds: 18_000)
        XCTAssertEqual(tightestWindow([weekly, session, tight])?.id, "t")
        XCTAssertEqual(tightestWindow([weekly, session])?.id, "s")
    }

    func testBounceStaysInside() {
        var body = TurtleBody(id: "a", position: Vec2(x: 80, y: 50), heading: 0, phase: 0)
        let bounds = ScreenRect(x: 0, y: 0, width: 100, height: 100)
        let padding = EdgePadding(left: 10, right: 10, top: 10, bottom: 10)
        for _ in 0..<40 {
            let stepped = TurtleSim.step(bodies: [body], speeds: ["a": 100], bounds: bounds, padding: padding, dt: 0.1, minSeparation: 0)
            body = stepped[0]
            XCTAssertGreaterThanOrEqual(body.position.x, 10)
            XCTAssertLessThanOrEqual(body.position.x, 90)
            XCTAssertGreaterThanOrEqual(body.position.y, 10)
            XCTAssertLessThanOrEqual(body.position.y, 90)
        }
        XCTAssertLessThan(cos(body.heading), 0)
    }

    func testSeparationPushesApart() {
        let left = TurtleBody(id: "a", position: Vec2(x: 50, y: 50), heading: 0, phase: 0)
        let right = TurtleBody(id: "b", position: Vec2(x: 60, y: 50), heading: 0, phase: 0)
        let bounds = ScreenRect(x: 0, y: 0, width: 400, height: 400)
        let padding = EdgePadding(left: 0, right: 0, top: 0, bottom: 0)
        let stepped = TurtleSim.step(
            bodies: [left, right],
            speeds: ["a": 0, "b": 0],
            bounds: bounds,
            padding: padding,
            dt: 0.1,
            minSeparation: 40
        )
        let distance = hypot(stepped[0].position.x - stepped[1].position.x, stepped[0].position.y - stepped[1].position.y)
        XCTAssertGreaterThanOrEqual(distance, 39)
    }

    func testSpawnIsInsideAndDeterministic() {
        let bounds = ScreenRect(x: 10, y: 20, width: 800, height: 500)
        let padding = EdgePadding(left: 30, right: 30, top: 80, bottom: 30)
        let ids = (0..<12).map { "turtle-\($0)" }
        let first = TurtleSim.reconcile(existing: [], ids: ids, bounds: bounds, padding: padding)
        let second = TurtleSim.reconcile(existing: [], ids: ids, bounds: bounds, padding: padding)
        XCTAssertEqual(first, second)
        XCTAssertGreaterThan(Set(first.map { $0.position.x }).count, 1)
        for body in first {
            XCTAssertGreaterThanOrEqual(body.position.x, 40)
            XCTAssertLessThanOrEqual(body.position.x, 780)
        }
        let kept = TurtleSim.reconcile(existing: first, ids: [ids[0]], bounds: bounds, padding: padding)
        XCTAssertEqual(kept[0].position.x, first[0].position.x)
    }

    func testDeltaTimeIsCapped() {
        let body = TurtleBody(id: "a", position: Vec2(x: 100, y: 100), heading: 0, phase: 0)
        let bounds = ScreenRect(x: 0, y: 0, width: 10_000, height: 400)
        let padding = EdgePadding(left: 0, right: 0, top: 0, bottom: 0)
        let stepped = TurtleSim.step(bodies: [body], speeds: ["a": 100], bounds: bounds, padding: padding, dt: 10, minSeparation: 0)
        XCTAssertLessThanOrEqual(stepped[0].position.x - 100, 100 * TurtleSim.maxDeltaTime + 0.001)
    }

    func testShellColorsAreDistinct() {
        let colors = ShellPalette.all
        for i in 0..<colors.count {
            for j in (i + 1)..<colors.count {
                let a = colors[i]
                let b = colors[j]
                let distance = sqrt(pow(a.red - b.red, 2) + pow(a.green - b.green, 2) + pow(a.blue - b.blue, 2))
                XCTAssertGreaterThan(distance, 0.25)
            }
        }
        XCTAssertEqual(ShellPalette.color(providerID: "grok-bot", providerName: "Grok Bot").red, ShellPalette.grokBot.red)
        XCTAssertEqual(ShellPalette.color(providerID: "custom", providerName: "笔记").green, ShellPalette.generic.green)
    }

    func testPlannerDefaultIsTightestAndAllWindows() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let account = AccountQuota(
            id: "codex:alice",
            providerID: "codex",
            providerName: "Codex",
            accountLabel: "alice@example.com",
            windows: [
                QuotaWindow(id: "primary", name: "5小时", remainingPercent: 50, limitWindowSeconds: 18_000),
                QuotaWindow(id: "secondary", name: "每周", remainingPercent: 80, limitWindowSeconds: 604_800),
            ],
            updatedAt: now,
            source: "oauth"
        )
        let one = TurtlePlanner.specs(accounts: [account], showAllWindows: false, now: now, staleAfter: 600)
        XCTAssertEqual(one.count, 1)
        XCTAssertEqual(one[0].title, "Codex · alice")
        XCTAssertEqual(one[0].windowName, "5小时")
        XCTAssertEqual(one[0].remainingPercent, 50)
        XCTAssertFalse(one[0].tucked)
        let all = TurtlePlanner.specs(accounts: [account], showAllWindows: true, now: now, staleAfter: 600)
        XCTAssertEqual(all.count, 2)
        var exhausted = account
        exhausted.windows = [QuotaWindow(id: "primary", name: "5小时", remainingPercent: 0)]
        let sleeping = TurtlePlanner.specs(accounts: [exhausted], showAllWindows: false, now: now, staleAfter: 600)
        XCTAssertTrue(sleeping[0].tucked)
        var stale = account
        stale.stale = true
        stale.errorMessage = "过期"
        let grey = TurtlePlanner.specs(accounts: [stale], showAllWindows: false, now: now, staleAfter: 600)
        XCTAssertTrue(grey[0].stale)
        XCTAssertFalse(grey[0].tucked)
    }

    func testRetryBackoff() {
        XCTAssertEqual(RetryPolicy.delay(attempt: 0, retryAfter: nil), 1)
        XCTAssertEqual(RetryPolicy.delay(attempt: 1, retryAfter: nil), 2)
        XCTAssertEqual(RetryPolicy.delay(attempt: 2, retryAfter: nil), 4)
        XCTAssertEqual(RetryPolicy.delay(attempt: 10, retryAfter: nil), 30)
        XCTAssertEqual(RetryPolicy.delay(attempt: 0, retryAfter: 7), 7)
        XCTAssertEqual(RetryPolicy.delay(attempt: 0, retryAfter: 120), 60)
    }
}

final class FormatAndRedactionTests: XCTestCase {
    func testCountdownAndAge() {
        let now = Date(timeIntervalSince1970: 1_764_547_200)
        let zone = TimeZone(secondsFromGMT: 0)!
        XCTAssertEqual(ChineseFormat.countdown(until: now.addingTimeInterval(-5), now: now), "即将重生")
        XCTAssertEqual(ChineseFormat.countdown(until: now.addingTimeInterval(30), now: now), "不到 1 分钟后重生")
        XCTAssertEqual(ChineseFormat.countdown(until: now.addingTimeInterval(3 * 3600 + 10 * 60), now: now), "3 小时 10 分后重生")
        XCTAssertEqual(ChineseFormat.countdown(until: now.addingTimeInterval(2 * 86_400), now: now), "2 天后重生")
        XCTAssertEqual(ChineseFormat.clock(now, timeZone: zone), "12月1日 00:00")
        XCTAssertEqual(ChineseFormat.age(since: now.addingTimeInterval(-10), now: now), "刚刚")
        XCTAssertEqual(ChineseFormat.age(since: now.addingTimeInterval(-120), now: now), "2 分钟前")
        XCTAssertEqual(ChineseFormat.shortAccount("alice@example.com"), "alice")
        XCTAssertEqual(ChineseFormat.percent(50.4), "50%")
        XCTAssertEqual(ChineseFormat.usd(10), "$10.00")
    }

    func testRedactionHidesTokens() {
        let jwt = makeJWT(["email": "a@b.c", "exp": 1_800_000_000])
        let text = "Authorization: Bearer \(jwt) refresh_token=\(jwt)&client_secret=GOCSPX-abcdefghijklmnopqrstuv"
        let scrubbed = Redaction.scrub(text)
        XCTAssertFalse(scrubbed.contains("GOCSPX-abcdefghijklmnopqrstuv"))
        XCTAssertFalse(scrubbed.contains(jwt))
        XCTAssertTrue(scrubbed.contains("[redacted]") || scrubbed.contains("[jwt]") || scrubbed.contains("[oauth-secret]"))
        let request = HTTPRequest(
            url: URL(string: "https://example.com")!,
            headers: ["Authorization": "Bearer secret-token", "Accept": "application/json"]
        )
        XCTAssertFalse(request.description.contains("secret-token"))
        XCTAssertTrue(request.description.contains("application/json"))
    }

    func testSecretsDoNotDescribeTokens() {
        let secrets = Secrets(
            antigravity: [
                AntigravityCredential(
                    email: "bob@example.com",
                    accessToken: "access-secret-value",
                    refreshToken: "refresh-secret-value",
                    clientID: "client",
                    clientSecret: "GOCSPX-supersecretvalue"
                ),
            ],
            antigravityClientSecret: "GOCSPX-supersecretvalue",
            grokBearers: [GrokBearer(label: "me", token: "grok-token-value")],
            xai: [XAIAccount(label: "team", teamID: "team-1", apiKey: "xai-management-key")]
        )
        for rendered in [String(describing: secrets), String(reflecting: secrets)] {
            XCTAssertFalse(rendered.contains("access-secret-value"))
            XCTAssertFalse(rendered.contains("refresh-secret-value"))
            XCTAssertFalse(rendered.contains("GOCSPX-supersecretvalue"))
            XCTAssertFalse(rendered.contains("grok-token-value"))
            XCTAssertFalse(rendered.contains("xai-management-key"))
            XCTAssertTrue(rendered.contains("bob@example.com"))
        }
    }

    func testProxyParseAndBypass() {
        let proxy = ProxyConfig.parse("http://127.0.0.1:7897")
        XCTAssertEqual(proxy?.host, "127.0.0.1")
        XCTAssertEqual(proxy?.port, 7897)
        XCTAssertEqual(proxy?.kind, .http)
        let dict = proxy?.sessionDictionary ?? [:]
        XCTAssertEqual(dict["HTTPSProxy"] as? String, "127.0.0.1")
        XCTAssertEqual(dict["HTTPSPort"] as? Int, 7897)
        XCTAssertNil(ProxyConfig.parse(""))
        XCTAssertNil(ProxyConfig.parse("not a proxy"))
        XCTAssertEqual(ProxyConfig.parse("socks5://127.0.0.1:7891")?.kind, .socks5)
        XCTAssertTrue(ProxyConfig.bypassesProxy(host: "127.0.0.1"))
        XCTAssertFalse(ProxyConfig.bypassesProxy(host: "chatgpt.com"))
        XCTAssertEqual(proxyEnvironment(from: "http://127.0.0.1:7897")["HTTPS_PROXY"], "http://127.0.0.1:7897")
    }

    func testJSONNumbersIgnoreBooleans() {
        let data = Data(#"{"n":50,"flag":true,"s":"12.5"}"#.utf8)
        let object = try! JSONSerialization.jsonObject(with: data) as! [String: Any]
        XCTAssertEqual(JSONValue.double(object["n"]), 50)
        XCTAssertNil(JSONValue.double(object["flag"]))
        XCTAssertEqual(JSONValue.double(object["s"]), 12.5)
        XCTAssertEqual(JSONValue.bool(object["flag"]), true)
    }

    func testWallpaperSafety() {
        XCTAssertTrue(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Movies/aerial.mov"), isDirectory: false, imageFrameCount: nil))
        XCTAssertTrue(WallpaperSafety.isDynamicOrProtected(url: nil, isDirectory: false, imageFrameCount: nil))
        XCTAssertTrue(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/Wallpapers"), isDirectory: true, imageFrameCount: nil))
        XCTAssertTrue(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/solar.heic"), isDirectory: false, imageFrameCount: 16))
        XCTAssertTrue(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/System/Library/Desktop Pictures/Sequoia.heic"), isDirectory: false, imageFrameCount: 1))
        XCTAssertTrue(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Library/Application Support/com.apple.idleassetsd/asset.jpg"), isDirectory: false, imageFrameCount: 1))
        XCTAssertFalse(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/static.jpg"), isDirectory: false, imageFrameCount: 1))
        XCTAssertFalse(WallpaperSafety.isDynamicOrProtected(url: URL(fileURLWithPath: "/Users/alice/Pictures/single.heic"), isDirectory: false, imageFrameCount: 1))
    }
}

final class ConfigStoreTests: XCTestCase {
    func testRoundTripAndPermissions() throws {
        let files = try tempFiles()
        let store = ConfigStore(files: files)
        var config = AppConfig.default
        config.proxyURL = "http://127.0.0.1:7897"
        config.refreshIntervalSeconds = 5
        config.codexExtraHomes = ["~/.codex_alt"]
        try store.saveConfig(config)
        let loaded = store.loadConfig().value
        XCTAssertEqual(loaded.refreshIntervalSeconds, 15)
        XCTAssertEqual(loaded.proxyURL, "http://127.0.0.1:7897")
        XCTAssertEqual(loaded.codexExtraHomes, ["~/.codex_alt"])
        let mode = files.posixPermissions(AppPaths.configFile(home: files.homeDirectory())) ?? 0
        XCTAssertEqual(mode & 0o777, 0o600)

        var secrets = Secrets.empty
        secrets.xai = [XAIAccount(label: "t", teamID: "team", apiKey: "xai-management-key")]
        try store.saveSecrets(secrets)
        let secretMode = files.posixPermissions(AppPaths.secretsFile(home: files.homeDirectory())) ?? 0
        XCTAssertEqual(secretMode & 0o777, 0o600)
        XCTAssertEqual(store.loadSecrets().value.xai.first?.teamID, "team")
        let raw = String(data: try files.read(AppPaths.configFile(home: files.homeDirectory())), encoding: .utf8) ?? ""
        XCTAssertFalse(raw.contains("xai-management-key"))
    }

    func testCorruptConfigIsBackedUp() throws {
        let files = try tempFiles()
        let store = ConfigStore(files: files)
        let url = AppPaths.configFile(home: files.homeDirectory())
        try files.write(Data("not-json".utf8), to: url)
        let outcome = store.loadConfig()
        XCTAssertEqual(outcome.value.refreshIntervalSeconds, 60)
        XCTAssertNotNil(outcome.warning)
        XCTAssertTrue(files.exists(url.appendingPathExtension("bad")))
    }
}
