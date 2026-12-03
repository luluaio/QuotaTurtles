import XCTest
@testable import QuotaTurtlesCore

final class CodexTests: XCTestCase {
    func testEndpointIgnoresComments() {
        let toml = """
        # chatgpt_base_url = "https://evil.example"
        chatgpt_base_url = "https://chatgpt.com/backend-api" # keep
          # chatgpt_base_url = "https://also-evil.example"
        """
        XCTAssertEqual(CodexEndpoint.chatgptBaseURL(toml: toml), "https://chatgpt.com/backend-api")
        XCTAssertEqual(
            CodexEndpoint.usageURL(base: CodexEndpoint.chatgptBaseURL(toml: toml))?.absoluteString,
            "https://chatgpt.com/backend-api/wham/usage"
        )
        XCTAssertEqual(
            CodexEndpoint.usageURL(base: "https://example.com")?.absoluteString,
            "https://example.com/api/codex/usage"
        )
        let later = """
        chatgpt_base_url = "https://chatgpt.com/backend-api"
        chatgpt_base_url = "https://chatgpt.com/backend-api/custom"
        """
        XCTAssertEqual(CodexEndpoint.chatgptBaseURL(toml: later), "https://chatgpt.com/backend-api/custom")
    }

    func testUsageParsingAndNoTokenRefresh() async throws {
        let files = try tempFiles()
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let token = makeJWT([
            "email": "alice@example.com",
            "exp": 1_800_000_000,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": "acct-1",
                "chatgpt_plan_type": "pro",
            ],
        ])
        let auth: [String: Any] = [
            "tokens": [
                "access_token": token,
                "refresh_token": "do-not-use",
                "account_id": "acct-1",
            ],
            "last_refresh": "2026-01-01T00:00:00Z",
        ]
        try writeFile(files, ".codex/auth.json", jsonData(auth))
        try writeFile(files, ".codex_alt/auth.json", jsonData(auth))
        try writeFile(files, ".not-codex/auth.json", jsonData(auth))
        try writeFile(files, ".codex/config.toml", Data("chatgpt_base_url = \"https://chatgpt.com/backend-api\"\n".utf8))
        let before = try files.read(files.homeDirectory().appendingPathComponent(".codex/auth.json"))

