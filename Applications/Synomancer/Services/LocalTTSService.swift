import AVFoundation
import Foundation
#if os(macOS)
import Darwin
#elseif os(iOS)
import UIKit
#endif

enum SpeechEngine: String {
    case native
    case kernStride
    case localQwen

    static let preferenceKey = "readerSpeechEngine"
}

enum KernStrideSpeechModel: String {
    case system
    case qwen3TTS = "local"
    case qwen3TTSClone = "clone"

    static let preferenceKey = "speechBackend"
    static let defaultSelection: Self = .qwen3TTS
}

enum KernStrideVoiceSelection: Hashable {
    case system
    case speaker(String)
    case builtIn
    case custom
    case saved(UUID)

    static let preferenceKey = "readerKernStrideVoice"
    static let speakers = ["auto", "vivian", "serena", "uncle_fu", "ryan", "aiden", "ono_anna", "sohee", "eric", "dylan"]

    init?(identifier: String) {
        if identifier == "system" {
            self = .system
            return
        }
        if identifier == "custom" {
            self = .custom
            return
        }
        let parts = identifier.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
        case "speaker":
            guard Self.speakers.contains(parts[1]) else { return nil }
            self = .speaker(parts[1])
        case "builtIn":
            guard ["automatic", "chinese", "english"].contains(parts[1]) else { return nil }
            self = .builtIn
        case "saved":
            guard let id = UUID(uuidString: parts[1]) else { return nil }
            self = .saved(id)
        default:
            return nil
        }
    }

    var identifier: String {
        switch self {
        case .system: "system"
        case .speaker(let speaker): "speaker:\(speaker)"
        case .builtIn: "builtIn:automatic"
        case .custom: "custom"
        case .saved(let id): "saved:\(id.uuidString)"
        }
    }

    var model: KernStrideSpeechModel {
        switch self {
        case .system: .system
        case .speaker: .qwen3TTS
        case .builtIn, .custom, .saved: .qwen3TTSClone
        }
    }

    static func stored(in preferences: UserDefaults) -> Self? {
        preferences.string(forKey: preferenceKey).flatMap(Self.init(identifier:))
    }

    static func selection(in preferences: UserDefaults) -> Self {
        if let selection = stored(in: preferences) { return selection }
        let model = preferences.string(forKey: KernStrideSpeechModel.preferenceKey)
            .flatMap(KernStrideSpeechModel.init(rawValue:)) ?? .defaultSelection
        switch model {
        case .system:
            return .system
        case .qwen3TTS:
            let speaker = preferences.string(forKey: "localTTSSpeaker") ?? "auto"
            return .speaker(speakers.contains(speaker) ? speaker : "auto")
        case .qwen3TTSClone:
            if preferences.data(forKey: VoiceCloneReference.audioBookmarkKey) != nil { return .custom }
            return .builtIn
        }
    }
}

enum SpeechVoiceBackend: Equatable {
    case native, kernStrideSystem, kernStrideQwen, kernStrideClone, localQwen

    var usesParagraphStream: Bool { self == .kernStrideQwen || self == .localQwen }
    var usesQwen: Bool { usesParagraphStream || self == .kernStrideClone }

    @MainActor static func selection(in preferences: UserDefaults) -> Self {
        #if os(macOS)
        if preferences.string(forKey: SpeechEngine.preferenceKey) == SpeechEngine.kernStride.rawValue {
            switch KernStrideVoiceSelection.selection(in: preferences).model {
            case .system: return .kernStrideSystem
            case .qwen3TTS: return .kernStrideQwen
            case .qwen3TTSClone: return .kernStrideClone
            }
        }
        #elseif os(iOS) && !targetEnvironment(simulator)
        if UIDevice.current.userInterfaceIdiom == .pad,
           preferences.string(forKey: SpeechEngine.preferenceKey) == SpeechEngine.localQwen.rawValue {
            return KernStrideVoiceSelection.selection(in: preferences).model == .qwen3TTSClone
                ? .kernStrideClone : .localQwen
        }
        #endif
        return .native
    }
}

