import AppKit

enum ConversionTrigger: Sendable {
    case tripleSpace
    case keyboardShortcut
    case menuClipboard
}

struct KeyboardTriggerContext: Sendable {
    let trigger: ConversionTrigger
    let terminalTypedTextBeforeTrigger: String?
    let terminalInputMethodActive: Bool
    let terminalProcessIdentifier: pid_t?
    let terminalBundleIdentifier: String?
    let terminalApplicationName: String?
}

enum TerminalAppDetector {
    // macOS input methods report the phonetic keys used to compose Chinese, Japanese,
    // and Korean—not necessarily the text eventually committed to a terminal. That
    // buffer must never be sent to a model as if it were the user's actual text.
    static func canUseTypedBuffer(_ text: String?, inputMethodActive: Bool) -> Bool {
        guard !inputMethodActive,
              let text,
              !text.isEmpty,
              !text.contains("\n"),
              !text.contains("\r") else { return false }
        return true
    }

    static func isTerminal(_ app: NSRunningApplication?) -> Bool {
        guard let app else { return false }

        let bundleID = app.bundleIdentifier?.lowercased() ?? ""
        let name = app.localizedName?.lowercased() ?? ""
        let terminalTokens = [
            "ghostty",
            "terminal",
            "iterm",
            "warp",
            "wezterm",
            "alacritty",
            "kitty"
        ]

        return terminalTokens.contains { token in
            bundleID.contains(token) || name.contains(token)
        }
    }
}
