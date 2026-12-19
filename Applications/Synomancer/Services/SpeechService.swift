import Foundation
import AVFoundation
import SwiftUI

@MainActor
protocol SystemSpeechSynthesizing: AnyObject {
    var delegate: AVSpeechSynthesizerDelegate? { get set }
    var isSpeaking: Bool { get }
    var isPaused: Bool { get }
    func speak(_ utterance: AVSpeechUtterance)
    @discardableResult func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool
    @discardableResult func continueSpeaking() -> Bool
    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool
}

/// KernStride renders the selected installed voice. Playback stays in the app
/// so the reader retains pause, resume, interruption and chapter transitions.
@MainActor
final class KernStrideVoice: NSObject, SystemSpeechSynthesizing, AVAudioPlayerDelegate {
    weak var delegate: AVSpeechSynthesizerDelegate?
    private var rendering: Task<Void, Never>?
    private var player: AVAudioPlayer?
    private var current: AVSpeechUtterance?
    private(set) var isPaused = false
    var isSpeaking: Bool { current != nil }
    var failed: ((String) -> Void)?

    @concurrent private static func synthesize(_ text: String, locale: String, voice: String?) async throws -> Data {
        let folder = try KernStride.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("voice.wav")
        var args = ["speech", "synthesize", "--locale", locale, "--text", text, "--output", file.path]
        if let voice { args += ["--voice", voice] }
        _ = try KernStride.media(args, in: folder)
        return try Data(contentsOf: file)
    }

    func speak(_ utterance: AVSpeechUtterance) {
        stopSpeaking(at: .immediate)
        current = utterance
        rendering = Task { [weak self] in
            do {
                let data = try await Self.synthesize(utterance.speechString,
                    locale: utterance.voice?.language ?? "zh-CN", voice: utterance.voice?.identifier)
                try Task.checkCancellation()
                guard let self, current === utterance else { return }
                let audio = try AVAudioPlayer(data: data)
                audio.volume = utterance.volume
                audio.delegate = self
                player = audio
                guard audio.play() else { throw LocalTTSService.TTSError.invalidAudio }
                notify(.started)
            } catch {
                guard let self, current === utterance else { return }
                failed?(error.localizedDescription)
                notify(.cancelled)
            }
        }
    }

    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        rendering?.cancel()
        rendering = nil
        player?.stop()
        player = nil
        current = nil
        isPaused = false
        return true
    }

    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        guard let player else { return false }
        player.pause()
        isPaused = true
        notify(.paused)
        return true
    }

    func continueSpeaking() -> Bool {
        guard player?.play() == true else { return false }
        isPaused = false
        return true
    }

    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let id = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, let audio = self.player, ObjectIdentifier(audio) == id else { return }
            notify(flag ? .finished : .cancelled)
        }
    }

    private func notify(_ kind: SpeechEventsDelegate.Kind) {
        guard let current else { return }
        if kind == .finished || kind == .cancelled { stopSpeaking(at: .immediate) }
        (delegate as? SpeechEventsDelegate)?.onEvent?(ObjectIdentifier(current), kind)
    }
}

@MainActor
private final class SpeechEventsDelegate: NSObject, AVSpeechSynthesizerDelegate {
    enum Kind: Sendable { case started, paused, finished, cancelled }

    private struct Event: @unchecked Sendable {
        let utterance: AVSpeechUtterance
        let kind: Kind
    }

    var onEvent: ((ObjectIdentifier, Kind) -> Void)?

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didStart utterance: AVSpeechUtterance) {
        dispatch(Event(utterance: utterance, kind: .started))
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didPause utterance: AVSpeechUtterance) {
        dispatch(Event(utterance: utterance, kind: .paused))
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        dispatch(Event(utterance: utterance, kind: .finished))
    }
    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        dispatch(Event(utterance: utterance, kind: .cancelled))
    }

    private nonisolated func dispatch(_ event: Event) {
        Task { @MainActor [weak self] in self?.onEvent?(ObjectIdentifier(event.utterance), event.kind) }
    }
}

