import Foundation
import AVFoundation

/// Local whisper.cpp large-v3-turbo. All public methods/callbacks run on main.
///
/// Live segments: during a long recording each pause after 6 s closes a piece
/// (see `SpeechSegmenter`), which is recognised right away and reported through
/// `onSegmentText` so the caller can polish it while the speaker goes on. On
/// key-up only the remaining tail is recognised. Recordings with no pause
/// worth cutting take the single-pass path unchanged.
final class WhisperVoiceService: VoiceServiceProtocol {
    static let liveSegmentsKey = "com.inputsa.liveSegments"
    static var liveSegmentsEnabled: Bool {
        get { UserDefaults.standard.object(forKey: liveSegmentsKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: liveSegmentsKey) }
    }

    var onLevelUpdate: ((Float) -> Void)?
    var onPartialText: ((String) -> Void)?
    var onSegmentText: ((Int, String) -> Void)?
    private(set) var isRecording = false
    private var recorder: WhisperAudio?
    private var sessionID = UUID()
    private var startError: Error?
    private var levelTimer: Timer?
    private var partialTimer: Timer?
    private var partialRequest: WhisperRequest?
    /// Latest live caption of this recording; ranks the final pass's prompt terms.
    private var lastCaption = ""
    private var finalRequest: WhisperRequest?
    private var pendingCompletion: ((Result<VoiceTranscriptionSnapshot, Error>) -> Void)?
    private let runtime: WhisperRuntime

    private struct Piece {
        var raw: String?
        var normalized: String?
        var failed = false
        var isPending: Bool { raw == nil && !failed }
    }
    private var liveSegments = false
    /// Byte offset where the piece still being recorded begins.
    private var cutOffset = 0
    private var pieces: [Piece] = []
    private var tail: Piece?
    /// The finished recording, kept for a whole-recording retry if a piece failed.
    private var finishedAudio: WhisperAudio?

    init(runtime: WhisperRuntime = .shared) { self.runtime = runtime }

