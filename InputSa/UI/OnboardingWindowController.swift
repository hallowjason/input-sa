import AppKit
import ApplicationServices
import AVFoundation

/// First-run setup guide: permissions, a speech engine, a text cleanup
/// service, the optional dojo vocabulary, then one real dictation. Every
/// choice is written with the same setters the preferences window uses, so
/// the guide adds no second settings path. Closing or skipping finishes it;
/// the menu item 「設定精靈…」 opens it again.
final class OnboardingWindowController: NSWindowController, NSWindowDelegate, NSTextFieldDelegate {
    static let shared = OnboardingWindowController()

    private enum Step: Int, CaseIterable {
        case permissions, speech, cleanup, vocabulary, tryIt

        var title: String {
            switch self {
            case .permissions: return "先開兩個權限"
            case .speech: return "用什麼辨識語音"
            case .cleanup: return "辨識後要不要整理文字"
            case .vocabulary: return "常用詞庫"
            case .tryIt: return "試講一次"
            }
        }

        var lead: String {
            switch self {
            case .permissions:
                return "Input-sa 要聽得到你說話，也要能在別的 App 裡偵測快捷鍵、把文字貼進去。"
            case .speech:
                return "兩種都可以之後在偏好設定更改。"
            case .cleanup:
                return "整理會補標點、去掉「嗯」「那個」，並處理說到一半的改口。"
            case .vocabulary:
                return "人名、專有名詞放進詞庫，辨識和整理時會參考。之後也能自己加。"
            case .tryIt:
                return "點一下下面的輸入框，按一下右邊的 Option 鍵開始說話，說完再按一下。"
            }
        }
    }

    private var step: Step = .permissions
    private let stepLabel = OnboardingWindowController.label(size: 12, weight: .medium,
                                                             color: DesignTokens.Palette.inkMuted(0.6))
    private let titleLabel = OnboardingWindowController.label(size: 22, weight: .semibold,
                                                              color: DesignTokens.Palette.ink)
    private let leadLabel = DesignTokens.caption("", width: 540)
    private let contentHolder = NSStackView()
    private var backButton: NSButton!
    private var nextButton: InkPillButton!
    private var pollTimer: Timer?
    private var modelObserver: NSObjectProtocol?

    // Permissions
    private var micStatus: StatusLine!
    private var axStatus: StatusLine!
    private var micButton: NSButton!
    private var axButton: NSButton!

    // Speech
    private var speechChoices: SoftChoiceGrid!
    private var whisperSection: NSView!
    private var groqSection: NSView!
    private var whisperStatus: StatusLine!
    private let groqField = NSSecureTextField()

    // Cleanup
    private var cleanupChoices: SoftChoiceGrid!
    private var geminiSection: NSView!
    private let geminiField = NSSecureTextField()
    private var cleanupNote: NSTextField!
    // A key field is saved only after it was filled from the Keychain during
    // this showing, and only if the user edited it away from the loaded value
    // (so a key changed meanwhile in Preferences is not overwritten).
    private var groqFieldLoaded = false
    private var geminiFieldLoaded = false
    private var groqLoadedValue = ""
    private var geminiLoadedValue = ""

    // Vocabulary and the test
    private let dojoCheckbox = NSButton(checkboxWithTitle: "加入一貫道道場常用詞（24 個），並同步其他道親分享的共編詞條",
                                        target: nil, action: nil)
    private let tryField = NSTextField()
    private var tryResult: NSTextField!

