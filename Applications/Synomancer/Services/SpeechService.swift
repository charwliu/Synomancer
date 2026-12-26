import Foundation
import AVFoundation
import OSLog
import SwiftUI
#if os(iOS)
import Combine
import UIKit
#endif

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

extension AVSpeechSynthesizer: SystemSpeechSynthesizing {}

enum ReaderPlaybackSpeed: Double, CaseIterable {
    static let preferenceKey = "readerPlaybackSpeed"

    case slow = 0.75
    case normal = 1
    case fast = 1.25
    case faster = 1.5
    case double = 2

    var title: String { rawValue.formatted(.number.precision(.fractionLength(0...2))) + "×" }
}

@MainActor
protocol ReaderSpeechPlaying: SystemSpeechSynthesizing {
    var playbackSpeed: Float { get set }
}

@MainActor
private protocol SpeechPreparing: ReaderSpeechPlaying {
    func prepare(_ utterance: AVSpeechUtterance)
}

private final class ReaderUtterance: AVSpeechUtterance, @unchecked Sendable {
    var expandedStandaloneLetters = false
}

@MainActor
private final class ReaderVoice: NSObject, SpeechPreparing, AVAudioPlayerDelegate {
    weak var delegate: AVSpeechSynthesizerDelegate?
    private let backend: SpeechVoiceBackend
    private let preferences: UserDefaults
    private lazy var nativeRenderer = AVSpeechSynthesizer()
    @MainActor private final class Preparation {
        let utterance: AVSpeechUtterance
        let paragraph: UInt32?
        var nativeAudio: NativeSpeechAudio?
        var rendering: Task<Void, Never>?
        var result: Result<AVAudioPlayer?, any Error>?
        let input: ReaderPCMPlayback.Input
        var streamError: (any Error)?

        init(_ utterance: AVSpeechUtterance, paragraph: UInt32?) {
            self.utterance = utterance
            self.paragraph = paragraph
            input = ReaderPCMPlayback.Input(paragraph: paragraph)
        }
    }

    private var preparation: Preparation?
    private var streaming: Preparation?
    private var streamSession: (any SpeechSynthesisSession)?
    private var nextParagraph: UInt32 = 1
    private var pcmPlayback: ReaderPCMPlayback?
    private var playingFile: NativeSpeechAudio?
    private var player: AVAudioPlayer?
    private var current: AVSpeechUtterance?
    private var hasStartedStreaming = false
    private(set) var isPaused = false
    var isSpeaking: Bool { current != nil }
    var playbackSpeed: Float = 1 {
        didSet {
            player?.rate = playbackSpeed
            pcmPlayback?.rate = playbackSpeed
        }
    }
    private static let logger = Logger(subsystem: "com.synomancer.notebook", category: "ReaderSpeech")

    init(backend: SpeechVoiceBackend, preferences: UserDefaults) {
        self.backend = backend
        self.preferences = preferences
    }

    func speak(_ utterance: AVSpeechUtterance) {
        clearPlayback()
        current = utterance
        prepare(utterance)
        if backend != .native {
            startStreaming()
        } else {
            playPrepared()
        }
    }

    func prepare(_ utterance: AVSpeechUtterance) {
        guard preparation?.utterance !== utterance else { return }
        cancelPreparation()
        let pending = Preparation(utterance, paragraph: backend.usesParagraphStream ? nextParagraph : nil)
        if backend.usesParagraphStream { nextParagraph += 1 }
        preparation = pending
        switch backend {
        case .native: renderNative(pending)
        case .kernStrideSystem, .kernStrideQwen, .kernStrideClone, .localQwen: prepareStream(pending)
        }
    }

    private func renderNative(_ pending: Preparation) {
        let source = AVSpeechUtterance(string: pending.utterance.speechString)
        source.voice = pending.utterance.voice
        do {
            let render = try NativeSpeechAudio(utterance: source) { [weak self, weak pending] result in
                guard let self, let pending, preparation === pending else { return }
                pending.result = Result { try result.get().map { try AVAudioPlayer(contentsOf: $0) } }
                playPrepared()
            }
            pending.nativeAudio = render
            nativeRenderer.delegate = render
            nativeRenderer.write(source) { @Sendable [weak render] buffer in render?.receive(buffer) }
        } catch {
            pending.result = .failure(error)
        }
    }