struct VoiceCloneReference: Sendable {
    static let audioBookmarkKey = "qwenVoiceCloneAudioBookmark"
    static let audioNameKey = "qwenVoiceCloneAudioName"
    static let transcriptKey = "qwenVoiceCloneTranscript"
    static let audioLanguageKey = "qwenVoiceCloneAudioLanguage"
    static let savedVoicesKey = "qwenVoiceCloneSavedVoices"

    enum ReferenceLanguage: String, CaseIterable, Identifiable, Sendable {
        case chinese = "zh-CN"
        case english = "en-US"

        var id: Self { self }

        var title: LocalizedStringResource {
            switch self {
            case .chinese: "中文参考音频"
            case .english: "英文参考音频"
            }
        }

        var recordingScript: String {
            switch self {
            case .chinese: "傍晚的风轻轻吹过河面。我们沿着石板路慢慢走，听见远处有人在说话。"
            case .english: "A gentle breeze drifted across the river. We took our time on the old stone path, listening to voices in the distance."
            }
        }
    }

    struct SavedReference: Codable, Sendable {
        fileprivate let audioBookmark: Data
        let transcript: String?

        var reference: VoiceCloneReference {
            .init(audio: .bookmark(audioBookmark), transcript: transcript)
        }
    }

    struct SavedVoice: Codable, Identifiable, Sendable {
        let id: UUID
        let name: String
        let chinese: SavedReference?
        let english: SavedReference?

        private enum CodingKeys: String, CodingKey { case id, name, chinese, english }
        private enum LegacyKeys: String, CodingKey { case audioBookmark, transcript }

        init(id: UUID, name: String, chinese: SavedReference?, english: SavedReference?) {
            self.id = id
            self.name = name
            self.chinese = chinese
            self.english = english
        }

        init(from decoder: Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            id = try fields.decode(UUID.self, forKey: .id)
            name = try fields.decode(String.self, forKey: .name)
            if fields.contains(.chinese) || fields.contains(.english) {
                chinese = try fields.decodeIfPresent(SavedReference.self, forKey: .chinese)
                english = try fields.decodeIfPresent(SavedReference.self, forKey: .english)
            } else {
                let legacy = try decoder.container(keyedBy: LegacyKeys.self)
                let bookmark = try legacy.decode(Data.self, forKey: .audioBookmark)
                let transcript = try legacy.decodeIfPresent(String.self, forKey: .transcript)
                chinese = SavedReference(audioBookmark: bookmark, transcript: transcript)
                english = nil
            }
        }

        var reference: VoiceCloneReference? {
            VoiceCloneReference.bilingual(chinese: chinese?.reference, english: english?.reference)
        }

        static func decode(_ data: Data?) -> [Self] {
            guard let data else { return [] }
            return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
        }
    }

    private enum Audio: Sendable {
        case bookmark(Data)
        case bundled(URL)
    }

    private let audio: Audio
    let transcript: String?
    private var alternateEnglish: (audio: Audio, transcript: String?)? = nil

    static func builtIn(bundle: Bundle = .main) -> Self? {
        bilingual(chinese: builtInReference(for: .chinese, bundle: bundle),
                  english: builtInReference(for: .english, bundle: bundle))
    }

    static func builtInReference(for language: ReferenceLanguage, bundle: Bundle = .main) -> Self? {
        let filename: String
        let transcript: String
        switch language {
        case .chinese:
            filename = "DefaultVoiceClone"
            transcript = "今天为大家带来一部高分经典悬疑电影。我给大家深度解说《禁闭岛》。1954年，在重重迷雾中，一艘渡轮缓缓驶来。Ted有些晕船，他看到大量的水，他无法抑制的感到恶心。"
        case .english:
            filename = "seedtts_ref_en_1"
            transcript = "Some call me nature. Others call me Mother Nature. I've been here for over 4.5 billion years—22,500 times longer than you."
        }
        return bundle.url(forResource: filename, withExtension: "wav").map {
            .init(audio: .bundled($0), transcript: transcript)
        }
    }

