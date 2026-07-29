import AppKit

enum PromptConversionError: LocalizedError {
    case accessibilityNotTrusted
    case inputMonitoringNotTrusted
    case noTextFound
    case emptyModel
    case ollamaTimedOut
    case terminalInputUnavailable
    case terminalInputMethodUnavailable
    case focusChangedDuringConversion

    var errorDescription: String? {
        switch self {
        case .accessibilityNotTrusted:
            return "Enable Accessibility for PromptConverter in System Settings so it can copy and paste from the focused composer."
        case .inputMonitoringNotTrusted:
            return "Enable Input Monitoring for PromptConverter in System Settings so triple-space can be detected globally. Then quit and reopen PromptConverter."
        case .noTextFound:
            return "No prompt text was found in the focused composer. Click into the composer and try triple-space again."
        case .emptyModel:
            return "Choose an Ollama model in Settings."
        case .ollamaTimedOut:
            return "The AI service did not return a converted prompt before the timeout. Try a shorter prompt or check the connection in Settings."
        case .terminalInputUnavailable:
            return "Terminal input could not be read safely. Type the prompt directly in the terminal after PromptConverter is running, then press triple-space. Pasted or history-edited terminal lines cannot be inferred reliably."
        case .terminalInputMethodUnavailable:
            return "PromptConverter cannot safely read committed Chinese, Japanese, or Korean text from a terminal input method. Use Convert Clipboard so it sends the actual text instead of phonetic keystrokes."
        case .focusChangedDuringConversion:
            return "The focused app changed before the converted prompt was ready, so PromptConverter did not paste into the wrong place."
        }
    }
}

@MainActor
final class PromptConversionController {
    private let aiClient = AIClient()
    private let pasteboard = NSPasteboard.general
    private var fallbackReplacementInProgress = false
    private(set) var activeConversionCount = 0

    func convertFocusedText(triggerContext: KeyboardTriggerContext? = nil) async throws {
        guard AXIsProcessTrusted() else {
            throw PromptConversionError.accessibilityNotTrusted
        }

        let configuration = AppSettings.configuration
        guard !configuration.model.isEmpty else {
            throw PromptConversionError.emptyModel
        }

        activeConversionCount += 1
        defer {
            activeConversionCount = max(0, activeConversionCount - 1)
            DiagnosticLog.write("Conversion state reset; activeJobs=\(activeConversionCount)")
        }

        DiagnosticLog.write("Conversion started")

        let target = try await captureFocusedComposer(triggerContext: triggerContext)
        let source = triggerContext?.trigger == .tripleSpace
            ? cleanTriggerSpaces(from: target.sourceText)
            : target.sourceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard source.count >= 2 else {
            throw PromptConversionError.noTextFound
        }
        DiagnosticLog.write("Source prompt captured (\(source.count) chars)")

        let converted = try await convertWithTimeout(source, configuration: configuration)
        try await replaceComposerText(target, with: converted)
        DiagnosticLog.write("Conversion replaced focused text")
    }

    func convertClipboard() async throws {
        let configuration = AppSettings.configuration
        guard !configuration.model.isEmpty else { throw PromptConversionError.emptyModel }
        guard let source = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              source.count >= 2 else { throw PromptConversionError.noTextFound }

        let converted = try await convertWithTimeout(source, configuration: configuration)
        pasteboard.clearContents()
        pasteboard.setString(converted, forType: .string)
        DiagnosticLog.write("Clipboard conversion completed")
    }

    private func convertWithTimeout(
        _ prompt: String,
        configuration: ConversionConfiguration
    ) async throws -> String {
        let client = self.aiClient
        return try await withThrowingTaskGroup(of: String.self) { group in
            group.addTask {
                try await client.convertPrompt(prompt, configuration: configuration)
            }
            group.addTask {
                try await Task.sleep(for: .seconds(configuration.timeout + 2))
                throw PromptConversionError.ollamaTimedOut
            }

            guard let result = try await group.next() else {
                throw PromptConversionError.ollamaTimedOut
            }
            group.cancelAll()
            return result
        }
    }

    private struct CapturedComposer {
        let sourceText: String
        let replacementStrategy: ReplacementStrategy
    }

    private enum ReplacementStrategy {
        case accessibility(
            AXUIElement,
            selectedTextOnly: Bool,
            processIdentifier: pid_t?,
            originalPasteboard: PasteboardSnapshot?
        )
        case pasteFallback(
            processIdentifier: pid_t?,
            replaceSelectionOnly: Bool,
            originalPasteboard: PasteboardSnapshot
        )
        case terminalTypedInput(
            visibleText: String,
            processIdentifier: pid_t?,
            bundleIdentifier: String?,
            applicationName: String?
        )
    }