    func startRecording() {
        cancelRecording()
        sessionID = UUID()
        startError = nil
        lastCaption = ""
        liveSegments = Self.liveSegmentsEnabled
        guard WhisperRuntime.isSupported else { startError = WhisperError(WhisperRuntime.unavailabilityReason!); return }
        // Still verifying is fine: record now, the runtime waits for the verdict before decoding.
        guard ModelManager.shared.isReady || ModelManager.shared.state == .verifying else { startError = WhisperError("Whisper 模型尚未下載或仍在驗證，請至偏好設定完成模型準備。"); return }
        guard WhisperRuntime.runtimeInstalled else { startError = WhisperError("App 未附 Whisper 引擎，請重新安裝完整版本。"); return }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            startError = WhisperError("麥克風尚未授權，請在系統設定開啟 Input-sa 麥克風權限。"); return
        }
        WhisperAudio.log = inputSaLog
        let audio = WhisperAudio()
        do { try audio.start() } catch { startError = error; return }
        recorder = audio
        isRecording = true
        runtime.prewarm()
        levelTimer = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in
            guard let self = self, self.isRecording else { return }
            self.onLevelUpdate?(self.recorder?.level ?? 0)
        }
        partialTimer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in self?.caption() }
    }

    func cancelRecording() {
        sessionID = UUID()
        isRecording = false
        stopTimers()
        recorder?.stop(); recorder = nil
        // Detach both, as in stopAndTranscribeDetailed: cancelling the active decode
        // kills the server, so pressing again mid-decode cost a ~13 s model reload.
        // The new sessionID makes the old result's callback a no-op.
        partialRequest = nil
        finalRequest = nil
        pieces = []; tail = nil; cutOffset = 0; finishedAudio = nil
        let completion = pendingCompletion; pendingCompletion = nil
        completion?(.failure(URLError(.cancelled)))
    }

    func stopAndTranscribe(completion: @escaping (Result<String, Error>) -> Void) {
        stopAndTranscribeDetailed { completion($0.map(\.normalizedText)) }
    }

    func stopAndTranscribeDetailed(completion: @escaping (Result<VoiceTranscriptionSnapshot, Error>) -> Void) {
        if let error = startError { startError = nil; completion(.failure(error)); return }
        guard isRecording, let audio = recorder else { completion(.failure(WhisperError("沒有正在進行的 Whisper 錄音。"))); return }
        isRecording = false
        stopTimers()
        audio.stop(); recorder = nil
        // Detach, don't cancel: cancelling an in-flight decode kills the server, and
        // reloading the model costs ~15 s versus ~1.5 s to let the caption finish.
        // The serial runtime queue runs the final decode right after it.
        partialRequest = nil
        guard audio.duration >= 0.8 else { completion(.failure(WhisperError("錄音太短，請按住快捷鍵後再說話。"))); return }
        pendingCompletion = completion
        guard !pieces.isEmpty else { transcribeWhole(audio); return }

        finishedAudio = audio
        let token = sessionID
        let tailSeconds = Double(audio.pcmCount - cutOffset) / 32000
        guard tailSeconds >= 0.3, !SpeechSegmenter.isSilent(audio.pcmSlice(from: cutOffset)),
              let wav = try? audio.snapshot(from: cutOffset) else {
            tail = Piece(raw: "", normalized: "")
            finishIfReady(); return
        }
        tail = Piece()
        inputSaLog("live tail: recognising \(Int(tailSeconds * 1000)) ms after \(pieces.count) piece(s)")
        let heard = pieces.last(where: { $0.normalized?.isEmpty == false })?.normalized ?? lastCaption
        finalRequest = runtime.transcribe(wav: wav, prompt: prompt(heard: heard)) { [weak self] result in
            guard let self = self, self.sessionID == token, self.tail != nil else { return }
            self.finalRequest = nil
            self.tail = Self.piece(from: result)
            self.finishIfReady()
        }
    }

    /// Single-pass recognition of the whole recording: the path for short
    /// recordings, and the retry when a live piece failed.
    private func transcribeWhole(_ audio: WhisperAudio) {
        let wav: Data
        do { wav = try audio.snapshot() } catch { complete(.failure(error)); return }
        let token = sessionID
        finalRequest = runtime.transcribe(wav: wav, prompt: prompt(heard: lastCaption)) { [weak self] result in
            guard let self = self, self.sessionID == token, !self.isRecording else { return }
            self.finalRequest = nil
            self.complete(result.flatMap { raw in
                guard raw.contains(where: { $0.isLetter || $0.isNumber }) else { return .failure(WhisperError("轉錄結果為空，請重試。")) }
                return .success(VoiceTranscriptionSnapshot(rawText: raw,
                    normalizedText: OpenCCConverter.shared.convert(raw), engine: "whisper-large-v3-turbo"))
            })
        }
    }

    /// Runs once the key is up and every piece plus the tail has an answer.
    private func finishIfReady() {
        guard !isRecording, pendingCompletion != nil, let tail = tail,
              !tail.isPending, !pieces.contains(where: \.isPending) else { return }
        let all = pieces + [tail]
        if all.contains(where: \.failed), let audio = finishedAudio {
            inputSaLog("live pieces: a piece failed — recognising the whole recording instead")
            pieces = []; self.tail = nil; finishedAudio = nil
            transcribeWhole(audio)
            return
        }
        finishedAudio = nil
        let raw = SegmentText.join(all.map { $0.raw ?? "" })
        let segments = all.map { $0.normalized ?? "" }
        guard raw.contains(where: { $0.isLetter || $0.isNumber }) else {
            complete(.failure(WhisperError("轉錄結果為空，請重試。"))); return
        }
        complete(.success(VoiceTranscriptionSnapshot(rawText: raw, normalizedText: SegmentText.join(segments),
                                                     engine: "whisper-large-v3-turbo", segments: segments)))
    }

    private func complete(_ result: Result<VoiceTranscriptionSnapshot, Error>) {
        let completion = pendingCompletion; pendingCompletion = nil
        completion?(result)
    }

    /// A decoded piece; audio with no words (a pause) is an empty piece, not a failure.
    private static func piece(from result: Result<String, Error>) -> Piece {
        guard case .success(let raw) = result else { return Piece(failed: true) }
        guard raw.contains(where: { $0.isLetter || $0.isNumber }) else { return Piece(raw: "", normalized: "") }
        let normalized = OpenCCConverter.shared.convert(raw)
        if SpeechSegmenter.isInventedLine(normalized) {
            inputSaLog("live piece dropped: invented line (\(normalized.count) chars)")
            return Piece(raw: "", normalized: "")
        }
        return Piece(raw: raw, normalized: normalized)
    }

    private func caption() {
        guard isRecording, let recorder = recorder else { return }
        if liveSegments { cutAtPause(recorder) }
        // A piece being recognised has priority over a provisional caption.
        guard partialRequest == nil, !pieces.contains(where: \.isPending),
              Double(recorder.pcmCount - cutOffset) / 32000 >= 1, recorder.level > 0.008,
              let wav = try? recorder.snapshot(from: cutOffset, tailSeconds: 15) else { return }
        let token = sessionID
        partialRequest = runtime.transcribe(wav: wav, prompt: prompt(), partial: true) { [weak self] result in
            guard let self = self, self.sessionID == token, self.isRecording else { return }
            self.partialRequest = nil
            if case .success(let text) = result, !text.isEmpty {
                let converted = OpenCCConverter.shared.convert(text)
                self.lastCaption = converted
                // Captions cover only the piece still being recorded; keep the
                // finished pieces in view so earlier sentences don't vanish.
                let finished = self.pieces.compactMap(\.normalized)
                self.onPartialText?(SegmentText.join(finished + [converted]))
            }
        }
    }

    /// Close the current piece at a pause and recognise it now.
    private func cutAtPause(_ recorder: WhisperAudio) {
        guard let cut = SpeechSegmenter.nextCut(in: recorder.pcmSlice(from: cutOffset)) else { return }
        let start = cutOffset, end = cutOffset + cut
        let index = pieces.count
        if SpeechSegmenter.isSilent(recorder.pcmSlice(from: start).prefix(cut)) {
            // A long pause to think: nothing to recognise, and nothing to invent.
            cutOffset = end
            pieces.append(Piece(raw: "", normalized: ""))
            inputSaLog("live piece \(index): \(cut * 1000 / 32000) ms of silence, skipped")
            onSegmentText?(index, "")
            return
        }
        guard let wav = try? recorder.snapshot(from: start, to: end) else { return }
        cutOffset = end
        pieces.append(Piece())
        let token = sessionID
        let began = Date()
        let heard = pieces.last(where: { $0.normalized?.isEmpty == false })?.normalized ?? lastCaption
        inputSaLog("live piece \(index): cut \(cut * 1000 / 32000) ms of audio")
        runtime.transcribe(wav: wav, prompt: prompt(heard: heard)) { [weak self] result in
            guard let self = self, self.sessionID == token, index < self.pieces.count else { return }
            let piece = Self.piece(from: result)
            self.pieces[index] = piece
            inputSaLog("live piece \(index): recognised in \(Int(Date().timeIntervalSince(began) * 1000)) ms"
                       + (piece.failed ? " (failed)" : " (\(piece.normalized?.count ?? 0) chars)"))
            if let text = piece.normalized { self.onSegmentText?(index, text) }
            self.finishIfReady()
        }
    }

    /// Only ~13 Chinese terms fit Whisper's 224-byte prompt, so terms the live
    /// caption already heard (or heard as a homophone) take those slots first.
    private func prompt(heard caption: String = "") -> String {
        let terms = DojoCorrectionTable.shared.preferredTerms(for: caption, maxTerms: 40, maxCharacters: 800)
        return SpeechRecognitionHints.whisperPrompt(vocabulary: terms)
    }

    private func stopTimers() {
        levelTimer?.invalidate(); levelTimer = nil
        partialTimer?.invalidate(); partialTimer = nil
        onLevelUpdate?(0)
    }

    deinit {
        levelTimer?.invalidate(); partialTimer?.invalidate()
        recorder?.stop(); partialRequest?.cancel(); finalRequest?.cancel()
    }
}
