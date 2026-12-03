#if canImport(AppKit)
import ApplicationServices

/// Gemini's native Stop button is a direct child of the chat split pane.
enum GeminiChatActivity {
    enum ResponseState: String, Sendable {
        case unavailable, idle, responding
    }

    static func state<Node>(
        in window: Node,
        role: (Node) -> String?,
        children: (Node) -> [Node],
        identifier: (Node) -> String?,
        enabled: (Node) -> Bool
    ) -> ResponseState {
        guard role(window) == kAXWindowRole else { return .unavailable }
        let groups = children(window).filter { role($0) == kAXGroupRole }
        let splits = groups.flatMap(children).filter { role($0) == kAXSplitGroupRole }
        let panes = splits.flatMap(children).filter { role($0) == kAXGroupRole }
        var result = ResponseState.unavailable
        for pane in panes {
            for button in children(pane) where role(button) == kAXButtonRole {
                switch identifier(button) {
                case "stop_button":
                    if enabled(button) { return .responding }
                    result = .idle
                case "send_button", "tab_stop_model_selector":
                    result = .idle
                default:
                    break
                }
            }
        }
        return result
    }
}
#endif