    private static func bilingual(chinese: Self?, english: Self?) -> Self? {
        guard var chinese else { return english }
        if let english { chinese.alternateEnglish = (english.audio, english.transcript) }
        return chinese
    }

    func alternate(for language: String) -> Self? {
        guard language == "english", let alternateEnglish else { return nil }
        return .init(audio: alternateEnglish.audio, transcript: alternateEnglish.transcript)
    }

    @MainActor static func selected(in preferences: UserDefaults, bundle: Bundle = .main) throws -> Self {
        switch KernStrideVoiceSelection.stored(in: preferences) {
        case .builtIn:
            break
        case .custom:
            return try custom(in: preferences)
        case .saved(let id):
            guard let reference = SavedVoice.decode(preferences.data(forKey: savedVoicesKey))
                .first(where: { $0.id == id })?.reference else {
                throw LocalTTSService.TTSError.cloneReferenceMissing
            }
            return reference
        default:
            if preferences.data(forKey: audioBookmarkKey) != nil {
                return try custom(in: preferences)
            }
        }
        guard let reference = builtIn(bundle: bundle) else {
            throw LocalTTSService.TTSError.cloneReferenceMissing
        }
        return reference
    }

    private static func custom(in preferences: UserDefaults) throws -> Self {
        guard let bookmark = preferences.data(forKey: audioBookmarkKey) else {
            throw LocalTTSService.TTSError.cloneReferenceMissing
        }
        let text = try preferences.string(forKey: transcriptKey).flatMap(normalizedTranscript)
        return .init(audio: .bookmark(bookmark), transcript: text)
    }

    static func normalizedTranscript(_ value: String) throws -> String? {
        let text = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count <= 8_192, !text.contains("\0") else {
            throw LocalTTSService.TTSError.invalidReferenceTranscript
        }
        return text.isEmpty ? nil : text
    }

    func audioURL() throws -> URL {
        switch audio {
        case .bookmark(let data): try SpeechCacheAccess.resolveBookmark(data)
        case .bundled(let url): url
        }
    }

    #if os(macOS) || os(iOS)
    struct ReplacementAudio: Sendable {
        let name: String
        fileprivate let bookmark: Data

        init(_ url: URL) throws {
            try self.init(name: url.lastPathComponent, bookmark: VoiceCloneReference.makeAudioBookmark(url))
        }

        fileprivate init(name: String, bookmark: Data) {
            self.name = name
            self.bookmark = bookmark
        }
    }

    struct ReferenceEdit {
        enum AudioEdit {
            case keep, remove, replace(ReplacementAudio)
        }

        var audio: AudioEdit
        var transcript: String

        init(_ reference: SavedReference?) {
            audio = reference == nil ? .remove : .keep
            transcript = reference?.transcript ?? ""
        }

        init(replacement: ReplacementAudio, transcript: String) {
            audio = .replace(replacement)
            self.transcript = transcript
        }

        var hasAudio: Bool {
            if case .remove = audio { return false }
            return true
        }
    }

    private static let savedVoiceDirectory = URL.applicationSupportDirectory
        .appending(path: "Synomancer/VoiceCloneReferences", directoryHint: .isDirectory)

    @MainActor static func saveVoice(named name: String, in preferences: UserDefaults = .standard,
                                    directory: URL = savedVoiceDirectory) throws -> SavedVoice {
        let reference = try custom(in: preferences)
        guard case .bookmark(let bookmark) = reference.audio else {
            throw LocalTTSService.TTSError.cloneReferenceMissing
        }
        let replacement = ReplacementAudio(name: preferences.string(forKey: audioNameKey) ?? "", bookmark: bookmark)
        let edit = ReferenceEdit(replacement: replacement, transcript: reference.transcript ?? "")
        let language = preferences.string(forKey: audioLanguageKey).flatMap(ReferenceLanguage.init(rawValue:)) ?? .chinese
        return try writeVoice(id: nil, name: name,
                              chinese: language == .chinese ? edit : ReferenceEdit(nil),
                              english: language == .english ? edit : ReferenceEdit(nil),
                              in: preferences, directory: directory)
    }

