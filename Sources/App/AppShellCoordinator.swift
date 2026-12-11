import Cocoa

struct LaunchAtLoginMenuPresentation: Equatable {
    let isEnabled: Bool
    let isOn: Bool
}

final class AppShellCoordinator: NSObject, NSMenuDelegate, NSMenuItemValidation {
    enum AttentionBanner: Equatable {
        case none
        case setupAPIKey
        case permissionsNeeded
    }

    private let activateApp: () -> Void
    private let currentExternalApp: () -> NSRunningApplication?
    private let reactivateApp: (NSRunningApplication?) -> Void
    private let openURL: (URL) -> Void
    private let currentVersion: () -> String?
    private let presentAboutDialog: (String?) -> AboutDialog.Action
    private let showSettings: () -> Void
    private let isLaunchAtLoginSupported: () -> Bool
    private let isLaunchAtLoginEnabled: () -> Bool
    private let setLaunchAtLoginEnabled: (Bool) throws -> Void
    private let originalTranscript: () -> String?
    private let toggleDictation: () -> Void
    private let currentDictationState: () -> DictationWorkflowCoordinator.DictationState
    private let currentAttentionBanner: () -> AttentionBanner

    private var statusItem: NSStatusItem?
    private var statusMenu: NSMenu?

    init(
        activateApp: @escaping () -> Void,
        currentExternalApp: @escaping () -> NSRunningApplication?,
        reactivateApp: @escaping (NSRunningApplication?) -> Void,
        openURL: @escaping (URL) -> Void,
        currentVersion: @escaping () -> String?,
        presentAboutDialog: @escaping (String?) -> AboutDialog.Action = AboutDialog.present,
        showSettings: @escaping () -> Void,
        isLaunchAtLoginSupported: @escaping () -> Bool,
        isLaunchAtLoginEnabled: @escaping () -> Bool,
        setLaunchAtLoginEnabled: @escaping (Bool) throws -> Void,
        originalTranscript: @escaping () -> String? = { nil },
        toggleDictation: @escaping () -> Void = {},
        currentDictationState: @escaping () -> DictationWorkflowCoordinator.DictationState = { .idle },
        currentAttentionBanner: @escaping () -> AttentionBanner = { .none }
    ) {
        self.activateApp = activateApp
        self.currentExternalApp = currentExternalApp
        self.reactivateApp = reactivateApp
        self.openURL = openURL
        self.currentVersion = currentVersion
        self.presentAboutDialog = presentAboutDialog
        self.showSettings = showSettings
        self.isLaunchAtLoginSupported = isLaunchAtLoginSupported
        self.isLaunchAtLoginEnabled = isLaunchAtLoginEnabled
        self.setLaunchAtLoginEnabled = setLaunchAtLoginEnabled
        self.originalTranscript = originalTranscript
        self.toggleDictation = toggleDictation
        self.currentDictationState = currentDictationState
        self.currentAttentionBanner = currentAttentionBanner
    }

    /// Groq's text from before phantom phrases were removed, so a wrong
    /// removal can be recovered. Shown only after one.
    @objc private func copyOriginalTranscript() {
        guard let text = originalTranscript() else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    @objc private func triggerDictationFromMenu() {
        toggleDictation()
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(copyOriginalTranscript): return originalTranscript() != nil
        case #selector(toggleLaunchAtLogin): return isLaunchAtLoginSupported()
        case #selector(triggerDictationFromMenu):
            return Self.primaryMenuItemPresentation(for: currentDictationState()).isEnabled
        default: return true
        }
    }

    func installMenus() {
        buildAppMenu()
        buildMenuBar()
    }

    func refreshLaunchAtLoginMenuState() {
        guard let menu = statusMenu else { return }
        populateStatusMenu(menu)
    }

