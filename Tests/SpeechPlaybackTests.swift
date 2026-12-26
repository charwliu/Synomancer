import Foundation
import AVFoundation

@main
@MainActor
struct SpeechPlaybackTests {
    static func main() async throws {
        setbuf(stdout, nil)
        if CommandLine.arguments.contains("--voice-selection") {
            try checkVoiceSelection()
            return
        }
        checkLeadingSilenceTrim()
        try await checkReaderInterruption()
        try await checkMixedReadingSequence()
        if CommandLine.arguments.contains("--reader-speech-control") { return }
        if CommandLine.arguments.contains("--reader-engines") {
            try await checkReaderEngines()
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--qwen-paragraphs" {
            try await checkQwenReaderParagraphs(model: CommandLine.arguments[2])
            return
        }
        let domain = "Synomancer.PlaybackTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        preferences.set(SpeechEngine.kernStride.rawValue, forKey: SpeechEngine.preferenceKey)
        preferences.set(KernStrideSpeechModel.qwen3TTS.rawValue, forKey: KernStrideSpeechModel.preferenceKey)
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

        let paragraph = String(repeating: "This is a local speech test. ", count: 6).trimmingCharacters(in: .whitespaces)
        let multiSegment = paragraph + "\n\n" + paragraph
        precondition(SpeechTextChunks.split(multiSegment) == [paragraph, paragraph])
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

    private static func checkVoiceSelection() throws {
        let domain = "Synomancer.VoiceSelectionTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        let directory = URL.temporaryDirectory.appending(path: domain, directoryHint: .isDirectory)
        let bundleURL = directory.appending(path: "Reference.bundle", directoryHint: .isDirectory)
        let resources = bundleURL.appending(path: "Contents/Resources", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let info = try PropertyListSerialization.data(fromPropertyList: [
            "CFBundleIdentifier": "com.synomancer.voiceselection.fixtures",
            "CFBundlePackageType": "BNDL",
        ], format: .xml, options: 0)
        try info.write(to: bundleURL.appending(path: "Contents/Info.plist"))
        let builtIn = resources.appending(path: "seedtts_ref_en_1.wav")
        try Data([1]).write(to: builtIn)
        try Data([9]).write(to: resources.appending(path: "DefaultVoiceClone.wav"))
        guard let bundle = Bundle(url: bundleURL) else { throw CocoaError(.fileReadCorruptFile) }

        preferences.set(SpeechEngine.kernStride.rawValue, forKey: SpeechEngine.preferenceKey)
        preferences.set(KernStrideSpeechModel.qwen3TTS.rawValue, forKey: KernStrideSpeechModel.preferenceKey)
        preferences.set("ryan", forKey: "localTTSSpeaker")
        precondition(KernStrideVoiceSelection.selection(in: preferences) == .speaker("ryan"))
        preferences.set(KernStrideVoiceSelection.speaker("vivian").identifier, forKey: KernStrideVoiceSelection.preferenceKey)
        precondition(SpeechVoiceBackend.selection(in: preferences) == .kernStrideQwen)
        precondition(LocalTTSService.profile(text: "测试", in: preferences).speaker == "vivian")

        let savedDirectory = directory.appending(path: "Saved", directoryHint: .isDirectory)
        let sample = directory.appending(path: "Draft.wav")
        try Data([2]).write(to: sample)
        try VoiceCloneReference.saveAudio(sample, transcript: "第一个逐字稿。", in: preferences)
        let first = try VoiceCloneReference.saveVoice(named: "叙述", in: preferences, directory: savedDirectory)
        try Data([3]).write(to: sample)
        try VoiceCloneReference.saveAudio(sample, transcript: "第二个逐字稿。", in: preferences)
        let second = try VoiceCloneReference.saveVoice(named: "对话", in: preferences, directory: savedDirectory)
        try FileManager.default.removeItem(at: sample)

        for identifier in ["builtIn:chinese", "builtIn:english", KernStrideVoiceSelection.builtIn.identifier] {
            preferences.set(identifier, forKey: KernStrideVoiceSelection.preferenceKey)
            precondition(KernStrideVoiceSelection.selection(in: preferences) == .builtIn)
            precondition(SpeechVoiceBackend.selection(in: preferences) == .kernStrideClone)
            let reference = try VoiceCloneReference.selected(in: preferences, bundle: bundle)
            let chineseAudio = try reference.audioURL()
            let englishAudio = try reference.alternate(for: "english")?.audioURL()
            let previewChinese = try VoiceCloneReference.builtInReference(for: .chinese, bundle: bundle)?.audioURL()
            let previewEnglish = try VoiceCloneReference.builtInReference(for: .english, bundle: bundle)?.audioURL()
            precondition(previewChinese == chineseAudio && previewEnglish == englishAudio)
            precondition(chineseAudio.lastPathComponent == "DefaultVoiceClone.wav")
            precondition(englishAudio?.lastPathComponent == builtIn.lastPathComponent)
            precondition(reference.alternate(for: "chinese") == nil)
        }

        let reloaded = UserDefaults(suiteName: domain)!
        let profiles = VoiceCloneReference.SavedVoice.decode(reloaded.data(forKey: VoiceCloneReference.savedVoicesKey))
        precondition(profiles.map(\.name) == ["叙述", "对话"])
        precondition(first.id != second.id)
        for (voice, transcript, expected) in [(first, "第一个逐字稿。", Data([2])),
                                               (second, "第二个逐字稿。", Data([3]))] {
            reloaded.set(KernStrideVoiceSelection.saved(voice.id).identifier, forKey: KernStrideVoiceSelection.preferenceKey)
            precondition(SpeechVoiceBackend.selection(in: reloaded) == .kernStrideClone)
            let reference = try VoiceCloneReference.selected(in: reloaded, bundle: bundle)
            precondition(reference.transcript == transcript)
            let audio = try reference.audioURL()
            let scoped = audio.startAccessingSecurityScopedResource()
            defer { if scoped { audio.stopAccessingSecurityScopedResource() } }
            let contents = try Data(contentsOf: audio)
            precondition(contents == expected)
        }
        print("PASS: preset, built-in, and named voices select their own backend and preserve saved references when switching")

        let original = try VoiceCloneReference.selected(in: reloaded, bundle: bundle)
        let originalAudio = try original.audioURL()
        let savedData = reloaded.data(forKey: VoiceCloneReference.savedVoicesKey)!
        let encoded = try JSONSerialization.jsonObject(with: savedData) as! [[String: Any]]
        let legacyProfiles = encoded.map { profile -> [String: Any] in
            var legacy = profile["chinese"] as! [String: Any]
            legacy["id"] = profile["id"]
            legacy["name"] = profile["name"]
            return legacy
        }
        reloaded.set(try JSONSerialization.data(withJSONObject: legacyProfiles), forKey: VoiceCloneReference.savedVoicesKey)
        let migrated = try VoiceCloneReference.selected(in: reloaded, bundle: bundle)
        let migratedAudio = try migrated.audioURL()
        precondition(migratedAudio.standardizedFileURL == originalAudio.standardizedFileURL)
        precondition(migrated.transcript == "第二个逐字稿。" && migrated.alternate(for: "english") == nil)

        var chinese = VoiceCloneReference.ReferenceEdit(second.chinese)
        chinese.transcript = "保留的文本。"
        let renamed = try VoiceCloneReference.updateVoice(id: second.id, name: " 对话新版 ", chinese: chinese,
                                                         english: .init(nil), in: reloaded, directory: savedDirectory)
        precondition(renamed.id == second.id && renamed.name == "对话新版")
        let sameAudio = try VoiceCloneReference.selected(in: reloaded, bundle: bundle).audioURL()
        precondition(sameAudio.standardizedFileURL == originalAudio.standardizedFileURL)
        try Data([4]).write(to: sample)
        let englishSample = directory.appending(path: "English.wav")
        try Data([5]).write(to: englishSample)
        let replacement = try VoiceCloneReference.ReplacementAudio(sample)
        let englishReplacement = try VoiceCloneReference.ReplacementAudio(englishSample)
        let updatedVoice = try VoiceCloneReference.updateVoice(
            id: second.id, name: renamed.name,
            chinese: .init(replacement: replacement, transcript: "替换后的文本。"),
            english: .init(replacement: englishReplacement, transcript: " We counted 1289 books. "),
            in: reloaded, directory: savedDirectory)
        let updated = try VoiceCloneReference.selected(in: reloaded, bundle: bundle)
        precondition(updated.transcript == "替换后的文本。")
        let updatedAudio = try updated.audioURL()
        let updatedBytes = try Data(contentsOf: updatedAudio)
        precondition(updatedBytes == Data([4]))
        let englishReference = updated.alternate(for: "english")!
        let englishAudio = try englishReference.audioURL()
        let englishBytes = try Data(contentsOf: englishAudio)
        precondition(englishReference.transcript == "We counted 1289 books." && englishBytes == Data([5]))
        precondition(updated.alternate(for: "chinese") == nil)
        precondition(FileManager.default.fileExists(atPath: originalAudio.path))

        _ = try VoiceCloneReference.updateVoice(id: second.id, name: renamed.name, chinese: .init(nil),
                                                english: .init(updatedVoice.english), in: reloaded, directory: savedDirectory)
        let englishOnly = try VoiceCloneReference.selected(in: reloaded, bundle: bundle)
        let fallbackAudio = try englishOnly.audioURL()
        precondition(fallbackAudio == englishAudio && englishOnly.alternate(for: "english") == nil)
        let noScript = try VoiceCloneReference.normalizedTranscript("   ")
        precondition(noScript == nil)
        print("PASS: legacy references migrate, bilingual references stay independent, and a single English reference serves both languages")
        try VoiceCloneReference.deleteVoice(id: second.id, in: reloaded)
        precondition(KernStrideVoiceSelection.selection(in: reloaded) == .speaker("auto"))
        let remaining = VoiceCloneReference.SavedVoice.decode(reloaded.data(forKey: VoiceCloneReference.savedVoicesKey))
        precondition(remaining.map(\.id) == [first.id])
        let retainedAudio = try Data(contentsOf: updatedAudio)
        let retainedOriginal = try Data(contentsOf: originalAudio)
        let retainedSource = try Data(contentsOf: sample)
        let retainedEnglish = try Data(contentsOf: englishAudio)
        precondition(retainedAudio == updatedBytes && retainedOriginal == Data([3]) &&
                     retainedSource == Data([4]) && retainedEnglish == Data([5]))
        print("PASS: deleting a voice leaves both saved audio copies and the input file byte-identical")
        reloaded.set(KernStrideVoiceSelection.saved(first.id).identifier, forKey: KernStrideVoiceSelection.preferenceKey)
        let unrelated = try VoiceCloneReference.selected(in: reloaded, bundle: bundle)
        precondition(unrelated.transcript == "第一个逐字稿。")
        let unrelatedBytes = try Data(contentsOf: unrelated.audioURL())
        precondition(unrelatedBytes == Data([2]))
        print("PASS: editing keeps profile identity, audio replacement is independent, and deletion falls back without changing other profiles")
    }

    private static func checkLeadingSilenceTrim() {
        let rate = 24_000
        let quiet = AudioChunk(samples: Array(repeating: 0.001, count: 4_800), sampleRate: rate, paragraph: 2)
        let onset: [Float] = [0.004, 0.06, -0.005, 0.0001]
        let voice = AudioChunk(samples: Array(repeating: 0.0015, count: 2_400) + onset, sampleRate: rate, paragraph: 2)
        let unchanged = AudioChunk.trimmingLeadingSilence(in: [voice])
        precondition(unchanged.flatMap(\.samples) == voice.samples)

        let stillWaiting = AudioChunk.trimmingLeadingSilence(in: [quiet, quiet])
        precondition(stillWaiting.flatMap(\.samples) == quiet.samples + quiet.samples)

        let trimmed = AudioChunk.trimmingLeadingSilence(in: [quiet, quiet, voice])
        let expected = Array(quiet.samples.suffix(1_200)) + voice.samples
        precondition(trimmed.flatMap(\.samples) == expected)
        precondition(trimmed.allSatisfy { $0.sampleRate == rate && $0.paragraph == 2 })
        print("PASS buffered voice-clone onset preserves 150 ms of silence and all voiced samples")
    }

    private static func checkQwenReaderParagraphs(model: String) async throws {
        let domain = "Synomancer.ParagraphSpeechTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        preferences.set(SpeechEngine.kernStride.rawValue, forKey: SpeechEngine.preferenceKey)
        preferences.set(model, forKey: SpeechCacheAccess.homeKey)
        let speech = SpeechSynthesizer(preferences: preferences, playbackVolume: 0)
        speech.setReadingSpeed(.double)
        let owner = UUID()
        // A wide gap forces the next request to reserve a fresh context without generating minutes of speech.
        let rollover = "第三天中午，兄妹在河边找到一把红色雨伞。" + String(repeating: " ", count: 2300)
            + "他们把雨伞交给了车站。"
        let paragraphs = ["第一天早晨，邮差骑着蓝色自行车经过广场。", "第二天傍晚，图书管理员把三本新书放回架子。",
                          rollover, "第四天晚上，村民们在广场观看露天电影。"]
        let positions = (0...paragraphs.count).map { SpeechReadingStream.Position(section: 0, offset: $0) }
        var starts: [SpeechReadingStream.Position] = []
        var interrupted: String?
        func start(at position: SpeechReadingStream.Position) throws {
            let stream = SpeechReadingStream(start: position) { cursor in
                guard paragraphs.indices.contains(cursor.offset) else { return nil }
                return .init(text: paragraphs[cursor.offset], language: "zh-CN", start: cursor,
                             end: positions[cursor.offset + 1])
            }
            try speech.read(stream, for: owner, onSegmentStarted: { current in
                precondition(speech.readingHighlight(for: owner)?.start == current)
                starts.append(current)
            }, onEmpty: { preconditionFailure("The test document has text") },
            onInterrupted: { interrupted = $0 ?? "Reader was interrupted" })
        }

        try start(at: positions[0])
        let startDeadline = Date().addingTimeInterval(40)
        while starts.count < 3, speech.isReading(for: owner), Date() < startDeadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(starts == Array(positions.prefix(3)), interrupted ?? "Paragraphs did not play in order through rollover")
        let resume = speech.readingHighlight(for: owner)!.start
        speech.stopReading(for: owner)
        starts.removeAll()
        try start(at: resume)
        let endDeadline = Date().addingTimeInterval(40)
        while speech.isReading(for: owner), Date() < endDeadline { try await Task.sleep(for: .milliseconds(20)) }
        precondition(!speech.isReading(for: owner) && interrupted == nil && starts == Array(positions[2...3]),
                     interrupted ?? "Qwen did not resume from the highlighted paragraph")
        print("PASS: real Qwen PCM played paragraphs in order through rollover and resumed from the highlighted source position")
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

    private static func checkReaderEngines() async throws {
        let domain = "Synomancer.ReaderPlaybackTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }

        let native = SpeechSynthesizer(preferences: preferences, playbackVolume: 0)
        preferences.set(FileManager.default.temporaryDirectory.path, forKey: SpeechCacheAccess.homeKey)
        precondition(SpeechVoiceBackend.selection(in: preferences) == .native)
        preferences.set(SpeechEngine.kernStride.rawValue, forKey: SpeechEngine.preferenceKey)
        precondition(preferences.object(forKey: KernStrideSpeechModel.preferenceKey) == nil)
        await native.speak(text: "Check the default KernStride speech model.")
        precondition(native.isGenerating, "An unset KernStride model must route chat to Qwen3-TTS")
        await native.stopSpeaking()

        let book = UUID()
        var failure: String?
        try native.read([.init(text: "测试书籍朗读模型。", language: "zh-Hans")], for: book,
                        onInterrupted: { failure = $0 })
        for _ in 0..<250 where native.isReading(for: book) {
            try await Task.sleep(for: .milliseconds(20))
        }
        precondition(failure?.contains("Qwen3-TTS") == true && !native.isReading(for: book),
                     "Book reading must use the same Qwen3-TTS model as chat")

        preferences.set(KernStrideSpeechModel.system.rawValue, forKey: KernStrideSpeechModel.preferenceKey)
        precondition(SpeechVoiceBackend.selection(in: preferences) == .kernStrideSystem)
        preferences.set(SpeechEngine.native.rawValue, forKey: SpeechEngine.preferenceKey)
        print("PASS: one engine and model setting routes both chat and books; KernStride defaults to Qwen3-TTS")

        precondition(native.readingSpeed == .normal)
        try await checkLiveNativeSpeed(native)
        native.setReadingSpeed(.fast)
        try await checkReaderAudioFocus(native)
        try await checkChineseReaderPlayback(native, verifyNativeAudio: true)
        try await checkStreamingReaderAudio(native)
        print("PASS: real Native reader playback")

        preferences.set(SpeechEngine.kernStride.rawValue, forKey: SpeechEngine.preferenceKey)
        let nativeProbe = ReaderVoiceProbe()
        let kernStride = SpeechSynthesizer(preferences: preferences, playbackVolume: 0, synthesizer: nativeProbe)
        precondition(kernStride.readingSpeed == .fast)
        try await checkReaderAudioFocus(kernStride)
        try await checkChineseReaderPlayback(kernStride)
        try await checkStreamingReaderAudio(kernStride)
        precondition(nativeProbe.utterances.isEmpty, "KernStride chat must use the shared KernStride engine")
        print("PASS: real KernStride System Voice for books and shared engine selection for chat")
        print("PASS: reader engines")
    }

    private static func checkChineseReaderPlayback(_ speech: SpeechSynthesizer, verifyNativeAudio: Bool = false) async throws {
        let session = UUID()
        let text = "今天天气很好。我们坐在窗边读书，听见树叶在风中摇动。"
        for sample in [text, "今天天氣很好，我們一起讀書。", "中文朗读 Native 和 KernStride 的测试。"] {
            let voice = SpeechReadingVoice.resolve(text: sample, language: nil, available: [])
            precondition(voice?.language.hasPrefix("zh-") == true, "Untagged Chinese must select a Chinese voice")
        }
        let samples = [
            SpeechSynthesizer.ReadingSegment(text: text, language: nil),
            .init(text: text, language: "zh-Hans"),
            .init(text: "先读中文，再读 the English phrase，然后继续用中文朗读。", language: nil)
        ]
        func renderedNativeFiles() throws -> Set<URL> {
            let folders = try FileManager.default.contentsOfDirectory(at: FileManager.default.temporaryDirectory,
                                                                       includingPropertiesForKeys: nil)
            return Set(folders.map { $0.appendingPathComponent("speech.caf") }
                .filter { FileManager.default.fileExists(atPath: $0.path) })
        }
        for sample in samples {
            let checkPCM = verifyNativeAudio && sample.text == text
            let existing = checkPCM ? try renderedNativeFiles() : []
            try speech.read([sample], for: session,
                            onInterrupted: { _ in preconditionFailure("Chinese reading was interrupted") })
            speech.pauseReading(for: session)
            for _ in 0..<250 where !speech.isReaderPaused && speech.isReading(for: session) {
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(speech.isReaderPaused, "Chinese and mixed text must produce playable audio")
            if checkPCM {
                let generated = try renderedNativeFiles().subtracting(existing)
                precondition(generated.count == 1)
                let file = try AVAudioFile(forReading: generated.first!)
                let rate = file.processingFormat.sampleRate
                precondition(Double(file.length) / rate > 0.6, "Native Chinese rendered only a short buffer")
                let pcm = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                           frameCapacity: AVAudioFrameCount(min(Double(file.length), rate * 2)))!
                try file.read(into: pcm)
                let samples = UnsafeBufferPointer(start: pcm.floatChannelData![0], count: Int(pcm.frameLength))
                precondition(samples.contains { abs($0) > 0.005 }, "Native Chinese synthesis produced silence")
            }
            speech.continueReading(for: session)
            for _ in 0..<500 where speech.isReading(for: session) {
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(!speech.isReading(for: session), "Chinese reading did not complete")
        }
        if verifyNativeAudio { print("PASS: Native Chinese speech contains non-silent PCM") }
        print("PASS: tagged and untagged Chinese and mixed Chinese/English text produce playable audio")
    }

    private static func checkMixedReadingSequence() async throws {
        let text = "先读中文，再读 English in 2026，然后继续中文。"
        func chineseRun(_ text: String, language: String? = nil) -> SpeechReadingVoice.Run {
            let runs = SpeechReadingVoice.runs(text: text, language: language, available: [])
            precondition(runs.count == 1 && runs[0].text == text && runs[0].voice?.language.hasPrefix("zh-") == true)
            return runs[0]
        }
        precondition(SpeechReadingVoice.spokenText(chineseRun(text, language: "en-GB"), usesQwen: false) == text)
        precondition(SpeechReadingVoice.spokenText(chineseRun(text, language: "en-GB"), usesQwen: true) == "先读中文，再读English in 2026，然后继续中文。")
        let words = "中 English  World 文\n甲\u{00a0}K 线乙"
        precondition(SpeechReadingVoice.spokenText(chineseRun(words), usesQwen: false) == words)
        precondition(SpeechReadingVoice.spokenText(chineseRun(words), usesQwen: true) == "中English  World文\n甲K线乙")
        let noisy = "甲\u{200B}乙，café🔖book 👩‍🔬\u{FFFC}\u{FFFD}\u{E000}2️⃣ × 3 = 6；€5，20°C。"
        let readable = "甲乙，café book 2 × 3 = 6；€5，20°C。"
        precondition(SpeechReadingVoice.spokenText(chineseRun(noisy), usesQwen: false) == readable)
        precondition(SpeechReadingVoice.spokenText(chineseRun(noisy), usesQwen: true) == readable)
        let identifiers = "比较1L3中枢、1L2上涨与1L1下跌。"
        precondition(SpeechReadingVoice.spokenText(chineseRun(identifiers), usesQwen: false) == identifiers)
        precondition(SpeechReadingVoice.spokenText(chineseRun(identifiers), usesQwen: true) == "比较一 L3中枢、一 L2上涨与一 L1下跌。")
        precondition(SpeechReadingVoice.spokenText(chineseRun("1L1", language: "zh-CN"), usesQwen: true) == "一 L1")
        let attachedIdentifier = "1L1中枢与12L03线段，重2kg。"
        precondition(SpeechReadingVoice.spokenText(chineseRun(attachedIdentifier), usesQwen: false) == attachedIdentifier)
        precondition(SpeechReadingVoice.spokenText(chineseRun(attachedIdentifier), usesQwen: true) == "一 L1中枢与一二 L03线段，重2kg。")
        let kLine = "在以 1 分钟 K 线为来源的同一套递归结构中，同一时刻可以同时存在"
        precondition(SpeechReadingVoice.spokenText(chineseRun(kLine), usesQwen: false) == kLine)
        let qwenKLine = kLine.replacingOccurrences(of: "分钟 K 线", with: "分钟K线")
        precondition(SpeechReadingVoice.spokenText(chineseRun(kLine), usesQwen: true) == qwenKLine)
        let terminology = "根 K 线统一记为 Ln，例如 L3 线段和L3中枢。"
        precondition(SpeechReadingVoice.spokenText(chineseRun(terminology), usesQwen: false) == terminology)
        precondition(SpeechReadingVoice.spokenText(chineseRun(terminology), usesQwen: true) == "根K线统一记为Ln，例如L 3 线段和L 3中枢。")
        precondition(SpeechReadingVoice.spokenText(chineseRun("比较2A7、x2和AB12结果。"), usesQwen: true) == "比较二 A7、x 2和诶比一二结果。")
        let list = "\(kLine)：\n• 1L3 中枢层面的中枢震荡；\n• 1L2 中枢层面的上涨；\n• 1L1 中枢层面的下跌或背驰。"
        let systemList = list.replacingOccurrences(of: "\n• ", with: "\n")
        let qwenList = "\(qwenKLine)：\n一 L3 中枢层面的中枢震荡；\n一 L2 中枢层面的上涨；\n一 L1 中枢层面的下跌或背驰。"
        precondition(SpeechReadingVoice.spokenText(chineseRun(list), usesQwen: false) == systemList)
        precondition(SpeechReadingVoice.spokenText(chineseRun(list), usesQwen: true) == qwenList)
        precondition(SpeechReadingVoice.spokenText(chineseRun("  •1L3 中枢；正文中的 A • B。"), usesQwen: true) == "一 L3 中枢；正文中的A • B。")
        let dialogue = chineseRun("“我……没有账户？”")
        precondition(SpeechReadingVoice.spokenPassages(dialogue, usesQwen: true) == [dialogue.text])
        let paragraph = String(repeating: "甲说了一句话。乙又接着说。", count: 60)
        precondition(paragraph.utf8.count > 768 && paragraph.utf8.count < 8192)
        precondition(SpeechSynthesizer.readingRequests(for: chineseRun(paragraph), usesQwen: true) == [paragraph])
        precondition(SpeechReadingVoice.spokenPassages(dialogue, usesQwen: false) == ["“我，没有账户？”"])
        precondition(SpeechReadingVoice.spokenPassages(chineseRun("「先等等⋯我想想。」"), usesQwen: true)
                     == ["「先等等⋯我想想。」"])
        let fractionSource = "+1/512英寸+1/1024英寸+1/2048英寸+1/4096英寸+1/8192英寸+1/16384英寸+1/32768英寸+1/65536英寸+1/131072英寸+1/262144英寸..."
        let fractionSpeech = "加五百一十二分之一英寸，加一千零二十四分之一英寸，加二千零四十八分之一英寸，"
            + "加四千零九十六分之一英寸，加八千一百九十二分之一英寸，加一万六千三百八十四分之一英寸，"
            + "加三万二千七百六十八分之一英寸，加六万五千五百三十六分之一英寸，"
            + "加十三万一千零七十二分之一英寸，加二十六万二千一百四十四分之一英寸"
        for usesQwen in [false, true] {
            precondition(SpeechReadingVoice.spokenText(chineseRun(fractionSource), usesQwen: usesQwen) == fractionSpeech)
            let quoted = "+1/262144英寸 . . . “这应该够他忙一阵子了。”"
            precondition(SpeechReadingVoice.spokenText(chineseRun(quoted), usesQwen: usesQwen)
                         == "加二十六万二千一百四十四分之一英寸，“这应该够他忙一阵子了。”")
            let pause = usesQwen ? "……" : "，"
            precondition(SpeechReadingVoice.spokenText(chineseRun("先等……再读3.14。"), usesQwen: usesQwen) == "先等\(pause)再读3.14。")
            precondition(SpeechReadingVoice.spokenText(chineseRun("区间1...3。"), usesQwen: usesQwen) == "区间1...3。")
            precondition(SpeechReadingVoice.spokenText(chineseRun(" . . . ", language: "zh-CN"), usesQwen: usesQwen).isEmpty)
            precondition(SpeechReadingVoice.spokenText(chineseRun("长度2／3 英尺 ＋ 3⁄4厘米。"), usesQwen: usesQwen)
                         == "长度三分之二英尺，加四分之三厘米。")
            let undecoded = "日期2026/1/2，路径/1/2米，先记1/2英寸；另有1/2英寸+1/0英寸。"
            precondition(SpeechReadingVoice.spokenText(chineseRun(undecoded), usesQwen: usesQwen)
                         == "日期2026/1/2，路径/1/2米，先记二分之一英寸；另有1/2英寸+1/0英寸。")
            let chineseList = "把1、1/2、1/4、1/8英寸依次加起来"
            let run = chineseRun(chineseList)
            precondition(run.text == chineseList)
            precondition(SpeechReadingVoice.spokenPassages(run, usesQwen: usesQwen)
                         == ["把1、二分之一、四分之一、八分之一英寸依次加起来"])
        }
        let english = SpeechReadingVoice.runs(text: "A book that I read.", language: "en-US", available: [])
        precondition(english.count == 1 && english[0].voice?.language == "en-US")
        precondition(english.map { SpeechReadingVoice.spokenText($0, usesQwen: false) } == ["A book that I read."])
        let englishVoice = english[0].voice
        let apostropheCases = [
            "I don’t, you can’t.", "Don’t you?", "I don't, you can't.", "Don't you?",
            "I’m sure he’d agree.", "I'm sure he'd agree.",
            "It’s John’s book, and we’ll read it.", "It's John's book, and we'll read it.",
            "They’ve said we’re ready.", "They've said we're ready.",
        ]
        for text in apostropheCases {
            let run = SpeechReadingVoice.Run(text: text, voice: englishVoice)
            for usesQwen in [true, false] {
                precondition(SpeechReadingVoice.spokenPassages(run, usesQwen: usesQwen) == [text],
                             "Apostrophe text changed: \(text), usesQwen: \(usesQwen)")
            }
        }
        let letters = SpeechReadingVoice.Run(text: "Press T, then ‘Z’ or 'F'.", voice: englishVoice)
        precondition(SpeechReadingVoice.spokenPassages(letters, usesQwen: true) == ["Press tee, then ‘zee’ or 'eff'."])
        func requests(_ text: String, usesQwen: Bool = true) -> [SpeechSynthesizer.ReadingRequest] {
            SpeechSynthesizer.preparedReadingRequests(for: .init(text: text, voice: englishVoice), usesQwen: usesQwen)
        }
        let expanded = requests(letters.text)
        let original = requests("Press tee, then ‘zee’ or 'eff'.")
        precondition(expanded.map(\.text) == original.map(\.text))
        precondition(expanded.map(\.expandedStandaloneLetters) == [true])
        precondition(original.map(\.expandedStandaloneLetters) == [false])
        precondition(requests("I don't, you can't.").map(\.expandedStandaloneLetters) == [false])
        precondition(requests("Launch T42.").map(\.expandedStandaloneLetters) == [false])
        precondition(requests("A book that I read.").map(\.expandedStandaloneLetters) == [false])
        precondition(requests(letters.text, usesQwen: false).map(\.expandedStandaloneLetters) == [false])
        let split = requests(String(repeating: "We read the book. ", count: 460) + "Press T.")
        precondition(split.count > 1 && split.last?.expandedStandaloneLetters == true)
        precondition(split.dropLast().allSatisfy { !$0.expandedStandaloneLetters })

        let inches = "+ 1/512 inch\n+ 1/1,024 inch + 1/2,048 inch + 1/4,096 inch + 1/8,192 inch + 1/16,384 inch"
            + " + 1/32,768 inch + 1/65,536 inch + 1/131,072 inch + 1/262,144 inch …"
        let inchRun = SpeechReadingVoice.runs(text: inches, language: nil, available: [], usesQwen: true)[0]
        precondition(inchRun.text == inches && inchRun.voice?.language == "en-US")
        let inchPassages = SpeechReadingVoice.spokenPassages(inchRun, usesQwen: true)
        let expectedInches = [
            "Plus one over five hundred twelve of an inch",
            "Plus one over one thousand twenty-four of an inch.",
            "Plus one over two thousand forty-eight of an inch.",
            "Plus one over four thousand ninety-six of an inch.",
            "Plus one over eight thousand one hundred ninety-two of an inch.",
            "Plus one over sixteen thousand three hundred eighty-four of an inch.",
            "Plus one over thirty-two thousand seven hundred sixty-eight of an inch.",
            "Plus one over sixty-five thousand five hundred thirty-six of an inch.",
            "Plus one over one hundred thirty-one thousand seventy-two of an inch.",
            "Plus one over two hundred sixty-two thousand one hundred forty-four of an inch",
        ]
        precondition(inchPassages == expectedInches, "Unexpected inch narration: \(inchPassages)")
        precondition(SpeechSynthesizer.readingRequests(for: inchRun, usesQwen: true) == [inchPassages.joined(separator: "\n")])
        precondition(SpeechReadingVoice.spokenPassages(inchRun, usesQwen: false) == [String(inches.dropLast(2))])
        let mixedNumerators = SpeechReadingVoice.runs(text: "3/8 inches + 1/2 inch", language: "en-US", available: [])[0]
        precondition(SpeechReadingVoice.spokenPassages(mixedNumerators, usesQwen: true)
                     == ["three eighths of an inch.", "Plus a half of an inch"])
        let fractionCases: [(String, [String])] = [
            ("1/2", ["one half"]),
            ("1/99", ["one ninety-ninth"]),
            ("1/100", ["one over one hundred"]),
            ("101/3", ["one hundred one over three"]),
            ("1/262,144", ["one over two hundred sixty-two thousand one hundred forty-four"]),
            ("1/2 inch + 1/262,144 inch",
             ["a half of an inch.", "Plus one over two hundred sixty-two thousand one hundred forty-four of an inch"]),
            ("3/4 cup", ["three quarters of a cup"]),
            ("1/2hour", ["a half of an hour"]),
            ("1/2 hour", ["a half of an hour"]),
            ("1/2 hr", ["a half of an hour"]),
            ("1/2 L + 2/3 kg + 7/8", ["a half of a liter.", "Plus two thirds of a kilogram.", "Plus seven eighths"]),
            ("Use 3⁄4 sample plus 1／2.", ["Use three quarters sample plus one half."]),
            ("Work on 1/2 of the batch.", ["Work on one half of the batch."]),
            ("3/1 ft", ["three feet"]),
            ("Add 1/2 cup.\nThen stir.", ["Add a half of a cup.\nThen stir."]),
        ]
        for (source, expected) in fractionCases {
            let run = SpeechReadingVoice.runs(text: source, language: "en-US", available: [], usesQwen: true)[0]
            precondition(run.text == source)
            let passages = SpeechReadingVoice.spokenPassages(run, usesQwen: true)
            precondition(passages == expected, "Unexpected fraction narration for \(source): \(passages)")
        }
        let untaggedFraction = SpeechReadingVoice.runs(text: "1/2", language: nil, available: [], usesQwen: true)[0]
        precondition(untaggedFraction.voice?.language == "en-US")
        precondition(SpeechReadingVoice.spokenPassages(untaggedFraction, usesQwen: false) == ["1/2"])
        for source in [
            "Date: 12/25", "on 12/25", "12/25/2026", "2026/12/25", "12 / 25 / 2026",
            "version 1/2", "v1/2", "1.2/3.4", "build 1/2", "version 1/2.0",
            "/tmp/1/2", "docs/1/2.pdf", "1/2.txt", #"C:\tmp\1/2"#, "https://example.test/1/2",
            "1/0", "0/0", "01/02", "1/2 + 2/0", "1/2/3", "3/4/2026 + 1/0",
        ] {
            let run = SpeechReadingVoice.runs(text: source, language: "en-US", available: [])[0]
            let unchanged = SpeechReadingVoice.spokenPassages(run, usesQwen: false)
            precondition(SpeechReadingVoice.spokenPassages(run, usesQwen: true) == unchanged,
                         "Treated as a fraction: \(source)")
        }
        for (source, language) in [
            ("嘎！", "zh-CN"), ("“嘎！”", "zh-CN"), ("嘿！", "zh-CN"), ("“嘿！”", "zh-CN"),
            ("Help!", "en-US"), ("“Help!”", "en-US"), ("“嘿！”劳莉追着那只鸟跑。", "zh-CN"),
        ] {
            let runs = SpeechReadingVoice.runs(text: source, language: language, available: [])
            precondition(runs.map(\.text) == [source])
            precondition(runs.map { SpeechReadingVoice.spokenText($0, usesQwen: true) } == [source])
        }
        let japan = SpeechReadingVoice.runs(text: "日本語の朗読 sample", language: "ja", available: [])
        precondition(japan.count == 1 && japan[0].voice?.language == "ja-JP")

        let domain = "Synomancer.MixedReadingTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        let probe = ReaderVoiceProbe()
        let speech = SpeechSynthesizer(preferences: preferences, playbackVolume: 0, reader: probe)
        let session = UUID()
        let decorative = "🔖\u{FFFD}\u{E000}"
        let source = list + "\n" + fractionSource
        let start = SpeechReadingStream.Position(section: 0, offset: 0)
        let firstReadable = SpeechReadingStream.Position(section: 0, offset: decorative.utf16.count)
        let end = SpeechReadingStream.Position(section: 0, offset: firstReadable.offset + source.utf16.count)
        var requests: [SpeechReadingStream.Position] = []
        var playbackStarts: [SpeechReadingStream.Position] = []
        try speech.read(.init(start: start) { position in
            requests.append(position)
            if position == start { return .init(text: decorative, language: nil, start: start, end: firstReadable) }
            return position == firstReadable ? .init(text: source, language: nil, start: firstReadable, end: end) : nil
        }, for: session, onSegmentStarted: { playbackStarts.append($0) },
        onEmpty: { preconditionFailure("The fixture has text") },
        onInterrupted: { _ in preconditionFailure("Mixed reading was interrupted") })

        for _ in 0..<250 where probe.utterances.isEmpty {
            try await Task.sleep(for: .milliseconds(4))
        }
        precondition(probe.utterances.count == 1)
        let utterance = probe.utterances[0]
        precondition(utterance.voice?.language.hasPrefix("zh-") == true)
        precondition(utterance.speechString == systemList + "\n" + fractionSpeech)
        precondition(requests == [start, firstReadable], "A graphic-only segment must be skipped before synthesis")
        probe.emit(.started, utterance)
        for _ in 0..<250 where playbackStarts.isEmpty {
            try await Task.sleep(for: .milliseconds(4))
        }
        probe.emit(.finished, utterance)
        for _ in 0..<250 where speech.isReading(for: session) {
            try await Task.sleep(for: .milliseconds(4))
        }
        precondition(requests == [start, firstReadable, end] && playbackStarts == [firstReadable] && !speech.isReading(for: session))
        print("PASS: Chinese mixed reading retains one voice and advances the original source position once")
    }

    private static func checkLiveNativeSpeed(_ speech: SpeechSynthesizer) async throws {
        let session = UUID()
        let text = "This paragraph has a single utterance. It plays at normal speed first, and then it plays twice as fast."
        let clock = ContinuousClock()

        func duration(changeSpeed: Bool) async throws -> Duration {
            speech.setReadingSpeed(.normal)
            try speech.read([.init(text: text, language: "en-US")], for: session,
                            onInterrupted: { _ in preconditionFailure("Native playback was interrupted") })
            speech.pauseReading(for: session)
            for _ in 0..<250 where !speech.isReaderPaused && speech.isReading(for: session) {
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(speech.isReaderPaused, "Native audio must be ready before measuring playback")

            let started = clock.now
            speech.continueReading(for: session)
            if changeSpeed {
                try await Task.sleep(for: .milliseconds(400))
                precondition(speech.isReading(for: session) && !speech.isReaderPaused)
                speech.setReadingSpeed(.double)
            }
            for _ in 0..<1000 where speech.isReading(for: session) {
                try await Task.sleep(for: .milliseconds(20))
            }
            precondition(!speech.isReading(for: session), "The single Native utterance did not finish")
            return started.duration(to: clock.now)
        }

        let normal = try await duration(changeSpeed: false)
        let accelerated = try await duration(changeSpeed: true)
        precondition(accelerated < normal * 0.8,
                     "Changing speed during one utterance must shorten its playback: \(normal) vs \(accelerated)")
        print("PASS: Native speed changes during the same utterance (\(normal) at 1×, \(accelerated) with a live switch to 2×)")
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
        let first = Segment(text: "你好呀。", language: "zh-CN", start: start, end: firstEnd)
        let second = Segment(text: "Go.", language: "en-US", start: secondStart, end: secondEnd)
        let source = Source()
        var playbackStarts: [Position] = []
        func play(from position: Position) throws {
            try speech.read(.init(start: position, load: source.load), for: owner,
                            onSegmentStarted: { playbackStarts.append($0) },
                            onEmpty: { preconditionFailure("The reader has text") },
                            onInterrupted: { _ in preconditionFailure("The system voice was interrupted") })
        }

        try play(from: start)
        try await wait("the first source request") { source.requests.count == 1 }
        precondition(source.requests[0].0 == start)
        source.requests[0].1.resume(returning: first)
        try await wait("the next passage to be requested while the first plays") { source.requests.count == 2 }
        precondition(source.requests[1].0 == firstEnd && playbackStarts == [start])
        source.requests[1].1.resume(throwing: ReadError.unavailable)
        try await wait("a retryable text error") { speech.readingError(for: owner) != nil }
        speech.pauseReading(for: owner)
        speech.retryReading(for: owner)
        speech.retryReading(for: owner)
        try await wait("a single retry") { source.requests.count == 3 }
        precondition(source.requests[2].0 == firstEnd)
        source.requests[2].1.resume(returning: second)
        try await Task.sleep(for: .seconds(1))
        precondition(source.requests.count == 3 && speech.isReaderPaused && playbackStarts == [start])
        speech.continueReading(for: owner)
        speech.continueReading(for: owner)
        try await wait("the second utterance to finish exactly once") { source.requests.count == 4 }
        precondition(source.requests[3].0 == secondEnd && playbackStarts == [start, secondStart])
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
        precondition(playbackStarts == [start, secondStart], "A stopped load must not notify page following")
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
        let domain = "Synomancer.ReaderControlTests.\(UUID().uuidString)"
        let preferences = UserDefaults(suiteName: domain)!
        defer { preferences.removePersistentDomain(forName: domain) }
        let speech = SpeechSynthesizer(preferences: preferences, playbackVolume: 0, reader: voice)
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
                            onInterrupted: { _ in interruptions += 1 })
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
        precondition(first.voice?.language.hasPrefix("zh-") == true, "Untagged Chinese must reach the reader with a Chinese voice")
        precondition(voice.playbackSpeed == 1)
        speech.setReadingSpeed(.fast)
        precondition(voice.playbackSpeed == 1.25 && voice.utterances.count == 1)
        try await confirmPause(first)
        precondition(playbackStarts.isEmpty)
        precondition(speech.readingHighlight(for: owner) == nil)
        speech.continueReading(for: owner)
        speech.continueReading(for: owner)
        precondition(playbackStarts == [start])
        precondition(speech.readingHighlight(for: owner)?.end == chapterEnd)
        precondition(speech.readingHighlight(for: UUID()) == nil)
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

        for manuallyPaused in [false, true] {
            let count = voice.utterances.count
            try play(from: start, through: documentEnd)
            try await wait("The lock-screen fixture did not start") { voice.utterances.count == count + 1 }
            let beforeLock = voice.utterances[count]
            if manuallyPaused { try await confirmPause(beforeLock) }
            speech.stopReadingWhenInactive()
            speech.stopReadingWhenInactive()
            voice.emit(.cancelled, beforeLock)
            voice.emit(.finished, beforeLock)
            for _ in 0..<10 { await Task.yield() }
            precondition(!speech.isReading(for: owner) && !speech.isReaderPaused && !voice.isSpeaking)
            precondition(voice.utterances.count == count + 1 && interruptions == 2)
        }
        print("PASS: leaving the active state stops active and paused narration without an interruption alert")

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
                        onInterrupted: { _ in interruptions += 1 })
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
private final class ReaderVoiceProbe: ReaderSpeechPlaying {
    enum Event { case started, paused, finished, cancelled }

    weak var delegate: AVSpeechSynthesizerDelegate?
    var isSpeaking = false
    var isPaused = false
    var playbackSpeed: Float = 1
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