    @MainActor static func updateVoice(id: UUID, name: String, chinese: ReferenceEdit, english: ReferenceEdit,
                                      in preferences: UserDefaults = .standard,
                                      directory: URL = savedVoiceDirectory) throws -> SavedVoice {
        try writeVoice(id: id, name: name, chinese: chinese, english: english, in: preferences, directory: directory)
    }

    @MainActor static func deleteVoice(id: UUID, in preferences: UserDefaults = .standard) throws {
        var voices = try loadSavedVoices(in: preferences)
        guard let index = voices.firstIndex(where: { $0.id == id }) else { return }
        voices.remove(at: index)
        let data = try JSONEncoder().encode(voices)
        if KernStrideVoiceSelection.stored(in: preferences) == .saved(id) {
            preferences.set(KernStrideVoiceSelection.speaker("auto").identifier,
                            forKey: KernStrideVoiceSelection.preferenceKey)
        }
        preferences.set(data, forKey: savedVoicesKey)
    }

    private static func loadSavedVoices(in preferences: UserDefaults) throws -> [SavedVoice] {
        guard let data = preferences.data(forKey: savedVoicesKey) else { return [] }
        return try JSONDecoder().decode([SavedVoice].self, from: data)
    }

    @MainActor private static func writeVoice(id: UUID?, name: String, chinese: ReferenceEdit, english: ReferenceEdit,
                                             in preferences: UserDefaults, directory: URL) throws -> SavedVoice {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw LocalTTSService.TTSError.cloneVoiceNameMissing }
        guard chinese.hasAudio || english.hasAudio else { throw LocalTTSService.TTSError.cloneReferenceMissing }
        var voices = try loadSavedVoices(in: preferences)
        let index = id.flatMap { selectedID in voices.firstIndex(where: { $0.id == selectedID }) }
        if id != nil && index == nil { throw LocalTTSService.TTSError.savedCloneVoiceMissing }
        let current = index.map { voices[$0] }
        var copies: [URL] = []

        func materialize(_ edit: ReferenceEdit, current: SavedReference?) throws -> SavedReference? {
            guard edit.hasAudio else { return nil }
            let transcript = try normalizedTranscript(edit.transcript)
            switch edit.audio {
            case .keep:
                guard let current else { throw LocalTTSService.TTSError.cloneReferenceMissing }
                return SavedReference(audioBookmark: current.audioBookmark, transcript: transcript)
            case .remove:
                return nil
            case .replace(let replacement):
                let reference = VoiceCloneReference(audio: .bookmark(replacement.bookmark), transcript: transcript)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                // Previous copies stay available to current speech sessions and the user.
                let copied = try reference.copyAudio(to: directory, name: "Voice-\(UUID().uuidString)")
                copies.append(copied)
                return SavedReference(audioBookmark: try makeAudioBookmark(copied), transcript: transcript)
            }
        }