@MainActor
final class SpeechSynthesizer: NSObject, ObservableObject {
    struct ReadingSegment: Decodable {
        let text: String
        let language: String?
    }

    private enum PlaybackOwner: Equatable {
        case chat, automaticResponse, reader(UUID)

        var isReader: Bool {
            if case .reader = self { return true }
            return false
        }
    }

    static let shared = SpeechSynthesizer()
    private let preferences: UserDefaults
    private let playbackVolume: Float
    private let synthesizer: any SystemSpeechSynthesizing
    private let speechDelegate = SpeechEventsDelegate()
    private let audioTeardownQueue = DispatchQueue(label: "SpeechSynthesizer.audioTeardown", qos: .userInteractive)
    private var audioEngine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var pendingBuffers = 0
    private var bufferedSeconds = 0.0
    private var generationFinished = false
    private var playbackStarted = false
    private var underruns = 0
    private var maximumBufferedSeconds = 0.0
    private var playbackTail = SpeechPlaybackTail()
    private let prebufferSeconds = 0.6
    private let maximumQueueSeconds = 4.0
    struct PlaybackMetrics {
        let underruns: Int
        let maximumBufferedSeconds: Double
    }
    private(set) var lastPlaybackMetrics: PlaybackMetrics?
    private var watchdog: Task<Void, Never>?
    private var lastActivity = Date()
    private var generationTask: Task<Void, Never>?
    private var voiceRefresh: Task<Void, Never>?
    private var requestID: UUID?
    private var utteranceID: ObjectIdentifier?
    private var completion: (() -> Void)?
    private var readingSegments: IndexingIterator<[ReadingSegment]>?
    private var readingStream: SpeechReadingStream?
    private var readingTask: Task<Void, Never>?
    private var readingTimeout: Task<Void, Never>?
    private var onEmptyReading: (() -> Void)?
    private var onInterruptedReading: (() -> Void)?
    private var onReadingSegmentStarted: ((SpeechReadingStream.Position) -> Void)?
    private var reportedReadingSegment: SpeechReadingStream.Position?
    private var utteranceStarted = false
    private var pauseRequested = false

    @Published private var owner: PlaybackOwner?
    @Published private var readingFailure: String?
    @Published private(set) var isReaderPaused = false
    @Published private(set) var isSpeaking = false
    @Published private(set) var isGenerating = false
    @Published private(set) var generatedAudioChunks = 0
    @Published private(set) var playedAudioChunks = 0
    @Published private(set) var generatedSegments = 0
    @Published private(set) var segmentCount = 0
    @Published private(set) var generationStatus = ""
    @Published var errorMessage: String?
    @Published var voices: [AVSpeechSynthesisVoice] = []

    override convenience init() {
        self.init(preferences: .standard)
    }

    init(preferences: UserDefaults, playbackVolume: Float = 1,
         synthesizer: any SystemSpeechSynthesizing = KernStrideVoice()) {
        self.preferences = preferences
        self.playbackVolume = playbackVolume
        self.synthesizer = synthesizer
        super.init()
        synthesizer.delegate = speechDelegate
        (synthesizer as? KernStrideVoice)?.failed = { [weak self] in self?.errorMessage = $0 }
        speechDelegate.onEvent = { [weak self] identity, event in
            guard let self, self.utteranceID == identity else { return }
            switch event {
            case .started:
                guard !self.utteranceStarted else { return }
                self.utteranceStarted = true
                if self.pauseRequested { self.pauseCurrentUtterance() }
                self.reportReadingSegmentStart()
            case .paused:
                if self.pauseRequested, self.synthesizer.isPaused { self.isReaderPaused = true }
            case .finished:
                self.utteranceID = nil
                self.utteranceStarted = false
                self.readingStream?.completeSegment()
                if self.owner?.isReader == true { self.speakNextReadingSegment() }
                else { self.finish() }
            case .cancelled:
                self.finishInterruptedReading()
            }
        }
        fetchVoices()
    }