    private func prepareStream(_ pending: Preparation) {
        let utterance = pending.utterance
        pending.rendering = Task { [weak self, weak pending] in
            guard let self, let pending else { return }
            do {
                let session = try await speechSession(for: pending)
                let input = pending.input
                let text = utterance.speechString
                if backend.usesQwen {
                    let profile = LocalTTSService.profile(text: text, voiceLanguage: utterance.voice?.language,
                                                          respectChineseVoice: true, in: preferences)
                    let paragraph = pending.paragraph
                    let expanded = (utterance as? ReaderUtterance)?.expandedStandaloneLetters == true
                    try await input.render {
                        try await session.speakReaderPassage(text: text, language: profile.language, speaker: profile.speaker,
                                                             paragraph: paragraph, expandedStandaloneLetters: expanded,
                                                             consume: input.accept)
                    }
                } else {
                    let voice = utterance.voice ?? AVSpeechSynthesisVoice(language: nil)
                    let locale = voice?.language ?? "en-US"
                    let speaker = voice?.identifier ?? ""
                    try await input.render {
                        try await session.speak(text: text, language: locale, speaker: speaker, consume: input.accept)
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                pending.streamError = error
                if streaming === pending { reportFailure(error) }
            }
        }
    }

    private func speechSession(for pending: Preparation) async throws -> any SpeechSynthesisSession {
        if let streamSession { return streamSession }
        let opened: any SpeechSynthesisSession
        if backend.usesQwen {
            let reference = backend == .kernStrideClone ? try VoiceCloneReference.selected(in: preferences) : nil
            let cache = try await SpeechCacheAccess.speechConfiguration(in: preferences, voiceClone: reference != nil)
            opened = try await LocalTTSService.shared.openSession(cache: cache, reference: reference)
        } else {
            opened = try KernStrideSpeechSession()
        }
        guard !Task.isCancelled, preparation === pending || streaming === pending else {
            await opened.close()
            throw CancellationError()
        }
        streamSession = opened
        return opened
    }

    private func startStreaming() {
        guard let pending = preparation, pending.utterance === current else { return }
        preparation = nil
        streaming = pending
        do {
            if let error = pending.streamError { throw error }
            let playback = pcmPlayback ?? ReaderPCMPlayback()
            pcmPlayback = playback
            #if os(macOS)
            let trimLeadingSilence = backend == .kernStrideClone && hasStartedStreaming
            #else
            let trimLeadingSilence = false
            #endif
            try playback.begin(pending.input, volume: pending.utterance.volume, rate: playbackSpeed,
                               adaptiveBuffering: backend.usesQwen, trimLeadingSilence: trimLeadingSilence, onStart: { [weak self, weak pending] in
                guard let self, let pending, streaming === pending else { return }
                hasStartedStreaming = true
                notify(.started)
            }, onFinish: { [weak self, weak pending] in
                guard let self, let pending, streaming === pending else { return }
                notify(.finished)
            }, onFailure: { [weak self, weak pending] error in
                guard let self, let pending, streaming === pending else { return }
                reportFailure(error)
            })
        } catch {
            reportFailure(error)
        }
    }

    private func playPrepared() {
        guard let preparation, preparation.utterance === current, let result = preparation.result else { return }
        playingFile = preparation.nativeAudio
        self.preparation = nil
        do {
            if let audio = try result.get() {
                try play(audio, volume: preparation.utterance.volume)
            } else {
                notify(.finished)
            }
        } catch {
            reportFailure(error)
        }
    }

    private func play(_ audio: AVAudioPlayer, volume: Float) throws {
        audio.volume = volume
        audio.delegate = self
        audio.enableRate = true
        audio.rate = playbackSpeed
        player = audio
        guard audio.play() else { throw LocalTTSService.TTSError.invalidAudio }
        notify(.started)
    }

    private func reportFailure(_ error: any Error) {
        Self.logger.error("Reader narration failed: \(error.localizedDescription)")
        notify(.failed(error.localizedDescription))
    }

    @discardableResult func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        clearPlayback()
        cancelPreparation()
        pcmPlayback?.stop()
        pcmPlayback = nil
        hasStartedStreaming = false
        nextParagraph = 1
        if let streamSession {
            self.streamSession = nil
            Task { await streamSession.close() }
        }
        return true
    }

    private func clearPlayback() {
        current = nil
        streaming?.input.cancel()
        streaming?.rendering?.cancel()
        streaming = nil
        pcmPlayback?.clear()
        player?.stop()
        player = nil
        playingFile = nil
        isPaused = false
    }

    private func cancelPreparation() {
        guard let pending = preparation else { return }
        preparation = nil
        pending.input.cancel()
        pending.rendering?.cancel()
        if pending.nativeAudio != nil {
            nativeRenderer.delegate = nil
            nativeRenderer.stopSpeaking(at: .immediate)
        }
    }

    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        if let pcmPlayback {
            guard pcmPlayback.pause() else { return false }
        } else {
            guard let player else { return false }
            player.pause()
        }
        isPaused = true
        notify(.paused)
        return true
    }

