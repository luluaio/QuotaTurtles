import AppKit
import Carbon.HIToolbox

/// Global hotkey via Carbon `RegisterEventHotKey` (public, sandbox-safe, needs no Accessibility
/// permission and never synthesises input). Used for one-click hide / show of all turtles.
@MainActor
final class GlobalHotKey {
    static let shared = GlobalHotKey()
    static let defaultSpec = "ctrl+opt+cmd+t"

    private var ref: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private(set) var registeredSpec = ""
    var action: (() -> Void)?

    /// "ctrl+opt+cmd+t" → (keyCode, modifiers). Empty string disables the hotkey.
    static func parse(_ spec: String) -> (UInt32, UInt32)? {
        let parts = spec.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
        guard let key = parts.last, !key.isEmpty else { return nil }
        var mods: UInt32 = 0
        for p in parts.dropLast() {
            switch p {
            case "ctrl", "control", "⌃": mods |= UInt32(controlKey)
            case "opt", "option", "alt", "⌥": mods |= UInt32(optionKey)
            case "cmd", "command", "⌘": mods |= UInt32(cmdKey)
            case "shift", "⇧": mods |= UInt32(shiftKey)
            default: return nil
            }
        }
        guard mods != 0, let code = keyCodes[key] else { return nil }
        return (code, mods)
    }

    /// Pretty form for menus, e.g. ⌃⌥⌘T.
    static func display(_ spec: String) -> String {
        let parts = spec.lowercased().split(separator: "+").map { String($0) }
        guard let key = parts.last else { return "" }
        var s = ""
        if parts.contains(where: { ["ctrl", "control"].contains($0) }) { s += "⌃" }
        if parts.contains(where: { ["opt", "option", "alt"].contains($0) }) { s += "⌥" }
        if parts.contains("shift") { s += "⇧" }
        if parts.contains(where: { ["cmd", "command"].contains($0) }) { s += "⌘" }
        return s + key.uppercased()
    }

    @discardableResult
    func register(_ spec: String) -> Bool {
        if spec == registeredSpec, ref != nil || spec.isEmpty { return true }
        unregister()
        registeredSpec = spec
        guard let (code, mods) = Self.parse(spec) else { return spec.isEmpty }
        installHandlerIfNeeded()
        let id = EventHotKeyID(signature: OSType(0x5154_4B59), id: 1) // 'QTKY'
        var newRef: EventHotKeyRef?
        let status = RegisterEventHotKey(code, mods, id, GetApplicationEventTarget(), 0, &newRef)
        guard status == noErr, let newRef else { return false }
        ref = newRef
        return true
    }

    func unregister() {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
    }

    private func installHandlerIfNeeded() {
        guard handlerRef == nil else { return }
        var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, _, _ -> OSStatus in
            DispatchQueue.main.async { MainActor.assumeIsolated { GlobalHotKey.shared.action?() } }
            return noErr
        }, 1, &type, nil, &handlerRef)
    }

    private static let keyCodes: [String: UInt32] = [
        "a": 0x00, "s": 0x01, "d": 0x02, "f": 0x03, "h": 0x04, "g": 0x05, "z": 0x06, "x": 0x07, "c": 0x08, "v": 0x09,
        "b": 0x0B, "q": 0x0C, "w": 0x0D, "e": 0x0E, "r": 0x0F, "y": 0x10, "t": 0x11, "1": 0x12, "2": 0x13, "3": 0x14,
        "4": 0x15, "6": 0x16, "5": 0x17, "9": 0x19, "7": 0x1A, "8": 0x1C, "0": 0x1D, "o": 0x1F, "u": 0x20, "i": 0x22,
        "p": 0x23, "l": 0x25, "j": 0x26, "k": 0x28, "n": 0x2D, "m": 0x2E, "space": 0x31, ".": 0x2F, ",": 0x2B,
        "f1": 0x7A, "f2": 0x78, "f3": 0x63, "f4": 0x76, "f5": 0x60, "f6": 0x61, "f7": 0x62, "f8": 0x64,
        "f9": 0x65, "f10": 0x6D, "f11": 0x67, "f12": 0x6F,
    ]
}