    private func captureFocusedComposer(triggerContext: KeyboardTriggerContext?) async throws -> CapturedComposer {
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        if let terminalTarget = terminalCapturedComposer(
            frontmostApp: frontmostApp,
            triggerContext: triggerContext
        ) {
            return terminalTarget
        }

        if TerminalAppDetector.isTerminal(frontmostApp) {
            if triggerContext?.terminalInputMethodActive == true {
                DiagnosticLog.write("Terminal input method is active; refusing to send uncommitted phonetic keystrokes")
                throw PromptConversionError.terminalInputMethodUnavailable
            }
            DiagnosticLog.write("Terminal focused but no usable typed buffer was available")
            throw PromptConversionError.terminalInputUnavailable
        }

        let focusedElement = focusedAccessibilityElement()

        if let focusedElement {
            if let selectedText = stringAttribute(kAXSelectedTextAttribute as CFString, from: focusedElement) {
                DiagnosticLog.write("Selected text read via Accessibility")
                return CapturedComposer(
                    sourceText: selectedText,
                    replacementStrategy: .accessibility(
                        focusedElement,
                        selectedTextOnly: true,
                        processIdentifier: frontmostApp?.processIdentifier,
                        originalPasteboard: nil
                    )
                )
            }
            if let text = readText(from: focusedElement) {
                DiagnosticLog.write("Composer text read via Accessibility")
                return CapturedComposer(
                    sourceText: text,
                    replacementStrategy: .accessibility(
                        focusedElement,
                        selectedTextOnly: false,
                        processIdentifier: frontmostApp?.processIdentifier,
                        originalPasteboard: nil
                    )
                )
            }
        }

        DiagnosticLog.write("Accessibility text read failed; using temporary copy fallback")
        let capture = try await copyFocusedComposerTextWithoutDeleting()
        let replacementStrategy: ReplacementStrategy = if let focusedElement {
            .accessibility(
                focusedElement,
                selectedTextOnly: capture.usedExistingSelection,
                processIdentifier: frontmostApp?.processIdentifier,
                originalPasteboard: capture.originalPasteboard
            )
        } else {
            .pasteFallback(
                processIdentifier: frontmostApp?.processIdentifier,
                replaceSelectionOnly: capture.usedExistingSelection,
                originalPasteboard: capture.originalPasteboard
            )
        }
        return CapturedComposer(sourceText: capture.text, replacementStrategy: replacementStrategy)
    }

    private func terminalCapturedComposer(
        frontmostApp: NSRunningApplication?,
        triggerContext: KeyboardTriggerContext?
    ) -> CapturedComposer? {
        guard TerminalAppDetector.canUseTypedBuffer(
            triggerContext?.terminalTypedTextBeforeTrigger,
            inputMethodActive: triggerContext?.terminalInputMethodActive ?? false
        ), let rawText = triggerContext?.terminalTypedTextBeforeTrigger else {
            return nil
        }

        let triggerProcessIdentifier = triggerContext?.terminalProcessIdentifier
        let frontmostProcessIdentifier = frontmostApp?.processIdentifier
        let sameProcess = triggerProcessIdentifier == nil ||
            frontmostProcessIdentifier == triggerProcessIdentifier
        guard sameProcess || TerminalAppDetector.isTerminal(frontmostApp) else {
            return nil
        }

        DiagnosticLog.write(
            "Source text captured from terminal key buffer (\(rawText.count) chars)"
        )
        return CapturedComposer(
            sourceText: rawText,
            replacementStrategy: .terminalTypedInput(
                visibleText: rawText,
                processIdentifier: triggerProcessIdentifier ?? frontmostProcessIdentifier,
                bundleIdentifier: triggerContext?.terminalBundleIdentifier,
                applicationName: triggerContext?.terminalApplicationName
            )
        )
    }

    private func focusedAccessibilityElement() -> AXUIElement? {
        let systemWide = AXUIElementCreateSystemWide()
        var rawFocusedElement: CFTypeRef?
        let result = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &rawFocusedElement
        )

        guard result == .success,
              let rawFocusedElement,
              CFGetTypeID(rawFocusedElement) == AXUIElementGetTypeID() else {
            DiagnosticLog.write("Focused accessibility element not available")
            return nil
        }