    func continueSpeaking() -> Bool {
        guard pcmPlayback?.resume() ?? (player?.play() == true) else { return false }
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
        switch kind {
        case .finished: clearPlayback()
        case .cancelled, .failed: stopSpeaking(at: .immediate)
        case .started, .paused: break
        }
        (delegate as? SpeechEventsDelegate)?.onEvent?(ObjectIdentifier(current), kind)
    }
}

extension AudioChunk {
    static func trimmingLeadingSilence(in chunks: [Self]) -> [Self] {
        guard let rate = chunks.first?.sampleRate else { return chunks }
        var quiet = 0
        var onsetBuffered = false
        for chunk in chunks {
            // A conservative peak threshold of about -54 dBFS preserves low-level onsets.
            if let onset = chunk.samples.firstIndex(where: { abs($0) > 1.0 / 512 }) {
                quiet += onset
                onsetBuffered = true
                break
            }
            quiet += chunk.samples.count
        }
        // Apply only when speech has already arrived. Preserve 150 ms of quiet
        // so the next passage can start immediately with room for a soft onset.
        guard onsetBuffered, quiet > rate / 4 else { return chunks }
        var skip = quiet - rate * 3 / 20
        let remaining = chunks.drop { chunk in
            guard skip >= chunk.samples.count else { return false }
            skip -= chunk.samples.count
            return true
        }
        guard skip > 0, let first = remaining.first else { return Array(remaining) }
        return [AudioChunk(samples: Array(first.samples.dropFirst(skip)), sampleRate: first.sampleRate,
                           paragraph: first.paragraph)] + remaining.dropFirst()
    }
}

/// Schedules PCM independently of the reader's main actor.
private final class ReaderPCMPlayback: @unchecked Sendable {
    private static let worker = DispatchQueue(label: "com.synomancer.speech.reader-playback", qos: .userInteractive)
    private static let logger = Logger(subsystem: "com.synomancer.notebook", category: "ReaderPCMPlayback")

    // A passage can start collecting PCM before the previous passage finishes.
    // This state and the playback graph are both confined to the serial queue.
    final class Input: @unchecked Sendable {
        private let paragraph: UInt32?
        fileprivate weak var playback: ReaderPCMPlayback?
        fileprivate var buffered: [AudioChunk] = []
        fileprivate var bufferedFrames = 0
        fileprivate var finished = false
        fileprivate var cancelled = false

        init(paragraph: UInt32?) { self.paragraph = paragraph }

        @concurrent
        func render(_ operation: @Sendable () async throws -> Void) async throws {
            try await operation()
            try Task.checkCancellation()
            worker.sync {
                guard !cancelled else { return }
                finished = true
                playback?.finishInput()
            }
        }

        func accept(_ chunk: AudioChunk) async throws {
            guard paragraph == chunk.paragraph else { throw LocalTTSService.TTSError.invalidAudio }
            while true {
                try Task.checkCancellation()
                let accepted = try worker.sync {
                    guard !cancelled else { throw CancellationError() }
                    if let playback {
                        let capacity = max(3 * chunk.sampleRate, playback.minimumFrames(chunk.sampleRate) + chunk.sampleRate)
                        guard playback.queuedFrames < capacity else { return false }
                        try playback.enqueue(chunk)
                    } else {
                        guard bufferedFrames < 3 * chunk.sampleRate / 2 else { return false }
                        buffered.append(chunk)
                        bufferedFrames += chunk.samples.count
                    }
                    return true
                }
                if accepted { return }
                try await Task.sleep(for: .milliseconds(20))
            }
        }

        func cancel() {
            worker.sync {
                cancelled = true
                playback = nil
                buffered.removeAll()
                bufferedFrames = 0
            }
        }
    }

    private struct Graph {
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let pitch = AVAudioUnitTimePitch()
        let format: AVAudioFormat
        let sampleRate: Int