    func updateMenuBarIcon(for state: DictationWorkflowCoordinator.DictationState) {
        let symbolName: String
        switch state {
        case .recording:
            symbolName = "waveform.circle.fill"
        case .processing, .pendingPaste:
            symbolName = "waveform.circle"
        case .error:
            symbolName = "exclamationmark.circle"
        case .idle, .notice, .discarded:
            symbolName = "waveform"
        }
        let img = NSImage(
            systemSymbolName: symbolName,
            accessibilityDescription: AppStrings.App.iconAccessibilityDescription
        ) ?? NSImage(
            systemSymbolName: "waveform",
            accessibilityDescription: AppStrings.App.iconAccessibilityDescription
        )
        img?.isTemplate = true
        statusItem?.button?.image = img
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if menu === statusMenu {
            populateStatusMenu(menu)
        }
    }

    @objc func showSettingsFromMenu() {
        showSettings()
    }

    @objc func toggleLaunchAtLogin() {
        guard isLaunchAtLoginSupported() else { return }

        let shouldEnable = !isLaunchAtLoginEnabled()
        do {
            try setLaunchAtLoginEnabled(shouldEnable)
            AppLog.event(
                shouldEnable ? "launch-at-login enabled" : "launch-at-login disabled",
                category: .app
            )
        } catch {
            AppLog.error("failed to toggle launch-at-login (\(error.localizedDescription))", category: .app)
        }

        refreshLaunchAtLoginMenuState()
    }

    @objc func showAbout() {
        let returnApp = currentExternalApp()
        activateApp()

        switch presentAboutDialog(currentVersion()) {
        case .openGitHub:
            openURL(AppConstants.URLs.projectGitHub)
        case .dismiss:
            reactivateApp(returnApp)
        }
    }

    static func launchAtLoginMenuPresentation(
        isSupported: Bool,
        isEnabled: Bool
    ) -> LaunchAtLoginMenuPresentation {
        guard isSupported else {
            return .init(isEnabled: false, isOn: false)
        }

        return .init(isEnabled: true, isOn: isEnabled)
    }

    struct PrimaryMenuItemPresentation: Equatable {
        let title: String
        let isEnabled: Bool
    }

    static func primaryMenuItemPresentation(
        for state: DictationWorkflowCoordinator.DictationState
    ) -> PrimaryMenuItemPresentation {
        switch DictationWorkflowCoordinator.toggleAction(for: state) {
        case .startRecording:
            return .init(title: AppStrings.Menu.startDictation, isEnabled: true)
        case .stopAndTranscribe:
            return .init(title: AppStrings.Menu.stopDictation, isEnabled: true)
        case .undoDiscard:
            return .init(title: AppStrings.Menu.undoDiscard, isEnabled: true)
        case .handleError(.retryable):
            return .init(title: AppStrings.Menu.retryTranscription, isEnabled: true)
        case .handleError(.tooLarge), .handleError(.noSound):
            return .init(title: AppStrings.Menu.newDictation, isEnabled: true)
        case .handleError(.invalidKey), .handleError(.restrictedAccount):
            return .init(title: AppStrings.Menu.openSettingsAction, isEnabled: true)
        case .handleError(.micDenied):
            return .init(title: AppStrings.Menu.openMicSettingsAction, isEnabled: true)
        case .handleError(.other):
            return .init(title: AppStrings.Menu.startDictation, isEnabled: false)
        case .ignore:
            switch state {
            case .processing, .pendingPaste:
                return .init(title: AppStrings.Menu.transcribing, isEnabled: false)
            default:
                return .init(title: AppStrings.Menu.startDictation, isEnabled: false)
            }
        }
    }

    static func buildStatusMenu(
        attentionBanner: AttentionBanner,
        dictationState: DictationWorkflowCoordinator.DictationState,
        hasOriginalTranscript: Bool,
        launchAtLogin: LaunchAtLoginMenuPresentation,
        target: AnyObject?
    ) -> NSMenu {
        let menu = NSMenu()
        populate(
            menu: menu,
            attentionBanner: attentionBanner,
            dictationState: dictationState,
            hasOriginalTranscript: hasOriginalTranscript,
            launchAtLogin: launchAtLogin,
            target: target
        )
        return menu
    }