        do {
            let voice = SavedVoice(id: id ?? UUID(), name: name,
                                   chinese: try materialize(chinese, current: current?.chinese),
                                   english: try materialize(english, current: current?.english))
            if let index { voices[index] = voice }
            else { voices.append(voice) }
            preferences.set(try JSONEncoder().encode(voices), forKey: savedVoicesKey)
            return voice
        } catch {
            for file in copies { try? FileManager.default.removeItem(at: file) }
            throw error
        }
    }

    @MainActor static func saveAudio(_ url: URL, transcript: String? = nil, language: ReferenceLanguage? = nil,
                                     in preferences: UserDefaults = .standard) throws {
        let normalized = try transcript.flatMap(normalizedTranscript)
        let bookmark = try makeAudioBookmark(url)
        let previous = preferences.data(forKey: audioBookmarkKey).flatMap { try? SpeechCacheAccess.resolveBookmark($0) }
        if transcript != nil {
            preferences.set(normalized, forKey: transcriptKey)
        } else if previous?.standardizedFileURL != url.standardizedFileURL {
            preferences.removeObject(forKey: transcriptKey)
        }
        if let language { preferences.set(language.rawValue, forKey: audioLanguageKey) }
        preferences.set(bookmark, forKey: audioBookmarkKey)
        preferences.set(url.lastPathComponent, forKey: audioNameKey)
    }

    private static func makeAudioBookmark(_ url: URL) throws -> Data {
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        #if os(macOS)
        let options: URL.BookmarkCreationOptions = [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
        #else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
        #endif
        return try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    }

    func copyAudio(to directory: URL, name: String = "reference") throws -> URL {
        let scoped = try audioURL()
        let accessing = scoped.startAccessingSecurityScopedResource()
        defer { if accessing { scoped.stopAccessingSecurityScopedResource() } }
        let source = scoped.resolvingSymlinksInPath()
        let metadata = try source.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard metadata.isRegularFile == true, let size = metadata.fileSize, (1...(128 << 20)).contains(size) else {
            throw LocalTTSService.TTSError.invalidReferenceAudio
        }
        let copy = directory.appendingPathComponent(name).appendingPathExtension(source.pathExtension)
        try FileManager.default.copyItem(at: source, to: copy)
        return copy
    }
    #endif
}

struct AudioChunk: Sendable {
    let samples: [Float]
    let sampleRate: Int
    var paragraph: UInt32? = nil
}

