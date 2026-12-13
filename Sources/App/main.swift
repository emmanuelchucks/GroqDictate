import Cocoa
import GroqDictateCore
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate {
    typealias PostEventDeniedHandling = DictationWorkflowCoordinator.PostEventDeniedHandling
    typealias ErrorKind = DictationWorkflowCoordinator.ErrorKind
    typealias DictationState = DictationWorkflowCoordinator.DictationState
    typealias ToggleAction = DictationWorkflowCoordinator.ToggleAction
    typealias EscapeAction = DictationWorkflowCoordinator.EscapeAction
    typealias PasteDisposition = DictationWorkflowCoordinator.PasteDisposition

    private let panel = FloatingPanel()
    private let recorder = AudioRecorder()
    private let focusTracker = FocusTracker()
    private let hotkeys = HotkeyMonitor()
    private let setupConfigurationController = SetupConfigurationController()
    private lazy var shellCoordinator = makeShellCoordinator()
    private lazy var setupCoordinator = makeSetupCoordinator()
    private lazy var bootstrapCoordinator = makeBootstrapCoordinator()
    private lazy var workflow = makeWorkflowCoordinator()

    enum LaunchAtLoginConfigurationError: LocalizedError {
        case requiresApplicationsInstall

        var errorDescription: String? {
            switch self {
            case .requiresApplicationsInstall:
                return "Launch at login is only supported when GroqDictate is installed in /Applications."
            }
        }
    }

    private static var isRunningUnderXCTest: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            || NSClassFromString("XCTestCase") != nil
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if Self.isRunningUnderXCTest {
            return
        }
        AppLog.audit("application did finish launching", category: .app)
        logRuntimeEnvironment()
        repairLaunchAtLoginRegistrationIfNeeded()
        AudioRecorder.pruneExpiredAudioCaptures()
        shellCoordinator.installMenus()
        wirePanelActions()
        wireFocusTracking()
        wireHotkeys()

        if Config.hasAPIKey {
            AppLog.audit("startup branch=runtime has_api_key=true", category: .app)
            applyConfig()
            GroqClient.warmConnection()
            bootstrapCoordinator.prepareForRuntimeUse()
        } else {
            AppLog.audit("startup branch=onboarding has_api_key=false", category: .app)
            setupCoordinator.show(isOnboarding: true)
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        shellCoordinator.refreshLaunchAtLoginMenuState()
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        AppLog.audit("reopen requested state=\(workflow.currentStateDescription)", category: .app)
        switch workflow.state {
        case .idle:
            setupCoordinator.show(isOnboarding: !Config.hasAPIKey)
        case .recording, .processing, .pendingPaste, .notice, .discarded, .error:
            workflow.presentRuntimePanelForReopen()
        }
        return false
    }

    private func wirePanelActions() {
        panel.waveformView.onAction = { [weak self] in
            self?.workflow.toggle(source: "panel_button")
        }
    }

    private func wireFocusTracking() {
        focusTracker.onExternalAppActivated = { [weak self] app in
            guard let self else { return }
            if self.workflow.shouldTrackFocusedApp {
                self.workflow.handleFocusedAppUpdate(app)
            }
        }
    }

    private func wireHotkeys() {
        hotkeys.onRightCommandPress = { [weak self] in self?.workflow.toggle(source: "right_command") }
        hotkeys.onEscapePress = { [weak self] in self?.workflow.handleEscape(source: "global_escape") }
        hotkeys.shouldConsumeEscape = { [weak self] in
            self?.workflow.shouldConsumeEscape ?? false
        }
    }

    private func applyConfig() {
        guard let config = Config.load() else { return }
        recorder.selectedDeviceUID = config.micUID
        AppLog.metric(
            "config_applied",
            category: .app,
            level: .audit,
            values: [
                "mic_selected": config.micUID == nil ? "false" : "true"
            ]
        )
    }

    private func makeBootstrapCoordinator() -> AppBootstrapCoordinator {
        AppBootstrapCoordinator(
            prepareAudioInput: { [weak self] in
                self?.recorder.prepareInput()
            },
            startHotkeys: { [weak self] in
                self?.hotkeys.start() ?? .failed
            },
            reactivateApp: { [weak self] app in
                self?.focusTracker.reactivate(app)
            }
        )
    }

    private func makeShellCoordinator() -> AppShellCoordinator {
        let bundleURL = Bundle.main.bundleURL

        return AppShellCoordinator(
            activateApp: {
                NSApp.activate(ignoringOtherApps: true)
            },
            currentExternalApp: { [weak self] in
                self?.focusTracker.currentExternalApp()
            },
            reactivateApp: { [weak self] app in
                self?.focusTracker.reactivate(app)
            },
            openURL: { url in
                NSWorkspace.shared.open(url)
            },
            currentVersion: {
                let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
                let commit = (Bundle.main.object(forInfoDictionaryKey: "GitCommit") as? String ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if let version, !version.isEmpty, !commit.isEmpty, !commit.hasPrefix("$(") {
                    return "\(version) (\(commit))"
                }
                return version
            },
            showSettings: { [weak self] in
                self?.setupCoordinator.show(isOnboarding: false)
            },
            isLaunchAtLoginSupported: {
                guard #available(macOS 13.0, *) else { return false }
                return Self.isEligibleForLaunchAtLoginRegistration(bundleURL: bundleURL)
            },
            isLaunchAtLoginEnabled: {
                guard #available(macOS 13.0, *) else { return false }
                guard Self.isEligibleForLaunchAtLoginRegistration(bundleURL: bundleURL) else { return false }
                return SMAppService.mainApp.status == .enabled
            },
            setLaunchAtLoginEnabled: { enabled in
                guard #available(macOS 13.0, *) else { return }
                guard Self.isEligibleForLaunchAtLoginRegistration(bundleURL: bundleURL) else {
                    throw LaunchAtLoginConfigurationError.requiresApplicationsInstall
                }
                if enabled {
                    try SMAppService.mainApp.register()
                } else {
                    try SMAppService.mainApp.unregister()
                }
            },
            originalTranscript: { [weak self] in
                self?.workflow.lastOriginalTranscript
            },
            toggleDictation: { [weak self] in
                self?.workflow.toggle(source: "menu")
            },
            currentDictationState: { [weak self] in
                self?.workflow.state ?? .idle
            },
            currentAttentionBanner: {
                guard Config.hasAPIKey else { return .setupAPIKey }
                let snap = PermissionService.shared.preflight()
                let permissionsOK = snap.microphone == .authorized
                    && snap.accessibility == .trusted
                    && snap.postEvent != .denied
                    && snap.listenEvent != .denied
                return permissionsOK ? .none : .permissionsNeeded
            }
        )
    }

    private func makeSetupCoordinator() -> SetupWindowCoordinator {
        SetupWindowCoordinator(
            makeWindow: { [weak self, setupConfigurationController] in
                let allowPreview = (self?.workflow.state ?? .idle) == .idle
                return SetupWindow(
                    configurationController: setupConfigurationController,
                    enableLiveMicPreview: allowPreview
                )
            },
            activateApp: {
                NSApp.activate(ignoringOtherApps: true)
            },
            currentExternalApp: { [weak self] in
                self?.focusTracker.currentExternalApp()
            },
            reactivateApp: { [weak self] app in
                self?.focusTracker.reactivate(app)
            },
            handleSave: { [weak self] returnApp in
                guard let self else { return }
                self.applyConfig()
                AudioRecorder.pruneExpiredAudioCaptures()
                if self.workflow.retryAfterSettingsSaveIfNeeded() {
                    self.bootstrapCoordinator.prepareForRuntimeUse(reactivateAppAfterBootstrap: false)
                } else {
                    self.bootstrapCoordinator.prepareForRuntimeUse(
                        reactivateAppAfterBootstrap: true,
                        appToReactivate: returnApp
                    )
                }
            }
        )
    }

    private func makeWorkflowCoordinator() -> DictationWorkflowCoordinator {
        let coordinator = DictationWorkflowCoordinator(
            recorder: recorder,
            focusTracker: focusTracker,
            loadConfig: Config.load,
            openMicrophoneSettings: { NSWorkspace.shared.open(AppConstants.URLs.microphonePrivacySettings) },
            showSettings: { [weak self] in
                self?.setupCoordinator.show(isOnboarding: false)
            },
            ui: .init(
                dismissPanel: { [weak self] in
                    self?.panel.dismiss()
                },
                orderFrontPanel: { [weak self] in
                    self?.panel.orderFront(nil)
                },
                showError: { [weak self] message, action in
                    self?.panel.waveformView.showError(message, action: action)
                    self?.panel.show()
                },
                showNotice: { [weak self] message, tone in
                    self?.panel.waveformView.showNotice(message, tone: tone)
                    self?.panel.show()
                },
                showDiscarded: { [weak self] duration in
                    self?.panel.waveformView.showDiscarded(duration: duration)
                    self?.panel.show()
                },
                showProcessing: { [weak self] in
                    self?.panel.waveformView.setProcessing()
                },
                showRecording: { [weak self] recorder in
                    self?.panel.waveformView.setRecording(levelSource: recorder)
                    self?.panel.show()
                },
                updateCompletedParts: { [weak self] count in
                    self?.panel.waveformView.setCompletedParts(count)
                }
            )
        )
        coordinator.onStateChanged = { [weak self] state in
            self?.shellCoordinator.updateMenuBarIcon(for: state)
        }
        panel.waveformView.onMicCueChange = { [weak coordinator] change in
            coordinator?.micCueChanged(change)
        }
        return coordinator
    }

    private func logRuntimeEnvironment() {
        let bundleURL = Bundle.main.bundleURL
        let bundleIdentifier = Bundle.main.bundleIdentifier ?? "unknown"

        AppLog.metric(
            "runtime_environment",
            category: .app,
            level: .audit,
            values: [
                "bundle_id": bundleIdentifier,
                "install_location": Self.installLocationCategory(for: bundleURL),
                "launch_at_login_eligible": Self.isEligibleForLaunchAtLoginRegistration(bundleURL: bundleURL)
                    ? "true"
                    : "false",
                "launch_at_login_status": launchAtLoginStatusDescription()
            ]
        )
    }

    private func launchAtLoginStatusDescription() -> String {
        guard #available(macOS 13.0, *) else { return "unsupported" }

        switch SMAppService.mainApp.status {
        case .notRegistered:
            return "not_registered"
        case .enabled:
            return "enabled"
        case .requiresApproval:
            return "requires_approval"
        case .notFound:
            return "not_found"
        @unknown default:
            return "unknown"
        }
    }

    private func repairLaunchAtLoginRegistrationIfNeeded() {
        guard #available(macOS 13.0, *) else { return }

        let bundleURL = Bundle.main.bundleURL
        let isRegistered = SMAppService.mainApp.status != .notRegistered
        guard Self.shouldRepairLaunchAtLoginRegistration(
            bundleURL: bundleURL,
            isLaunchAtLoginRegistered: isRegistered
        ) else {
            return
        }

        do {
            try SMAppService.mainApp.unregister()
            AppLog.event(
                "launch-at-login unregistered because app is not installed in /Applications",
                category: .app
            )
        } catch {
            AppLog.error(
                "failed to unregister launch-at-login for non-installed app (\(error.localizedDescription))",
                category: .app
            )
        }
    }

    static func shouldPresentPostEventDeniedGuidance(
        shownActions: Set<PermissionService.GuidanceAction>
    ) -> Bool {
        DictationWorkflowCoordinator.shouldPresentPostEventDeniedGuidance(shownActions: shownActions)
    }

    static func toggleAction(for state: DictationState) -> ToggleAction {
        DictationWorkflowCoordinator.toggleAction(for: state)
    }

    static func escapeAction(for state: DictationState) -> EscapeAction {
        DictationWorkflowCoordinator.escapeAction(for: state)
    }

    static func shouldHandleRecorderStopCallback(for state: DictationState) -> Bool {
        DictationWorkflowCoordinator.shouldHandleRecorderStopCallback(for: state)
    }

    static func shouldHandleTranscriptionCallback(for state: DictationState) -> Bool {
        DictationWorkflowCoordinator.shouldHandleTranscriptionCallback(for: state)
    }

    static func initialPasteDisposition(clipboardWriteSucceeded: Bool) -> PasteDisposition {
        DictationWorkflowCoordinator.initialPasteDisposition(clipboardWriteSucceeded: clipboardWriteSucceeded)
    }

    static func executionPasteDisposition(postEventAccessGranted: Bool) -> PasteDisposition {
        DictationWorkflowCoordinator.executionPasteDisposition(postEventAccessGranted: postEventAccessGranted)
    }

    static func pasteDisposition(clipboardWriteSucceeded: Bool, canAutoPaste: Bool) -> PasteDisposition {
        DictationWorkflowCoordinator.pasteDisposition(
            clipboardWriteSucceeded: clipboardWriteSucceeded,
            canAutoPaste: canAutoPaste
        )
    }

    static func postEventDeniedHandling(openedSystemSettings: Bool) -> PostEventDeniedHandling {
        DictationWorkflowCoordinator.postEventDeniedHandling(openedSystemSettings: openedSystemSettings)
    }

    static func installLocationCategory(for bundleURL: URL) -> String {
        let path = bundleURL.resolvingSymlinksInPath().standardizedFileURL.path

        if path.hasPrefix("/Applications/") {
            return "applications"
        }
        if path.contains("/DerivedData/") {
            return "derived_data"
        }
        return "other"
    }

    static func isEligibleForLaunchAtLoginRegistration(bundleURL: URL) -> Bool {
        installLocationCategory(for: bundleURL) == "applications"
    }

    static func shouldRepairLaunchAtLoginRegistration(
        bundleURL: URL,
        isLaunchAtLoginRegistered: Bool
    ) -> Bool {
        isLaunchAtLoginRegistered && !isEligibleForLaunchAtLoginRegistration(bundleURL: bundleURL)
    }
}

#if DEBUG
private enum QARenderRunner {
    /// `scale` 1 draws the panel as a standard-resolution monitor shows it (the
    /// Mac mini's is 1920×1080 at 1x), where a half-point line can vanish. It
    /// renders the panel only and puts nothing on screen; Settings at 1x is
    /// `--qa-window`, because SwiftUI's on-screen drawing differs from this.
    /// The live waveform as the panel draws it 60 times a second, fed 128 ms
    /// buffers of real audio (`pcmFile`: 16 kHz mono 16-bit, little-endian) on
    /// the recorder's schedule, as numbered PNGs: its motion, judged without
    /// putting anything on screen.
    static func renderMotion(to dir: URL, pcmFile: URL, seconds: Double = 5) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let data = (try? Data(contentsOf: pcmFile)) ?? Data()
        let samples = data.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }
        let bufferFrames = 2048
        let bars = WaveformBarsView(frame: NSRect(x: 0, y: 0, width: 190, height: 34))
        bars.reset(mode: .recording)
        var readings = WaveformReadings(endingAt: 0)
        var delivered = 0
        for frame in 0..<Int(seconds * 60) {
            let now = Double(frame) / 60
            while (delivered + 1) * bufferFrames <= samples.count, Double((delivered + 1) * bufferFrames) / 16_000 <= now {
                let start = delivered * bufferFrames
                samples[start..<start + bufferFrames].withUnsafeBufferPointer {
                    readings.append(samples: $0, sampleRate: 16_000, endingAt: Double(start + bufferFrames) / 16_000, scale: .mic)
                }
                delivered += 1
            }
            bars.show(readings, at: now - WaveformReadings.displayLag)
            guard let rep = bars.bitmapImageRepForCachingDisplay(in: bars.bounds) else { continue }
            bars.cacheDisplay(in: bars.bounds, to: rep)
            let name = String(format: "frame-%04d.png", frame)
            try? rep.representation(using: .png, properties: [:])?.write(to: dir.appendingPathComponent(name))
        }
    }

    static func run(to dir: URL, scale: Int = 2) {
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let panelOnly = scale == 1
        let panel = FloatingPanel()
        if !panelOnly { panel.show() }

        func capture2xRep(_ view: NSView) -> NSBitmapImageRep? {
            view.layoutSubtreeIfNeeded()
            view.displayIfNeeded()
            let bounds = view.bounds
            let pxW = max(1, Int(ceil(bounds.width)) * scale)
            let pxH = max(1, Int(ceil(bounds.height)) * scale)
            guard let rep = NSBitmapImageRep(
                bitmapDataPlanes: nil,
                pixelsWide: pxW,
                pixelsHigh: pxH,
                bitsPerSample: 8,
                samplesPerPixel: 4,
                hasAlpha: true,
                isPlanar: false,
                colorSpaceName: .deviceRGB,
                bytesPerRow: 0,
                bitsPerPixel: 0
            ) else { return nil }
            rep.size = bounds.size
            view.cacheDisplay(in: bounds, to: rep)
            return rep
        }

        func snapView2x(_ view: NSView, _ name: String) {
            guard let rep = capture2xRep(view) else { return }
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: dir.appendingPathComponent(name))
            }
            print("SNAP \(name) pt=\(Int(view.bounds.width))x\(Int(view.bounds.height)) px=\(rep.pixelsWide)x\(rep.pixelsHigh)")
        }

        let sampleLevels: [CGFloat] = (0..<48).map { i in
            let t = Double(i) / 47.0
            let env = sin(t * .pi)
            let raw = 0.16 + 0.72 * abs(sin(Double(i) * 0.52 + 0.4)) * (0.45 + 0.55 * env)
            return CGFloat(min(0.95, raw))
        }

        // s01: Starting mic (fixed 320x86, muted gray dot + Starting… + Esc)
        panel.waveformView.applyQASnapshot(mic: .starting(captionShown: true))
        snapView2x(panel.waveformView, "s01_panel_starting_mic.png")

        // s01n: No sound 3 s after the start (dotted line, grey 0:00, amber symbol + the mic's name)
        panel.waveformView.applyQASnapshot(mic: .noSound(.start), micName: "Desk Mic (A02)")
        snapView2x(panel.waveformView, "s01n_panel_no_sound_start.png")

        // s01m: No sound mid-take, two parts done (timer runs, bars flat after the dropout)
        let droppedLevels = sampleLevels.enumerated().map { $0.offset < 30 ? $0.element : 0 }
        panel.waveformView.applyQASnapshot(
            mic: .noSound(.mid), micName: "Desk Mic (A02)",
            recordingLevels: droppedLevels, durationSeconds: 614, completedParts: 2
        )
        snapView2x(panel.waveformView, "s01m_panel_no_sound_mid.png")

        // s01l: A long mic name, to see where it's cut
        panel.waveformView.applyQASnapshot(mic: .noSound(.start), micName: "MacBook Pro Microphone (External USB Audio Interface)")
        snapView2x(panel.waveformView, "s01l_panel_no_sound_long_name.png")

        // s02: Recording (Ember 320x86, vermilion hairlines + 31pt timer + Recording + esc)
        panel.waveformView.applyQASnapshot(recordingLevels: sampleLevels, durationSeconds: 14)
        snapView2x(panel.waveformView, "s02_panel_recording.png")

        // s02b: Long recording with 2 background parts transcribed (tick beside timer)
        panel.waveformView.applyQASnapshot(recordingLevels: sampleLevels, durationSeconds: 614, completedParts: 2)
        snapView2x(panel.waveformView, "s02b_panel_recording_parts.png")

        // s03: Transcribing (Ember 320x86, the take's held hairlines with a light sweeping over + Transcribing + esc)
        panel.waveformView.applyQASnapshot(processingLevels: sampleLevels, durationSeconds: 14)
        snapView2x(panel.waveformView, "s03_panel_transcribing.png")

        // s04: Copied (same 320x86, settled hairlines + white check + Copied)
        panel.waveformView.applyQASnapshot(settledLevels: sampleLevels, durationSeconds: 14)
        panel.waveformView.showNotice(AppStrings.Panel.copiedToClipboard, tone: .success)
        snapView2x(panel.waveformView, "s04_panel_copied.png")

        // s04n: No speech (dotted line, no symbol, nothing to retry)
        panel.waveformView.applyQASnapshot(settledLevels: [], durationSeconds: 3)
        panel.waveformView.showNotice(SharedStrings.noSpeech, tone: .quiet)
        snapView2x(panel.waveformView, "s04n_panel_no_speech.png")

        // s05: Auto-paste blocked (same 320x86, settled hairlines + white check + Copied · press ⌘V)
        panel.waveformView.applyQASnapshot(settledLevels: sampleLevels, durationSeconds: 14)
        panel.waveformView.showNotice(AppStrings.Panel.copiedToClipboardAutoPasteDenied, tone: .success)
        snapView2x(panel.waveformView, "s05_panel_copied_autopaste_blocked.png")

        // s05b: Discarded long take with Undo pill
        panel.waveformView.showDiscarded(duration: 127)
        snapView2x(panel.waveformView, "s05b_panel_discarded_undo.png")

        // s06: Error with single Retry pill (same 320x86, frozen dimmed bars + orange dot + Check connection + Retry)
        panel.waveformView.applyQASnapshot(settledLevels: sampleLevels, durationSeconds: 14)
        panel.waveformView.showError(GroqError.networkUnavailable.presentation.message, action: .retry)
        snapView2x(panel.waveformView, "s06_panel_error_retry.png")

        // s06n: Stop on a take with no sound (stays until Esc or a new take)
        panel.waveformView.applyQASnapshot(settledLevels: [], durationSeconds: 0)
        panel.waveformView.showNotice(SharedStrings.noSound(from: "Desk Mic (A02)"), tone: .attention)
        snapView2x(panel.waveformView, "s06n_panel_no_sound_stopped.png")

        // s07: Error with single Settings pill
        panel.waveformView.applyQASnapshot(settledLevels: [], durationSeconds: 0)
        panel.waveformView.showError(GroqError.invalidKey.presentation.message, action: .settings)
        snapView2x(panel.waveformView, "s07_panel_error_settings.png")

        // s08: Recording panel over light backdrop
        panel.waveformView.applyQASnapshot(recordingLevels: sampleLevels, durationSeconds: 14)
        let lightBackdrop = renderOverLightBackdrop(panelView: panel.waveformView)
        snapView2x(lightBackdrop, "s08_panel_over_light_bg.png")

        if panelOnly { return }
        panel.dismiss()

        // s09 & s10: Settings in Dark (healthy — permissions section hidden!) & Light (missing Accessibility — only that row shown!)
        NSApp.activate(ignoringOtherApps: true)
        let qaController = makeQAController(engine: .gemini, keysSaved: true)

        let allGranted = PermissionService.Snapshot(
            microphone: .authorized,
            accessibility: .trusted,
            listenEvent: .granted,
            postEvent: .granted
        )
        let retoggleNeeded = PermissionService.Snapshot(
            microphone: .authorized,
            accessibility: .trusted,
            listenEvent: .granted,
            postEvent: .denied
        )

        for (appearanceName, snapshot, filename) in [
            (NSAppearance.Name.darkAqua, allGranted, "s09_settings_dark.png"),
            (NSAppearance.Name.aqua, retoggleNeeded, "s10_settings_light.png")
        ] {
            let win = SetupWindow(
                configurationController: qaController,
                enableLiveMicPreview: false
            )
            win.applyQAOverrides(permissions: snapshot, meterLevel: 0.62)
            win.appearance = NSAppearance(named: appearanceName)
            win.makeKeyAndOrderFront(nil)
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
            if let frameView = win.contentView?.superview {
                snapView2x(frameView, filename)
            }
            win.orderOut(nil)
        }

        // s11 & s12: Menu bar snapshots (healthy idle vs attention + retry + copy original)
        let idleMenu = AppShellCoordinator.buildStatusMenu(
            attentionBanner: .none,
            dictationState: .idle,
            hasOriginalTranscript: false,
            launchAtLogin: .init(isEnabled: true, isOn: true),
            target: nil
        )
        snapView2x(renderMenuSnapshot(menu: idleMenu), "s11_menu_idle.png")

        let attentionMenu = AppShellCoordinator.buildStatusMenu(
            attentionBanner: .permissionsNeeded,
            dictationState: .error(.retryable),
            hasOriginalTranscript: true,
            launchAtLogin: .init(isEnabled: true, isOn: true),
            target: nil
        )
        snapView2x(renderMenuSnapshot(menu: attentionMenu), "s12_menu_attention.png")
    }

    private static func makeQAController(engine: TranscriptionEngine, keysSaved: Bool) -> SetupConfigurationController {
        SetupConfigurationController(
            loadAPIKey: { keysSaved ? "gsk_example_placeholder_key_for_qa" : nil },
            loadSelectedMicrophoneID: { "BlackHole2ch_UID" },
            loadInputDevices: {
                [
                    AudioDevice(uid: "BlackHole2ch_UID", name: "BlackHole 2ch", deviceID: 1),
                    AudioDevice(uid: "KG33_UID", name: "KG-33", deviceID: 2)
                ]
            },
            saveAPIKey: { _ in },
            savePreferences: { _ in },
            loadSpellingFixes: {
                "Celedom: Celadon, Celedon\nGroqDictate: grog dictate, grok dictate\nGroq: grog, grok"
            },
            loadTranscriptionEngine: { engine },
            loadGeminiAPIKey: { keysSaved ? "AQ.example_placeholder_gemini_key_qa7f" : nil }
        )
    }

    /// Keeps Settings open behind every other window, without activating, so
    /// its real on-screen pixels can be captured by window id (SwiftUI's own
    /// drawing differs from an offscreen render at 1x).
    static func holdSettingsWindow(
        dark: Bool, needsPermission: Bool, testing: Bool, engine: TranscriptionEngine, keysSaved: Bool, seconds: TimeInterval
    ) {
        let granted = PermissionService.Snapshot(
            microphone: .authorized, accessibility: .trusted, listenEvent: .granted, postEvent: .granted
        )
        let retoggle = PermissionService.Snapshot(
            microphone: .authorized, accessibility: .trusted, listenEvent: .granted, postEvent: .denied
        )
        let win = SetupWindow(configurationController: makeQAController(engine: engine, keysSaved: keysSaved), enableLiveMicPreview: false)
        win.applyQAOverrides(permissions: needsPermission ? retoggle : granted, meterLevel: testing ? 0.62 : nil)
        win.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        win.level = .normal
        win.orderBack(nil)
        win.clearInitialFocusIfKeySaved()
        print("WINDOW pid=\(ProcessInfo.processInfo.processIdentifier) id=\(win.windowNumber)")
        fflush(stdout)
        RunLoop.current.run(until: Date().addingTimeInterval(seconds))
        win.orderOut(nil)
    }

    private static func renderOverLightBackdrop(panelView: NSView) -> NSView {
        let pad: CGFloat = 24
        let size = NSSize(width: panelView.bounds.width + pad * 2, height: panelView.bounds.height + pad * 2)
        let host = NSView(frame: NSRect(origin: .zero, size: size))
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor(calibratedWhite: 0.96, alpha: 1.0).cgColor

        for row in 0..<5 {
            let line = NSView(frame: NSRect(
                x: 18,
                y: size.height - 26 - CGFloat(row) * 24,
                width: size.width - 36 - CGFloat((row % 3) * 44),
                height: 10
            ))
            line.wantsLayer = true
            line.layer?.cornerRadius = 4
            line.layer?.backgroundColor = NSColor(calibratedWhite: 0.87, alpha: 1.0).cgColor
            host.addSubview(line)
        }

        panelView.layoutSubtreeIfNeeded()
        panelView.displayIfNeeded()
        let img = NSImage(size: panelView.bounds.size)
        if let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(panelView.bounds.width) * 2,
            pixelsHigh: Int(panelView.bounds.height) * 2,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) {
            rep.size = panelView.bounds.size
            panelView.cacheDisplay(in: panelView.bounds, to: rep)
            img.addRepresentation(rep)
        }
        let imgView = NSImageView(frame: NSRect(x: pad, y: pad, width: panelView.bounds.width, height: panelView.bounds.height))
        imgView.image = img
        imgView.wantsLayer = true
        imgView.layer?.shadowColor = NSColor.black.cgColor
        imgView.layer?.shadowOpacity = 0.28
        imgView.layer?.shadowRadius = 12
        imgView.layer?.shadowOffset = CGSize(width: 0, height: -4)
        host.addSubview(imgView)
        return host
    }

    private static func renderMenuSnapshot(menu: NSMenu) -> NSView {
        let menuFont = NSFont.menuFont(ofSize: 13)
        let maxTitleW = menu.items
            .filter { !$0.isSeparatorItem }
            .map { ceil(($0.title as NSString).size(withAttributes: [.font: menuFont]).width) }
            .max() ?? 160
        let width: CGFloat = max(248, maxTitleW + 68)
        var totalH: CGFloat = 12
        for item in menu.items {
            totalH += item.isSeparatorItem ? 9 : 24
        }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: totalH))
        container.wantsLayer = true
        container.layer?.cornerRadius = 10
        container.layer?.backgroundColor = NSColor(calibratedWhite: 0.14, alpha: 0.96).cgColor
        container.layer?.borderWidth = 1
        container.layer?.borderColor = NSColor(calibratedWhite: 1.0, alpha: 0.14).cgColor

        var y = totalH - 6
        for item in menu.items {
            if item.isSeparatorItem {
                y -= 5
                let sep = NSView(frame: NSRect(x: 10, y: y, width: width - 20, height: 1))
                sep.wantsLayer = true
                sep.layer?.backgroundColor = NSColor(calibratedWhite: 1.0, alpha: 0.12).cgColor
                container.addSubview(sep)
                y -= 4
                continue
            }
            y -= 24
            if item.state == .on {
                let check = NSTextField(labelWithString: "✓")
                check.font = NSFont.menuFont(ofSize: 12)
                check.textColor = NSColor(calibratedWhite: 0.90, alpha: 1)
                check.frame = NSRect(x: 8, y: y + 3, width: 14, height: 18)
                container.addSubview(check)
            }
            let title = NSTextField(labelWithString: item.title)
            title.font = menuFont
            title.textColor = item.isEnabled ? NSColor(calibratedWhite: 0.94, alpha: 1) : NSColor(calibratedWhite: 0.52, alpha: 1)
            title.frame = NSRect(x: 24, y: y + 3, width: width - 58, height: 18)
            container.addSubview(title)

            if !item.keyEquivalent.isEmpty {
                let right = NSTextField(labelWithString: "⌘" + item.keyEquivalent.uppercased())
                right.font = NSFont.menuFont(ofSize: 12)
                right.alignment = .right
                right.textColor = NSColor(calibratedWhite: 0.56, alpha: 1)
                right.frame = NSRect(x: width - 48, y: y + 4, width: 34, height: 16)
                container.addSubview(right)
            }
        }
        return container
    }
}
#endif

