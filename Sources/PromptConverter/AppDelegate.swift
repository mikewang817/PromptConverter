import AppKit

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private enum StatusIcon {
        static let idle = "wand.and.stars"
        static let busy = "arrow.triangle.2.circlepath"
        static let warning = "exclamationmark.triangle"
    }

    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let converter = PromptConversionController()
    private lazy var eventTap = EventTapManager { [weak self] context in
        Task { @MainActor in
            await self?.runConversionFromTrigger(context: context)
        }
    }
    private var settingsWindowController: SettingsWindowController?
    private var activeJobIDs = Set<UUID>()
    private var hasRecentError = false
    private var lastErrorItem: NSMenuItem?

    func applicationDidFinishLaunching(_ notification: Notification) {
        DiagnosticLog.write("App launched")
        NSApp.setActivationPolicy(.accessory)
        configureApplicationMenu()
        configureMenu()
        PermissionManager.requestRequiredPermissions()
        if eventTap.start() {
            DiagnosticLog.write("Keyboard event tap started")
            setStatusIcon(StatusIcon.idle)
        } else {
            DiagnosticLog.write("Keyboard event tap failed to start")
            setStatusIcon(StatusIcon.warning)
            logError(PromptConversionError.inputMonitoringNotTrusted)
        }
    }

    private func configureApplicationMenu() {
        // Agent/menu-bar apps do not receive AppKit's default Edit menu. SwiftUI's
        // TextEditor delegates Command-A/C/X/V/Z to these responder-chain actions, so
        // install the standard menu even though it is hidden while no window is open.
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu(title: "PromptConverter")
        appMenu.addItem(NSMenuItem(
            title: "Settings…",
            action: #selector(openSettings),
            keyEquivalent: ","
        ))
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(NSMenuItem(
            title: "Quit PromptConverter",
            action: #selector(quit),
            keyEquivalent: "q"
        ))
        appMenu.items.forEach { $0.target = self }
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(responderMenuItem("Undo", action: Selector(("undo:")), key: "z"))
        let redo = responderMenuItem("Redo", action: Selector(("redo:")), key: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(redo)
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(responderMenuItem("Cut", action: #selector(NSText.cut(_:)), key: "x"))
        editMenu.addItem(responderMenuItem("Copy", action: #selector(NSText.copy(_:)), key: "c"))
        editMenu.addItem(responderMenuItem("Paste", action: #selector(NSText.paste(_:)), key: "v"))
        editMenu.addItem(responderMenuItem("Delete", action: #selector(NSText.delete(_:)), key: ""))
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(responderMenuItem("Select All", action: #selector(NSText.selectAll(_:)), key: "a"))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(responderMenuItem("Minimize", action: #selector(NSWindow.performMiniaturize(_:)), key: "m"))
        windowMenu.addItem(responderMenuItem("Close", action: #selector(NSWindow.performClose(_:)), key: "w"))
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)

        NSApp.mainMenu = mainMenu
    }

    private func responderMenuItem(_ title: String, action: Selector, key: String) -> NSMenuItem {
        // A nil target routes the command to the active text editor/window.
        NSMenuItem(title: title, action: action, keyEquivalent: key)
    }

    private func configureMenu() {
        setStatusIcon(StatusIcon.idle)

        let menu = NSMenu()
        let shortcutHint = NSMenuItem(title: "Convert focused text   ⌃⌥Space", action: nil, keyEquivalent: "")
        shortcutHint.isEnabled = false
        menu.addItem(shortcutHint)
        menu.addItem(NSMenuItem(
            title: "Convert Clipboard",
            action: #selector(convertClipboard),
            keyEquivalent: ""
        ))
        menu.addItem(NSMenuItem.separator())
        menu.addItem(NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ","))
        menu.addItem(NSMenuItem(title: "Open Diagnostic Log", action: #selector(openDiagnosticLog), keyEquivalent: ""))
        menu.addItem(NSMenuItem.separator())
        let errorItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
        errorItem.isHidden = true
        menu.addItem(errorItem)
        lastErrorItem = errorItem
        menu.addItem(NSMenuItem(title: "Quit PromptConverter", action: #selector(quit), keyEquivalent: "q"))
        menu.items.forEach { $0.target = self }
        statusItem.menu = menu
    }

    private func runConversionFromTrigger(context: KeyboardTriggerContext) async {
        DiagnosticLog.write("Keyboard conversion trigger received")
        await runConversion(context: context)
    }

    @MainActor
    private func runConversion(context: KeyboardTriggerContext) async {
        let jobID = UUID()
        activeJobIDs.insert(jobID)
        hasRecentError = false
        lastErrorItem?.isHidden = true
        updateStatusTitle()

        let watchdogSeconds = AppSettings.requestTimeout + 10
        let watchdog = Task { @MainActor in
            try? await Task.sleep(for: .seconds(watchdogSeconds))
            guard activeJobIDs.contains(jobID) else { return }
            DiagnosticLog.write("Conversion watchdog fired after \(watchdogSeconds) seconds for job \(jobID.uuidString)")
            activeJobIDs.remove(jobID)
            hasRecentError = true
            updateStatusTitle()
        }

        defer {
            watchdog.cancel()
            activeJobIDs.remove(jobID)
            updateStatusTitle()
        }

        do {
            DiagnosticLog.write("Conversion job started: \(jobID.uuidString)")
            try await converter.convertFocusedText(triggerContext: context)
            DiagnosticLog.write("Conversion job finished: \(jobID.uuidString)")
        } catch {
            hasRecentError = true
            updateStatusTitle()
            showError(error)
        }
    }

    private func updateStatusTitle() {
        if !activeJobIDs.isEmpty {
            setStatusIcon(StatusIcon.busy)
        } else if hasRecentError {
            setStatusIcon(StatusIcon.warning)
        } else {
            setStatusIcon(StatusIcon.idle)
        }
    }

    private func setStatusIcon(_ symbolName: String) {
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: "PromptConverter")
        image?.isTemplate = true
        statusItem.button?.image = image
        statusItem.button?.title = ""
        statusItem.button?.toolTip = "PromptConverter"
    }

    private func showError(_ error: Error) {
        logError(error)
        NSSound.beep()
        lastErrorItem?.title = "Last error: \(error.localizedDescription)"
        lastErrorItem?.toolTip = error.localizedDescription
        lastErrorItem?.isHidden = false
    }

    private func logError(_ error: Error) {
        DiagnosticLog.write("Error: \(error.localizedDescription)")
    }

    @objc private func convertClipboard() {
        Task { @MainActor in
            let jobID = UUID()
            activeJobIDs.insert(jobID)
            hasRecentError = false
            lastErrorItem?.isHidden = true
            updateStatusTitle()
            defer {
                activeJobIDs.remove(jobID)
                updateStatusTitle()
            }
            do {
                try await converter.convertClipboard()
            } catch {
                hasRecentError = true
                showError(error)
            }
        }
    }

    @objc private func openDiagnosticLog() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appending(path: "Library/Logs/PromptConverter.log")
        NSWorkspace.shared.open(url)
    }

    @objc private func openSettings() {
        // A status-item menu is still tracking while its action executes. Defer window
        // activation until the menu has closed, otherwise the window can look active
        // while refusing first-responder status (notably in SwiftUI TextEditor).
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.settingsWindowController == nil {
                self.settingsWindowController = SettingsWindowController { [weak self] in
                    guard let self else { return }
                    self.eventTap.stop()
                    if self.eventTap.start() {
                        self.hasRecentError = false
                        self.updateStatusTitle()
                    }
                }
            }
            NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
            NSApp.activate(ignoringOtherApps: true)
            self.settingsWindowController?.showWindow(nil)
            self.settingsWindowController?.window?.makeFirstResponder(nil)
            self.settingsWindowController?.window?.makeKeyAndOrderFront(nil)
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }
}