protocol SpeechSynthesisSession: Actor {
    func speak(text: String, language: String, speaker: String, paragraph: UInt32?,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws
    func close() async
}

extension SpeechSynthesisSession {
    func speak(text: String, language: String, speaker: String,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        try await speak(text: text, language: language, speaker: speaker, paragraph: nil, consume: consume)
    }
}

extension SpeechSynthesisSession {
    func speakReaderPassage(text: String, language: String, speaker: String, paragraph: UInt32?,
                            expandedStandaloneLetters: Bool,
                            consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        #if os(macOS)
        #if os(macOS) && canImport(KernStrideTTS)
        if expandedStandaloneLetters, let local = self as? OnDeviceQwenSpeechSession {
            try await local.speak(text: text, language: language, speaker: speaker, paragraph: paragraph,
                                  expandedStandaloneLetters: true, consume: consume)
            return
        }
        #endif
        if expandedStandaloneLetters, let helper = self as? KernStrideSpeechSession {
            try await helper.speak(text: text, language: language, speaker: speaker, paragraph: paragraph,
                                   expandedStandaloneLetters: true, consume: consume)
            return
        }
        #endif
        try await speak(text: text, language: language, speaker: speaker, paragraph: paragraph, consume: consume)
    }
}

actor LocalTTSService {
    static let shared = LocalTTSService()

    nonisolated static func profile(text: String, voiceLanguage: String? = nil,
                                    respectChineseVoice: Bool = false,
                                    in preferences: UserDefaults) -> (language: String, speaker: String) {
        let preferred = preferences.string(forKey: "localTTSLanguage") ?? "auto"
        let code = voiceLanguage.flatMap { Locale.Language(identifier: $0).languageCode?.identifier }
        let names = ["zh": "chinese", "en": "english", "ja": "japanese", "ko": "korean", "fr": "french",
                     "de": "german", "es": "spanish", "it": "italian", "ru": "russian", "pt": "portuguese"]
        let detected = code.flatMap { names[$0] }
            ?? (text.unicodeScalars.contains { $0.properties.isIdeographic } ? "chinese" : "english")
        let followsVoice = preferred == "auto" || (respectChineseVoice && code == "zh")
        let speaker: String
        if case .speaker(let selected) = KernStrideVoiceSelection.selection(in: preferences) {
            speaker = selected
        } else {
            speaker = preferences.string(forKey: "localTTSSpeaker") ?? "auto"
        }
        return (followsVoice ? detected : preferred, speaker)
    }

    nonisolated static func localeIdentifier(for language: String) -> String {
        let locales = ["chinese": "zh-CN", "english": "en-US", "japanese": "ja-JP", "korean": "ko-KR",
                       "french": "fr-FR", "german": "de-DE", "spanish": "es-ES", "italian": "it-IT",
                       "russian": "ru-RU", "portuguese": "pt-PT"]
        return locales[language] ?? language
    }

    static func snapshot(_ root: URL, prequantized: Bool = false, voiceClone: Bool = false) -> URL? {
        snapshot(root, variant: voiceClone ? "Base" : "CustomVoice", prequantized: prequantized,
                 expectedType: voiceClone ? "base" : nil)
    }

    static func voiceDesignSnapshot(_ root: URL) -> URL? {
        snapshot(root, variant: "VoiceDesign", prequantized: false, expectedType: "voice_design")
    }

    private static func snapshot(_ root: URL, variant: String, prequantized: Bool, expectedType: String?) -> URL? {
        let repo = "models--Qwen--Qwen3-TTS-12Hz-1.7B-\(variant)"
        var candidates = [root]
        for hub in [root, root.appendingPathComponent("hub")] {
            let directory = hub.appendingPathComponent(repo + "/snapshots")
            candidates += (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        }
        return candidates.first { url in
            let files = [prequantized ? "model.int8.safetensors" : "model.safetensors",
                         "speech_tokenizer/model.safetensors", "config.json", "vocab.json"]
            guard files.allSatisfy({ FileManager.default.isReadableFile(atPath: url.appendingPathComponent($0).path) }) else {
                return false
            }
            if let expectedType {
                guard let data = try? Data(contentsOf: url.appendingPathComponent("config.json")),
                      let config = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return false }
                return config["tts_model_type"] as? String == expectedType
            }
            return true
        }
    }

    func openSession(cache: SpeechCacheAccess.Configuration,
                     reference: VoiceCloneReference? = nil) throws -> any SpeechSynthesisSession {
        #if (os(iOS) && !targetEnvironment(simulator)) || (os(macOS) && canImport(KernStrideTTS))
        return OnDeviceQwenSpeechSession(configuration: cache, reference: reference)
        #else
        let root = try cache.resolve()
        let accessing = root.startAccessingSecurityScopedResource()
        do {
            guard let model = Self.snapshot(root, voiceClone: reference != nil) else {
                throw reference == nil ? TTSError.cacheMissing(root.path) : TTSError.cloneModelMissing(root.path)
            }
            return try KernStrideSpeechSession(model: model, scopedRoot: accessing ? root : nil, reference: reference)
        } catch {
            if accessing { root.stopAccessingSecurityScopedResource() }
            throw error
        }
        #endif
    }

    func stream(text: String, language: String, speaker: String, cache: SpeechCacheAccess.Configuration,
                progress: @escaping @Sendable (Double) -> Void,
                consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        let session = try openSession(cache: cache)
        do {
            progress(0.1)
            try await session.speak(text: text, language: language, speaker: speaker, consume: consume)
            progress(1)
            await session.close()
        } catch {
            await session.close()
            throw error
        }
    }

    enum TTSError: LocalizedError {
        case cacheMissing(String), cloneModelMissing(String), cloneReferenceMissing
        case invalidReferenceAudio, invalidReferenceTranscript, cloneVoiceNameMissing, savedCloneVoiceMissing, invalidAudio
        var errorDescription: String? {
            switch self {
            case .cacheMissing(let path): return "No complete Qwen3-TTS 1.7B CustomVoice model and speech tokenizer found in HF_HOME: \(path). Choose the huggingface/hub root in Settings."
            case .cloneModelMissing(let path):
                return "No complete Qwen3-TTS 1.7B Base model found in HF_HOME: \(path)."
            case .cloneReferenceMissing:
                return String(localized: "请在朗读设置中选择声音克隆的参考音频。")
            case .cloneVoiceNameMissing:
                return String(localized: "请输入自定义音色的名称。")
            case .savedCloneVoiceMissing:
                return String(localized: "找不到该自定义音色。")
            case .invalidReferenceAudio:
                return String(localized: "参考音频必须是可读取的音频文件，大小不能超过 128 MiB。")
            case .invalidReferenceTranscript:
                return String(localized: "参考音频逐字稿不能超过 8,192 字节或包含空字符。")
            case .invalidAudio: return "The local TTS model did not produce valid audio."
            }
        }
    }
}

/// One helper per playback, with one ordered request at a time and PCM arriving before EOS.
actor KernStrideSpeechSession: SpeechSynthesisSession {
#if os(macOS)
    private struct Request: Encodable {
        let task: String?
        let text: String
        let locale: String
        let voice: String
        var paragraph: UInt32? = nil
        var expanded_standalone_letters: Bool? = nil
        var reference_audio: String? = nil
        var reference_text: String? = nil
    }

    private struct Event: Decodable {
        let type: String
        let frames: Int?
        let sample_rate: Int?
        let channels: Int?
        let start_frame: Int?
        let format: String?
        let audio: String?
        let message: String?
        let paragraph: UInt32?
    }

    private let process: Process
    private let input: FileHandle
    private let output: FileHandle
    private let errors: FileHandle
    private let folder: URL
    private let scopedRoot: URL?
    private let usesSystemVoice: Bool
    private let referenceAudio: (path: String, transcript: String?)?
    private let englishReferenceAudio: (path: String, transcript: String?)?
    private var buffered = Data()
    private var closed = false
    private var busy = false

    init(model: URL? = nil, scopedRoot: URL? = nil, reference: VoiceCloneReference? = nil) throws {
        let folder = try KernStride.temporaryDirectory()
        do {
            let referenceAudio = try reference.map { (try $0.copyAudio(to: folder).path, $0.transcript) }
            let englishReferenceAudio = try reference?.alternate(for: "english").map {
                (try $0.copyAudio(to: folder, name: "reference-en").path, $0.transcript)
            }
            let process = Process()
            let helpers = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
            if let model {
                process.executableURL = helpers.appendingPathComponent("kernstride")
                process.arguments = ["speech", "stream", "--model", model.path]
            } else {
                process.executableURL = helpers.appendingPathComponent("ks_speech_worker")
                process.arguments = ["--synthesis-stream"]
            }
            let stdin = Pipe()
            let stdout = Pipe()
            let errorPath = folder.appendingPathComponent("stderr")
            try Data().write(to: errorPath)
            let errors = try FileHandle(forWritingTo: errorPath)
            process.standardInput = stdin
            process.standardOutput = stdout
            process.standardError = errors
            guard fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
                throw LocalTTSService.TTSError.invalidAudio
            }
            try Task.checkCancellation()
            try process.run()
            self.process = process
            self.input = stdin.fileHandleForWriting
            self.output = stdout.fileHandleForReading
            self.errors = errors
            self.folder = folder
            self.scopedRoot = scopedRoot
            self.usesSystemVoice = model == nil
            self.referenceAudio = referenceAudio
            self.englishReferenceAudio = englishReferenceAudio
        } catch {
            try? FileManager.default.removeItem(at: folder)
            throw error
        }
    }