    private static func populate(
        menu: NSMenu,
        attentionBanner: AttentionBanner,
        dictationState: DictationWorkflowCoordinator.DictationState,
        hasOriginalTranscript: Bool,
        launchAtLogin: LaunchAtLoginMenuPresentation,
        target: AnyObject?
    ) {
        menu.removeAllItems()

        switch attentionBanner {
        case .none:
            break
        case .setupAPIKey:
            let item = NSMenuItem(
                title: AppStrings.Menu.setupAPIKey,
                action: #selector(showSettingsFromMenu),
                keyEquivalent: ""
            )
            item.target = target
            menu.addItem(item)
            menu.addItem(.separator())
        case .permissionsNeeded:
            let item = NSMenuItem(
                title: AppStrings.Menu.permissionsNeeded,
                action: #selector(showSettingsFromMenu),
                keyEquivalent: ""
            )
            item.target = target
            menu.addItem(item)
            menu.addItem(.separator())
        }

        let primary = primaryMenuItemPresentation(for: dictationState)
        let primaryItem = NSMenuItem(
            title: primary.title,
            action: primary.isEnabled ? #selector(triggerDictationFromMenu) : nil,
            keyEquivalent: ""
        )
        primaryItem.target = target
        primaryItem.isEnabled = primary.isEnabled
        menu.addItem(primaryItem)

        if hasOriginalTranscript {
            let copyOriginalItem = NSMenuItem(
                title: AppStrings.Menu.copyOriginal,
                action: #selector(copyOriginalTranscript),
                keyEquivalent: ""
            )
            copyOriginalItem.target = target
            menu.addItem(copyOriginalItem)
        }

        menu.addItem(.separator())

        let launchAtLoginItem = NSMenuItem(
            title: AppStrings.Menu.launchAtLogin,
            action: #selector(toggleLaunchAtLogin),
            keyEquivalent: ""
        )
        launchAtLoginItem.target = target
        launchAtLoginItem.state = launchAtLogin.isOn ? .on : .off
        launchAtLoginItem.isEnabled = launchAtLogin.isEnabled
        menu.addItem(launchAtLoginItem)

        let settingsItem = NSMenuItem(
            title: AppStrings.Menu.settings,
            action: #selector(showSettingsFromMenu),
            keyEquivalent: ","
        )
        settingsItem.target = target
        menu.addItem(settingsItem)

        let aboutItem = NSMenuItem(
            title: AppStrings.Menu.about,
            action: #selector(showAbout),
            keyEquivalent: ""
        )
        aboutItem.target = target
        menu.addItem(aboutItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: AppStrings.Menu.quit, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func populateStatusMenu(_ menu: NSMenu) {
        let presentation = Self.launchAtLoginMenuPresentation(
            isSupported: isLaunchAtLoginSupported(),
            isEnabled: isLaunchAtLoginEnabled()
        )
        Self.populate(
            menu: menu,
            attentionBanner: currentAttentionBanner(),
            dictationState: currentDictationState(),
            hasOriginalTranscript: originalTranscript() != nil,
            launchAtLogin: presentation,
            target: self
        )
    }

    private func buildAppMenu() {
        let mainMenu = NSMenu()

        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: AppStrings.Menu.quit, action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        appItem.submenu = appMenu
        mainMenu.addItem(appItem)

        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: AppStrings.EditMenu.title)
        editMenu.addItem(NSMenuItem(title: AppStrings.EditMenu.undo, action: #selector(UndoManager.undo), keyEquivalent: "z"))
        editMenu.addItem(NSMenuItem(title: AppStrings.EditMenu.redo, action: #selector(UndoManager.redo), keyEquivalent: "Z"))
        editMenu.addItem(.separator())
        editMenu.addItem(NSMenuItem(title: AppStrings.EditMenu.cut, action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        editMenu.addItem(NSMenuItem(title: AppStrings.EditMenu.copy, action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        editMenu.addItem(NSMenuItem(title: AppStrings.EditMenu.paste, action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        editMenu.addItem(NSMenuItem(title: AppStrings.EditMenu.selectAll, action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = editMenu
        mainMenu.addItem(editItem)

        NSApp.mainMenu = mainMenu
    }

    private func buildMenuBar() {
        let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        self.statusItem = statusItem
        updateMenuBarIcon(for: currentDictationState())

        let menu = NSMenu()
        menu.delegate = self
        populateStatusMenu(menu)
        statusItem.menu = menu
        self.statusMenu = menu
    }
}
