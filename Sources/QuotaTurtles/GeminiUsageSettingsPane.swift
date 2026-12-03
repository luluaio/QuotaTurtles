#if canImport(AppKit)
import ApplicationServices
import QuotaTurtlesCore

/// The native Gemini settings window has a split view with an outline sidebar and a separate content pane.
enum GeminiUsageSettingsPane {
    static func find<Node>(
        in window: Node,
        title: String,
        role: (Node) -> String?,
        children: (Node) -> [Node],
        selectedRows: (Node) -> [Node],
        label: (Node) -> String?
    ) -> Node? {
        guard GeminiAppAccessibilityParser.isUsagePageTitle(title) else { return nil }

        let splitGroups = children(window).filter { role($0) == kAXGroupRole }
            .flatMap(children).filter { role($0) == kAXSplitGroupRole }
        guard splitGroups.count == 1, let split = splitGroups.first else { return nil }
        let scrollAreas = children(split).filter { role($0) == kAXGroupRole }
            .flatMap(children).filter { role($0) == kAXScrollAreaRole }
        guard scrollAreas.count == 2 else { return nil }

        // The settings sidebar is the first split pane. Read its single selected
        // row to verify navigation, then return only the second pane for parsing.
        let sidebar = children(scrollAreas[0]).filter { role($0) == kAXOutlineRole }
        guard sidebar.count == 1, let outline = sidebar.first else { return nil }
        let rows = selectedRows(outline)
        guard rows.count == 1, let row = rows.first, role(row) == kAXRowRole else { return nil }
        let labels = children(row).filter { role($0) == kAXCellRole }.flatMap(children)
        guard labels.contains(where: {
            let marker = role($0)
            return (marker == kAXUnknownRole || marker == kAXStaticTextRole || marker == kAXHeadingRole)
                && label($0).map(GeminiAppAccessibilityParser.isUsagePageTitle) == true
        }) else { return nil }
        return scrollAreas[1]
    }
}
#endif