        init(sampleRate: Int) throws {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: Double(sampleRate), channels: 1) else {
                throw LocalTTSService.TTSError.invalidAudio
            }
            self.format = format
            self.sampleRate = sampleRate
            engine.attach(player)
            engine.attach(pitch)
            if #available(macOS 27, iOS 27, visionOS 27, *) {
                try engine.connectNode(player, to: pitch, format: format)
                try engine.connectNode(pitch, to: engine.mainMixerNode, format: format)
            } else {
                engine.connect(player, to: pitch, format: format)
                engine.connect(pitch, to: engine.mainMixerNode, format: format)
            }
            engine.prepare()
            try engine.start()
        }
    }

    private var graph: Graph?
    private var passage = UUID()
    private var started = false
    private var recovering = false
    private var pausedByUser = false
    private var adaptiveBuffering = false
    private var reserveMoreAudio = false
    private var previousArrival: TimeInterval?
    private var inputFinished = false
    private var onStart: (@MainActor @Sendable () -> Void)?
    private var onFinish: (@MainActor @Sendable () -> Void)?
    private var onFailure: (@MainActor @Sendable (any Error) -> Void)?
    private var queuedFrames = 0
    private var volume: Float = 1
    private var playbackRate: Float = 1

    var rate: Float {
        get { Self.worker.sync { playbackRate } }
        set {
            Self.worker.sync {
                playbackRate = newValue
                graph?.pitch.rate = newValue
            }
        }
    }

    func begin(_ input: Input, volume: Float, rate: Float, adaptiveBuffering: Bool, trimLeadingSilence: Bool,
               onStart: @escaping @MainActor @Sendable () -> Void,
               onFinish: @escaping @MainActor @Sendable () -> Void,
               onFailure: @escaping @MainActor @Sendable (any Error) -> Void) throws {
        try Self.worker.sync {
            guard !input.cancelled else { throw CancellationError() }
            self.volume = volume
            playbackRate = rate
            #if os(macOS)
            self.adaptiveBuffering = adaptiveBuffering
            #endif
            graph?.player.volume = volume
            graph?.pitch.rate = rate
            self.onStart = onStart
            self.onFinish = onFinish
            self.onFailure = onFailure
            input.playback = self
            let buffered = trimLeadingSilence ? AudioChunk.trimmingLeadingSilence(in: input.buffered) : input.buffered
            for chunk in buffered { try enqueue(chunk) }
            input.buffered.removeAll()
            input.bufferedFrames = 0
            if input.finished { finishInput() }
        }
    }

    private func enqueue(_ chunk: AudioChunk) throws {
        if graph?.sampleRate != chunk.sampleRate {
            guard queuedFrames == 0 else { throw LocalTTSService.TTSError.invalidAudio }
            graph?.engine.stop()
            let newGraph = try Graph(sampleRate: chunk.sampleRate)
            newGraph.pitch.rate = playbackRate
            newGraph.player.volume = volume
            graph = newGraph
        }

        let frames = chunk.samples.count
        guard let graph, frames > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: graph.format, frameCapacity: AVAudioFrameCount(frames)),
              let samples = buffer.floatChannelData?[0] else { throw LocalTTSService.TTSError.invalidAudio }
        let arrival = ProcessInfo.processInfo.systemUptime
        if adaptiveBuffering, !started, let previousArrival,
           arrival - previousArrival > 0.65 / Double(playbackRate) {
            reserveMoreAudio = true
        }
        previousArrival = arrival
        buffer.frameLength = AVAudioFrameCount(frames)
        chunk.samples.withUnsafeBufferPointer { samples.update(from: $0.baseAddress!, count: frames) }
        queuedFrames += frames
        let id = passage
        graph.player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Self.worker.async { [weak self] in
                guard let self, self.passage == id else { return }
                self.queuedFrames -= frames
                if self.queuedFrames == 0 {
                    if self.inputFinished {
                        self.notifyFinished()
                    } else if self.started {
                        Self.logger.debug("Reader PCM queue ran out while synthesis was active")
                        if self.adaptiveBuffering {
                            self.reserveMoreAudio = true
                            self.recovering = true
                            self.graph?.player.pause()
                        }
                    }
                }
            }
        }
        startIfReady()
    }

    private func finishInput() {
        inputFinished = true
        if queuedFrames == 0 { notifyFinished() }
        else { startIfReady() }
    }

    private func notifyFinished() {
        if let onFinish { Task { @MainActor in onFinish() } }
    }

    private func minimumFrames(_ sampleRate: Int) -> Int {
        #if os(macOS)
        let playbackSeconds = reserveMoreAudio ? 3.0 : 0.5
        // Desktop BF16 emits up to eight 80 ms frames per batch. Keep one
        // batch ahead of the ordinary reserve so a late batch can still arrive in time.
        let batchSeconds = adaptiveBuffering && !reserveMoreAudio ? 0.64 : 0
        return Int((Double(sampleRate) * (Double(playbackRate) * playbackSeconds + batchSeconds)).rounded(.up))
        #else
        return sampleRate * 3 / 20
        #endif
    }

    private func startIfReady() {
        guard let graph, !pausedByUser, !started || recovering,
              queuedFrames > 0, inputFinished || queuedFrames >= minimumFrames(graph.sampleRate) else { return }
        do {
            try play(graph.player)
            recovering = false
            Self.logger.debug("Reader PCM started playing from \(self.queuedFrames, privacy: .public) queued frames")
            if !started, let onStart { Task { @MainActor in onStart() } }
            started = true
        } catch {
            notifyFailure(error)
        }
    }

    func pause() -> Bool {
        Self.worker.sync {
            guard started, let graph else { return false }
            pausedByUser = true
            graph.player.pause()
            return true
        }
    }

    func resume() -> Bool {
        Self.worker.sync {
            guard started, let graph else { return false }
            pausedByUser = false
            if recovering {
                startIfReady()
                return true
            }
            do {
                try play(graph.player)
                return true
            } catch {
                notifyFailure(error)
                return false
            }
        }
    }

    private func notifyFailure(_ error: any Error) {
        if let onFailure { Task { @MainActor in onFailure(error) } }
    }

    private func play(_ player: AVAudioPlayerNode) throws {
        if #available(macOS 27, iOS 27, visionOS 27, *) { try player.playAudio() }
        else { player.play() }
    }

    private func reset() {
        passage = UUID()
        graph?.player.stop()
        queuedFrames = 0
        started = false
        recovering = false
        pausedByUser = false
        reserveMoreAudio = false
        previousArrival = nil
        inputFinished = false
        onStart = nil
        onFinish = nil
        onFailure = nil
    }

    func clear() {
        Self.worker.sync { reset() }
    }

    func stop() {
        Self.worker.sync {
            reset()
            graph?.engine.stop()
            graph = nil
        }
    }
}