        return (rawFocusedElement as! AXUIElement)
    }

    private func readText(from element: AXUIElement) -> String? {
        if let valueText = stringAttribute(kAXValueAttribute as CFString, from: element) {
            return valueText
        }

        if let rangeText = stringForFullTextRange(from: element) {
            return rangeText
        }

        DiagnosticLog.write("Focused accessibility element has no readable text")
        return nil
    }

    private func stringAttribute(_ attribute: CFString, from element: AXUIElement) -> String? {
        var rawValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &rawValue) == .success else {
            return nil
        }
        return text(from: rawValue)
    }

    private func stringForFullTextRange(from element: AXUIElement) -> String? {
        var rawLength: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element,
            kAXNumberOfCharactersAttribute as CFString,
            &rawLength
        ) == .success else {
            return nil
        }

        guard let length = (rawLength as? NSNumber)?.intValue, length > 0 else {
            return nil
        }

        var range = CFRange(location: 0, length: length)
        guard let axRange = AXValueCreate(.cfRange, &range) else {
            return nil
        }

        var rawString: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            axRange,
            &rawString
        ) == .success else {
            return nil
        }

        return text(from: rawString)
    }

    private func text(from rawValue: CFTypeRef?) -> String? {
        if let text = rawValue as? String {
            return normalizedReadableText(text)
        }

        if let attributedText = rawValue as? NSAttributedString {
            return normalizedReadableText(attributedText.string)
        }

        return nil
    }

    private func normalizedReadableText(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private struct PasteboardSnapshot {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    private struct FallbackCapture {
        let text: String
        let usedExistingSelection: Bool
        let originalPasteboard: PasteboardSnapshot
    }

    private func copyFocusedComposerTextWithoutDeleting() async throws -> FallbackCapture {
        let originalPasteboard = snapshotPasteboard()
        let marker = "promptconverter-marker-\(UUID().uuidString)"
        pasteboard.clearContents()
        pasteboard.setString(marker, forType: .string)

        // First honor an existing selection. This makes the shortcut useful in editors,
        // web views, remote desktops, and controls that do not expose AX text.
        sendKeyCombo(keyCode: 8, flags: .maskCommand) // C
        try await Task.sleep(for: .milliseconds(180))
        var copied = pasteboard.string(forType: .string)
        var usedExistingSelection = copied != nil && copied != marker

        if !usedExistingSelection {
            sendKeyCombo(keyCode: 0, flags: .maskCommand) // A
            try await Task.sleep(for: .milliseconds(90))
            pasteboard.clearContents()
            pasteboard.setString(marker, forType: .string)
            sendKeyCombo(keyCode: 8, flags: .maskCommand) // C
            try await Task.sleep(for: .milliseconds(180))
            copied = pasteboard.string(forType: .string)
            usedExistingSelection = false

            // Avoid leaving the user's entire composer visibly selected while the model runs.
            sendKey(keyCode: 124) // Right arrow
            try await Task.sleep(for: .milliseconds(60))
        }

        guard let text = copied?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty, text != marker else {
            restorePasteboard(originalPasteboard)
            throw PromptConversionError.noTextFound
        }

        DiagnosticLog.write(
            "Fallback copy captured \(text.count) chars; existingSelection=\(usedExistingSelection)"
        )
        return FallbackCapture(
            text: text,
            usedExistingSelection: usedExistingSelection,
            originalPasteboard: originalPasteboard
        )
    }

    private func snapshotPasteboard() -> PasteboardSnapshot {
        let items = (pasteboard.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            })
        }
        return PasteboardSnapshot(items: items)
    }

    private func restorePasteboard(_ snapshot: PasteboardSnapshot) {
        pasteboard.clearContents()
        let items = snapshot.items.map { values -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in values { item.setData(data, forType: type) }
            return item
        }
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }

    private func cleanTriggerSpaces(from text: String) -> String {
        text
            .replacingOccurrences(of: #" {2,}$"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func replaceComposerText(_ target: CapturedComposer, with text: String) async throws {
        switch target.replacementStrategy {
        case let .accessibility(
            element,
            selectedTextOnly,
            processIdentifier,
            originalPasteboard
        ):
            if replaceViaAccessibility(
                element: element,
                text: text,
                selectedTextOnly: selectedTextOnly
            ) {
                if let originalPasteboard { restorePasteboard(originalPasteboard) }
                DiagnosticLog.write("Replacement completed via Accessibility")
                return
            }

            DiagnosticLog.write("Accessibility replacement unavailable; using serialized paste fallback")
            try await replaceViaSerializedPasteFallback(
                text,
                processIdentifier: processIdentifier,
                replaceSelectionOnly: selectedTextOnly,
                originalPasteboard: originalPasteboard
            )
        case let .pasteFallback(processIdentifier, replaceSelectionOnly, originalPasteboard):
            DiagnosticLog.write("Using serialized paste fallback")
            try await replaceViaSerializedPasteFallback(
                text,
                processIdentifier: processIdentifier,
                replaceSelectionOnly: replaceSelectionOnly,
                originalPasteboard: originalPasteboard
            )
        case let .terminalTypedInput(visibleText, processIdentifier, bundleIdentifier, applicationName):
            try await replaceViaTerminalTypedInput(
                visibleText: visibleText,
                convertedText: text,
                processIdentifier: processIdentifier,
                bundleIdentifier: bundleIdentifier,
                applicationName: applicationName
            )
        }
    }

    private func replaceViaAccessibility(
        element: AXUIElement,
        text: String,
        selectedTextOnly: Bool
    ) -> Bool {
        let attribute = selectedTextOnly ? kAXSelectedTextAttribute : kAXValueAttribute
        let result = AXUIElementSetAttributeValue(
            element,
            attribute as CFString,
            text as CFTypeRef
        )
        if result != .success {
            DiagnosticLog.write("Accessibility replacement failed with AXError \(result.rawValue)")
            return false
        }
        return true
    }

    private func replaceViaTerminalTypedInput(
        visibleText: String,
        convertedText: String,
        processIdentifier: pid_t?,
        bundleIdentifier: String?,
        applicationName: String?
    ) async throws {
        if let processIdentifier,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != processIdentifier {
            DiagnosticLog.write("Terminal replacement skipped because focus changed")
            throw PromptConversionError.focusChangedDuringConversion
        }

        while fallbackReplacementInProgress {
            DiagnosticLog.write("Terminal replacement waiting for shared pasteboard operation")
            try await Task.sleep(for: .milliseconds(100))
        }

        fallbackReplacementInProgress = true
        defer { fallbackReplacementInProgress = false }

        let originalPasteboard = snapshotPasteboard()
        DiagnosticLog.write(
            "Terminal replacement started: app=\(applicationName ?? "unknown"), bundle=\(bundleIdentifier ?? "unknown"), eraseChars=\(visibleText.count)"
        )
        for (index, _) in visibleText.enumerated() {
            sendKey(keyCode: 51) // Backspace deletes the typed command line without selecting terminal scrollback.
            if index % 32 == 31 {
                try await Task.sleep(for: .milliseconds(5))
            }
        }

        try await Task.sleep(for: .milliseconds(60))
        pasteboard.clearContents()
        pasteboard.setString(convertedText, forType: .string)
        sendKeyCombo(keyCode: 9, flags: .maskCommand) // V
        try await Task.sleep(for: .milliseconds(250))
        restorePasteboard(originalPasteboard)
        DiagnosticLog.write("Terminal replacement completed via backspace and paste")
    }

    private func replaceViaSerializedPasteFallback(
        _ text: String,
        processIdentifier: pid_t?,
        replaceSelectionOnly: Bool,
        originalPasteboard: PasteboardSnapshot?
    ) async throws {
        if let processIdentifier,
           NSWorkspace.shared.frontmostApplication?.processIdentifier != processIdentifier {
            if let originalPasteboard { restorePasteboard(originalPasteboard) }
            throw PromptConversionError.focusChangedDuringConversion
        }

        while fallbackReplacementInProgress {
            DiagnosticLog.write("Paste fallback waiting for another fallback replacement")
            try await Task.sleep(for: .milliseconds(100))
        }

        fallbackReplacementInProgress = true
        defer { fallbackReplacementInProgress = false }

        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        if !replaceSelectionOnly {
            sendKeyCombo(keyCode: 0, flags: .maskCommand) // A
            try await Task.sleep(for: .milliseconds(80))
        }
        sendKeyCombo(keyCode: 9, flags: .maskCommand) // V
        try await Task.sleep(for: .milliseconds(250))
        if let originalPasteboard { restorePasteboard(originalPasteboard) }
    }

    private func sendKey(keyCode: CGKeyCode) {
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }

    private func sendKeyCombo(keyCode: CGKeyCode, flags: CGEventFlags) {
        let source = CGEventSource(stateID: .hidSystemState)
        let keyDown = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true)
        let keyUp = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false)
        keyDown?.flags = flags
        keyUp?.flags = flags
        keyDown?.post(tap: .cghidEventTap)
        keyUp?.post(tap: .cghidEventTap)
    }
}