    private init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 620, height: 660),
                              styleMask: [.titled, .closable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.title = "設定 Input-sa"
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.isMovableByWindowBackground = true
        window.backgroundColor = DesignTokens.Palette.canvas
        window.isReleasedWhenClosed = false
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        super.init(window: window)
        window.delegate = self
        buildFrame()
    }

    required init?(coder: NSCoder) { fatalError() }

    func show() {
        saveAndClearKeyFields()
        step = .permissions
        render()
        window?.center()
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
        startPolling()
    }

    // MARK: - Frame

    private func buildFrame() {
        guard let root = window?.contentView else { return }
        let skip = DesignTokens.textButton(title: "略過設定", target: self, action: #selector(skipGuide))
        backButton = DesignTokens.pushButton(title: "上一步", target: self, action: #selector(goBack))
        nextButton = DesignTokens.inkButton(title: "下一步", target: self, action: #selector(goNext))
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        let footer = NSStackView(views: [skip, spacer, backButton, nextButton])
        footer.orientation = .horizontal
        footer.alignment = .centerY
        footer.spacing = 10

        contentHolder.orientation = .vertical
        contentHolder.alignment = .leading
        contentHolder.spacing = 14

        let header = NSStackView(views: [stepLabel, titleLabel, leadLabel])
        header.orientation = .vertical
        header.alignment = .leading
        header.spacing = 6
        header.setCustomSpacing(10, after: titleLabel)

        for view in [header, contentHolder, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            root.addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: root.topAnchor, constant: 44),
            header.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 40),
            header.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -40),
            leadLabel.widthAnchor.constraint(equalTo: header.widthAnchor),
            contentHolder.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 22),
            contentHolder.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            contentHolder.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            contentHolder.bottomAnchor.constraint(lessThanOrEqualTo: footer.topAnchor, constant: -16),
            footer.leadingAnchor.constraint(equalTo: header.leadingAnchor),
            footer.trailingAnchor.constraint(equalTo: header.trailingAnchor),
            footer.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -28),
        ])
    }

    private func render() {
        let total = Step.allCases.count
        stepLabel.stringValue = "第 \(step.rawValue + 1) 步，共 \(total) 步"
        titleLabel.stringValue = step.title
        leadLabel.stringValue = step.lead
        backButton.isHidden = step == .permissions
        nextButton.setTitle(step == .tryIt ? "完成" : "下一步")

        contentHolder.arrangedSubviews.forEach { $0.removeFromSuperview() }
        let views: [NSView]
        switch step {
        case .permissions: views = makePermissions()
        case .speech: views = makeSpeech()
        case .cleanup: views = makeCleanup()
        case .vocabulary: views = makeVocabulary()
        case .tryIt: views = makeTry()
        }
        for view in views {
            contentHolder.addArrangedSubview(view)
            view.widthAnchor.constraint(equalTo: contentHolder.widthAnchor).isActive = true
        }
        refreshStatus()
        if step == .tryIt { window?.makeFirstResponder(tryField) }
    }

    // MARK: - Step 1: permissions

    private func makePermissions() -> [NSView] {
        micButton = DesignTokens.pushButton(title: "允許", target: self, action: #selector(requestMicrophone))
        axButton = DesignTokens.pushButton(title: "前往開啟", target: self, action: #selector(requestAccessibility))
        micStatus = StatusLine(title: "麥克風", subtitle: "聽你說話", button: micButton)
        axStatus = StatusLine(title: "輔助使用", subtitle: "偵測快捷鍵、貼上文字", button: axButton)
        let card = DesignTokens.groupCard([micStatus.row, axStatus.row])
        let note = DesignTokens.caption(
            "「輔助使用」要在系統設定裡手動打開：找到 Input-sa，把開關打開。打開後這裡會自動變成「已允許」。" +
            "如果開關已經是開的卻還是顯示未允許，先用「－」把 Input-sa 移除，再用「＋」加回來。", width: 532)
        return [card, note]
    }


    @objc private func requestMicrophone() {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { _ in
                DispatchQueue.main.async { [weak self] in self?.refreshStatus() }
            }
        case .denied, .restricted:
            SelfDiagnostics.presentMicPermissionRecovery()
        default:
            break
        }
    }

    @objc private func requestAccessibility() {
        let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(options) {
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
        }
    }

    // MARK: - Step 2: speech engine

    private enum SpeechChoice: Int { case whisper, groq }

    private func makeSpeech() -> [NSView] {
        let whisperOK = WhisperRuntime.isSupported
        let provider = APIKeyStore.shared.voiceProvider
        // A new install starts on Groq with no key: suggest Whisper instead.
        // Google / SenseVoice users reopening the guide keep their engine
        // until they pick one here.
        let current: SpeechChoice
        let storeInitial: Bool
        switch provider {
        case .groq where !APIKeyStore.shared.groqKey.isEmpty || !whisperOK:
            current = .groq; storeInitial = false
        case .groq:
            current = .whisper; storeInitial = true
        case .whisper:
            current = .whisper; storeInitial = false
        case .google, .sherpa:
            current = .whisper; storeInitial = false
        }
        speechChoices = SoftChoiceGrid(options: [
            .init(title: "本地 Whisper（建議）",
                  detail: whisperOK ? "在這台 Mac 上辨識，不用金鑰、不用網路；要先下載約 1.6 GB 的模型"
                                    : "這台 Mac 不支援：\(WhisperRuntime.unavailabilityReason ?? "需要 Apple Silicon 與 macOS 14 以上")"),
            .init(title: "Groq 雲端", detail: "速度快，錄音會傳到 Groq；要自己申請免費的 API Key"),
        ], selectedIndex: current.rawValue)
        speechChoices.onSelect = { [weak self] index in
            self?.applySpeech(SpeechChoice(rawValue: index) ?? .whisper)
        }

        let download = DesignTokens.pushButton(title: "下載模型…", target: self, action: #selector(openModelWindow))
        whisperStatus = StatusLine(title: "Whisper 模型", subtitle: "large-v3-turbo · 約 1.6 GB", button: download)
        whisperSection = DesignTokens.groupCard([whisperStatus.row])

        configureKeyField(groqField, placeholder: "gsk_...")
        groqLoadedValue = APIKeyStore.shared.groqKey.trimmingCharacters(in: .whitespacesAndNewlines)
        groqField.stringValue = groqLoadedValue
        groqFieldLoaded = true
        groqSection = DesignTokens.groupCard([
            DesignTokens.row(title: "Groq API Key", control: groqField),
            linkRow("前往 Groq 申請金鑰 ↗", url: "https://console.groq.com/keys"),
        ])

        applySpeech(current, store: storeInitial)
        if modelObserver == nil {
            modelObserver = NotificationCenter.default.addObserver(forName: ModelManager.didChange, object: nil,
                                                                   queue: .main) { [weak self] _ in self?.refreshStatus() }
        }
        return [speechChoices, whisperSection, groqSection]
    }

    private func applySpeech(_ choice: SpeechChoice, store: Bool = true) {
        whisperSection?.isHidden = choice != .whisper
        groqSection?.isHidden = choice != .groq
        guard store else { return refreshStatus() }
        if choice == .groq {
            APIKeyStore.shared.voiceProvider = .groq
        } else if WhisperRuntime.isSupported {
            APIKeyStore.shared.voiceProvider = .whisper
        }
        refreshStatus()
    }

    @objc private func openModelWindow() {
        WhisperModelWindowController.shared.show()
    }

    // MARK: - Step 3: cleanup

    private enum CleanupChoice: Int { case none, gemini, apple }

    private func makeCleanup() -> [NSView] {
        let appleOK = ApplePolishService.availabilityStatus.isAvailable
        let current: CleanupChoice
        var storeInitial = false
        if DictationCleanupStyle.selected == .verbatim {
            current = .none
        } else if APIKeyStore.shared.polishProvider == .apple && appleOK {
            current = .apple
        } else if APIKeyStore.shared.polishProvider == .gemini && !APIKeyStore.shared.geminiKey.isEmpty {
            current = .gemini
        } else if APIKeyStore.shared.polishProvider == .gemini {
            // New install: Gemini without a key would fail every dictation.
            current = .none; storeInitial = true
        } else {
            current = .none   // Claude / Codex users: shown, not changed
        }
        cleanupChoices = SoftChoiceGrid(options: [
            .init(title: "不整理", detail: "直接貼出辨識結果，不用任何設定"),
            .init(title: "Gemini 雲端", detail: "整理得最好，文字會傳到 Google；要自己申請 API Key"),
            .init(title: "Apple 本地", detail: appleOK ? "在這台 Mac 上整理，不用金鑰"
                                                       : "這台 Mac 不能用（需要 macOS 26 與 Apple Intelligence）"),
        ], selectedIndex: current.rawValue, columns: 1)
        cleanupChoices.onSelect = { [weak self] index in
            self?.applyCleanup(CleanupChoice(rawValue: index) ?? .none)
        }

        configureKeyField(geminiField, placeholder: "AIzaSy...")
        geminiLoadedValue = APIKeyStore.shared.geminiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        geminiField.stringValue = geminiLoadedValue
        geminiFieldLoaded = true
        geminiSection = DesignTokens.groupCard([
            DesignTokens.row(title: "Gemini API Key", control: geminiField),
            linkRow("前往 Google AI Studio 申請金鑰 ↗", url: "https://aistudio.google.com/apikey"),
        ])
        cleanupNote = DesignTokens.caption("", width: 532)
        cleanupNote.isHidden = true
        applyCleanup(current, store: storeInitial)
        let more = DesignTokens.caption(
            "已經在這台 Mac 登入 Claude Code 或 Codex 的人，可以到偏好設定改用它們整理。", width: 532)
        return [cleanupChoices, geminiSection, cleanupNote, more]
    }

    private func applyCleanup(_ choice: CleanupChoice, store: Bool = true) {
        geminiSection?.isHidden = choice != .gemini
        cleanupNote?.isHidden = true
        guard store else { return }
        switch choice {
        case .none:
            DictationCleanupStyle.selected = .verbatim
        case .gemini:
            APIKeyStore.shared.polishProvider = .gemini
            if DictationCleanupStyle.selected == .verbatim { DictationCleanupStyle.selected = .light }
        case .apple:
            guard ApplePolishService.availabilityStatus.isAvailable else {
                cleanupNote.stringValue = "這台 Mac 不能用 Apple 本地整理，請改選其他項目。"
                cleanupNote.isHidden = false
                return
            }
            APIKeyStore.shared.polishProvider = .apple
            if DictationCleanupStyle.selected == .verbatim { DictationCleanupStyle.selected = .light }
        }
        TranscriptionMode.activeCustomPromptID = nil
    }

    // MARK: - Step 4: vocabulary

    private func makeVocabulary() -> [NSView] {
        dojoCheckbox.font = DesignTokens.uiFont(13)
        dojoCheckbox.state = FirstRunPolicy.isSharedVocabularyEnabled() ? .on : .off
        let box = NSStackView(views: [dojoCheckbox])
        box.edgeInsets = NSEdgeInsets(top: 14, left: 20, bottom: 14, right: 20)
        let card = DesignTokens.groupCard([box])
        let note = DesignTokens.caption(
            "給一貫道道親使用：會加入「老前人」「六祖壇經」這類詞，並在每次啟動時下載大家分享、審核過的詞條。" +
            "不是道場的人不用勾，詞庫從空白開始。", width: 532)
        return [card, note]
    }

    // MARK: - Step 5: try it

    private func makeTry() -> [NSView] {
        tryField.placeholderString = "說完的文字會出現在這裡"
        tryField.font = DesignTokens.uiFont(14)
        tryField.delegate = self
        tryField.stringValue = ""
        tryField.heightAnchor.constraint(greaterThanOrEqualToConstant: 30).isActive = true
        tryResult = DesignTokens.caption("", width: 532)
        let keys = NSStackView(views: [DesignTokens.keycap("右 Option"),
                                       DesignTokens.caption("按一下開始，再按一下結束。翻譯是右 Command。", width: 400)])
        keys.orientation = .horizontal
        keys.spacing = 10
        return [tryField, tryResult, keys]
    }

    func controlTextDidChange(_ obj: Notification) {
        guard (obj.object as? NSTextField) === tryField else { return }
        refreshStatus()
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        saveKeys()
    }

    // MARK: - Status

    private func startPolling() {
        pollTimer?.invalidate()
        pollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.refreshStatus()
        }
    }

    private func refreshStatus() {
        let ok = DesignTokens.Palette.statusOK
        let warn = DesignTokens.Palette.statusWarn
        switch step {
        case .permissions:
            let mic = AVCaptureDevice.authorizationStatus(for: .audio)
            micStatus.set(mic == .authorized ? "已允許" : (mic == .notDetermined ? "尚未允許" : "被拒絕"),
                          color: mic == .authorized ? ok : warn)
            micButton.isHidden = mic == .authorized
            micButton.title = mic == .notDetermined ? "允許" : "修復"
            let ax = AXIsProcessTrusted()
            axStatus.set(ax ? "已允許" : "尚未開啟", color: ax ? ok : warn)
            axButton.isHidden = ax
        case .speech:
            guard let whisperStatus else { break }
            let ready = WhisperRuntime.isSupported && ModelManager.shared.isReady
            whisperStatus.set(!WhisperRuntime.isSupported ? "這台 Mac 不支援" : (ready ? "已就緒" : "尚未下載"),
                              color: ready ? ok : warn)
            whisperStatus.button?.isHidden = ready || !WhisperRuntime.isSupported
        case .tryIt:
            let ax = AXIsProcessTrusted()
            if !tryField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                tryResult.stringValue = "成功了。之後在任何 App 的輸入框都可以這樣用。"
                tryResult.textColor = ok
            } else if !ax {
                tryResult.stringValue = "還沒開「輔助使用」權限，快捷鍵不會有反應。請回到第 1 步。"
                tryResult.textColor = warn
            } else if let problem = speechNotReady() {
                tryResult.stringValue = problem
                tryResult.textColor = warn
            } else {
                tryResult.stringValue = "沒反應的話，可以從選單列圖示的「系統診斷…」檢查。"
                tryResult.textColor = DesignTokens.Palette.inkMuted(0.7)
            }
        default:
            break
        }
    }

    /// Why a dictation would fail right now with the chosen engine, if it would.
    private func speechNotReady() -> String? {
        switch APIKeyStore.shared.voiceProvider {
        case .whisper:
            if !WhisperRuntime.isSupported { return "這台 Mac 不能用本地 Whisper，請回到第 2 步改選 Groq。" }
            if !ModelManager.shared.isReady { return "Whisper 模型還沒下載完成，請回到第 2 步按「下載模型…」，下載完再試。" }
        case .groq:
            if APIKeyStore.shared.groqKey.isEmpty { return "還沒填 Groq 的 API Key，請回到第 2 步填入。" }
        case .google:
            if APIKeyStore.shared.googleSttKey.isEmpty { return "還沒填 Google 的 API Key，請到偏好設定填入。" }
        case .sherpa:
            break
        }
        return nil
    }

    // MARK: - Navigation

    @objc private func goNext() {
        saveKeys()
        guard let next = Step(rawValue: step.rawValue + 1) else { return finish() }
        if step == .vocabulary { applyVocabularyChoice() }
        step = next
        render()
    }

    @objc private func goBack() {
        saveKeys()
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        step = previous
        render()
    }

    @objc private func skipGuide() {
        saveKeys()
        close()
    }

    private func finish() {
        close()
    }

    func windowWillClose(_ notification: Notification) {
        saveAndClearKeyFields()
        pollTimer?.invalidate()
        pollTimer = nil
        FirstRunPolicy.markCompleted()
    }

    private func applyVocabularyChoice() {
        let wantsDojo = dojoCheckbox.state == .on
        guard wantsDojo != FirstRunPolicy.isSharedVocabularyEnabled() else { return }
        UserDefaults.standard.set(wantsDojo, forKey: FirstRunPolicy.sharedVocabularyKey)
        if wantsDojo {
            UserDefaults.standard.set(true, forKey: FirstRunPolicy.vocabularySeedKey)
            let added = DojoCorrectionTable.shared.addBundledTerms()
            inputSaLog("setup guide: dojo vocabulary on (\(added.map(String.init) ?? "save failed") added)")
            DojoSharedSync.shared.syncNow()
        } else {
            inputSaLog("setup guide: dojo vocabulary off")
        }
    }

    /// Saved only when the field was loaded from the Keychain during this
    /// showing and the user edited it here, through the same Keychain setters
    /// as the preferences window. Clearing a loaded field removes the key on
    /// purpose. The saved value becomes the new baseline.
    private func saveKeys() {
        if groqFieldLoaded {
            let groq = groqField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if groq != groqLoadedValue {
                APIKeyStore.shared.groqKey = groq
                groqLoadedValue = groq
            }
        }
        if geminiFieldLoaded {
            let gemini = geminiField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if gemini != geminiLoadedValue {
                APIKeyStore.shared.geminiKey = gemini
                geminiLoadedValue = gemini
            }
        }
    }

    /// Commits an edit in progress, saves, then empties both key fields so no
    /// key stays in a hidden or closed window between showings.
    private func saveAndClearKeyFields() {
        window?.makeFirstResponder(nil)
        saveKeys()
        groqFieldLoaded = false
        geminiFieldLoaded = false
        groqLoadedValue = ""
        geminiLoadedValue = ""
        groqField.stringValue = ""
        geminiField.stringValue = ""
    }

    // MARK: - Helpers

    private static func label(size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSTextField {
        let label = NSTextField(labelWithString: "")
        label.font = DesignTokens.uiFont(size, weight: weight)
        label.textColor = color
        return label
    }

    /// Card row: title and subtitle left; status dot, status text and an
    /// optional action button right.
    private final class StatusLine {
        let row: NSView
        let button: NSButton?
        private let dot = StatusDotView(color: DesignTokens.Palette.statusWarn)
        private let value = NSTextField(labelWithString: "")

        init(title: String, subtitle: String, button: NSButton?) {
            self.button = button
            value.font = DesignTokens.uiFont(12, weight: .medium)
            value.textColor = DesignTokens.Palette.ink
            var views: [NSView] = [dot, value]
            if let button {
                button.setContentHuggingPriority(.required, for: .horizontal)
                views.append(button)
            }
            let trailing = NSStackView(views: views)
            trailing.orientation = .horizontal
            trailing.alignment = .centerY
            trailing.spacing = 8
            trailing.setCustomSpacing(14, after: value)
            // NSStackView sizes by its own hugging priority, not content hugging.
            trailing.setHuggingPriority(.required, for: .horizontal)
            row = DesignTokens.row(title: title, subtitle: subtitle, control: trailing)
        }

        func set(_ text: String, color: NSColor) {
            value.stringValue = text
            dot.setColor(color)
        }
    }

    private func configureKeyField(_ field: NSSecureTextField, placeholder: String) {
        field.placeholderString = placeholder
        field.font = DesignTokens.monoFont(12)
        field.delegate = self
        if field.constraints.isEmpty {
            field.widthAnchor.constraint(equalToConstant: 240).isActive = true
        }
    }

    private func linkRow(_ title: String, url: String) -> NSView {
        let link = DesignTokens.textButton(title: title, target: self, action: #selector(openLink(_:)))
        link.toolTip = url
        let row = NSStackView(views: [NSView(), link])
        row.orientation = .horizontal
        row.edgeInsets = NSEdgeInsets(top: 0, left: 20, bottom: 10, right: 20)
        return row
    }

    @objc private func openLink(_ sender: NSButton) {
        guard let raw = sender.toolTip, let url = URL(string: raw) else { return }
        NSWorkspace.shared.open(url)
    }
}
