import Foundation
import AVFoundation
import AudioCommon

@main
@MainActor
struct SpeechPlaybackTests {
    static func main() async throws {
        setbuf(stdout, nil)
        try await checkReaderInterruption()
        if CommandLine.arguments.contains("--reader-speech-control") { return }
        let domain = "Synomancer.PlaybackTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        preferences.set("local", forKey: "speechBackend")
        preferences.set("english", forKey: "localTTSLanguage")
        preferences.set("ryan", forKey: "localTTSSpeaker")
        preferences.set(CommandLine.arguments[1], forKey: SpeechCacheAccess.homeKey)
        let speaker = SpeechSynthesizer(preferences: preferences, playbackVolume: 0)
        let temp = FileManager.default.temporaryDirectory
        func files() -> Set<URL> {
            Set(((try? FileManager.default.contentsOfDirectory(at: temp, includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.lastPathComponent.hasPrefix("synomancer-tts-") })
        }
        let before = files()
        var completions = 0
        let longAnswer = "# Answer\n" + String(repeating: "This is a local speech test. The next paragraph explains another point. ", count: 8)
        preferences.set(true, forKey: AutomaticResponseSpeech.enabledKey)
        var automaticText: String?
        let automatic = AutomaticResponseSpeech(preferences: preferences,
            speak: { text in
                automaticText = text
                await speaker.speak(text: text) { completions += 1 }
            }, stop: { await speaker.stopSpeaking() })
        automatic.responseCompleted("<think>Do not read this reasoning.</think>" + longAnswer)
        for _ in 0..<100 where !speaker.isSpeaking { try await Task.sleep(for: .milliseconds(10)) }
        precondition(automaticText == longAnswer.trimmingCharacters(in: .whitespacesAndNewlines) && speaker.isSpeaking)
        let start = Date()
        while speaker.isGenerating, Date().timeIntervalSince(start) < 90 {
            try await Task.sleep(for: .milliseconds(50))
        }
        precondition(speaker.errorMessage == nil, speaker.errorMessage ?? "")
        precondition(speaker.isSpeaking && !speaker.isGenerating)
        precondition(speaker.generatedAudioChunks > 0 && speaker.generatedSegments == 0 && speaker.segmentCount > 0)
        print("PASS: actual muted PCM playback begins before even the first text segment finishes generating; first playback=\(Date().timeIntervalSince(start))s")
        automatic.cancel()
        for _ in 0..<100 where speaker.isSpeaking { try await Task.sleep(for: .milliseconds(10)) }
        precondition(!speaker.isSpeaking && !speaker.isGenerating && completions == 1)
        for _ in 0..<100 where !files().subtracting(before).isEmpty {
            try await Task.sleep(for: .milliseconds(100))
        }
        precondition(files().subtracting(before).isEmpty, "Cancelled audio files were not removed")
        print("PASS: stop cancels generation/playback, finishes once and removes temporary files")
        print("PASS: auto-read routes only the completed answer into real local TTS and stops muted playback")

        // Start immediately after stop; the old GPU producer must finish before
        // a new stream reuses the cached model. Old buffer callbacks are ignored.
        await speaker.speak(text: "This is a speech playback test.") { completions += 1 }
        let second = Date()
        var received = 0
        var played = 0
        var firstPlayback: Double?
        while speaker.isSpeaking, Date().timeIntervalSince(second) < 60 {
            received = max(received, speaker.generatedAudioChunks)
            played = max(played, speaker.playedAudioChunks)
            if !speaker.isGenerating, firstPlayback == nil { firstPlayback = Date().timeIntervalSince(second) }
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(received > 1 && played > 0 && firstPlayback != nil)
        print("BENCH: warm App first PCM playback=\(firstPlayback!)s chunks=\(received), played before completion=\(played)")
        precondition(speaker.errorMessage == nil, speaker.errorMessage ?? "")
        precondition(!speaker.isSpeaking && completions == 2)
        precondition(files().subtracting(before).isEmpty)
        print("PASS: actual muted PCM playback completion resets state and cleans up")

        let multiSegment = String(repeating: "This is a local speech test. ", count: 12)
        precondition(SpeechTextChunks.split(multiSegment, firstLimit: 256, limit: 256).count > 1)
        await speaker.speak(text: multiSegment) { completions += 1 }
        let third = Date()
        var completedSegments = 0
        var playedChunks = 0
        while speaker.isSpeaking, Date().timeIntervalSince(third) < 90 {
            completedSegments = max(completedSegments, speaker.generatedSegments)
            playedChunks = max(playedChunks, speaker.playedAudioChunks)
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(speaker.errorMessage == nil, speaker.errorMessage ?? "")
        precondition(!speaker.isSpeaking && completions == 3 && completedSegments > 0 && playedChunks > 5)
        precondition(files().subtracting(before).isEmpty)
        precondition(speaker.lastPlaybackMetrics?.underruns == 0, "Playback queue ran dry inside a multi-segment answer")
        print("BENCH: complete playback underruns=\(speaker.lastPlaybackMetrics!.underruns), max queued PCM=\(speaker.lastPlaybackMetrics!.maximumBufferedSeconds)s")
        print("PASS: complete multi-segment answer drains PCM playback continuously and finishes once")
        try await checkReaderAudioFocus(speaker)
        try await checkStreamingReaderAudio(speaker)
    }

    private static func checkReaderAudioFocus(_ speaker: SpeechSynthesizer) async throws {
        let session = UUID()
        let otherSession = UUID()
        let passage = String(repeating: "This paragraph belongs to the current book. ", count: 3)
        try speaker.read([.init(text: passage, language: "en-US"),
                          .init(text: "This is the second paragraph.", language: "en-US")], for: session)
        for _ in 0..<100 where !speaker.isReaderPaused {
            speaker.pauseReading(for: session)
            try await Task.sleep(for: .milliseconds(30))
        }
        precondition(speaker.isReaderPaused && speaker.isReading(for: session), "The system voice must pause")

        await speaker.speak(text: "Automatic chat response", automatically: true)
        speaker.stopAutomaticSpeech()
        speaker.stopReading(for: otherSession)
        await speaker.stopSpeaking()
        precondition(speaker.isReaderPaused && speaker.isReading(for: session) && !speaker.isChatSpeaking)

        speaker.continueReading(for: session)
        precondition(!speaker.isReaderPaused && speaker.isReading(for: session))
        for _ in 0..<360 where speaker.isReading(for: session) {
            try await Task.sleep(for: .milliseconds(60))
        }
        precondition(!speaker.isSpeaking, "Both paragraphs must complete")

        await speaker.speak(text: "Manual chat reading")
        speaker.stopReading(for: session)
        speaker.stopAutomaticSpeech()
        precondition(speaker.isChatSpeaking)
        await speaker.stopSpeaking()
        print("PASS: muted system reading pauses and resumes without chat or another book taking its playback")
    }

    private static func checkStreamingReaderAudio(_ speech: SpeechSynthesizer) async throws {
        typealias Position = SpeechReadingStream.Position
        typealias Segment = SpeechReadingStream.Segment
        enum ReadError: Error { case unavailable }
        @MainActor final class Source {
            var requests: [(Position, CheckedContinuation<Segment?, any Error>)] = []

            func load(_ position: Position) async throws -> Segment? {
                try await withCheckedThrowingContinuation { requests.append((position, $0)) }
            }
        }
        func wait(_ description: String, until condition: () -> Bool) async throws {
            for _ in 0..<400 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(20))
            }
            preconditionFailure("Timed out waiting for " + description)
        }

        let owner = UUID()
        let start = Position(section: 0, offset: 0)
        let firstEnd = Position(section: 0, offset: 4)
        let secondStart = Position(section: 1, offset: 0)
        let secondEnd = Position(section: 1, offset: 3)
        let first = Segment(text: "Yes.", language: "en-US", start: start, end: firstEnd)
        let second = Segment(text: "Go.", language: "en-US", start: secondStart, end: secondEnd)
        let source = Source()
        func play(from position: Position) throws {
            try speech.read(.init(start: position, load: source.load), for: owner,
                            onEmpty: { preconditionFailure("The reader has text") },
                            onInterrupted: { preconditionFailure("The system voice was interrupted") })
        }

        try play(from: start)
        try await wait("the first source request") { source.requests.count == 1 }
        precondition(source.requests[0].0 == start)
        source.requests[0].1.resume(returning: first)
        try await wait("the first utterance to finish") { source.requests.count == 2 }
        precondition(source.requests[1].0 == firstEnd)
        speech.pauseReading(for: owner)
        source.requests[1].1.resume(throwing: ReadError.unavailable)
        try await wait("a retryable text error") { speech.readingError(for: owner) != nil }
        speech.retryReading(for: owner)
        speech.retryReading(for: owner)
        try await wait("a single retry") { source.requests.count == 3 }
        precondition(source.requests[2].0 == firstEnd)
        source.requests[2].1.resume(returning: second)
        try await Task.sleep(for: .seconds(1))
        precondition(source.requests.count == 3 && speech.isReaderPaused)
        speech.continueReading(for: owner)
        speech.continueReading(for: owner)
        try await wait("the second utterance to finish exactly once") { source.requests.count == 4 }
        precondition(source.requests[3].0 == secondEnd)
        source.requests[3].1.resume(returning: nil)
        try await wait("natural end of book") { !speech.isReading(for: owner) }

        try play(from: start)
        try await wait("the old session's pending request") { source.requests.count == 5 }
        speech.stopReading(for: owner)
        try play(from: secondStart)
        try await wait("the new session's pending request") { source.requests.count == 6 }
        source.requests[4].1.resume(returning: first)
        try await Task.sleep(for: .milliseconds(700))
        precondition(source.requests.count == 6 && speech.isReading(for: owner) && speech.readingError(for: owner) == nil)
        source.requests[5].1.resume(returning: second)
        try await wait("only the new utterance to finish") { source.requests.count == 7 }
        precondition(source.requests[6].0 == secondEnd)
        source.requests[6].1.resume(returning: nil)
        try await wait("the replacement session to finish") { !speech.isReading(for: owner) }
        print("PASS: mute system reading retried while paused, continued once and rejected the stopped session's result")
    }

    private static func checkReaderInterruption() async throws {
        typealias Position = SpeechReadingStream.Position
        typealias Segment = SpeechReadingStream.Segment
        let voice = ReaderVoiceProbe()
        let speech = SpeechSynthesizer(preferences: .standard, playbackVolume: 0, synthesizer: voice)
        let owner = UUID()
        let firstText = "晨钟一响，河水向东，晚船靠岸。"
        let secondText = "灯亮，船停。"
        let start = Position(section: 0, offset: 0)
        let restart = Position(section: 0, offset: 6)
        let chapterEnd = Position(section: 0, offset: firstText.utf16.count)
        let next = Position(section: 1, offset: 0)
        let selectedEnd = Position(section: 1, offset: 2)
        let documentEnd = Position(section: 1, offset: secondText.utf16.count)
        var loads: [Position] = []
        var playbackStarts: [Position] = []
        var interruptions = 0

        func play(from position: Position, through endpoint: Position) throws {
            let source = SpeechReadingStream(start: position) { position in
                loads.append(position)
                switch position {
                case start: return Segment(text: firstText, language: nil, start: start, end: chapterEnd)
                case restart: return Segment(text: "水向东，晚船靠岸。", language: nil, start: restart, end: chapterEnd)
                case chapterEnd:
                    let text = endpoint == selectedEnd ? "灯亮" : secondText
                    return Segment(text: text, language: nil, start: next, end: endpoint)
                default: return nil
                }
            }
            try speech.read(source, for: owner, onSegmentStarted: { playbackStarts.append($0) }, onEmpty: { preconditionFailure("The fixture has readable text") },
                            onInterrupted: { interruptions += 1 })
        }

        func wait(_ message: String, until condition: () -> Bool) async throws {
            for _ in 0..<250 {
                if condition() { return }
                try await Task.sleep(for: .milliseconds(4))
            }
            preconditionFailure(message)
        }

        func confirmPause(_ utterance: AVSpeechUtterance, starts: Bool = true) async throws {
            let expected = voice.pauses + 1
            speech.pauseReading(for: owner)
            if starts { voice.emit(.started, utterance) }
            try await wait("The current utterance was not asked to pause") { voice.pauses == expected }
            voice.isPaused = true
            voice.emit(.paused, utterance)
            try await wait("The pause was not confirmed") { speech.isReaderPaused }
        }

        try play(from: start, through: documentEnd)
        try await wait("The initial passage was not submitted") { voice.utterances.count == 1 }
        let first = voice.utterances[0]
        try await confirmPause(first)
        precondition(playbackStarts.isEmpty)
        speech.continueReading(for: owner)
        speech.continueReading(for: owner)
        precondition(playbackStarts == [start])
        precondition(voice.resumes == 1 && !speech.isReaderPaused && voice.utterances.count == 1)
        voice.emit(.paused, first)
        for _ in 0..<10 { await Task.yield() }
        precondition(!speech.isReaderPaused, "A delayed pause callback overrode a successful resume")
        voice.rejectPause = true
        speech.pauseReading(for: owner)
        voice.rejectPause = false
        try await confirmPause(first, starts: false)
        voice.isPaused = false
        voice.isSpeaking = false
        voice.emit(.cancelled, first)
        try await wait("The invalidated utterance did not end its reading") { interruptions == 1 }
        precondition(!speech.isReaderPaused && !speech.isReading(for: owner) && loads == [start])

        for endpoint in [selectedEnd, documentEnd] {
            loads.removeAll()
            let count = voice.utterances.count
            try play(from: restart, through: endpoint)
            voice.emit(.finished, first)
            voice.emit(.cancelled, first)
            try await wait("A new reading did not start at the requested position") { voice.utterances.count == count + 1 }
            let leading = voice.utterances[count]
            precondition(leading.speechString == "水向东，晚船靠岸。" && loads == [restart])
            voice.emit(.finished, leading)
            try await wait("The next chapter was not submitted") { voice.utterances.count == count + 2 }
            let trailing = voice.utterances[count + 1]
            voice.emit(.finished, leading)
            voice.emit(.cancelled, first)
            voice.emit(.finished, trailing)
            try await wait("The restarted reading did not finish") { !speech.isReading(for: owner) }
            precondition(voice.utterances.count == count + 2 && loads == [restart, chapterEnd, endpoint])
            precondition(trailing.speechString == (endpoint == selectedEnd ? "灯亮" : "灯亮，船停。") && interruptions == 1)
        }

        loads.removeAll()
        let count = voice.utterances.count
        try play(from: start, through: documentEnd)
        try await wait("The resume-refusal fixture did not start") { voice.utterances.count == count + 1 }
        let lost = voice.utterances[count]
        try await confirmPause(lost)
        voice.isPaused = false
        voice.isSpeaking = false
        let resumeCount = voice.resumes
        speech.continueReading(for: owner)
        speech.continueReading(for: owner)
        voice.emit(.cancelled, lost)
        voice.emit(.finished, lost)
        for _ in 0..<10 { await Task.yield() }
        precondition(interruptions == 2 && !speech.isReading(for: owner) && !speech.isReaderPaused)
        precondition(voice.resumes == resumeCount + 1 && voice.utterances.count == count + 1 && loads == [start])

        loads.removeAll()
        let boundaryCount = voice.utterances.count
        try play(from: start, through: documentEnd)
        try await wait("The boundary fixture did not start") { voice.utterances.count == boundaryCount + 1 }
        let completed = voice.utterances[boundaryCount]
        try await confirmPause(completed)
        voice.emit(.finished, completed)
        for _ in 0..<10 { await Task.yield() }
        precondition(voice.utterances.count == boundaryCount + 1 && loads == [start] && speech.isReaderPaused)
        let beforeBoundaryResume = voice.resumes
        speech.continueReading(for: owner)
        try await wait("Continuing at the chapter boundary did not read the next text") { voice.utterances.count == boundaryCount + 2 }
        precondition(voice.resumes == beforeBoundaryResume && voice.utterances.last?.speechString == secondText)
        let stopped = voice.utterances[boundaryCount + 1]
        precondition(playbackStarts == [start])
        voice.emit(.started, stopped)
        try await wait("The next page only follows playback start") { playbackStarts == [start, next] }
        speech.stopReading(for: owner)
        voice.emit(.started, stopped)
        voice.emit(.cancelled, stopped)
        for _ in 0..<10 { await Task.yield() }
        precondition(playbackStarts == [start, next])
        precondition(interruptions == 2 && !speech.isReading(for: owner) && loads == [start, chapterEnd])

        try speech.read([.init(text: "只朗读这个 OCR 选区。", language: nil)], for: owner,
                        onInterrupted: { interruptions += 1 })
        let recognized = voice.utterances.last!
        try await confirmPause(recognized)
        voice.emit(.cancelled, recognized)
        voice.emit(.cancelled, recognized)
        try await wait("A cancelled OCR selection did not notify the reader") { interruptions == 3 }
        precondition(!speech.isReading(for: owner))
        print("PASS: delayed callbacks, both interruption routes, exact selection and continuation restarts, paused chapter boundary, and explicit stop")
    }
}

@MainActor
private final class ReaderVoiceProbe: SystemSpeechSynthesizing {
    enum Event { case started, paused, finished, cancelled }

    weak var delegate: AVSpeechSynthesizerDelegate?
    var isSpeaking = false
    var isPaused = false
    var rejectPause = false
    private(set) var pauses = 0
    private(set) var resumes = 0
    private(set) var utterances: [AVSpeechUtterance] = []
    private let callbackSource = AVSpeechSynthesizer()

    func speak(_ utterance: AVSpeechUtterance) {
        isSpeaking = true
        isPaused = false
        utterances.append(utterance)
    }

    func pauseSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        pauses += 1
        return isSpeaking && !rejectPause
    }

    func continueSpeaking() -> Bool {
        resumes += 1
        guard isPaused else { return false }
        isPaused = false
        return true
    }

    func stopSpeaking(at boundary: AVSpeechBoundary) -> Bool {
        isSpeaking = false
        isPaused = false
        return true
    }

    func emit(_ event: Event, _ utterance: AVSpeechUtterance) {
        switch event {
        case .started: delegate?.speechSynthesizer?(callbackSource, didStart: utterance)
        case .paused: delegate?.speechSynthesizer?(callbackSource, didPause: utterance)
        case .finished:
            if utterances.last === utterance {
                isSpeaking = false
                isPaused = false
            }
            delegate?.speechSynthesizer?(callbackSource, didFinish: utterance)
        case .cancelled:
            if utterances.last === utterance {
                isSpeaking = false
                isPaused = false
            }
            delegate?.speechSynthesizer?(callbackSource, didCancel: utterance)
        }
    }
}