    func speak(text: String, language: String, speaker: String, paragraph: UInt32?,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        try await speak(text: text, language: language, speaker: speaker, paragraph: paragraph,
                        expandedStandaloneLetters: false, consume: consume)
    }

    func speak(text: String, language: String, speaker: String, paragraph: UInt32?, expandedStandaloneLetters: Bool,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        if usesSystemVoice {
            try await speakSystem(text: text, locale: language, voice: speaker, consume: consume)
            return
        }
        let locale = LocalTTSService.localeIdentifier(for: language)
        let reference = language == "english" ? (englishReferenceAudio ?? referenceAudio) : referenceAudio
        if let reference {
            try await speak(.init(task: nil, text: text, locale: locale, voice: "",
                                  reference_audio: reference.path, reference_text: reference.transcript), consume: consume)
        } else {
            let voice = speaker == "auto" ? (language == "chinese" ? "vivian" : "ryan") : speaker
            try await speak(.init(task: nil, text: text, locale: locale, voice: voice, paragraph: paragraph,
                                  expanded_standalone_letters: expandedStandaloneLetters ? true : nil), consume: consume)
        }
    }

    func speakSystem(text: String, locale: String, voice: String,
                     consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        try await speak(.init(task: "synthesize", text: text, locale: locale, voice: voice), consume: consume)
    }

