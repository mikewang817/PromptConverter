import AppKit
import Carbon

final class EventTapManager {
    private let onTripleSpace: @Sendable (KeyboardTriggerContext) -> Void
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var spaceTimes: [CFTimeInterval] = []
    private var lastTriggerTime: CFTimeInterval = 0
    private var terminalTypedBuffer = ""
    private var trackedTerminalProcessIdentifier: pid_t?
    private let maxTerminalTypedBufferLength = 8_000

    init(onTripleSpace: @escaping @Sendable (KeyboardTriggerContext) -> Void) {
        self.onTripleSpace = onTripleSpace
    }

    func start() -> Bool {
        guard eventTap == nil else { return true }

        let mask = (1 << CGEventType.keyDown.rawValue)
        let callback: CGEventTapCallBack = { _, type, event, refcon in
            guard let refcon else { return Unmanaged.passUnretained(event) }
            let manager = Unmanaged<EventTapManager>.fromOpaque(refcon).takeUnretainedValue()
            return manager.handle(type: type, event: event)
        }

        eventTap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: callback,
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        )

        guard let eventTap else { return false }
        runLoopSource = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, eventTap, 0)
        if let runLoopSource {
            CFRunLoopAddSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        CGEvent.tapEnable(tap: eventTap, enable: true)
        return true
    }

    func stop() {
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
        }
        runLoopSource = nil
        eventTap = nil
    }

    private func handle(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown else {
            return Unmanaged.passUnretained(event)
        }

        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        let isRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        let frontmostApp = NSWorkspace.shared.frontmostApplication
        let isTerminal = updateTerminalTracking(frontmostApp)
        let terminalInputMethodActive = isTerminal && inputMethodIsActive()
        if terminalInputMethodActive { terminalTypedBuffer.removeAll() }

        guard !isRepeat else {
            if keyCode != 49 {
                spaceTimes.removeAll()
            }
            return Unmanaged.passUnretained(event)
        }

        guard keyCode == 49 else {
            spaceTimes.removeAll()
            recordTerminalInputIfNeeded(
                from: event,
                keyCode: keyCode,
                isTerminal: isTerminal,
                inputMethodActive: terminalInputMethodActive
            )
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        let isUniversalShortcut = AppSettings.keyboardShortcutEnabled &&
            flags.contains(.maskControl) && flags.contains(.maskAlternate) &&
            !flags.contains(.maskCommand)
        if isUniversalShortcut {
            spaceTimes.removeAll()
            let context = triggerContext(
                trigger: .keyboardShortcut,
                isTerminal: isTerminal,
                inputMethodActive: terminalInputMethodActive,
                app: frontmostApp
            )
            terminalTypedBuffer.removeAll()
            deliver(context, description: "Control-Option-Space")
            return nil
        }

        // Modified space keystrokes must never count toward the typing trigger.
        if !flags.intersection([.maskCommand, .maskControl, .maskAlternate]).isEmpty {
            spaceTimes.removeAll()
            if isTerminal { terminalTypedBuffer.removeAll() }
            return Unmanaged.passUnretained(event)
        }

        guard AppSettings.tripleSpaceEnabled else {
            spaceTimes.removeAll()
            recordTerminalSpaceIfNeeded(
                isTerminal: isTerminal,
                inputMethodActive: terminalInputMethodActive
            )
            return Unmanaged.passUnretained(event)
        }

        let now = CACurrentMediaTime()
        let window = AppSettings.triggerWindow
        let updatedSpaceTimes = (spaceTimes + [now]).filter { now - $0 <= window }

        if updatedSpaceTimes.count >= 3 && now - lastTriggerTime > 1.2 {
            lastTriggerTime = now
            spaceTimes.removeAll()
            let context = triggerContext(
                trigger: .tripleSpace,
                isTerminal: isTerminal,
                inputMethodActive: terminalInputMethodActive,
                app: frontmostApp
            )
            terminalTypedBuffer.removeAll()
            deliver(context, description: "Triple-space")
            return nil
        }

        spaceTimes = updatedSpaceTimes
        recordTerminalSpaceIfNeeded(
            isTerminal: isTerminal,
            inputMethodActive: terminalInputMethodActive
        )
        return Unmanaged.passUnretained(event)
    }

    private func triggerContext(
        trigger: ConversionTrigger,
        isTerminal: Bool,
        inputMethodActive: Bool,
        app: NSRunningApplication?
    ) -> KeyboardTriggerContext {
        KeyboardTriggerContext(
            trigger: trigger,
            terminalTypedTextBeforeTrigger: isTerminal && !inputMethodActive ? terminalTypedBuffer : nil,
            terminalInputMethodActive: isTerminal && inputMethodActive,
            terminalProcessIdentifier: isTerminal ? app?.processIdentifier : nil,
            terminalBundleIdentifier: isTerminal ? app?.bundleIdentifier : nil,
            terminalApplicationName: isTerminal ? app?.localizedName : nil
        )
    }

    private func deliver(_ context: KeyboardTriggerContext, description: String) {
        DiagnosticLog.write("\(description) detected")
        DispatchQueue.main.async { [onTripleSpace] in
            onTripleSpace(context)
        }
    }

    private func updateTerminalTracking(_ app: NSRunningApplication?) -> Bool {
        guard TerminalAppDetector.isTerminal(app) else {
            terminalTypedBuffer.removeAll()
            trackedTerminalProcessIdentifier = nil
            return false
        }

        let processIdentifier = app?.processIdentifier
        if trackedTerminalProcessIdentifier != processIdentifier {
            terminalTypedBuffer.removeAll()
            trackedTerminalProcessIdentifier = processIdentifier
        }
        return true
    }

    private func recordTerminalSpaceIfNeeded(isTerminal: Bool, inputMethodActive: Bool) {
        guard isTerminal, !inputMethodActive else { return }
        appendTerminalText(" ")
    }

    private func recordTerminalInputIfNeeded(
        from event: CGEvent,
        keyCode: Int64,
        isTerminal: Bool,
        inputMethodActive: Bool
    ) {
        guard isTerminal, !inputMethodActive else { return }

        let flags = event.flags
        if flags.contains(.maskCommand) {
            if keyCode == 9,
               let pastedText = NSPasteboard.general.string(forType: .string),
               !pastedText.isEmpty {
                appendTerminalText(pastedText)
            } else {
                terminalTypedBuffer.removeAll()
            }
            return
        }

        if flags.contains(.maskControl) {
            terminalTypedBuffer.removeAll()
            return
        }

        switch keyCode {
        case 36, 48, 53, 76, 115, 116, 117, 119, 121, 123, 124, 125, 126:
            terminalTypedBuffer.removeAll()
        case 51:
            if !terminalTypedBuffer.isEmpty {
                terminalTypedBuffer.removeLast()
            }
        default:
            guard let text = printableText(from: event) else { return }
            appendTerminalText(text)
        }
    }

    private func printableText(from event: CGEvent) -> String? {
        var length = 0
        var characters = [UniChar](repeating: 0, count: 8)
        characters.withUnsafeMutableBufferPointer { buffer in
            event.keyboardGetUnicodeString(
                maxStringLength: buffer.count,
                actualStringLength: &length,
                unicodeString: buffer.baseAddress
            )
        }

        guard length > 0 else { return nil }
        let text = String(utf16CodeUnits: characters, count: length)
        let hasControlCharacter = text.unicodeScalars.contains {
            CharacterSet.controlCharacters.contains($0) || CharacterSet.newlines.contains($0)
        }
        return hasControlCharacter ? nil : text
    }

    private func inputMethodIsActive() -> Bool {
        guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
              let rawID = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return false
        }
        let sourceID = Unmanaged<CFString>.fromOpaque(rawID).takeUnretainedValue() as String
        return sourceID.contains(".inputmethod.")
    }

    private func appendTerminalText(_ text: String) {
        terminalTypedBuffer.append(text)
        if terminalTypedBuffer.count > maxTerminalTypedBufferLength {
            terminalTypedBuffer = String(terminalTypedBuffer.suffix(maxTerminalTypedBufferLength))
        }
    }
}