        let transport = ScriptedTransport { request in
            XCTAssertEqual(request.url.absoluteString, "https://chatgpt.com/backend-api/wham/usage")
            XCTAssertEqual(request.headers["User-Agent"], "codex-cli")
            XCTAssertEqual(request.headers["ChatGPT-Account-Id"], "acct-1")
            XCTAssertTrue(request.headers["Authorization"]?.hasPrefix("Bearer ") == true)
            XCTAssertFalse(request.url.absoluteString.contains("oauth/token"))
            return httpJSON([
                "plan_type": "pro",
                "email": "alice@example.com",
                "rate_limit": [
                    "primary_window": [
                        "used_percent": 50,
                        "reset_at": 1_765_000_000,
                        "limit_window_seconds": 18_000,
                    ],
                    "secondary_window": [
                        "used_percent": 20,
                        "reset_at": 1_765_400_000,
                        "limit_window_seconds": 604_800,
                    ],
                ],
                "credits": [
                    "has_credits": true,
                    "unlimited": false,
                    "balance": 150,
                ],
                "additional_rate_limits": [
                    [
                        "name": "gpt-5.3-codex-spark",
                        "primary_window": [
                            "used_percent": 5,
                            "reset_at": 1_765_000_000,
                            "limit_window_seconds": 18_000,
                        ],
                    ],
                ],
            ])
        }
        let result = await CodexProvider().fetch(context(files: files, transport: transport, now: now))
        XCTAssertEqual(result.accounts.count, 2)
        let account = try XCTUnwrap(result.accounts.first { $0.origin.hasSuffix("/.codex") })
        XCTAssertEqual(account.accountLabel, "alice@example.com")
        XCTAssertEqual(account.plan, "pro")
        XCTAssertEqual(account.windows.map(\.name).sorted(), ["5小时", "gpt-5.3-codex-spark · 5小时", "每周"])
        let session = try XCTUnwrap(account.windows.first { $0.id == "primary" })
        XCTAssertEqual(session.remainingPercent, 50)
        XCTAssertEqual(account.creditsBalance, 150)
        XCTAssertFalse(account.accountLabel.contains(token))
        XCTAssertFalse(account.origin.contains(token))
        XCTAssertEqual(try files.read(files.homeDirectory().appendingPathComponent(".codex/auth.json")), before)
        XCTAssertFalse(transport.requests.contains { $0.url.absoluteString.contains("oauth") })
        let specs = TurtlePlanner.specs(accounts: [account], showAllWindows: false, now: now, staleAfter: 600)
        XCTAssertEqual(specs.count, 1)
        XCTAssertEqual(specs[0].windowName, "5小时")
        XCTAssertEqual(specs[0].remainingPercent, 50)
    }

    func testExpiredCodexDoesNotCallNetwork() async throws {
        let files = try tempFiles()
        let token = makeJWT(["email": "a@b.c", "exp": 1_600_000_000])
        try writeFile(files, ".codex/auth.json", jsonData(["tokens": ["access_token": token, "account_id": "a"]]))
        let transport = ScriptedTransport { _ in
            XCTFail("expired tokens must not be sent")
            return httpJSON([:])
        }
        let result = await CodexProvider().fetch(context(files: files, transport: transport, now: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertEqual(transport.requests.count, 0)
        XCTAssertTrue(result.accounts.first?.stale == true)
        XCTAssertTrue(result.accounts.first?.errorMessage?.contains("codex") == true)
    }
}

final class AntigravityAndGeminiTests: XCTestCase {
    func testSummaryGroupsBecomeFourWindows() throws {
        let data = jsonData([
            "response": [
                "groups": [
                    [
                        "displayName": "Gemini Models",
                        "buckets": [
                            ["bucketId": "gemini-weekly", "displayName": "Weekly Limit", "window": "weekly", "remainingFraction": 0.958, "resetTime": "2026-07-30T12:05:10Z"],
                            ["bucketId": "gemini-5h", "displayName": "Five Hour Limit", "window": "5h", "remainingFraction": 0.749, "resetTime": "2026-07-23T17:05:10Z"],
                        ],
                    ],
                    [
                        "displayName": "Claude and GPT models",
                        "buckets": [
                            ["bucketId": "3p-weekly", "displayName": "Weekly Limit", "window": "weekly", "remainingFraction": 1, "resetTime": "2026-07-30T16:18:48Z"],
                            ["bucketId": "3p-5h", "displayName": "Five Hour Limit", "window": "5h", "remainingFraction": 1, "resetTime": "2026-07-23T21:18:48Z"],
                        ],
                    ],
                ],
            ],
        ])
        let parsed = CloudCode.parseQuota(data, now: Date(timeIntervalSince1970: 1_784_000_000), grouping: .antigravityPools, trustUngroupedFractions: true)
        XCTAssertTrue(parsed.measured)
        XCTAssertEqual(parsed.windows.count, 4)
        XCTAssertTrue(parsed.windows.contains { $0.name == "Gemini · 每周" })
        XCTAssertTrue(parsed.windows.contains { $0.name == "Gemini · 5小时" })
        XCTAssertTrue(parsed.windows.contains { $0.name == "Claude/GPT · 每周" })
        XCTAssertTrue(parsed.windows.contains { $0.name == "Claude/GPT · 5小时" })
        let geminiWeekly = try XCTUnwrap(parsed.windows.first { $0.name == "Gemini · 每周" })
        XCTAssertEqual(geminiWeekly.remainingPercent ?? 0, 95.8, accuracy: 0.01)
    }

    func testAllFullModelsAreNotMeasured() {
        let data = jsonData([
            "models": [
                "gemini-2.5-pro": ["quotaInfo": ["remainingFraction": 1]],
                "gemini-2.5-flash": ["quotaInfo": ["remainingFraction": 1]],
            ],
        ])
        let parsed = CloudCode.parseQuota(data, now: Date(), grouping: .antigravityPools, trustUngroupedFractions: false)
        XCTAssertFalse(parsed.measured)
        let trusted = CloudCode.parseQuota(data, now: Date(), grouping: .geminiTiers, trustUngroupedFractions: true)
        XCTAssertTrue(trusted.measured)
        XCTAssertTrue(trusted.windows.contains { $0.name == "Pro" })
        XCTAssertTrue(trusted.windows.contains { $0.name == "Flash" })
    }

    func testMigrationSignal() {
        let data = jsonData([
            "ineligibleTiers": [
                ["reasonCode": "UNSUPPORTED_CLIENT", "reason": "migrate to Antigravity"],
            ],
        ])
        let profile = CloudCode.parseLoadCodeAssist(data)
        XCTAssertTrue(profile.consumerDeprecated)
        let paid = jsonData([
            "paidTier": ["name": "Standard"],
            "ineligibleTiers": [["reasonCode": "UNSUPPORTED_CLIENT"]],
        ])
        XCTAssertFalse(CloudCode.parseLoadCodeAssist(paid).consumerDeprecated)
    }

    func testUnifiedAntigravityTurtleAndActiveModelDetection() throws {
        let now = Date(timeIntervalSince1970: 1_784_000_000)
        let account1 = AccountQuota(
            id: "antigravity:alice@example.com",
            providerID: "antigravity",
            providerName: "Antigravity",
            accountLabel: "alice@example.com",
            windows: [
                QuotaWindow(id: "gemini-5h", name: "Gemini · 5小时", remainingPercent: 58, resetsAt: now.addingTimeInterval(3600), limitWindowSeconds: 18_000),
                QuotaWindow(id: "gemini-weekly", name: "Gemini · 每周", remainingPercent: 77, resetsAt: now.addingTimeInterval(100_000), limitWindowSeconds: 604_800),
                QuotaWindow(id: "claude-gpt-weekly", name: "Claude/GPT · 每周", remainingPercent: 0, resetsAt: now.addingTimeInterval(50_000), limitWindowSeconds: 604_800),
            ],
            updatedAt: now,
            source: "agy",
            origin: "local"
        )
        let active = AntigravityActiveModel(poolID: "gemini", rawModel: "gemini-4-neon-high", displayName: "Gemini 4 Neon", observedAt: now)
        let singleSpecs = TurtlePlanner.specs(
            accounts: [account1],
            showAllWindows: true,
            now: now,
            staleAfter: 1800,
            antigravityActiveModel: active,
            localAntigravityEmail: "alice@example.com"
        )
        XCTAssertEqual(singleSpecs.count, 1)
        XCTAssertEqual(singleSpecs[0].modelSlices.count, 2)
        XCTAssertFalse(singleSpecs[0].tucked)
        XCTAssertEqual(singleSpecs[0].remainingPercent, 58)
        XCTAssertEqual(singleSpecs[0].modelSlices.first(where: { $0.id == "gemini" })?.isActive, true)
        XCTAssertEqual(singleSpecs[0].modelSlices.first(where: { $0.id == "claude-gpt" })?.isActive, false)

        let account2 = AccountQuota(
            id: "antigravity:bob@example.com",
            providerID: "antigravity",
            providerName: "Antigravity",
            accountLabel: "bob@example.com",
            windows: [
                QuotaWindow(id: "gemini-5h", name: "Gemini · 5小时", remainingPercent: 90, resetsAt: now.addingTimeInterval(3600), limitWindowSeconds: 18_000),
            ],
            updatedAt: now,
            source: "oauth",
            origin: "bob@example.com"
        )
        let multiSpecs = TurtlePlanner.specs(
            accounts: [account1, account2],
            showAllWindows: false,
            now: now,
            staleAfter: 1800,
            antigravityActiveModel: active,
            localAntigravityEmail: "alice@example.com"
        )
        XCTAssertEqual(multiSpecs.count, 2)
        XCTAssertNotEqual(multiSpecs[0].shell, multiSpecs[1].shell)
        XCTAssertEqual(multiSpecs[1].modelSlices.first?.isActive, false)

        let detectedGemini = AntigravityActiveModelDetector.parseTranscriptTail("{\"type\":\"PLANNER_RESPONSE\",\"model\":\"gemini-4-neon-high\"}\n", modifiedAt: now)
        XCTAssertEqual(detectedGemini?.poolID, "gemini")
        XCTAssertEqual(detectedGemini?.displayName, "Gemini 4 Neon")
        let detectedClaude = AntigravityActiveModelDetector.parseTranscriptTail("{\"type\":\"PLANNER_RESPONSE\",\"model\":\"claude-opus-5-5-medium\"}\n", modifiedAt: now)
        XCTAssertEqual(detectedClaude?.poolID, "claude-gpt")
        XCTAssertEqual(detectedClaude?.displayName, "Claude Opus 5.5")
    }

    func testGrokBotLocalCacheAndSourcePriority() throws {
        let now = Date(timeIntervalSince1970: 1_784_000_000)
        let decoded = GrokBotLocalCache.decodeBase32("onqw4zbomnwgszlooqxhg3djmnss4yldmnxxk3tufztw633hnrss233bov2gqmrfg5bxk43fojptamkkkazdkrcgjnjuqocnhbfvenk2gzltsvrqkzmdqltxmvsww3dzfv2xgylhmuxggyldnbsq")
        XCTAssertEqual(decoded?.hasSuffix(".weekly-usage.cache"), true)

        let payload = """
        {"schemaVersion":3,"value":{"kind":"present","reading":{"usage":{"percentUsed":64.66,"nextResetMs":\(Int64(now.addingTimeInterval(3600).timeIntervalSince1970 * 1000)),"isSandTrial":false,"hasNonZeroIncludedLimit":true,"unifiedPlanName":"Premium"},"readAtMs":\(Int64(now.addingTimeInterval(-120).timeIntervalSince1970 * 1000))},"expiresAtMs":\(Int64(now.addingTimeInterval(3600).timeIntervalSince1970 * 1000))}}
        """.data(using: .utf8)!
        let parsed = try XCTUnwrap(GrokBotLocalCache.parseWeeklyUsageCache(payload, accountKey: "test.weekly-usage.cache", now: now, staleAfter: 21_600))
        XCTAssertFalse(parsed.stale)
        XCTAssertEqual(parsed.plan, "Premium")
        XCTAssertEqual(parsed.windows.first?.remainingPercent ?? 0, 35.34, accuracy: 0.05)

        let staleManual = AccountQuota(id: "manual:grok-bot:default", providerID: "grok-bot", providerName: "Grok Bot", accountLabel: "Premium", windows: [QuotaWindow(id: "weekly", name: "每周", remainingPercent: 35.9)], updatedAt: now.addingTimeInterval(-36_000), stale: true, errorMessage: "数据已过期。", source: "manual")
        let picked = GrokBotSources.pick([parsed, staleManual])
        XCTAssertEqual(picked.count, 1)
        XCTAssertEqual(picked.first?.source, "grok-bot-app")
        XCTAssertEqual(picked.first?.stale, false)
    }

    func testRemoteQuotaAndRefresh() async throws {
        let files = try tempFiles()
        let now = Date(timeIntervalSince1970: 1_784_000_000)
        let summary: [String: Any] = [
            "response": [
                "groups": [
                    [
                        "displayName": "Gemini Models",
                        "buckets": [
                            ["bucketId": "gemini-5h", "window": "5h", "remainingFraction": 0.5, "resetTime": "2026-07-23T17:05:10Z"],
                        ],
                    ],
                ],
            ],
        ]
        let transport = ScriptedTransport { request in
            let url = request.url.absoluteString
            if url.contains("oauth2.googleapis.com/token") {
                return httpJSON(["access_token": "new-access", "expires_in": 3600, "refresh_token": "new-refresh"])
            }
            if url.contains("loadCodeAssist") {
                return httpJSON(["cloudaicompanionProject": "proj-1", "paidTier": ["name": "AI Pro"]])
            }
            if url.contains("retrieveUserQuotaSummary") {
                return httpJSON(summary)
            }
            return httpJSON([:], status: 404)
        }
        let secret = AntigravityCredential(
            email: "bob@example.com",
            accessToken: "old-access",
            refreshToken: "old-refresh",
            expiresAt: now.addingTimeInterval(-10),
            clientID: "client-id",
            clientSecret: "client-secret"
        )
        let result = await AntigravityProvider().fetch(
            context(files: files, transport: transport, secrets: Secrets(antigravity: [secret]), now: now)
        )
        let account = try XCTUnwrap(result.accounts.first { $0.accountLabel == "bob@example.com" })
        XCTAssertEqual(account.plan, "AI Pro")
        XCTAssertFalse(account.stale)
        XCTAssertEqual(account.windows.first?.remainingPercent, 50)
        let updated = try XCTUnwrap(result.refreshedAntigravity.first)
        XCTAssertEqual(updated.accessToken, "new-access")
        XCTAssertEqual(updated.projectID, "proj-1")
        XCTAssertFalse(String(reflecting: result.refreshedAntigravity).contains("new-access"))
    }

    func testProcessListAndOAuthScan() {
        let ps = """
          42 /Applications/Antigravity.app/Contents/MacOS/language_server_macos_arm --app_data_dir antigravity --csrf_token csrf123 --extension_server_port 53111
          99 /opt/homebrew/bin/agy
        """
        let servers = parseProcessList(ps)
        XCTAssertEqual(servers.map(\.kind), ["app", "cli"])
        XCTAssertEqual(servers[0].csrf, "csrf123")
        XCTAssertEqual(servers[0].httpPort, 53111)
        let ports = parseLsofListenPorts("agy 99 user 12u IPv4 0x0 0t0 TCP 127.0.0.1:53112 (LISTEN)\n")
        XCTAssertEqual(ports, [53112])
        let id = "123456789012-abcdefghijklmnop.apps.googleusercontent.com"
        let secret = "GOCSPX-abcdefghijklmnopqrstuvwx"
        var blob = Data("noise".utf8)
        blob.append(Data(id.utf8))
        blob.append(Data(repeating: 0, count: 80))
        blob.append(Data(secret.utf8))
        let found = OAuthClientScanner.find(in: blob)
        XCTAssertEqual(found?.clientID, id)
        XCTAssertEqual(found?.clientSecret, secret)
        XCTAssertFalse(String(reflecting: found as Any).contains(secret))
        let url = GoogleOAuth.authorizationURL(clientID: id, redirect: "http://127.0.0.1:9/callback", state: "abc", challenge: "xyz")
        XCTAssertTrue(url?.absoluteString.contains("select_account") == true)
        XCTAssertTrue(url?.absoluteString.contains("code_challenge=xyz") == true)
        let form = String(data: GoogleOAuth.tokenForm(clientID: "id", clientSecret: "sec+ret", code: "code", redirect: "http://127.0.0.1/cb", verifier: "ver"), encoding: .utf8) ?? ""
        XCTAssertTrue(form.contains("grant_type=authorization_code"))
        XCTAssertTrue(form.contains("sec%2Bret"))
        XCTAssertFalse(form.contains("sec+ret"))
    }

    func testGeminiMigrationDoesNotRefresh() async throws {
        let files = try tempFiles()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let token = makeJWT(["email": "person@example.com", "exp": 1_900_000_000])
        try writeFile(files, ".gemini/oauth_creds.json", jsonData([
            "access_token": token,
            "refresh_token": "should-not-send",
            "id_token": makeJWT(["email": "person@example.com"]),
            "expiry_date": 1_900_000_000_000,
        ]))
        let transport = ScriptedTransport { request in
            XCTAssertFalse(request.url.absoluteString.contains("oauth2.googleapis.com/token"))
            if request.url.absoluteString.contains("loadCodeAssist") {
                return httpJSON(["ineligibleTiers": [["reasonCode": "UNSUPPORTED_CLIENT"]]])
            }
            return httpJSON([:])
        }
        let result = await GeminiProvider().fetch(context(files: files, transport: transport, now: now))
        XCTAssertTrue(result.accounts.first?.errorMessage?.contains("Antigravity") == true)
        XCTAssertEqual(transport.requests.count, 1)
    }

    func testMissingGeminiHint() async throws {
        let files = try tempFiles()
        let result = await GeminiProvider().fetch(context(files: files))
        XCTAssertTrue(result.error?.contains("Antigravity") == true)
    }
}

final class GrokXAIManualTests: XCTestCase {
    func testGrokCreditsAndExpiredSkip() async throws {
        let files = try tempFiles()
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let auth: [String: Any] = [
            "https://auth.x.ai::default": [
                "key": "grok-live-token",
                "refresh_token": "do-not-send",
                "expires_at": "2026-12-20T00:00:00Z",
                "email": "ada@example.com",
                "team_id": "team",
            ],
        ]
        try writeFile(files, ".grok/auth.json", jsonData(auth))
        let transport = ScriptedTransport { request in
            XCTAssertEqual(request.headers["x-xai-token-auth"], "xai-grok-cli")
            XCTAssertEqual(request.headers["Authorization"], "Bearer grok-live-token")
            if request.url.absoluteString.contains("/v1/settings") {
                return httpJSON(["subscription_tier_display": "SuperGrok"])
            }
            return httpJSON([
                "config": [
                    "creditUsagePercent": 12.5,
                    "currentPeriod": [
                        "start": "2026-12-01T00:00:00Z",
                        "end": "2026-12-08T00:00:00Z",
                    ],
                    "prepaidBalance": ["val": 1446],
                    "productUsage": [
                        ["product": "GrokBuild", "usagePercent": 1.0],
                    ],
                ],
            ])
        }
        let result = await GrokProvider().fetch(context(files: files, transport: transport, now: now))
        let account = try XCTUnwrap(result.accounts.first)
        XCTAssertEqual(account.accountLabel, "ada@example.com")
        XCTAssertEqual(account.plan, "SuperGrok")
        XCTAssertEqual(account.windows.first?.name, "每周")
        XCTAssertEqual(account.windows.first?.remainingPercent ?? 0, 87.5, accuracy: 0.01)
        XCTAssertEqual(account.creditsBalance ?? 0, 14.46, accuracy: 0.001)
        XCTAssertTrue(account.details.contains { $0.label == "GrokBuild" })
    }

    func testXAIInvertedCents() async throws {
        let files = try tempFiles()
        let secrets = Secrets(xai: [XAIAccount(label: "lab", teamID: "team-1", apiKey: "xai-key")])
        let transport = ScriptedTransport { request in
            if request.url.absoluteString.hasSuffix("/prepaid/balance") {
                return httpJSON(["total": ["val": "-2500"], "changes": []])
            }
            if request.url.absoluteString.hasSuffix("/invoice/preview") {
                return httpJSON(["coreInvoice": ["amountAfterVat": "1000"]])
            }
            return httpJSON([:], status: 404)
        }
        var config = AppConfig.default
        config.xaiFullScaleUSD = 20
        let result = await XAIProvider().fetch(context(files: files, transport: transport, config: config, secrets: secrets))
        let window = try XCTUnwrap(result.accounts.first?.windows.first)
        XCTAssertEqual(window.meter, .usd)
        XCTAssertEqual(window.credits ?? 0, 15, accuracy: 0.001)
        XCTAssertEqual(window.remainingPercent ?? 0, 75, accuracy: 0.001)
        XCTAssertEqual(XAIParser.balanceDollars(from: jsonData(["total": ["val": "-1000"]])), 10)
    }

    func testManualJSONAndTemplate() async throws {
        let files = try tempFiles()
        let created = try ManualJSON.installTemplateIfNeeded(files: files)
        XCTAssertTrue(files.exists(created))
        try files.write(Data("{\"provider\":\"changed\"}".utf8), to: created)
        _ = try ManualJSON.installTemplateIfNeeded(files: files)
        let kept = String(data: try files.read(created), encoding: .utf8)
        XCTAssertEqual(kept, "{\"provider\":\"changed\"}")

        let healthy = """
        {"provider":"Grok Bot","providerId":"grok-bot","account":"desk","windows":[{"name":"每周","remainingPercent":40,"resetsAt":"2026-12-08T00:00:00Z"}],"updatedAt":"2026-12-01T00:00:00Z"}
        """
        try writeFile(files, "Library/Application Support/QuotaTurtles/manual/bot.json", Data(healthy.utf8))
        try writeFile(files, "Library/Application Support/QuotaTurtles/manual/broken.json", Data("[]".utf8))
        let now = Date(timeIntervalSince1970: 1_796_000_000)
        let result = await ManualJSONProvider().fetch(context(files: files, now: now))
        XCTAssertTrue(result.accounts.contains { $0.providerName == "Grok Bot" && $0.windows.first?.remainingPercent == 40 && $0.stale == false })
        XCTAssertTrue(result.accounts.contains { $0.stale && ($0.errorMessage?.contains("无法解析") == true || $0.errorMessage?.contains("没有") == true) })
        let waiting = ManualJSON.account(from: Data(ManualJSON.grokBotTemplate.utf8), filename: "grok-bot.json", now: now, staleAfter: 3600)
        XCTAssertFalse(waiting.stale)
        XCTAssertEqual(waiting.origin, "unconfigured:grok-bot.json")
        XCTAssertEqual(waiting.providerID, "grok-bot")
    }

    func testCodexBarFallback() async throws {
        let files = try tempFiles()
        let bin = files.homeDirectory().appendingPathComponent(".local/bin/codexbar")
        try files.write(Data([0x00]), to: bin)
        try files.setPOSIXPermissions(bin, 0o755)
        let payload = """
        {"provider":"codex","account":"alice@example.com","usage":{"primary":{"usedPercent":28,"windowMinutes":300,"resetsAt":"2026-12-04T19:15:00Z"},"secondary":{"usedPercent":59,"windowMinutes":10080,"resetsAt":"2026-12-05T17:00:00Z"},"tertiary":null,"accountEmail":"alice@example.com","updatedAt":"2026-12-04T18:10:22Z"},"credits":{"remaining":112.4}}
        """
        let commands = ScriptedCommands { executable, arguments in
            XCTAssertTrue(executable.hasSuffix("codexbar"))
            XCTAssertEqual(arguments, ["usage", "--json", "--provider", "codex", "--all-accounts"])
            return CommandResult(exitCode: 0, stdout: Data(payload.utf8), stderr: Data(), timedOut: false)
        }
        var config = AppConfig.default
        config.useCodexBarFallback = true
        let service = QuotaService(providers: [CodexProvider()], fallback: CodexBarCLIProvider())
        let report = await service.refresh(context(files: files, commands: commands, config: config, now: Date(timeIntervalSince1970: 1_780_000_000)))
        let account = try XCTUnwrap(report.accounts.first { $0.source == "codexbar" })
        XCTAssertEqual(account.windows.first { $0.id == "primary" }?.remainingPercent, 72)
        XCTAssertEqual(account.windows.first { $0.id == "primary" }?.name, "5小时")
        XCTAssertEqual(account.creditsBalance, 112.4)

        config.useCodexBarFallback = false
        var calls = 0
        let quiet = ScriptedCommands { _, _ in
            calls += 1
            return CommandResult(exitCode: 0, stdout: Data(payload.utf8), stderr: Data(), timedOut: false)
        }
        _ = await service.refresh(context(files: files, commands: quiet, config: config))
        XCTAssertEqual(calls, 0)
    }
}

final class HTTPAndProcessTests: XCTestCase {
    func test429RetriesThenSucceeds() async throws {
        final class Counter { var value = 0 }
        let counter = Counter()
        let transport = ScriptedTransport { _ in
            counter.value += 1
            if counter.value < 3 {
                return HTTPResponse(statusCode: 429, headers: ["Retry-After": "9"], body: Data())
            }
            return HTTPResponse(statusCode: 200, headers: [:], body: Data("ok".utf8))
        }
        let response = try await performHTTP(
            HTTPRequest(url: URL(string: "https://example.com")!),
            transport: transport,
            sleeper: ImmediateSleeper(),
            maxAttempts: 4
        )
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertEqual(transport.requests.count, 3)
        XCTAssertEqual(transport.requests[0].headers["Retry-After"] == nil ? HTTPResponse(statusCode: 429, headers: ["Retry-After": "9"], body: Data()).retryAfterSeconds : nil, 9)
    }

    func testEchoAndTimeout() async {
        let runner = ProcessCommandRunner()
        let echo = await runner.run(executable: "/bin/echo", arguments: ["hello"], environment: [:], timeout: 5, workingDirectory: nil)
        XCTAssertEqual(echo.exitCode, 0)
        XCTAssertEqual(echo.stdoutText.trimmingCharacters(in: .whitespacesAndNewlines), "hello")
        let sleep = await runner.run(executable: "/bin/sleep", arguments: ["5"], environment: [:], timeout: 0.3, workingDirectory: nil)
        XCTAssertTrue(sleep.timedOut)
    }
}