    private func speak(_ request: Request, consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        while busy {
            try await Task.sleep(for: .milliseconds(20))
        }
        try Task.checkCancellation()
        guard !closed else { throw CancellationError() }
        busy = true
        defer { busy = false }
        do {
            var line = try JSONEncoder().encode(request)
            line.append(10)
            try input.write(contentsOf: line)
            let decoder = JSONDecoder()
            var frames = 0
            var rate: Int?
            while true {
                let event = try decoder.decode(Event.self, from: nextLine())
                if event.type == "speech.error" {
                    throw KernStrideError(event.message ?? "KernStride speech synthesis failed.")
                }
                guard let count = event.frames, let sampleRate = event.sample_rate, event.channels == 1,
                      event.paragraph == request.paragraph,
                      (8000...96000).contains(sampleRate), rate == nil || rate == sampleRate,
                      request.task != nil || sampleRate == 24000 else { throw LocalTTSService.TTSError.invalidAudio }
                rate = sampleRate
                if event.type == "speech.completed" {
                    guard frames > 0, count == frames else { throw LocalTTSService.TTSError.invalidAudio }
                    return
                }
                guard event.type == "speech.audio", event.format == "pcm_s16le", event.start_frame == frames,
                      (1...4096).contains(count), let audio = event.audio,
                      let pcm = Data(base64Encoded: audio), pcm.count == count * 2 else {
                    throw LocalTTSService.TTSError.invalidAudio
                }
                let samples = pcm.withUnsafeBytes { bytes in
                    (0..<count).map { index in
                        Float(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32768
                    }
                }
                frames += count
                try await consume(.init(samples: samples, sampleRate: sampleRate, paragraph: event.paragraph))
                try Task.checkCancellation()
            }
        } catch {
            close()
            throw error
        }
    }

    private func nextLine() throws -> Data {
        while true {
            try Task.checkCancellation()
            guard !closed else { throw CancellationError() }
            if let newline = buffered.firstIndex(of: 10) {
                let line = Data(buffered[..<newline])
                buffered.removeFirst(buffered.distance(from: buffered.startIndex, to: newline) + 1)
                return line
            }
            guard buffered.count <= 64 * 1024 else { throw LocalTTSService.TTSError.invalidAudio }
            var descriptor = pollfd(fd: output.fileDescriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, 50)
            if ready == 0 || (ready < 0 && errno == EINTR) { continue }
            var bytes = [UInt8](repeating: 0, count: 8192)
            let count = ready > 0 ? read(output.fileDescriptor, &bytes, bytes.count) : -1
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else {
                let diagnostics = (try? Data(contentsOf: folder.appendingPathComponent("stderr"))) ?? Data()
                let message = String(decoding: diagnostics.suffix(2048), as: UTF8.self)
                throw KernStrideError(message.isEmpty ? "KernStride speech stream ended." : message)
            }
            buffered.append(contentsOf: bytes.prefix(count))
        }
    }

    func close() {
        guard !closed else { return }
        closed = true
        try? input.close()
        try? output.close()
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        try? errors.close()
        try? FileManager.default.removeItem(at: folder)
        scopedRoot?.stopAccessingSecurityScopedResource()
    }
#else
    init(model: URL? = nil, scopedRoot: URL? = nil, reference: VoiceCloneReference? = nil) throws {
        throw KernStrideError("KernStride requires Apple Silicon macOS 27.2+")
    }

    func speak(text: String, language: String, speaker: String, paragraph: UInt32?,
               consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        throw KernStrideError("KernStride requires Apple Silicon macOS 27.2+")
    }

    func speakSystem(text: String, locale: String, voice: String,
                     consume: @escaping @Sendable (AudioChunk) async throws -> Void) async throws {
        throw KernStrideError("KernStride requires Apple Silicon macOS 27.2+")
    }

    func close() {}
#endif
}