#if DEBUG
let args = CommandLine.arguments
if args.count >= 3, args[1] == "--qa-render" {
    let app = NSApplication.shared
    let scale = args.contains("1x") ? 1 : 2
    app.setActivationPolicy(scale == 1 ? .accessory : .regular)
    QARenderRunner.run(to: URL(fileURLWithPath: args[2], isDirectory: true), scale: scale)
    exit(0)
}
if args.count >= 4, args[1] == "--qa-motion" {
    NSApplication.shared.setActivationPolicy(.accessory)
    QARenderRunner.renderMotion(to: URL(fileURLWithPath: args[2], isDirectory: true), pcmFile: URL(fileURLWithPath: args[3]))
    exit(0)
}
if args.count >= 2, args[1] == "--qa-window" {
    let app = NSApplication.shared
    app.setActivationPolicy(.accessory)
    QARenderRunner.holdSettingsWindow(
        dark: !args.contains("light"),
        needsPermission: args.contains("permission"),
        testing: args.contains("testing"),
        engine: args.contains("groq") ? .groq : .gemini,
        keysSaved: !args.contains("nokey"),
        seconds: 45
    )
    exit(0)
}
#endif

let app = NSApplication.shared
app.setActivationPolicy(.accessory)
let delegate = AppDelegate()
app.delegate = delegate
app.run()