/// The system supplies PCM off the main actor. Serialize file writes and settle once,
/// including voices that report completion through the delegate instead of an empty buffer.
private final class NativeSpeechAudio: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let folder: URL
    private let utteranceID: ObjectIdentifier
    private var output: AVAudioFile?
    private var completion: (@MainActor @Sendable (Result<URL?, any Error>) -> Void)?

    init(utterance: AVSpeechUtterance,
         completion: @escaping @MainActor @Sendable (Result<URL?, any Error>) -> Void) throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        utteranceID = ObjectIdentifier(utterance)
        self.completion = completion
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
    }

    deinit { try? FileManager.default.removeItem(at: folder) }

    nonisolated func receive(_ buffer: AVAudioBuffer) {
        lock.withLock {
            guard completion != nil else { return }
            guard let pcm = buffer as? AVAudioPCMBuffer else {
                finish(.failure(LocalTTSService.TTSError.invalidAudio))
                return
            }
            if pcm.frameLength == 0 {
                finish(.success(output?.url))
                return
            }
            do {
                if output == nil {
                    output = try AVAudioFile(forWriting: folder.appendingPathComponent("speech.caf"),
                                             settings: pcm.format.settings, commonFormat: pcm.format.commonFormat,
                                             interleaved: pcm.format.isInterleaved)
                }
                try output?.write(from: pcm)
            } catch {
                finish(.failure(error))
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        guard ObjectIdentifier(utterance) == utteranceID else { return }
        lock.withLock { finish(.success(output?.url)) }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        guard ObjectIdentifier(utterance) == utteranceID else { return }
        lock.withLock { finish(.failure(CancellationError())) }
    }

    // Call with the lock held. Release the writer to finalize the audio file before playback opens it.
    private func finish(_ result: Result<URL?, any Error>) {
        guard let completion else { return }
        self.completion = nil
        output = nil
        Task { @MainActor in completion(result) }
    }
}

@MainActor
private final class SpeechEventsDelegate: NSObject, AVSpeechSynthesizerDelegate {
    enum Kind: Sendable { case started, paused, finished, cancelled, failed(String) }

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
    private let nativeSynthesizer: any SystemSpeechSynthesizing
    private let nativeReader: any ReaderSpeechPlaying
    private var renderedVoice: (any ReaderSpeechPlaying)?
    private var playbackBackend: SpeechVoiceBackend = .native
    private var synthesizer: any SystemSpeechSynthesizing { renderedVoice ?? nativeSynthesizer }
    private lazy var kernStrideSystem = ReaderVoice(backend: .kernStrideSystem, preferences: preferences)
    private lazy var kernStrideQwen = ReaderVoice(backend: .kernStrideQwen, preferences: preferences)
    private lazy var kernStrideClone = ReaderVoice(backend: .kernStrideClone, preferences: preferences)
    private lazy var localQwen = ReaderVoice(backend: .localQwen, preferences: preferences)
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
    private var pendingUtterances: ArraySlice<AVSpeechUtterance> = []
    private var prefetchedUtterances: ArraySlice<AVSpeechUtterance>?
    private var prefetchedReadingFailure: String?
    private var readingTask: Task<Void, Never>?
    private var readingTimeout: Task<Void, Never>?
    private var onEmptyReading: (() -> Void)?
    private var onCompletedReading: (() -> Void)?
    private var onInterruptedReading: ((String?) -> Void)?
    private var onReadingSegmentStarted: ((SpeechReadingStream.Position) -> Void)?
    @Published private var playingReadingSegment: SpeechReadingStream.Segment?
    private var utteranceStarted = false
    private var pauseRequested = false
#if os(iOS)
    private var readerInactivityObserver: AnyCancellable?
#endif

    @Published private var owner: PlaybackOwner?
    @Published private var readingFailure: String?
    @Published private(set) var isReaderPaused = false
    @Published private(set) var readingSpeed: ReaderPlaybackSpeed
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
         synthesizer: any SystemSpeechSynthesizing = AVSpeechSynthesizer(),
         reader: (any ReaderSpeechPlaying)? = nil) {
        self.preferences = preferences
        self.playbackVolume = playbackVolume
        self.nativeSynthesizer = synthesizer
        self.nativeReader = reader ?? ReaderVoice(backend: .native, preferences: preferences)
        self.readingSpeed = ReaderPlaybackSpeed(rawValue: preferences.double(forKey: ReaderPlaybackSpeed.preferenceKey)) ?? .normal
        super.init()
        synthesizer.delegate = speechDelegate
        speechDelegate.onEvent = { [weak self] identity, event in
            guard let self, self.utteranceID == identity else { return }
            switch event {
            case .started:
                guard !self.utteranceStarted else { return }
                self.utteranceStarted = true
                if self.pauseRequested { self.pauseCurrentUtterance() }
                self.reportReadingSegmentStart()
                self.prepareFollowingUtterance()
            case .paused:
                if self.pauseRequested, self.synthesizer.isPaused { self.isReaderPaused = true }
            case .finished:
                self.utteranceID = nil
                self.utteranceStarted = false
                if self.owner?.isReader == true {
                    if self.pendingUtterances.isEmpty {
                        self.playingReadingSegment = nil
                        self.readingStream?.completeSegment()
                        if let message = self.prefetchedReadingFailure {
                            self.readingFailure = message
                            self.prefetchedReadingFailure = nil
                        }
                    }
                    self.speakNextReadingSegment()
                } else if let utterance = self.pendingUtterances.popFirst() {
                    self.speakUtterance(utterance)
                } else {
                    self.finish()
                }
            case .cancelled:
                self.finishInterruptedReading()
            case .failed(let message):
                self.finishInterruptedReading(message)
            }
        }
#if os(iOS)
        readerInactivityObserver = NotificationCenter.default
            .publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in self?.stopReadingWhenInactive() }
#endif
        fetchVoices()
    }

    func stopReadingWhenInactive() {
        guard owner?.isReader == true else { return }
        stopCurrentPlayback()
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
        let backend = SpeechVoiceBackend.selection(in: preferences)
        playbackBackend = backend
        if backend.usesQwen {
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
            generationTask = Task { [weak self] in
                do {
                    let reference = backend == .kernStrideClone ? try VoiceCloneReference.selected(in: settings) : nil
                    let cache = try await SpeechCacheAccess.speechConfiguration(in: settings, voiceClone: reference != nil)
                    try Task.checkCancellation()
                    let chunks = SpeechTextChunks.split(text).flatMap {
                        SpeechReadingVoice.runs(text: $0, language: nil, available: [])
                    }
                    guard !chunks.isEmpty else { self?.finish(); return }
                    let session = try await LocalTTSService.shared.openSession(cache: cache, reference: reference)
                    defer { Task { await session.close() } }
                    self?.segmentCount = chunks.count
                    for (index, chunk) in chunks.enumerated() {
                        try Task.checkCancellation()
                        guard let self, self.requestID == request else { return }
                        self.generationStatus = "Generating Speech \(index + 1) / \(chunks.count)…"
                        self.lastActivity = Date()
                        let profile = LocalTTSService.profile(text: chunk.text, voiceLanguage: chunk.voice?.language,
                                                             in: settings)
                        try await session.speak(
                            text: chunk.text, language: profile.language, speaker: profile.speaker,
                            paragraph: backend.usesParagraphStream ? UInt32(index + 1) : nil,
                            consume: { [weak self] chunk in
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
            let voice = AVSpeechSynthesisVoice(identifier: identifier)
            if backend == .kernStrideSystem {
                kernStrideSystem.delegate = speechDelegate
                kernStrideSystem.playbackSpeed = 1
                renderedVoice = kernStrideSystem
                pendingUtterances = SpeechTextChunks.passages(text).map { passage in
                    let utterance = AVSpeechUtterance(string: passage)
                    utterance.voice = voice
                    utterance.volume = playbackVolume
                    return utterance
                }[...]
                if let utterance = pendingUtterances.popFirst() { speakUtterance(utterance) }
                else { finish() }
            } else {
                let utterance = AVSpeechUtterance(string: text)
                utterance.voice = voice
                utterance.rate = 0.5
                speakUtterance(utterance)
            }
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

    var readsWholeParagraphs: Bool { SpeechVoiceBackend.selection(in: preferences).usesQwen }

    func readingHighlight(for sessionID: UUID) -> SpeechReadingStream.Segment? {
        isReading(for: sessionID) ? playingReadingSegment : nil
    }

    func readingError(for sessionID: UUID) -> String? {
        isReading(for: sessionID) ? readingFailure : nil
    }

    func read(_ segments: [ReadingSegment], for sessionID: UUID, onInterrupted: ((String?) -> Void)? = nil) throws {
        guard !segments.isEmpty else { return }
        try startReading(for: sessionID)
        readingSegments = segments.makeIterator()
        onInterruptedReading = onInterrupted
        speakNextReadingSegment()
    }

    func read(_ stream: SpeechReadingStream, for sessionID: UUID,
              onSegmentStarted: ((SpeechReadingStream.Position) -> Void)? = nil, onEmpty: @escaping () -> Void,
              onInterrupted: @escaping (String?) -> Void, onCompleted: (() -> Void)? = nil) throws {
        try startReading(for: sessionID)
        readingStream = stream
        onReadingSegmentStarted = onSegmentStarted
        onEmptyReading = onEmpty
        onInterruptedReading = onInterrupted
        onCompletedReading = onCompleted
        speakNextReadingSegment()
    }

    private func startReading(for sessionID: UUID) throws {
        stopCurrentPlayback()
        try activateAudioSession()
        let reader: any ReaderSpeechPlaying
        playbackBackend = SpeechVoiceBackend.selection(in: preferences)
        switch playbackBackend {
        case .native: reader = nativeReader
        case .kernStrideSystem: reader = kernStrideSystem
        case .kernStrideQwen: reader = kernStrideQwen
        case .kernStrideClone: reader = kernStrideClone
        case .localQwen: reader = localQwen
        }
        reader.delegate = speechDelegate
        reader.playbackSpeed = Float(readingSpeed.rawValue)
        renderedVoice = reader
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
        guard utteranceStarted, !pauseRequested, !isReaderPaused,
              case .speaking(let segment) = readingStream?.state,
              segment.start != playingReadingSegment?.start else { return }
        playingReadingSegment = segment
        onReadingSegmentStarted?(segment.start)
    }

    func stopReading(for sessionID: UUID) {
        if isReading(for: sessionID) { stopCurrentPlayback() }
    }

    func setReadingSpeed(_ speed: ReaderPlaybackSpeed) {
        guard readingSpeed != speed else { return }
        readingSpeed = speed
        preferences.set(speed.rawValue, forKey: ReaderPlaybackSpeed.preferenceKey)
        if owner?.isReader == true { renderedVoice?.playbackSpeed = Float(speed.rawValue) }
    }

    private func speakNextReadingSegment() {
        guard utteranceID == nil else { return }
        if pauseRequested { isReaderPaused = true; return }
        if let utterance = pendingUtterances.popFirst() {
            speakUtterance(utterance)
        } else if let stream = readingStream {
            switch stream.state {
            case .idle: loadNextReadingSegment()
            case .ready(nil):
                let onEnd = stream.hasCompletedSegment ? onCompletedReading : onEmptyReading
                finish()
                onEnd?()
            case .ready:
                if let segment = readingStream?.startSegment() {
                    startReadingUtterances(prefetchedUtterances
                        ?? makeReadingUtterances(.init(text: segment.text, language: segment.language)))
                }
            case .loading, .speaking, .failed: break
            }
        } else if prefetchedUtterances != nil {
            startReadingUtterances(prefetchedUtterances ?? [])
        } else if let segment = readingSegments?.next() {
            startReadingUtterances(makeReadingUtterances(segment))
        } else {
            finish()
        }
    }

    private func prepareFollowingUtterance() {
        guard let renderer = renderedVoice as? any SpeechPreparing else { return }
        if owner?.isReader == true {
            if let (request, position) = readingStream?.prefetch() {
                loadReadingSegment(at: position, request: request)
            }
            if prefetchedUtterances == nil {
                if let segment = readingStream?.nextSegment {
                    prefetchedUtterances = makeReadingUtterances(.init(text: segment.text, language: segment.language))
                } else if readingStream == nil, let segment = readingSegments?.next() {
                    prefetchedUtterances = makeReadingUtterances(segment)
                }
            }
        }
        if let next = pendingUtterances.first ?? prefetchedUtterances?.first {
            renderer.prepare(next)
        }
    }

    private func loadNextReadingSegment() {
        guard let position = readingStream?.position, let request = readingStream?.request() else { return }
        loadReadingSegment(at: position, request: request)
    }

    private func loadReadingSegment(at position: SpeechReadingStream.Position, request: UUID) {
        guard let stream = readingStream else { return }
        readingTask = Task { [weak self] in
            do {
                let segment = try await stream.load(position)
                guard !Task.isCancelled, let self, self.readingStream?.receive(segment, for: request) == true else { return }
                self.readingTask = nil
                self.readingTimeout?.cancel()
                self.readingTimeout = nil
                if self.utteranceID == nil { self.speakNextReadingSegment() }
                else if self.utteranceStarted { self.prepareFollowingUtterance() }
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
        if case .speaking = readingStream?.state { prefetchedReadingFailure = message }
        else { readingFailure = message }
    }

    private func finishInterruptedReading(_ message: String? = nil) {
        let reading = owner?.isReader == true
        let interrupted = reading ? onInterruptedReading : nil
        if !reading { errorMessage = message }
        finish()
        interrupted?(message)
    }

    private func makeReadingUtterances(_ segment: ReadingSegment) -> ArraySlice<AVSpeechUtterance> {
        let usesQwen = playbackBackend.usesQwen
        let runs = SpeechReadingVoice.runs(text: segment.text, language: segment.language, available: voices,
                                           usesQwen: usesQwen)
        let preferred = preferences.string(forKey: "voiceIdentifier").flatMap(AVSpeechSynthesisVoice.init(identifier:))
        return runs.flatMap { run in
            Self.preparedReadingRequests(for: run, usesQwen: usesQwen).map { request -> AVSpeechUtterance in
                let utterance = ReaderUtterance(string: request.text)
                utterance.expandedStandaloneLetters = request.expandedStandaloneLetters
                utterance.voice = usesQwen ? run.voice : SpeechReadingVoice.preferred(preferred, for: run.voice)
                utterance.volume = playbackVolume
                return utterance
            }
        }[...]
    }

    struct ReadingRequest: Equatable {
        let text: String
        let expandedStandaloneLetters: Bool
    }

    static func readingRequests(for run: SpeechReadingVoice.Run, usesQwen: Bool) -> [String] {
        preparedReadingRequests(for: run, usesQwen: usesQwen).map(\.text)
    }

    static func preparedReadingRequests(for run: SpeechReadingVoice.Run, usesQwen: Bool) -> [ReadingRequest] {
        let passages = SpeechReadingVoice.preparedPassages(run, usesQwen: usesQwen)
        // Keep the pauses inserted by pronunciation rules within the paragraph's request.
        let text = passages.map(\.text).joined(separator: "\n")
        let requests = SpeechTextChunks.passages(text)
        var ranges: [NSRange] = []
        if usesQwen {
            var offset = 0
            for passage in passages {
                ranges += passage.expandedLetterRanges.map { NSRange(location: offset + $0.location, length: $0.length) }
                offset += passage.text.utf16.count + 1
            }
        }
        guard !ranges.isEmpty else {
            return requests.map { .init(text: $0, expandedStandaloneLetters: false) }
        }

        // The splitter emits ordered substrings of the normalized paragraph.
        // Match their ranges so a split request inherits only its own expansions.
        let source = text as NSString
        var cursor = 0
        var first = 0
        return requests.map { request in
            let range = source.range(of: request, options: .literal,
                                     range: NSRange(cursor..<source.length))
            guard range.location != NSNotFound else {
                return .init(text: request, expandedStandaloneLetters: false)
            }
            cursor = NSMaxRange(range)
            while first < ranges.count && NSMaxRange(ranges[first]) <= range.location { first += 1 }
            let expanded = first < ranges.count && NSIntersectionRange(ranges[first], range).length > 0
            return .init(text: request, expandedStandaloneLetters: expanded)
        }
    }

    private func startReadingUtterances(_ utterances: ArraySlice<AVSpeechUtterance>) {
        pendingUtterances = utterances
        prefetchedUtterances = nil
        if let utterance = pendingUtterances.popFirst() {
            speakUtterance(utterance)
        } else {
            readingStream?.completeSegment()
            speakNextReadingSegment()
        }
    }

    private func speakUtterance(_ utterance: AVSpeechUtterance) {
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
        renderedVoice?.stopSpeaking(at: .immediate)
        renderedVoice = nil
        pendingUtterances = []
        prefetchedUtterances = nil
        prefetchedReadingFailure = nil
        readingSegments = nil
        readingStream = nil
        readingTask?.cancel()
        readingTask = nil
        readingTimeout?.cancel()
        readingTimeout = nil
        readingFailure = nil
        onEmptyReading = nil
        onCompletedReading = nil
        onInterruptedReading = nil
        onReadingSegmentStarted = nil
        playingReadingSegment = nil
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
