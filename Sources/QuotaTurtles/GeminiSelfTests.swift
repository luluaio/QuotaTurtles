#if canImport(AppKit)
import Foundation
import QuotaTurtlesCore

enum GeminiSelfTests {
    private struct LayoutNode {
        var role: String
        var label: String? = nil
        var identifier: String? = nil
        var enabled = true
        var children: [LayoutNode] = []
        var selection: [LayoutNode] = []
    }

    static func run(check: (Bool, String) -> Void) {
        let marker = LayoutNode(role: "AXUnknown", label: "用量限额")
        let usageRow = LayoutNode(role: "AXRow", children: [LayoutNode(role: "AXCell", children: [marker])])
        let otherRow = LayoutNode(role: "AXRow", children: [
            LayoutNode(role: "AXCell", children: [LayoutNode(role: "AXUnknown", label: "常规")]),
        ])
        let content = LayoutNode(role: "AXScrollArea", label: "content")
        func settings(selection: [LayoutNode]) -> LayoutNode {
            let outline = LayoutNode(role: "AXOutline", children: [usageRow, otherRow], selection: selection)
            return LayoutNode(role: "AXWindow", children: [
                LayoutNode(role: "AXGroup", children: [
                    LayoutNode(role: "AXSplitGroup", children: [
                        LayoutNode(role: "AXGroup", children: [LayoutNode(role: "AXScrollArea", children: [outline])]),
                        LayoutNode(role: "AXSplitter"),
                        LayoutNode(role: "AXGroup", children: [content]),
                    ]),
                ]),
            ])
        }
        func recognizedContent(_ window: LayoutNode) -> String? {
            GeminiUsageSettingsPane.find(in: window, title: "用量限额", role: { $0.role },
                                         children: { $0.children }, selectedRows: { $0.selection },
                                         label: { $0.label })?.label
        }
        check(recognizedContent(settings(selection: [usageRow])) == "content",
              "Gemini finds the content pane of its native settings window")
        check(recognizedContent(settings(selection: [otherRow])) == nil,
              "Gemini ignores a settings window with an unselected Usage Limits sidebar item")
        let transcript = LayoutNode(role: "AXWindow", children: [
            LayoutNode(role: "AXGroup", children: [
                LayoutNode(role: "AXSplitGroup", children: [
                    LayoutNode(role: "AXGroup", children: [LayoutNode(role: "AXScrollArea", children: [marker])]),
                    LayoutNode(role: "AXGroup", children: [content]),
                ]),
            ]),
        ])
        check(recognizedContent(transcript) == nil,
              "Gemini ignores a same-titled chat with Usage Limits text and a split view")

        func chatWindow(_ controls: [LayoutNode]) -> LayoutNode {
            LayoutNode(role: "AXWindow", children: [
                LayoutNode(role: "AXGroup", children: [
                    LayoutNode(role: "AXSplitGroup", children: [
                        LayoutNode(role: "AXGroup", children: controls),
                    ]),
                ]),
            ])
        }
        func responseState(_ window: LayoutNode) -> GeminiChatActivity.ResponseState {
            GeminiChatActivity.state(in: window, role: { $0.role }, children: { $0.children },
                                     identifier: { $0.identifier }, enabled: { $0.enabled })
        }
        let stop = LayoutNode(role: "AXButton", identifier: "stop_button")
        let send = LayoutNode(role: "AXButton", identifier: "send_button")
        let modelSelector = LayoutNode(role: "AXButton", identifier: "tab_stop_model_selector")
        check(responseState(chatWindow([modelSelector, stop])) == .responding
              && responseState(chatWindow([send])) == .idle
              && responseState(chatWindow([modelSelector])) == .idle
              && responseState(chatWindow([])) == .unavailable,
              "Gemini distinguishes native generation, a ready composer and missing controls")
        check(responseState(chatWindow([
            LayoutNode(role: "AXButton", identifier: "tab_stop_model_selector_other"),
            LayoutNode(role: "AXScrollArea", children: [stop]),
            LayoutNode(role: "AXStaticText", label: "停止回答", identifier: "stop_button"),
        ])) == .unavailable
              && responseState(chatWindow([LayoutNode(role: "AXButton", identifier: "stop_button", enabled: false)])) == .idle,
              "Gemini ignores transcript, static text, disabled controls and similarly named buttons")

        let now = Date(timeIntervalSince1970: 1_000_000)
        func label(_ text: String) -> AXTextNode {
            AXTextNode(role: "AXStaticText", text: text)
        }

        let weekly = GeminiAppAccessibilityParser.parse(nodes: [
            label("用量限额"),
            label("当前用量"),
            label("已使用 28%"),
            label("每周"),
            label("已使用 45%"),
            label("2小时15分后重置"),
        ], now: now)
        check(
            weekly?.windows.map(\.id) == ["session", "weekly"]
                && weekly?.windows.map(\.remainingPercent) == [72, 55]
                && weekly?.windows.last?.resetsAt == now.addingTimeInterval(8_100),
            "Gemini parses the standalone 每周 label and assigns its own quota and reset"
        )

        var localCalendar = Calendar(identifier: .gregorian)
        localCalendar.timeZone = TimeZone(secondsFromGMT: 8 * 3_600)!
        func observedDate(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int) -> Date {
            localCalendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
        }
        let pageReadAt = observedDate(2026, 12, 2, 13, 6)
        let realPage = GeminiAppAccessibilityParser.parse(nodes: [
            label("用量限额"), label("当前用量"), label("已使用 0%"), label("重置时间：17:29"),
            label("每周限额"), label("已使用 0%"), label("重置时间：12月 316:29"),
        ], now: pageReadAt, timeZone: localCalendar.timeZone)
        check(
            realPage?.windows.map(\.remainingPercent) == [100, 100]
                && realPage?.windows.map(\.resetsAt) == [observedDate(2026, 12, 2, 17, 29), observedDate(2026, 12, 3, 16, 29)],
            "Gemini reads both quotas and the different calendar days shown on the live Usage Limits page"
        )
        check(
            GeminiAppAccessibilityParser.parseResetDate(
                text: "重置时间：1月 216:29", now: observedDate(2026, 12, 30, 13, 6), timeZone: localCalendar.timeZone
            ) == observedDate(2027, 1, 2, 16, 29),
            "Gemini resolves compact month and day across New Year"
        )
        check(
            GeminiAppAccessibilityParser.parseResetDate(
                text: "重置时间：12月 399:29", now: pageReadAt, timeZone: localCalendar.timeZone
            ) == nil,
            "Gemini rejects a malformed calendar label instead of deriving a clock time from its suffix"
        )

        let legacyJSON = """
        {
          "accountLabel": "Gemini App",
          "details": [{"label": "AI 点数", "value": "1200"}],
          "windows": [],
          "updatedAt": "1970-01-12T13:46:40Z"
        }
        """
        check(
            GeminiAppSnapshot.decodeJSON(Data(legacyJSON.utf8)) == nil,
            "Gemini ignores old cache entries created before page validation"
        )

        let unsupportedJSON = #"{"version":0,"snapshot":\#(legacyJSON)}"#
        check(
            GeminiAppSnapshot.decodeJSON(Data(unsupportedJSON.utf8)) == nil,
            "Gemini ignores cache format versions it cannot verify"
        )

        check(
            GeminiAppSnapshot.decodeJSON(Data(#"{"version":1,"snapshot":\#(legacyJSON)}"#.utf8)) == nil,
            "Gemini invalidates snapshots from the earlier weekly date parser"
        )

        let restored = weekly.flatMap(GeminiAppSnapshot.encodeJSON).flatMap(GeminiAppSnapshot.decodeJSON)
        check(restored != nil && restored == weekly, "Gemini restores the verified weekly snapshot from its current cache")

        let shortChineseChat = GeminiAppAccessibilityParser.parse(nodes: [
            label("用量限额在哪里？"),
            label("当前用量"),
            label("已使用 40%"),
        ], now: now)
        check(shortChineseChat == nil, "Gemini rejects short Chinese chat that mentions the page title")

        let shortEnglishChat = GeminiAppAccessibilityParser.parse(nodes: [
            label("How do I open Usage Limits?"),
            label("AI credits: 1,200"),
            label("Updated 2 min ago"),
        ], now: now)
        check(shortEnglishChat == nil, "Gemini rejects short English chat that mentions the page title and AI credits")

        let chatWithMenuLink = GeminiAppAccessibilityParser.parse(nodes: [
            AXTextNode(role: "AXButton", text: "Usage Limits"),
            label("Current usage"),
            label("20% used"),
            label("Weekly"),
            label("95% used"),
        ], now: now)
        check(chatWithMenuLink == nil, "Gemini rejects a navigation button and usage examples in chat")

        let chatWithUsageWindowTitle = GeminiAppAccessibilityParser.parse(nodes: [
            AXTextNode(role: "AXWindow", text: "Usage limits"),
            label("Current usage"),
            label("25% used"),
            label("Weekly"),
            label("35% used"),
        ], now: now)
        check(chatWithUsageWindowTitle == nil, "Gemini rejects a chat window titled Usage limits")

        let proseMetric = GeminiAppAccessibilityParser.parse(nodes: [
            label("Usage limits"),
            label("Weekly"),
            label("Suppose 25% used as an example."),
        ], now: now)
        check(proseMetric == nil, "Gemini rejects a percentage embedded in prose")
    }
}
#endif