    private func getVoiceIdentifier() -> String? {
        let selected = preferences.string(forKey: "voiceIdentifier")
        return voices.first(where: { $0.identifier == selected })?.identifier ?? voices.first?.identifier
    }

    var isChatSpeaking: Bool { isSpeaking && owner?.isReader != true }

    func speak(text: String, automatically: Bool = false, onFinished: @escaping () -> Void = {}) async {
        guard !Task.isCancelled else { onFinished(); return }
        guard !automatically || owner?.isReader != true else { onFinished(); return }
        stopCurrentPlayback()
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { onFinished(); return }
        owner = automatically ? .automaticResponse : .chat
        let request = UUID()
        requestID = request
        completion = onFinished
        errorMessage = nil
        isSpeaking = true
        underruns = 0
        maximumBufferedSeconds = 0
        lastPlaybackMetrics = nil
        if preferences.string(forKey: "speechBackend") == "local" {
            isGenerating = true
            generationFinished = false
            generationStatus = "Preparing Local Speech…"
            lastActivity = Date()
            watchdog = Task { [weak self] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    guard let self, self.requestID == request else { return }
                    if self.isGenerating, Date().timeIntervalSince(self.lastActivity) > 120 {
                        self.errorMessage = "Local speech synthesis made no progress for two minutes. Try again or select a system voice."
                        self.finish()
                        return
                    }
                }
            }
            let settings = preferences
            let preferredLanguage = settings.string(forKey: "localTTSLanguage") ?? "auto"
            let language = preferredLanguage == "auto"
                ? (text.unicodeScalars.contains { (0x4E00...0x9FFF).contains($0.value) } ? "chinese" : "english")
                : preferredLanguage
            let speaker = settings.string(forKey: "localTTSSpeaker") ?? "auto"
            generationTask = Task { [weak self] in
                do {
                    let cache = try await SpeechCacheAccess.authorizedConfiguration(in: settings)
                    try Task.checkCancellation()
                    let chunks = SpeechTextChunks.split(text, firstLimit: 256, limit: 256)
                    guard !chunks.isEmpty else { self?.finish(); return }
                    self?.segmentCount = chunks.count
                    for (index, chunk) in chunks.enumerated() {
                        try Task.checkCancellation()
                        guard let self, self.requestID == request else { return }
                        self.generationStatus = "Generating Speech \(index + 1) / \(chunks.count)…"
                        self.lastActivity = Date()
                        try await LocalTTSService.shared.stream(
                            text: chunk, language: language, speaker: speaker, cache: cache,
                            progress: { [weak self] value in
                                Task { @MainActor in
                                    guard let self, self.requestID == request else { return }
                                    self.lastActivity = Date()
                                    self.generationStatus = value < 1
                                        ? "Loading Speech Model \(Int(value * 100))%…"
                                        : "Generating Speech \(index + 1) / \(chunks.count)…"
                                }
                            }, consume: { [weak self] chunk in
                                try await self?.enqueue(chunk, request: request)
                            })
                        try Task.checkCancellation()
                        guard self.requestID == request else { return }
                        self.lastActivity = Date()
                        self.generatedSegments = index + 1
                    }
                    guard let self, self.requestID == request else { return }
                    // Flush once for the whole answer, including when the model
                    // signalled EOS with an empty final chunk. Keep chunk and text
                    // segment boundaries unchanged throughout the utterance.
                    try await self.enqueueSamples(self.playbackTail.finish(), sampleRate: 24000, request: request)
                    try Task.checkCancellation()
                    guard self.requestID == request else { return }
                    self.generationFinished = true
                    if self.pendingBuffers == 0 { self.finish() }
                    else { try self.startPlaybackIfReady(force: true) }

                } catch {
                    guard let self, self.requestID == request else { return }
                    if !(error is CancellationError) { self.errorMessage = error.localizedDescription }
                    self.finish()
                }
            }
        } else {
            if voices.isEmpty { await voiceRefresh?.value }
            guard requestID == request else { return }
            if Task.isCancelled { finish(); return }
            guard let identifier = getVoiceIdentifier() else {
                errorMessage = "No system voice is available."
                finish()
                return
            }
            do { try activateAudioSession() } catch {
                errorMessage = error.localizedDescription
                finish()
                return
            }
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = AVSpeechSynthesisVoice(identifier: identifier)
            utterance.rate = 0.5
            utteranceID = ObjectIdentifier(utterance)
            synthesizer.speak(utterance)
        }
    }

    func stopSpeaking() async {
        guard owner?.isReader != true else { return }
        stopCurrentPlayback()
    }

    func stopAutomaticSpeech() {
        if owner == .automaticResponse { stopCurrentPlayback() }
    }

    func isReading(for sessionID: UUID) -> Bool { owner == .reader(sessionID) }

    func readingError(for sessionID: UUID) -> String? {
        isReading(for: sessionID) ? readingFailure : nil
    }

    func read(_ segments: [ReadingSegment], for sessionID: UUID, onInterrupted: (() -> Void)? = nil) throws {
        guard !segments.isEmpty else { return }
        try startReading(for: sessionID)
        readingSegments = segments.makeIterator()
        onInterruptedReading = onInterrupted
        speakNextReadingSegment()
    }

    func read(_ stream: SpeechReadingStream, for sessionID: UUID,
              onSegmentStarted: ((SpeechReadingStream.Position) -> Void)? = nil, onEmpty: @escaping () -> Void,
              onInterrupted: @escaping () -> Void) throws {
        try startReading(for: sessionID)
        readingStream = stream
        onReadingSegmentStarted = onSegmentStarted
        onEmptyReading = onEmpty
        onInterruptedReading = onInterrupted
        speakNextReadingSegment()
    }

    private func startReading(for sessionID: UUID) throws {
        stopCurrentPlayback()
        try activateAudioSession()
        owner = .reader(sessionID)
        isSpeaking = true
    }

    func retryReading(for sessionID: UUID) {
        guard isReading(for: sessionID), readingStream?.retry() == true else { return }
        readingFailure = nil
        // A retry can prepare text while paused. Submitting the utterance still
        // requires the user to continue.
        loadNextReadingSegment()
    }

    func pauseReading(for sessionID: UUID) {
        guard isReading(for: sessionID), !pauseRequested, !isReaderPaused else { return }
        pauseRequested = true
        if utteranceID == nil { isReaderPaused = true }
        else if utteranceStarted { pauseCurrentUtterance() }
    }

    private func pauseCurrentUtterance() {
        guard !synthesizer.pauseSpeaking(at: .word) else { return }
        if synthesizer.isPaused {
            isReaderPaused = true
        } else if synthesizer.isSpeaking {
            pauseRequested = false
        }
    }

    func continueReading(for sessionID: UUID) {
        guard isReading(for: sessionID), isReaderPaused else { return }
        if utteranceID == nil {
            pauseRequested = false
            isReaderPaused = false
            speakNextReadingSegment()
        } else if synthesizer.continueSpeaking() {
            pauseRequested = false
            isReaderPaused = false
            reportReadingSegmentStart()
        } else if !synthesizer.isPaused, !synthesizer.isSpeaking {
            finishInterruptedReading()
        }
    }

    private func reportReadingSegmentStart() {
        guard let onReadingSegmentStarted, utteranceStarted, !pauseRequested, !isReaderPaused,
              case .speaking(let segment) = readingStream?.state,
              segment.start != reportedReadingSegment else { return }
        reportedReadingSegment = segment.start
        onReadingSegmentStarted(segment.start)
    }

    func stopReading(for sessionID: UUID) {
        if isReading(for: sessionID) { stopCurrentPlayback() }
    }

    private func speakNextReadingSegment() {
        guard utteranceID == nil else { return }
        if pauseRequested { isReaderPaused = true; return }
        if let stream = readingStream {
            switch stream.state {
            case .idle: loadNextReadingSegment()
            case .ready(nil):
                let onEmpty = stream.hasCompletedSegment ? nil : onEmptyReading
                finish()
                onEmpty?()
            case .ready:
                if let segment = readingStream?.startSegment() {
                    speakReadingSegment(.init(text: segment.text, language: segment.language))
                }
            case .loading, .speaking, .failed: break
            }
        } else if let segment = readingSegments?.next() {
            speakReadingSegment(segment)
        } else {
            finish()
        }
    }

    private func loadNextReadingSegment() {
        guard let stream = readingStream, let request = readingStream?.request() else { return }
        readingTask = Task { [weak self] in
            do {
                let segment = try await stream.load(stream.position)
                guard !Task.isCancelled, let self, self.readingStream?.receive(segment, for: request) == true else { return }
                self.readingTask = nil
                self.readingTimeout?.cancel()
                self.readingTimeout = nil
                self.speakNextReadingSegment()
            } catch {
                if !Task.isCancelled { self?.failReadingRequest(request, message: error.localizedDescription) }
            }
        }
        readingTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(20)) }
            catch { return }
            self?.failReadingRequest(request, message: String(localized: "Timed out loading the next reading passage."))
        }
    }

    private func failReadingRequest(_ request: UUID, message: String) {
        guard readingStream?.fail(request) == true else { return }
        readingTask?.cancel()
        readingTask = nil
        readingTimeout?.cancel()
        readingTimeout = nil
        readingFailure = message
    }

    private func finishInterruptedReading() {
        let interrupted = owner?.isReader == true ? onInterruptedReading : nil
        finish()
        interrupted?()
    }

    private func speakReadingSegment(_ segment: ReadingSegment) {
        let utterance = AVSpeechUtterance(string: segment.text)
        if let language = segment.language {
            utterance.voice = SpeechReadingVoice.resolve(language, available: voices)
        }
        utterance.volume = playbackVolume
        utteranceID = ObjectIdentifier(utterance)
        synthesizer.speak(utterance)
    }

    private func stopCurrentPlayback() {
        guard owner != nil else { return }
        generationTask?.cancel()
        utteranceID = nil
        synthesizer.stopSpeaking(at: .immediate)
        finish()
    }

    private func enqueue(_ chunk: AudioChunk, request: UUID) async throws {
        try Task.checkCancellation()
        guard requestID == request else { throw CancellationError() }
        try await enqueueSamples(playbackTail.append(chunk.samples), sampleRate: chunk.sampleRate, request: request)
    }

    private func enqueueSamples(_ samples: [Float], sampleRate: Int, request: UUID) async throws {
        try Task.checkCancellation()
        guard requestID == request else { throw CancellationError() }
        lastActivity = Date()
        guard !samples.isEmpty else { return }
        // Keep enough queued PCM to cover decoder and next-segment preparation jitter.
        while bufferedSeconds >= maximumQueueSeconds {
            try await Task.sleep(for: .milliseconds(20))
            guard requestID == request else { throw CancellationError() }
        }
        try Task.checkCancellation()
        guard requestID == request else { throw CancellationError() }
        if audioEngine == nil {
            try activateAudioSession()
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            guard let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1) else {
                throw LocalTTSService.TTSError.invalidAudio
            }
            engine.attach(node)
            if #available(macOS 27, iOS 27, visionOS 27, *) {
                try engine.connectNode(node, to: engine.mainMixerNode, format: format)
            } else {
                engine.connect(node, to: engine.mainMixerNode, format: format)
            }
            node.volume = playbackVolume
            engine.prepare()
            try engine.start()
            audioEngine = engine
            playerNode = node
        }
        guard let node = playerNode,
              let format = AVAudioFormat(standardFormatWithSampleRate: 24000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count)),
              let channel = buffer.floatChannelData?[0] else { throw LocalTTSService.TTSError.invalidAudio }
        buffer.frameLength = buffer.frameCapacity
        samples.withUnsafeBufferPointer { samples in
            channel.update(from: samples.baseAddress!, count: samples.count)
        }
        let duration = Double(samples.count) / Double(sampleRate)
        pendingBuffers += 1
        bufferedSeconds += duration
        maximumBufferedSeconds = max(maximumBufferedSeconds, bufferedSeconds)
        generatedAudioChunks += 1
        node.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.requestID == request else { return }
                self.pendingBuffers -= 1
                self.bufferedSeconds = max(0, self.bufferedSeconds - duration)
                self.playedAudioChunks += 1
                self.lastActivity = Date()
                if self.pendingBuffers == 0 {
                    if self.generationFinished { self.finish() }
                    else {
                        self.underruns += 1
                        self.playerNode?.pause()
                        self.playbackStarted = false
                        self.isGenerating = true
                    }
                }
            }
        }
        try startPlaybackIfReady(force: generationFinished)
    }

    private func startPlaybackIfReady(force: Bool = false) throws {
        guard !playbackStarted, pendingBuffers > 0,
              force || bufferedSeconds >= prebufferSeconds, let node = playerNode else { return }
        if #available(macOS 27, iOS 27, visionOS 27, *) { try node.playAudio() }
        else { node.play() }
        playbackStarted = true
        isGenerating = false
    }

    private func finish() {
        if requestID != nil {
            lastPlaybackMetrics = .init(underruns: underruns, maximumBufferedSeconds: maximumBufferedSeconds)
        }
        generationTask?.cancel()
        watchdog?.cancel()
        watchdog = nil
        tearDownLocalPlayback()
        playbackTail = SpeechPlaybackTail()
        pendingBuffers = 0
        bufferedSeconds = 0
        generationFinished = false
        playbackStarted = false
        generationStatus = ""
        generatedSegments = 0
        segmentCount = 0
        generatedAudioChunks = 0
        playedAudioChunks = 0
        requestID = nil
        utteranceID = nil
        utteranceStarted = false
        pauseRequested = false
        readingSegments = nil
        readingStream = nil
        readingTask?.cancel()
        readingTask = nil
        readingTimeout?.cancel()
        readingTimeout = nil
        readingFailure = nil
        onEmptyReading = nil
        onReadingSegmentStarted = nil
        reportedReadingSegment = nil
        onInterruptedReading = nil
        generationTask = nil
        isSpeaking = false
        isGenerating = false
        isReaderPaused = false
        owner = nil
#if os(iOS) || os(visionOS)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
#endif
        let callback = completion
        completion = nil
        callback?()
    }

    private func tearDownLocalPlayback() {
        let node = playerNode
        let engine = audioEngine
        playerNode = nil
        audioEngine = nil

        audioTeardownQueue.async {
            node?.stop()
            engine?.stop()
        }
    }

    private func activateAudioSession() throws {
#if os(iOS) || os(visionOS)
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: .duckOthers)
        try session.setActive(true)
#endif
    }

    func fetchVoices() {
        guard voiceRefresh == nil else { return }
        voiceRefresh = Task { [weak self] in
            let fetched = await Self.loadSystemVoices()
            guard let self else { return }
            if !voices.elementsEqual(fetched, by: { $0.identifier == $1.identifier }) { voices = fetched }
            voiceRefresh = nil
        }
    }

    @concurrent
    private static func loadSystemVoices() async -> [AVSpeechSynthesisVoice] {
        AVSpeechSynthesisVoice.speechVoices().sorted { $0.quality.rawValue > $1.quality.rawValue }
    }
}
