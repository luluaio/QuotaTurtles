import AppKit
import QuotaTurtlesCore

/// Applies `L10n.render` to whole menus (titles, attributed titles, submenus) right before they show.
@MainActor
enum MenuL10n {
    static func localize(_ menu: NSMenu) {
        guard L10n.isEnglish else { return }
        menu.title = L10n.render(menu.title)
        for item in menu.items {
            if item.isSeparatorItem { continue }
            if let attributed = item.attributedTitle, attributed.length > 0 {
                item.attributedTitle = localize(attributed)
            } else {
                item.title = L10n.render(item.title)
            }
            if let tip = item.toolTip { item.toolTip = L10n.render(tip) }
            if let sub = item.submenu { localize(sub) }
        }
    }

    /// Translates run by run so colours / fonts of each run are kept.
    static func localize(_ text: NSAttributedString) -> NSAttributedString {
        guard L10n.isEnglish else { return text }
        let out = NSMutableAttributedString()
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { attrs, range, _ in
            let piece = (text.string as NSString).substring(with: range)
            out.append(NSAttributedString(string: L10n.render(piece), attributes: attrs))
        }
        return out
    }

    /// 「语言 / Language」 submenu: follow system / 中文 / English. Titles are bilingual on purpose.
    static func languageItem(model: AppModel) -> NSMenuItem {
        let root = NSMenuItem(title: "语言 / Language", action: nil, keyEquivalent: "")
        let sub = NSMenu(title: "语言 / Language")
        sub.autoenablesItems = false
        let current = UILanguage(rawValue: model.config.uiLanguage) ?? .system
        let options: [(UILanguage, String)] = [
            (.system, L10n.systemIsChinese ? "跟随系统 / System（中文）" : "跟随系统 / System (English)"),
            (.zh, "中文"),
            (.en, "English"),
        ]
        for (lang, title) in options {
            let item = ClosureMenuItem(title: title) { [weak model] in model?.setLanguage(lang) }
            item.state = lang == current ? .on : .off
            sub.addItem(item)
        }
        root.submenu = sub
        return root
    }
}
