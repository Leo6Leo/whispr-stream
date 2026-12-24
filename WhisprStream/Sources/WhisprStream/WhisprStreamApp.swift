import AppKit
import AVFoundation
import Combine
import SwiftUI

struct DeferredTranscriptDelivery: Equatable {
    let text: String
    let adjustForCursor: Bool
    var reviews: [DictationReview] = []
}

struct TranscriptDeliveryGate {
    private(set) var pending: DeferredTranscriptDelivery?

    mutating func submit(
        _ delivery: DeferredTranscriptDelivery,
        whileContextIsResolving: Bool
    ) -> DeferredTranscriptDelivery? {
        guard whileContextIsResolving else {
            pending = nil
            return delivery
        }
        pending = delivery
        return nil
    }

    mutating func takePending() -> DeferredTranscriptDelivery? {
        defer { pending = nil }
        return pending
    }

    mutating func reset() {
        pending = nil
    }
}

@main
enum Main {
    static func main() {
        if TriggerShortcutE2E.isRequested {
            TriggerShortcutE2E.run()
            return
        }

        if ContextAwareCapitalizationE2E.isRequested {
            ContextAwareCapitalizationE2E.run()
            return
        }

        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)  // menu bar only, no Dock icon
        app.run()
    }
}

private final class StatusUpdateDotView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)

        NSColor.white.withAlphaComponent(0.95).setFill()
        NSBezierPath(ovalIn: bounds).fill()

        NSColor.controlAccentColor.setFill()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 1, dy: 1)).fill()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = AppState()
    private lazy var settings = Settings.shared
    private let windows = AppWindows()
    private let runtime = RuntimeManager.shared
    private let updates = AppUpdateManager()
    private let updatePromptPolicy = AppUpdatePromptPolicy()

    private var panel: HUDPanel!
    private var statusItem: NSStatusItem!
    private var statusUpdateDot: StatusUpdateDotView?
    private var updateStatusObservation: AnyCancellable?
    private var launchReadinessObservation: AnyCancellable?
    private var engineHealthObservation: AnyCancellable?
    private var isShowingEngineRepairAlert = false
    private var promptedEngineRepairReason: String?
    private var periodicUpdateTimer: Timer?
    private var initialUpdateCheckWork: DispatchWorkItem?
    private let capture = AudioCapture()
    private let performanceMonitor = SystemPerformanceMonitor()
    private let systemCapture = SystemAudioCapture()
    private let sourceToggleTap = SourceToggleKeyTap()
    private var hotkey: HotKeyMonitor!
    private var asr: ASRService!
    private var dismissWork: DispatchWorkItem?
    private var isASRReady = false
    private var speechEngineGeneration = 0
    private var speechEngineStartedAt: TimeInterval?
    private var speechEngineStartupWork: DispatchWorkItem?
    private var shouldShowFirstDictationCoach = false
    private var precedingTextAtDictationStart: String?
    private var resolvedPrecedingText: String?
    private var hasResolvedPrecedingText = false
    private var isResolvingPrecedingText = false
    private var transcriptDeliveryGate = TranscriptDeliveryGate()
    private var cursorContextGeneration = 0
    private var activeCursorContextGeneration: Int?
    private var reviewPanel: DictationReviewPanel?
    private var reviewTarget: TextInserter.ReviewTarget?
    private var pendingTranscriptDeliveries = 0
    private var needsCursorSnapshotAfterDelivery = false
    /// Passive correction capture: the utterance audio is kept only until the
    /// destination field settles, and is written to disk only with a correction.
    private let utteranceAudio = ReviewAudioBuffer()
    /// The raw transcript and audio of the utterance whose transcript is being
    /// delivered. Snapshotted when the final result arrives, because the next
    /// dictation may begin (and restart `utteranceAudio`) before the paste
    /// completion that starts the correction watch has run.
    private struct CapturedUtterance {
        let rawTranscript: String
        let audio: Data
    }
    private var capturedUtterance: CapturedUtterance?
    private var correctionCapture: CorrectionCaptureSession?
    /// Start-of-utterance timing, logged once per dictation: when the first
    /// microphone buffer arrived and when the first preview became visible.
    private var dictationStartedAt: Date?
    private var loggedFirstBuffer = false
    private var loggedFirstPreview = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        // The updater retains its rollback copy until this process proves that
        // AppKit reached the application delegate and stays alive briefly.
        // Read the parent before signalling: the helper that spawned us exits
        // shortly after it sees the health token.
        let parentProcess = getppid()
        let launchedByUpdater = UpdateLaunchHealth.signalIfRequested()
        // A pre-1.0.4 helper spawned us as its child, which leaves the
        // microphone charged to the exited previous version; relaunch once
        // through LaunchServices after that helper has finished.
        UpdateRelaunch.performIfNeeded(launchedByUpdater: launchedByUpdater, parentProcess: parentProcess)
        mergeCrossBuildContentIfNeeded()
        panel = HUDPanel(state: state)
        performanceMonitor.onChange = { [weak self] condition in
            guard let self else { return }
            self.state.updatePerformanceCondition(condition)
            Log.write("system performance condition: \(condition.logValue)")
        }
        performanceMonitor.start()
        state.onDictationLimitReached = { [weak self] in
            guard let self else { return }
            self.hotkey.cancelActiveDictation()
            self.endDictation()
        }
        setUpStatusItem()
        setUpUpdateMonitoring()
        // After hours of idle the first decode runs on evicted weights and
        // cold kernels (measured ~650 ms instead of ~120 ms). Wake and unlock
        // are the moments a long idle ends, so re-warm once there; the engine
        // never runs idle inference on its own.
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        workspaceCenter.addObserver(
            self, selector: #selector(rewarmSpeechEngine),
            name: NSWorkspace.didWakeNotification, object: nil
        )
        // A locked screen or a session switched away cannot receive dictated
        // text, so dictation is suspended there instead of keeping the
        // microphone hot with nowhere for the transcript to go.
        workspaceCenter.addObserver(
            self, selector: #selector(handleSessionLock),
            name: NSWorkspace.sessionDidResignActiveNotification, object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleSessionLock),
            name: Notification.Name("com.apple.screenIsLocked"), object: nil
        )
        workspaceCenter.addObserver(
            self, selector: #selector(handleSessionUnlock),
            name: NSWorkspace.sessionDidBecomeActiveNotification, object: nil
        )
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(handleSessionUnlock),
            name: Notification.Name("com.apple.screenIsUnlocked"), object: nil
        )

        let trusted = AXIsProcessTrusted()
        Log.write("launch: accessibility=\(trusted ? "granted" : "DENIED") "
                  + "onboarded=\(settings.hasCompletedOnboarding) "
                  + "coachPending=\(settings.needsFirstDictationCoach) "
                  + "developerTestMode=\(DeveloperTestMode.isEnabled)")
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(openDeveloperTestSetup),
            name: .whisprDeveloperTestModeActivated,
            object: nil
        )

        if !settings.hasCompletedOnboarding {
            // The guide handles engine install, model download, and permissions
            // itself, and starts the engine through its callback.
            showOnboarding()
        } else if runtime.isReady, ModelCatalog.state(for: settings.model).isInstalled {
            beginOnboardedSession()
        } else if runtime.phase == .checking {
            // RuntimeManager.init started an async health check; isReady stays
            // false until it finishes, so deciding now would reopen the setup
            // guide on every launch. Decide once the check settles.
            launchReadinessObservation = runtime.$phase
                .removeDuplicates()
                .sink { [weak self] phase in
                    guard let self, phase != .checking else { return }
                    self.launchReadinessObservation = nil
                    // @Published emits from willSet; re-read state after commit.
                    DispatchQueue.main.async { self.resumeLaunchAfterRuntimeCheck() }
                }
        } else {
            presentSetupUnlessEngineNeedsRepair()
        }
        observeEngineHealth()

        if settings.hasCompletedOnboarding {
            scheduleInitialUpdateCheck()
        }

        // System Settings can change the login item behind our back, so the
        // stored preference follows the system instead of fighting it. Sync
        // before installing the hook so launch never re-applies a no-op.
        syncLaunchAtLoginFromSystem()
        settings.onLaunchAtLoginChange = { [weak self] in
            // Apply outside didSet: a nested set inside the observer would
            // skip it, which matters when the system rejects the change and
            // the preference has to revert.
            Task { @MainActor in self?.applyLaunchAtLoginPreference() }
        }
    }

    private func mergeCrossBuildContentIfNeeded() {
        do {
            guard let pending = try LegacyPreferencesMigration.pendingPlan() else { return }
            LegacyPreferencesMigration.apply(pending)
            let summary = pending.summary
            Log.write(
                "cross-build content merge completed: "
                    + "vocabularyAdded=\(summary.vocabularyAdded) "
                    + "shortcutsAdded=\(summary.shortcutsAdded) "
                    + "shortcutConflictsSkipped=\(summary.shortcutConflictsSkipped) "
                    + "invalidShortcutsSkipped=\(summary.invalidShortcutsSkipped)"
            )
        } catch {
            // A malformed counterpart must never overwrite the current domain.
            Log.write("cross-build content merge failed: \(error)")
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Returning from System Settings is the only reliable signal that an
        // Accessibility grant may have changed. A pending coach survives the
        // permission-skip path and is retried here.
        presentFirstDictationCoachIfReady()
        refreshStatusMenu()
        // The same return trip is when a login item toggled in System Settings
        // becomes visible to us.
        syncLaunchAtLoginFromSystem()
    }

    // Launching the app while it is already running opens Settings instead
    // of doing nothing.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        windows.showSettings(settings, runtime: runtime, updates: updates)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        NotificationCenter.default.removeObserver(self, name: .whisprDeveloperTestModeActivated, object: nil)
        initialUpdateCheckWork?.cancel()
        periodicUpdateTimer?.invalidate()
        updateStatusObservation?.cancel()
        launchReadinessObservation?.cancel()
        engineHealthObservation?.cancel()
        stopCapture()
        state.stopDictationTimer()
        hotkey?.stop()
        speechEngineStartupWork?.cancel()
        asr?.shutdown()
    }

    // MARK: - Wiring

    private func presentSetup() {
        showOnboarding()
    }

    /// The post-onboarding launch path: warm the engine and prompt for the
    /// permissions onboarding would otherwise request itself.
    private func beginOnboardedSession() {
        queueFirstDictationCoachIfNeeded()
        startSpeechEngine()
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] _ in
            Task { @MainActor in self?.presentFirstDictationCoachIfReady() }
        }
        if !AXIsProcessTrusted() { HotKeyMonitor.ensureAccessibility() }
    }

    private func resumeLaunchAfterRuntimeCheck() {
        if runtime.isReady, ModelCatalog.state(for: settings.model).isInstalled {
            beginOnboardedSession()
        } else {
            presentSetupUnlessEngineNeedsRepair()
        }
    }

    /// After setup, an engine that is not usable belongs to the health
    /// observer: it raises the repair alert, or starts the engine once a
    /// check or repair succeeds. That includes a check still in flight;
    /// Engine settings re-runs it, and reading that as "not broken" here
    /// reopened the whole guide behind the alert. The guide remains the
    /// path for a missing model.
    private func presentSetupUnlessEngineNeedsRepair() {
        if settings.hasCompletedOnboarding, !runtime.isDeveloperTestMode, !runtime.isReady { return }
        presentSetup()
    }

    // MARK: - Engine health

    /// Watches the engine for the whole session: a failed health check at
    /// launch, or an integrity failure found when dictation starts, raises
    /// one alert; a finished repair starts the engine without a relaunch.
    private func observeEngineHealth() {
        var previous: RuntimeManager.Phase?
        engineHealthObservation = runtime.$phase
            .removeDuplicates()
            .sink { [weak self] phase in
                let before = previous
                previous = phase
                // @Published emits from willSet; act after the commit.
                DispatchQueue.main.async { self?.engineHealthChanged(from: before, to: phase) }
            }
    }

    private func engineHealthChanged(from previous: RuntimeManager.Phase?, to phase: RuntimeManager.Phase) {
        guard settings.hasCompletedOnboarding, !runtime.isDeveloperTestMode else { return }
        if phase == .ready {
            promptedEngineRepairReason = nil
            if previous != nil, asr == nil, runtime.isReady {
                if ModelCatalog.state(for: settings.model).isInstalled {
                    Log.write("speech engine became ready; starting it")
                    startSpeechEngine()
                } else {
                    presentSetup()
                }
            }
            return
        }
        guard RuntimeManager.shouldPromptForRepair(from: previous, to: phase),
              let reason = phase.repairReason,
              // Opening Engine settings re-runs the check and lands on the
              // same failure; ask once until the engine has worked again.
              reason != promptedEngineRepairReason else { return }
        promptedEngineRepairReason = reason
        presentEngineRepairAlert(reason: reason)
    }

    private func presentEngineRepairAlert(reason: String) {
        guard !isShowingEngineRepairAlert else { return }
        isShowingEngineRepairAlert = true
        defer { isShowingEngineRepairAlert = false }
        Log.write("speech engine needs repair: \(reason)")

        let alert = NSAlert()
        alert.messageText = "The Speech Engine Needs Repair"
        alert.informativeText = reason
            + "\n\nDictation is unavailable until it is repaired. Your model, settings, and vocabulary are kept."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Repair…")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            windows.showSettings(settings, runtime: runtime, updates: updates, section: .engine)
        }
    }

    private func showOnboarding() {
        windows.showOnboarding(
            settings: settings,
            runtime: runtime,
            onPrerequisitesReady: { [weak self] in self?.startSpeechEngine() }
        ) { [weak self] in
            guard let self else { return }
            self.settings.hasCompletedOnboarding = true
            self.startSpeechEngine()
            self.queueFirstDictationCoachIfNeeded()
            self.scheduleInitialUpdateCheck()
        }
    }

    // MARK: - App updates

    private func setUpUpdateMonitoring() {
        updateStatusObservation = updates.$status
            .removeDuplicates()
            .sink { [weak self] status in
                self?.handleUpdateStatus(status)
            }

        periodicUpdateTimer = Timer.scheduledTimer(
            withTimeInterval: 6 * 60 * 60,
            repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.checkForUpdatesIfAppropriate() }
        }
    }

    private func scheduleInitialUpdateCheck() {
        initialUpdateCheckWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.checkForUpdatesIfAppropriate()
        }
        initialUpdateCheckWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    private func checkForUpdatesIfAppropriate() {
        guard settings.hasCompletedOnboarding else { return }
        switch updates.status {
        case .idle, .upToDate, .failed:
            updates.checkForUpdates()
        case .checking, .available, .downloading, .installing:
            break
        }
    }

    private func handleUpdateStatus(_ status: AppUpdateManager.Status) {
        // `@Published` delivers from `willSet`, so `updates.status` still holds
        // the previous value while this callback is running. Use the emitted
        // value directly to keep the badge and menu in sync on the first frame.
        refreshStatusMenu(using: status)
        if case .available = status { scheduleAutomaticUpdatePrompt() }
    }

    private func scheduleAutomaticUpdatePrompt() {
        // Wait until @Published has committed the status and any enclosing
        // cancellation/error handler has finished changing dictation state.
        DispatchQueue.main.async { [weak self] in
            self?.presentAutomaticUpdateIfPossible()
        }
    }

    private func presentAutomaticUpdateIfPossible() {
        let isBusy = state.phase != .idle || reviewPanel != nil
            || activeCursorContextGeneration != nil || pendingTranscriptDeliveries > 0
        guard settings.hasCompletedOnboarding,
              case let .available(release) = updates.status,
              updatePromptPolicy.shouldPresent(version: release.version, isBusy: isBusy)
        else { return }

        updatePromptPolicy.markPresented(version: release.version)
        windows.showUpdatePrompt(updates: updates)
    }

    private func queueFirstDictationCoachIfNeeded() {
        guard FirstDictationCoachPolicy.shouldOffer(
            needsFirstDictationCoach: settings.needsFirstDictationCoach,
            isDeveloperFirstRunSimulation: DeveloperTestMode.isEnabled
        ) else { return }
        shouldShowFirstDictationCoach = true
        presentFirstDictationCoachIfReady()
    }

    private func presentFirstDictationCoachIfReady() {
        guard FirstDictationCoachPolicy.shouldPresent(
            isQueued: shouldShowFirstDictationCoach,
            isSpeechEngineReady: isASRReady,
            hasMicrophonePermission: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized,
            hasAccessibilityPermission: AXIsProcessTrusted()
        ) else { return }
        markFirstDictationCoachHandled()
        windows.showFirstDictationCoach(
            shortcut: settings.triggerShortcut,
            mode: settings.activationMode
        )
    }

    private func markFirstDictationCoachHandled() {
        shouldShowFirstDictationCoach = false
        settings.needsFirstDictationCoach = false
    }

    private func startSpeechEngine() {
        guard asr == nil else { return }
        isASRReady = false

        // Keep input available even when startup fails, so the next press can
        // retry. Reuse the monitor instead of leaving old global hooks behind.
        if hotkey == nil {
            hotkey = HotKeyMonitor(
                shortcut: settings.triggerShortcut,
                mode: settings.activationMode
            )
        }
        hotkey.onStart = { [weak self] in
            guard let self, self.beginDictation() else { return false }
            if self.shouldShowFirstDictationCoach {
                self.markFirstDictationCoachHandled()
            }
            self.windows.dismissFirstDictationCoach()
            return true
        }
        hotkey.onStop = { [weak self] in self?.endDictation() }
        settings.onHotKeyConfigurationChange = { [weak self] in
            guard let self else { return }
            self.hotkey.rebind(
                shortcut: self.settings.triggerShortcut,
                mode: self.settings.activationMode
            )
            self.refreshStatusMenu()
        }
        settings.onTriggerShortcutCaptureChange = { [weak self] capturing in
            guard let hotkey = self?.hotkey else { return }
            hotkey.setSuspendedForShortcutCapture(capturing)
        }
        hotkey.setSuspendedForShortcutCapture(settings.isCapturingTriggerShortcut)
        settings.onContextChange = { [weak self] terms in self?.asr?.setContext(terms) }
        settings.onLearningChange = { [weak self] in self?.refreshLearnedContext() }
        CorrectionStore.shared.onChange = { [weak self] in self?.refreshLearnedContext() }
        settings.onModelChange = { [weak self] _ in self?.reloadASR() }
        settings.onShortUtteranceLanguageChange = { [weak self] _ in self?.reloadASR() }
        let onBuffer: (Data, Float) -> Void = { [weak self] pcm, level in
            self?.asr?.sendAudio(pcm)
            self?.utteranceAudio.append(pcm)
            DispatchQueue.main.async {
                guard let self, self.state.phase == .listening else { return }
                if !self.loggedFirstBuffer, let started = self.dictationStartedAt {
                    self.loggedFirstBuffer = true
                    Log.write("first audio buffer \(Int(Date().timeIntervalSince(started) * 1000))ms after dictation start")
                }
                self.state.level = self.state.level * 0.55 + CGFloat(level) * 0.45
            }
        }
        capture.onBuffer = onBuffer
        systemCapture.onBuffer = onBuffer
        capture.onFailure = { [weak self] error in
            guard let self, self.state.phase == .listening else { return }
            Log.write("microphone capture stopped: \(error.localizedDescription)")
            self.failSpeechEngine("Microphone unavailable")
        }
        sourceToggleTap.onToggle = { [weak self] in self?.toggleAudioSource() }
        systemCapture.onFailure = { [weak self] error in
            guard let self, self.state.phase == .listening else { return }
            Log.write("system audio capture stopped: \(error.localizedDescription)")
            self.failSpeechEngine("System audio unavailable")
        }

        do {
            try launchSpeechEngine()
        } catch {
            failSpeechEngine("Could not start the ASR engine")
            return
        }
        refreshStatusMenu()
    }

    private func launchSpeechEngine() throws {
        speechEngineGeneration &+= 1
        let generation = speechEngineGeneration
        let service = try makeService()
        service.onEvent = { [weak self] event in
            guard let self, self.speechEngineGeneration == generation else { return }
            self.handle(event)
        }
        speechEngineStartedAt = ProcessInfo.processInfo.systemUptime
        try service.start()
        asr = service
        armSpeechEngineStartupTimeout(generation: generation, timeout: service.startupTimeout)
    }

    /// `timeout` comes from the launched service, so it reflects the models
    /// the sidecar was really given, developer overrides included.
    private func armSpeechEngineStartupTimeout(generation: Int, timeout: TimeInterval) {
        speechEngineStartupWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self,
                  self.speechEngineGeneration == generation,
                  !self.isASRReady else { return }
            Log.write("speech engine startup timed out after \(Int(timeout))s")
            self.failSpeechEngine("Speech engine took too long to start")
        }
        speechEngineStartupWork = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + timeout,
            execute: work
        )
    }

    private func makeService() throws -> ASRService {
        let root = Bundle.main.resourceURL ?? URL(fileURLWithPath: ".")
        let script = root.appendingPathComponent("asr_server.py")

        let env = ProcessInfo.processInfo.environment
        guard let python = runtime.executableURL else {
            Log.write("no managed Python runtime")
            throw CocoaError(.fileNoSuchFile)
        }

        let selectedModel = settings.model.isBuiltIn ? settings.model : .small
        let model: String
        let engine: ASREngine
        let bits: Int
        if FeatureFlags.optionalModelsEnabled {
            model = env["WHISPR_MODEL"] ?? selectedModel.rawValue
            engine = ASREngine(rawValue: env["WHISPR_ENGINE"] ?? "")
                ?? selectedModel.engine
            bits = Int(env["WHISPR_BITS"] ?? "8") ?? 8
        } else {
            // Release builds ignore developer overrides as well as old custom
            // selections, keeping the public runtime on its pinned Qwen path.
            model = selectedModel.rawValue
            engine = .qwen3
            bits = 8
        }

        return ASRService(
            python: python,
            script: script,
            model: model,
            engine: engine,
            bits: bits,
            context: settings.asrContext,
            shortUtteranceLanguage: settings.shortUtteranceLanguage,
            learnedContext: learnedContext,
            finalModel: engine == .qwen3 && model == ASRModel.small.rawValue
                ? settings.finalTextModel?.rawValue
                : nil
        )
    }

    /// Restarts the sidecar on the currently selected model.
    ///
    /// The weights load once at sidecar start, so a model switch cannot be
    /// applied to the running process the way the vocabulary can — the whole
    /// sidecar has to come down and pay the load again.
    private func reloadASR() {
        speechEngineGeneration &+= 1
        hotkey?.cancelActiveDictation()
        if state.phase == .thinking {
            reviewPanel?.cancel()
            reviewPanel = nil
            reviewTarget = nil
            cancelCursorContextResolution()
            dismissNow()
        }
        // Reload in the background, reporting progress only in Settings.
        if state.phase == .listening {
            stopCapture()
            state.stopDictationTimer()
            state.level = 0
            utteranceAudio.discard()
            cancelCursorContextResolution()
            dismissNow()
        }

        speechEngineStartupWork?.cancel()
        isASRReady = false
        speechEngineStartedAt = nil
        asr?.shutdown()
        asr = nil
        settings.isReloadingModel = true

        do {
            try launchSpeechEngine()
        } catch {
            failSpeechEngine("Could not start the ASR engine")
        }
        refreshStatusMenu()
    }

    // MARK: - Menu bar

    private func setUpStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.image = NSImage(
            systemSymbolName: "waveform",
            accessibilityDescription: "WhisprStream"
        )
        button.image?.isTemplate = true
        button.imagePosition = .imageOnly

        let dot = StatusUpdateDotView()
        dot.translatesAutoresizingMaskIntoConstraints = false
        dot.setAccessibilityElement(false)
        button.addSubview(dot, positioned: .above, relativeTo: nil)
        NSLayoutConstraint.activate([
            dot.widthAnchor.constraint(equalToConstant: 7),
            dot.heightAnchor.constraint(equalToConstant: 7),
            dot.centerXAnchor.constraint(equalTo: button.centerXAnchor, constant: 5),
            dot.centerYAnchor.constraint(equalTo: button.centerYAnchor, constant: 5),
        ])
        statusUpdateDot = dot
        refreshStatusMenu()
    }

    private func refreshStatusMenu(using emittedStatus: AppUpdateManager.Status? = nil) {
        let updateStatus = emittedStatus ?? updates.status
        let menu = NSMenu()
        let showsUpdateDot = updateStatus.showsUpdateAttention
        updateStatusButtonBadge(isVisible: showsUpdateDot)

        switch updateStatus {
        case .available:
            statusItem.button?.toolTip = "WhisprStream — update available"
        case .downloading, .installing:
            statusItem.button?.toolTip = "WhisprStream — installing update"
        case .idle, .checking, .upToDate, .failed:
            statusItem.button?.toolTip = "WhisprStream"
        }

        let verb = settings.activationMode == .hold ? "Hold" : "Tap"
        let hintTitle: String
        if isASRReady {
            hintTitle = "\(verb) \(settings.triggerShortcut.compactDisplay) to dictate"
        } else if asr != nil {
            hintTitle = "Speech engine warming up…"
        } else {
            hintTitle = "Speech engine unavailable"
        }
        let hint = NSMenuItem(
            title: hintTitle,
            action: nil, keyEquivalent: ""
        )
        hint.isEnabled = false
        menu.addItem(hint)

        switch updateStatus {
        case let .available(release):
            menu.addItem(.separator())
            let updateItem = menu.addItem(
                withTitle: "Update WhisprStream to \(release.version)…",
                action: #selector(openUpdatePrompt),
                keyEquivalent: ""
            )
            updateItem.image = NSImage(
                systemSymbolName: "arrow.down.circle.fill",
                accessibilityDescription: "Update available"
            )
            updateItem.target = self
        case let .downloading(release):
            menu.addItem(.separator())
            let item = NSMenuItem(
                title: "Downloading WhisprStream \(release.version)…",
                action: nil,
                keyEquivalent: ""
            )
            item.isEnabled = false
            menu.addItem(item)
        case let .installing(release):
            menu.addItem(.separator())
            let item = NSMenuItem(
                title: "Installing WhisprStream \(release.version)…",
                action: nil,
                keyEquivalent: ""
            )
            item.isEnabled = false
            menu.addItem(item)
        case .idle, .checking, .upToDate, .failed:
            break
        }

        menu.addItem(.separator())

        menu.addItem(withTitle: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
            .target = self
        menu.addItem(withTitle: "Setup Guide…", action: #selector(openOnboarding), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "About WhisprStream", action: #selector(openAbout), keyEquivalent: "")
            .target = self
        menu.addItem(.separator())
        menu.addItem(
            withTitle: "Quit WhisprStream",
            action: #selector(NSApplication.terminate(_:)),
            keyEquivalent: "q"
        )

        statusItem.menu = menu
    }

    private func updateStatusButtonBadge(isVisible: Bool) {
        statusUpdateDot?.isHidden = !isVisible
        statusUpdateDot?.needsDisplay = isVisible
    }

    @objc private func openSettings() {
        windows.showSettings(settings, runtime: runtime, updates: updates)
    }

    @objc private func openAbout() { windows.showAbout(updates: updates) }

    @objc private func openUpdatePrompt() { windows.showUpdatePrompt(updates: updates) }

    @objc private func openDeveloperTestSetup() { presentSetup() }

    @objc private func openOnboarding() { showOnboarding() }

    private func syncLaunchAtLoginFromSystem() {
        let enabled = LaunchAtLogin.isEnabled
        if settings.launchAtLogin != enabled { settings.launchAtLogin = enabled }
    }

    private func applyLaunchAtLoginPreference() {
        guard LaunchAtLogin.isEnabled != settings.launchAtLogin else { return }
        if LaunchAtLogin.setEnabled(settings.launchAtLogin) { return }
        // Keep the toggle honest when the system rejects the change, and do
        // it before the alert so the toggle is not wrong while the alert is up.
        syncLaunchAtLoginFromSystem()
        presentLaunchAtLoginError()
    }

    private func presentLaunchAtLoginError() {
        let alert = NSAlert()
        alert.messageText = "Unable to Update Login Item"
        alert.informativeText =
            "You can manage login items in System Settings › General › Login Items."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Open Login Items")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            LaunchAtLogin.openSystemSettingsPane()
        }
    }

    /// Wake or unlock while idle: ask the engine for one short decode.
    @objc private func rewarmSpeechEngine() {
        guard state.phase == .idle, isASRReady, let asr else { return }
        Log.write("speech engine re-warm requested after wake or unlock")
        asr.warm()
    }

    /// Locked screen or switched-away session: the password field cannot
    /// take dictated text, so end any active dictation and ignore the
    /// trigger until the session returns.
    @objc private func handleSessionLock() {
        hotkey?.suspend()
        Log.write("session locked; dictation suspended")
    }

    /// Back on an unlocked session: re-arm the trigger and warm the engine
    /// that sat idle through the lock.
    @objc private func handleSessionUnlock() {
        // Re-apply the shortcut recorder's state wholesale, so a recorder
        // left open keeps its suspension instead of racing the unlock.
        hotkey?.setSuspendedForShortcutCapture(settings.isCapturingTriggerShortcut)
        rewarmSpeechEngine()
    }

    // MARK: - Dictation lifecycle

    @discardableResult
    private func beginDictation() -> Bool {
        guard reviewPanel == nil, state.phase != .thinking else { return false }
        if asr == nil { startSpeechEngine() }
        // The serial sidecar writer queues start/audio/stop while the model
        // loads and warms once in the background. Capture immediately so the
        // first shortcut press works, including after a long idle or restart.
        // A synchronous launch failure has already presented its error.
        guard asr != nil else { return false }
        guard state.phase != .listening else { return false }
        guard activeCursorContextGeneration == nil else {
            Log.write("dictation start ignored while cursor context probe settles")
            return false
        }
        if settings.audioSource == .systemAudio, !Permissions.isScreenCaptureGranted {
            presentSystemAudioPermissionNeeded()
            return false
        }
        dismissWork?.cancel()
        // A new dictation settles whatever the previous insertion became.
        correctionCapture?.finish()
        correctionCapture = nil
        capturedUtterance = nil
        utteranceAudio.begin(retaining: settings.captureCorrections)
        dictationStartedAt = Date()
        loggedFirstBuffer = false
        loggedFirstPreview = false
        cursorContextGeneration &+= 1
        resolvedPrecedingText = nil
        isResolvingPrecedingText = false
        transcriptDeliveryGate.reset()
        reviewTarget = nil
        precedingTextAtDictationStart = nil
        hasResolvedPrecedingText = false
        // Recording can start immediately, but the preceding paste still
        // owns the clipboard and may change this field's value and selection.
        needsCursorSnapshotAfterDelivery = pendingTranscriptDeliveries > 0
        if !needsCursorSnapshotAfterDelivery { captureDictationCursorSnapshot() }
        state.reset()
        state.phase = .listening
        state.startDictationTimer()
        panel.present()

        settings.playStart()
        let shortLanguage = ShortUtteranceLanguageResolver.modelLanguage(
            for: settings.shortUtteranceLanguage
        )
        asr.beginUtterance(shortUtteranceLanguage: shortLanguage)
        startCapture()
        // Accessibility is instantaneous when an editor exposes its text.
        // For other apps, run the guarded keyboard fallback while the user
        // is speaking so its clipboard waits are off the critical path.
        if settings.autoInsert,
           settings.contextAwareCapitalization,
           !hasResolvedPrecedingText {
            startCursorContextResolution(allowWhilePhysicalModifiersPressed: true)
        }
        return true
    }

    /// Both sources start asynchronously and report problems through
    /// `onFailure`, so the HUD is never blocked behind device setup.
    private func startCapture() {
        switch settings.audioSource {
        case .microphone: capture.start(rankedUIDs: settings.microphonePriority.map(\.uid))
        case .systemAudio: systemCapture.start()
        }
        sourceToggleTap.setEnabled(true)
    }

    private func stopCapture() {
        sourceToggleTap.setEnabled(false)
        capture.stop()
        systemCapture.stop()
    }

    /// System audio cannot start without Screen & System Audio Recording.
    /// Left alone, ScreenCaptureKit shows the system prompt and then fails
    /// with a bare "unavailable", so say what is missing and open the
    /// Permissions tab, where one click grants it. Onboarding never asks for
    /// this permission: it is optional and only matters once this source is
    /// chosen.
    private func presentSystemAudioPermissionNeeded() {
        Log.write("dictation start blocked: system audio selected without Screen & System Audio Recording")
        dismissWork?.cancel()
        state.reset()
        state.phase = .failed("System audio needs Screen & System Audio Recording")
        panel.present()
        scheduleDismiss(after: 3)
        windows.showSettings(settings, runtime: runtime, updates: updates, section: .permissions)
    }

    /// ⌥S while listening. Both sources feed the same utterance, so the
    /// transcript continues across the switch; the HUD's rainbow tint follows
    /// `settings.audioSource`. The choice persists for the next dictation.
    private func toggleAudioSource() {
        guard state.phase == .listening else { return }
        let next: AudioSource = settings.audioSource == .microphone ? .systemAudio : .microphone
        if next == .systemAudio, !Permissions.isScreenCaptureGranted {
            // Stay on the microphone. A system prompt or a window mid-sentence
            // would take focus from the field being dictated into, so the HUD
            // only says where the grant lives.
            Log.write("audio source switch refused: Screen & System Audio Recording not granted")
            state.showNotice("Grant Screen & System Audio Recording in Settings → Permissions")
            return
        }
        settings.audioSource = next
        Log.write("audio source switched mid-dictation to \(next.rawValue)")
        switch next {
        case .systemAudio:
            capture.stop()
            systemCapture.start()
        case .microphone:
            systemCapture.stop()
            capture.start(rankedUIDs: settings.microphonePriority.map(\.uid))
        }
    }

    private func endDictation() {
        guard state.phase == .listening else { return }
        stopCapture()
        state.stopDictationTimer()
        state.level = 0
        state.beginTranscriptionWait()
        if settings.autoInsert,
           settings.contextAwareCapitalization,
           !hasResolvedPrecedingText,
           !isResolvingPrecedingText {
            startCursorContextResolution(allowWhilePhysicalModifiersPressed: false)
        }
        asr.stopUtterance()
    }

    private func handle(_ event: ASRService.Event) {
        switch event {
        case let .ready(ms):
            completeSpeechEngineStartup(ms: ms)

        case let .warming(waking):
            guard state.phase == .listening else { return }
            state.isModelWaking = waking

        case let .partial(committed, tail):
            guard state.phase == .listening else { return }
            // An empty preview mid-utterance (a breath the model heard as
            // nothing) would swap the line back to "Listening…" for a moment.
            // Keep the last words; the next preview or the final replaces them.
            if committed.isEmpty, tail.isEmpty, !state.displayText.isEmpty { return }
            if !loggedFirstPreview, !(committed.isEmpty && tail.isEmpty), let started = dictationStartedAt {
                loggedFirstPreview = true
                Log.write("first preview \(Int(Date().timeIntervalSince(started) * 1000))ms after dictation start (\(committed.count + tail.count) chars)")
            }
            state.committed = committed
            state.tail = tail

        case let .final(text, secs, ms, reviews):
            guard state.phase == .thinking, reviewPanel == nil else { return }
            state.finishTranscriptionWait()
            precedingTextAtDictationStart = nil
            captureUtterance(rawTranscript: text)
            state.lastAudioSecs = secs
            state.lastDurationMS = ms
            if state.performanceCondition != .normal {
                Log.write(
                    "asr performance context: condition=\(state.performanceCondition.logValue) "
                        + "audio=\(String(format: "%.2f", secs))s inference=\(ms)ms"
                )
            }
            guard !text.isEmpty else {
                cancelCursorContextResolution()
                dismissNow()
                return
            }
            let delivery = prepareDelivery(text, reviews: reviews)
            if let ready = transcriptDeliveryGate.submit(
                delivery,
                whileContextIsResolving: isResolvingPrecedingText
                    || pendingTranscriptDeliveries > 0 || needsCursorSnapshotAfterDelivery
            ) {
                deliverTranscript(ready)
            } else {
                Log.write("transcript delivery waiting for clipboard or cursor context")
            }

        case let .error(message), let .terminated(message):
            failSpeechEngine(message)
        }
    }

    private func failSpeechEngine(_ message: String) {
        state.finishTranscriptionWait()
        // Stop hardware before leaving .listening: key release and the safety
        // timer can no longer own cleanup once the UI has entered .failed.
        stopCapture()
        hotkey?.cancelActiveDictation()
        state.stopDictationTimer()
        state.level = 0
        // No final result will follow, so nothing can consume the held audio.
        utteranceAudio.discard()

        speechEngineStartupWork?.cancel()
        speechEngineStartupWork = nil
        speechEngineStartedAt = nil
        // Retire the entire sidecar, fencing both queued events and review
        // callbacks. Sending only "stop" could deliver an aborted final during
        // the next dictation. A new shortcut press can restart the engine.
        speechEngineGeneration &+= 1
        isASRReady = false
        asr?.shutdown()
        asr = nil
        settings.isReloadingModel = false

        reviewPanel?.cancel()
        reviewPanel = nil
        reviewTarget = nil
        cancelCursorContextResolution()
        state.phase = .failed(message)
        panel.present()
        refreshStatusMenu()
        scheduleDismiss(after: 1.8)
    }

    private func completeSpeechEngineStartup(ms: Int) {
        let wallMS = speechEngineStartedAt.map {
            Int((ProcessInfo.processInfo.systemUptime - $0) * 1000)
        } ?? ms
        Log.write("speech engine ready: kind=startup reported=\(ms)ms wall=\(wallMS)ms")
        speechEngineStartupWork?.cancel()
        speechEngineStartupWork = nil
        speechEngineStartedAt = nil
        isASRReady = true
        settings.isReloadingModel = false
        presentFirstDictationCoachIfReady()
        // Readiness must not replace an active recording or pending final,
        // nor present a HUD when startup completes without user interaction.
        refreshStatusMenu()
        scheduleAutomaticUpdatePrompt()
    }

    private func deliverPendingTranscriptIfReady() {
        guard pendingTranscriptDeliveries == 0,
              !needsCursorSnapshotAfterDelivery, !isResolvingPrecedingText,
              let delivery = transcriptDeliveryGate.takePending() else { return }
        deliverTranscript(delivery)
    }

    private func captureDictationCursorSnapshot() {
        needsCursorSnapshotAfterDelivery = false
        reviewTarget = settings.reviewUncertainWords ? TextInserter.captureReviewTarget() : nil
        // The text before the cursor decides the separator of every paste.
        // Sentence capitalization wants it too and alone pays for the keyboard
        // fallback when this Accessibility read comes back empty.
        precedingTextAtDictationStart = settings.autoInsert
            ? TextInserter.textBeforeCursor()
            : nil
        resolvedPrecedingText = precedingTextAtDictationStart
        hasResolvedPrecedingText = precedingTextAtDictationStart != nil
    }

    private func resumeDictationAfterDelivery() {
        guard pendingTranscriptDeliveries == 0 else { return }
        if needsCursorSnapshotAfterDelivery {
            guard state.phase == .listening || state.phase == .thinking else { return }
            captureDictationCursorSnapshot()
            if settings.autoInsert, settings.contextAwareCapitalization, !hasResolvedPrecedingText {
                startCursorContextResolution(allowWhilePhysicalModifiersPressed: state.phase == .listening)
            }
        }
        deliverPendingTranscriptIfReady()
    }

    private func startCursorContextResolution(
        allowWhilePhysicalModifiersPressed: Bool
    ) {
        guard pendingTranscriptDeliveries == 0,
              !isResolvingPrecedingText, !hasResolvedPrecedingText else { return }
        let contextGeneration = cursorContextGeneration
        let startedAt = ProcessInfo.processInfo.systemUptime
        isResolvingPrecedingText = true
        activeCursorContextGeneration = contextGeneration
        TextInserter.resolveTextBeforeCursor(
            fallback: precedingTextAtDictationStart,
            allowWhilePhysicalModifiersPressed: allowWhilePhysicalModifiersPressed
        ) { [weak self] text in
            guard let self,
                  self.activeCursorContextGeneration == contextGeneration else { return }
            self.activeCursorContextGeneration = nil
            self.isResolvingPrecedingText = false
            defer { self.scheduleAutomaticUpdatePrompt() }
            guard self.cursorContextGeneration == contextGeneration else { return }
            self.hasResolvedPrecedingText = true
            self.resolvedPrecedingText = text
            let durationMS = Int(
                (ProcessInfo.processInfo.systemUptime - startedAt) * 1_000
            )
            Log.write(
                "cursor context prefetch finished duration=\(durationMS)ms "
                    + "available=\(text != nil)"
            )
            self.deliverPendingTranscriptIfReady()
        }
    }

    private func deliverTranscript(_ delivery: DeferredTranscriptDelivery) {
        let precedingText = resolvedPrecedingText
        cancelCursorContextResolution()
        if settings.reviewUncertainWords, !delivery.reviews.isEmpty {
            presentReview(delivery.reviews, precedingText: precedingText)
            return
        }
        deliverFinalTranscript(
            delivery.text,
            precedingText: precedingText,
            adjustForCursor: delivery.adjustForCursor
        )
    }

    private var learnedContext: String {
        settings.learnFromCorrections ? CorrectionStore.shared.preferredTerms.joined(separator: "\n") : ""
    }

    private func refreshLearnedContext() { asr?.setLearnedContext(learnedContext) }

    private func prepareDelivery(_ text: String, reviews: [DictationReview] = []) -> DeferredTranscriptDelivery {
        let fluent = settings.removeFillerWords ? FillerWordNormalizer.normalize(text) : text
        let normalized = SpokenSymbolNormalizer.normalize(
            SpelledLetterNormalizer.normalize(SpokenNumberNormalizer.normalize(fluent))
        )
        let formatted = TranscriptFormatter.format(normalized, usePunctuation: settings.usePunctuation)
        let expansion = TranscriptExpander.expand(formatted, using: settings.voiceShortcuts)
        // Explicit shortcut expansions remain literal and bypass word review.
        return DeferredTranscriptDelivery(
            text: expansion.text,
            adjustForCursor: settings.autoInsert && settings.contextAwareCapitalization
                && expansion.matchedShortcutID == nil,
            reviews: expansion.matchedShortcutID == nil ? reviews : []
        )
    }

    private func presentReview(_ reviews: [DictationReview], precedingText: String?) {
        dismissWork?.cancel()
        panel.dismiss()
        let target = reviewTarget
        let savesChoices = settings.learnFromCorrections
        let model = settings.model.rawValue
        let generation = speechEngineGeneration
        reviewPanel = DictationReviewPanel(reviews: reviews, savesChoices: savesChoices,
                                           playsSound: settings.playSound) { [weak self] text, manual, alternatives in
            guard let self, self.speechEngineGeneration == generation else { return }
            self.reviewPanel = nil
            self.reviewTarget = nil
            guard let text else {
                target?.application.activate(options: [])
                self.state.phase = .idle
                self.scheduleAutomaticUpdatePrompt()
                return
            }
            if savesChoices && self.settings.learnFromCorrections {
                if manual, let first = reviews.first {
                    // One rewritten sentence is one piece of feedback.
                    CorrectionStore.shared.record(first, chosenText: text, model: model, manual: true)
                } else {
                    // Each word is learned on its own, exactly as a single-word
                    // review would record it.
                    for (review, alternative) in zip(reviews, alternatives) {
                        CorrectionStore.shared.record(
                            review,
                            chosenText: alternative ? review.alternativeText : review.recommendedText,
                            model: model, manual: false
                        )
                    }
                }
            }
            let chosen = self.prepareDelivery(text)
            guard self.settings.autoInsert else {
                target?.application.activate(options: [])
                self.panel.present()
                // The panel already played its confirm sound.
                self.deliverFinalTranscript(chosen.text, precedingText: nil, adjustForCursor: false,
                                            playsFeedback: false)
                return
            }
            TextInserter.restoreReviewTarget(target, isCurrent: { [weak self] in
                self?.speechEngineGeneration == generation
            }) { [weak self] processID in
                guard let self, self.speechEngineGeneration == generation else { return }
                self.panel.present()
                self.deliverFinalTranscript(chosen.text, precedingText: precedingText,
                                            adjustForCursor: chosen.adjustForCursor && processID != nil,
                                            targetProcessID: processID, forceClipboard: processID == nil,
                                            playsFeedback: false)
            }
        }
        reviewPanel?.show()
    }

    private func cancelCursorContextResolution() {
        cursorContextGeneration &+= 1
        needsCursorSnapshotAfterDelivery = false
        precedingTextAtDictationStart = nil
        resolvedPrecedingText = nil
        hasResolvedPrecedingText = false
        if activeCursorContextGeneration == nil {
            isResolvingPrecedingText = false
        }
        transcriptDeliveryGate.reset()
    }

    private func deliverFinalTranscript(
        _ text: String,
        precedingText: String?,
        adjustForCursor: Bool,
        targetProcessID: pid_t? = nil,
        forceClipboard: Bool = false,
        playsFeedback: Bool = true
    ) {
        let deliveredText = adjustForCursor
            ? TranscriptFormatter.adjustedForCursor(text, precedingText: precedingText)
            : text
        guard !deliveredText.isEmpty else {
            dismissNow()
            return
        }
        let insertionText = TranscriptFormatter.textForInsertion(deliveredText, precedingText: precedingText)
        state.committed = deliveredText
        state.tail = ""
        state.phase = forceClipboard ? .failed("Copied — return to your original field to paste") : .inserted

        pendingTranscriptDeliveries += 1
        let insertAtCursor = settings.autoInsert && !forceClipboard
        // Take the utterance now: by the time the paste completes, a new
        // dictation may already own `utteranceAudio` and `capturedUtterance`.
        let utterance = insertAtCursor ? capturedUtterance : nil
        capturedUtterance = nil
        TextInserter.deliver(
            deliveredText,
            insertionText: insertionText,
            insertAtCursor: insertAtCursor,
            copyToClipboard: settings.copyToClipboard || forceClipboard,
            targetProcessID: targetProcessID,
            completion: { [weak self] in
                guard let self else { return }
                self.pendingTranscriptDeliveries -= 1
                if let utterance {
                    self.beginCorrectionCapture(insertedText: deliveredText, utterance: utterance)
                }
                self.resumeDictationAfterDelivery()
                self.scheduleAutomaticUpdatePrompt()
            }
        )
        if playsFeedback { settings.playFeedback() }
        scheduleDismiss(after: forceClipboard ? 3 : 0.42)
    }

    /// Keeps the utterance's raw transcript and audio for the correction watch.
    /// Audio is held only while the feature is on and only until the paste
    /// that it describes has landed.
    private func captureUtterance(rawTranscript: String) {
        let audio = utteranceAudio.snapshot()
        utteranceAudio.discard()
        guard settings.captureCorrections, !rawTranscript.isEmpty, !audio.isEmpty else {
            capturedUtterance = nil
            return
        }
        capturedUtterance = CapturedUtterance(rawTranscript: rawTranscript, audio: audio)
    }

    /// Watches the field the transcript was pasted into. A hand edit confined
    /// to the inserted text becomes a local training sample with the audio.
    private func beginCorrectionCapture(insertedText: String, utterance: CapturedUtterance) {
        guard settings.captureCorrections else { return }
        correctionCapture?.finish()
        let model = settings.model
        let session = CorrectionCaptureSession(insertedText: insertedText) { [weak self] correction in
            guard let self else { return }
            self.correctionCapture = nil
            guard let correction, self.settings.captureCorrections else { return }
            let corrected = insertedText.replacingOccurrences(of: correction.inserted, with: correction.corrected)
            do {
                try TrainingDataStore.shared.addSample(
                    rawTranscript: utterance.rawTranscript,
                    suggestedTranscript: insertedText,
                    correctedTranscript: corrected,
                    pcm16Mono16k: utterance.audio,
                    model: model,
                    origin: "passive-edit"
                )
                // Counts only: dictated text never goes to the log.
                Log.write("correction capture: saved sample replaced=\(correction.inserted.count) chars corrected=\(correction.corrected.count) chars")
            } catch {
                Log.write("correction capture: save failed \(error.localizedDescription)")
            }
        }
        if session.start() { correctionCapture = session }
    }

    private func scheduleDismiss(after delay: TimeInterval) {
        dismissWork?.cancel()
        let generation = panel.presentationGeneration
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.panel.presentationGeneration == generation else { return }
            self.dismissNow()
        }
        dismissWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// Clears state only once the fade has finished. Resetting any earlier makes
    /// the HUD flip back to the "Listening…" placeholder mid-fade, because
    /// `.idle` renders as the listening state.
    private func dismissNow() {
        dismissWork?.cancel()
        dismissWork = nil
        panel.dismiss { [weak self] in
            guard let self else { return }
            self.state.phase = .idle
            self.state.reset()
            self.scheduleAutomaticUpdatePrompt()
        }
    }
}
