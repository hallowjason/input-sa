import AppKit
import ApplicationServices
import AVFoundation
import Darwin

class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    let inputController = InputController()
    private var statusItem: NSStatusItem?
    private var accessibilityPollTimer: Timer?
    private var aiModeMenu: NSMenu?
    private var sharedSyncTimer: Timer?
    /// Disabled "今日：N 字・M 次" row, retitled whenever the menu opens.
    private var todaySummaryItem: NSMenuItem?
    private var isTerminating = false
    private var terminationSignal: DispatchSourceSignal?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Decided in main.swift, before any store could create the data folder.
        let firstRun = firstRunOutcome
        inputSaLog("first run: \(firstRun.rawValue)")
        _ = ModelManager.shared   // start model verification now, not at the first recording
        ScreenContextCapture.installProbeObserver()   // inert unless screen-context diagnostics are on
        DispatchQueue.global(qos: .utility).async { _ = HabitExampleStore.shared }   // load off the main thread
        // The installer sends SIGTERM only to this exact app. Route it through
        // normal termination so history drains and the owned Whisper child exits.
        signal(SIGTERM, SIG_IGN)
        let terminationSignal = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        terminationSignal.setEventHandler { [weak self] in
            // terminateLater enters a nested run loop. Leave the main dispatch
            // callback first so queued drain completions can reply to AppKit.
            RunLoop.main.perform(inModes: [.common]) { [weak self] in
                guard let self, !self.isTerminating else { return }
                // An install that restarted the app mid-dictation threw the spoken text away.
                // Stay up while a session is active; install.sh gives up and can be re-run.
                self.terminateWhenIdle(deadline: Date().addingTimeInterval(600))
            }
        }
        terminationSignal.resume()
        self.terminationSignal = terminationSignal
        // Load bounded local history before the event tap starts; recording
        // callbacks only snapshot its in-memory write generation.
        _ = TranscriptHistoryStore.shared
        setupEditMenu()
        setupStatusItem()

        if firstRun.showsGuide {
            // New user: the guide asks for each permission with an explanation,
            // instead of two system prompts appearing at once.
            startInputWhenTrusted(prompt: false)
            OnboardingWindowController.shared.show()
        } else {
            // Request microphone permission (required for AVAudioRecorder).
            // Must be requested at launch — AVAudioRecorder silently records silence when denied.
            requestMicrophonePermission()
            // Request / check Accessibility permission (required for CGEventTap + AXUIElement)
            startInputWhenTrusted(prompt: true)
        }

        // Pull the community-shared dojo vocabulary. Fire-and-forget and off the
        // transcription path — needs no Accessibility permission, only network.
        startSharedVocabSync()

        // Fail fast on a broken install: the local model ships inside the app
        // bundle, so a missing model is an install problem, not a user problem —
        // surface it now instead of on the first transcription attempt.
        if APIKeyStore.shared.voiceProvider == .sherpa && !SherpaVoiceService.modelInstalled {
            inputSaLog("launch check: local model missing from bundle")
            let alert = NSAlert()
            alert.messageText = "安裝不完整"
            alert.informativeText = "找不到本地語音模型（model.int8.onnx / tokens.txt）。請重新執行 install.sh 或重新下載完整安裝包。"
            alert.runModal()
        }
    }

    /// Start the key listener now if Accessibility is granted, otherwise as
    /// soon as it is (checked every second).
    private func startInputWhenTrusted(prompt: Bool) {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: prompt] as CFDictionary
        let trusted = AXIsProcessTrustedWithOptions(options)
        NSLog("[InputSa] Accessibility trusted: \(trusted)")
        if trusted {
            inputController.start()
            return
        }
        guard accessibilityPollTimer == nil else { return }
        accessibilityPollTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] timer in
            if AXIsProcessTrusted() {
                timer.invalidate()
                self?.accessibilityPollTimer = nil
                self?.inputController.start()
                NSLog("[InputSa] Accessibility granted — CGEventTap started")
            }
        }
    }

    /// Sync the 共編詞庫 once at launch, then every 24h (this is a long-lived
    /// menu-bar app). Failures are silent — offline is a normal state.
    private func startSharedVocabSync() {
        DojoSharedSync.shared.syncNow()
        let timer = Timer.scheduledTimer(withTimeInterval: 24 * 60 * 60, repeats: true) { _ in
            DojoSharedSync.shared.syncNow()
        }
        timer.tolerance = 60 * 60   // generous — this is a background refresh, not time-critical
        sharedSyncTimer = timer
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        WhisperRuntime.shared.shutdown()
    }

    private func terminateWhenIdle(deadline: Date) {
        guard !isTerminating else { return }
        if inputController.hasActiveSession, Date() < deadline {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.terminateWhenIdle(deadline: deadline) }
            return
        }
        NSApp.terminate(nil)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminating else { return .terminateLater }
        isTerminating = true
        inputController.prepareToTerminate { sender.reply(toApplicationShouldTerminate: true) }
        return .terminateLater
    }

    /// A menu-bar-only app has no menu bar of its own, so ⌘V/⌘C/⌘A in its
    /// text fields (API keys, the setup guide's test field — which also
    /// receives our own dictation paste) went nowhere. A main menu with the
    /// standard Edit items routes those key equivalents; it is never shown.
    private func setupEditMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        appItem.submenu = NSMenu(title: "Input-sa")
        main.addItem(appItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: "編輯")
        edit.addItem(withTitle: "還原", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "重做", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "剪下", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "拷貝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "貼上", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "全選", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    // MARK: - Status Bar
    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem?.button {
            // Geometric volume-bars mark as a template image — adapts to
            // light/dark menu bars and highlight states. Falls back to the
            // old emoji if the resource is somehow missing from the bundle.
            if let path = Bundle.main.path(forResource: "inputsa-menu@2x", ofType: "png"),
               let icon = NSImage(contentsOfFile: path) {
                icon.isTemplate = true
                icon.size = NSSize(width: 18, height: 18)
                button.image = icon
                button.imagePosition = .imageOnly
            } else {
                button.title = "🎙"
            }
            button.toolTip = "Input-sa — 語音輸入 & 文字潤飾"
        }

        let menu = NSMenu()
        menu.addItem(withTitle: "偏好設定...", action: #selector(openPreferences), keyEquivalent: ",")
            .target = self
        menu.addItem(withTitle: "口述紀錄…", action: #selector(openHistory), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "Whisper 本地模型…", action: #selector(openModels), keyEquivalent: "")
            .target = self
        menu.addItem(NSMenuItem.separator())

        // AI 模式 quick pick — the invocation point for custom prompts defined
        // in Preferences (they had no way to be applied before this submenu).
        let aiModeItem = NSMenuItem(title: "AI 模式", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: "AI 模式")
        submenu.delegate = self   // repopulated on every open via menuNeedsUpdate
        aiModeItem.submenu = submenu
        aiModeMenu = submenu
        menu.addItem(aiModeItem)
        menu.addItem(NSMenuItem.separator())
        // Today's usage summary — disabled (informational), retitled on open.
        let todayItem = NSMenuItem(title: "今日：0 字・0 次", action: nil, keyEquivalent: "")
        todayItem.isEnabled = false
        todaySummaryItem = todayItem
        menu.addItem(todayItem)
        menu.addItem(withTitle: "語音輸入：點按右 Option 開始，再按一下結束並輸出", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "語音翻譯：點按右 Command 開始，再按一下看原文、選語言", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "劃詞問答：選字後按 Ctrl+Option+Q 開始，再按一下顯示答案", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "劃詞翻譯：選字後按 Ctrl+Option+T，浮窗顯示譯文", action: nil, keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "設定精靈…", action: #selector(openSetupGuide), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "系統診斷...", action: #selector(runDiagnostics), keyEquivalent: "")
            .target = self
        menu.addItem(withTitle: "關於 Input-sa", action: #selector(showAbout), keyEquivalent: "")
            .target = self
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "結束 Input-sa", action: #selector(quit), keyEquivalent: "q")
            .target = self
        // Delegate drives menuNeedsUpdate for the today summary (the AI 模式
        // submenu has its own delegate assignment above).
        menu.delegate = self
        statusItem?.menu = menu
    }

    // MARK: - AI 模式 submenu
    /// Rebuilt each time the menu opens so modes added/removed in Preferences
    /// show up without an app restart.
    func menuNeedsUpdate(_ menu: NSMenu) {
        // Top-level status menu: refresh the today summary and stop.
        if menu === statusItem?.menu {
            let today = UsageStatsStore.shared.today()
            let f = NumberFormatter()
            f.numberStyle = .decimal
            let chars = f.string(from: NSNumber(value: today.chars)) ?? "\(today.chars)"
            let segs = f.string(from: NSNumber(value: today.segments)) ?? "\(today.segments)"
            todaySummaryItem?.title = "今日：\(chars) 字・\(segs) 次"
            return
        }
        guard menu === aiModeMenu else { return }
        menu.removeAllItems()
        let activeID = TranscriptionMode.activeCustomPromptID

        for style in DictationCleanupStyle.allCases {
            let item = NSMenuItem(title: style.title, action: #selector(selectCleanupStyle(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = style.rawValue
            item.toolTip = style.explanation
            item.state = activeID == nil && DictationCleanupStyle.selected == style ? .on : .off
            menu.addItem(item)
        }

        let prompts = UserStyleModel.shared.customPrompts
        if !prompts.isEmpty { menu.addItem(NSMenuItem.separator()) }
        for prompt in prompts {
            let item = NSMenuItem(title: "\(prompt.emoji) \(prompt.name)",
                                  action: #selector(selectAIMode(_:)), keyEquivalent: "")
            item.target = self
            item.representedObject = prompt.id
            item.state = prompt.id == activeID ? .on : .off
            menu.addItem(item)
        }
    }

    @objc private func selectAIMode(_ sender: NSMenuItem) {
        TranscriptionMode.activeCustomPromptID = sender.representedObject as? String
    }

    @objc private func selectCleanupStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let style = DictationCleanupStyle(rawValue: raw) else { return }
        DictationCleanupStyle.selected = style
        TranscriptionMode.activeCustomPromptID = nil
    }

    @objc private func openHistory() { HistoryWindowController.shared.show() }
    @objc private func openModels() { WhisperModelWindowController.shared.show() }

    @objc private func openPreferences() {
        PreferencesWindowController.shared.showPreferences()
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc private func showAbout() {
        NSApp.orderFrontStandardAboutPanel(nil)
    }

    @objc private func openSetupGuide() {
        OnboardingWindowController.shared.show()
    }

    @objc private func runDiagnostics() {
        SelfDiagnostics.presentReport()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    // MARK: - Microphone Permission

    private func requestMicrophonePermission() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            NSLog("[InputSa] Microphone permission: already authorized")
        case .notDetermined:
            // First run — ask the user. The system dialog appears automatically.
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                NSLog("[InputSa] Microphone permission: \(granted ? "granted" : "denied")")
                if !granted {
                    DispatchQueue.main.async { SelfDiagnostics.presentMicPermissionRecovery() }
                }
            }
        case .denied, .restricted:
            // Includes the stale-TCC state (toggle shows ON but the grant no
            // longer matches this binary's signature) — the recovery dialog
            // offers the tccutil reset that actually fixes it.
            NSLog("[InputSa] Microphone permission: denied — voice input will not work")
            SelfDiagnostics.presentMicPermissionRecovery()
        @unknown default:
            break
        }
    }
}
