import Foundation
#if os(macOS)
import AppKit
#elseif os(iOS)
import OSLog
#endif

/// Chat, images and TTS share one HF_HOME and directory grant.
/// Model downloads upgrade the grant to read/write through the native picker.
enum SpeechCacheAccess {
    static let homeKey = "HF_HOME"
#if os(macOS)
    static let defaultPath = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".cache/huggingface/hub", isDirectory: true).path
#elseif os(iOS)
    static let defaultPath = URL.documentsDirectory
        .appendingPathComponent("Local Speech Models", isDirectory: true).path
#else
    static let defaultPath = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        .appendingPathComponent(".cache/huggingface/hub", isDirectory: true).path
#endif
    static let bookmarkKey = "localSpeechCacheBookmark"
    // Retained for migration and to associate an existing bookmark with its path.
    static let pathKey = "localSpeechCachePath"
    static let writablePathKey = "hfCacheWritablePath"

    struct Configuration: Equatable, Sendable {
        let path: String
        let bookmark: Data?

        func resolve() throws -> URL {
            if let bookmark { return try SpeechCacheAccess.resolveBookmark(bookmark) }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
    }

    static func configuration(in defaults: UserDefaults = .standard) -> Configuration {
        let saved = defaults.string(forKey: homeKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let legacy = defaults.string(forKey: pathKey)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selected: String
        if let saved {
            selected = saved.isEmpty ? defaultPath : saved
        } else if let legacy, !legacy.isEmpty {
            selected = legacy
        } else {
            selected = defaultPath
        }
        let path = normalized(selected)
        let authorizedPath = legacy.map(normalized)
        let bookmark = authorizedPath == path ? defaults.data(forKey: bookmarkKey) : nil
        #if os(iOS)
        // A device update may move the app container. An old default path is
        // unrelated to a folder the user selected and authorized in Files.
        if bookmark == nil,
           path.contains("/mobile/Containers/Data/Application/"),
           path.hasSuffix("/.cache/huggingface/hub") || path.hasSuffix("/Documents/Local Speech Models") {
            return Configuration(path: defaultPath, bookmark: nil)
        }
        #endif
        return Configuration(path: path, bookmark: bookmark)
    }

    #if os(iOS)
    static let onDeviceSpeechDirectory = URL.applicationSupportDirectory
        .appendingPathComponent("Synomancer/Local Speech Models", isDirectory: true)
    static let onDeviceCloneDirectory = URL.applicationSupportDirectory
        .appendingPathComponent("Synomancer/Local Voice Clone Model", isDirectory: true)
    static let onDeviceVoiceDesignDirectory = URL.applicationSupportDirectory
        .appendingPathComponent("Synomancer/Local Voice Design Model", isDirectory: true)
    private static let onDeviceSpeechBookmarkKey = "onDeviceSpeechModelBookmark"
    private static let onDeviceCloneBookmarkKey = "onDeviceCloneModelBookmark"
    private static let onDeviceVoiceDesignBookmarkKey = "onDeviceVoiceDesignModelBookmark"
    private static let logger = Logger(subsystem: "com.synomancer.notebook", category: "LocalSpeechModels")

    static func excludeManagedSpeechModelsFromBackup() {
        for var directory in [onDeviceSpeechDirectory, onDeviceCloneDirectory, onDeviceVoiceDesignDirectory]
        where FileManager.default.fileExists(atPath: directory.path) {
            do {
                var values = URLResourceValues()
                values.isExcludedFromBackup = true
                try directory.setResourceValues(values)
            } catch {
                logger.error("Could not exclude local speech models from backup: \(error.localizedDescription, privacy: .public)")
            }
        }
    }

    static func onDeviceSpeechConfiguration(in defaults: UserDefaults = .standard, voiceClone: Bool = false) -> Configuration {
        let bookmarkKey = voiceClone ? onDeviceCloneBookmarkKey : onDeviceSpeechBookmarkKey
        let managedDirectory = voiceClone ? onDeviceCloneDirectory : onDeviceSpeechDirectory
        if let bookmark = defaults.data(forKey: bookmarkKey),
           let folder = try? resolveBookmark(bookmark) {
            return Configuration(path: folder.path, bookmark: bookmark)
        }
        if FileManager.default.fileExists(atPath: managedDirectory.path) {
            return Configuration(path: managedDirectory.path, bookmark: nil)
        }
        return configuration(in: defaults)
    }

    static func saveOnDeviceSpeechFolder(_ folder: URL, in defaults: UserDefaults = .standard,
                                        voiceClone: Bool = false) throws {
        let bookmark = try folder.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: voiceClone ? onDeviceCloneBookmarkKey : onDeviceSpeechBookmarkKey)
    }

    static func onDeviceVoiceDesignConfiguration(in defaults: UserDefaults = .standard) -> Configuration {
        if let bookmark = defaults.data(forKey: onDeviceVoiceDesignBookmarkKey),
           let folder = try? resolveBookmark(bookmark) {
            return Configuration(path: folder.path, bookmark: bookmark)
        }
        if FileManager.default.fileExists(atPath: onDeviceVoiceDesignDirectory.path) {
            return Configuration(path: onDeviceVoiceDesignDirectory.path, bookmark: nil)
        }
        return configuration(in: defaults)
    }

    static func saveOnDeviceVoiceDesignFolder(_ folder: URL, in defaults: UserDefaults = .standard) throws {
        let bookmark = try folder.bookmarkData(options: [.minimalBookmark], includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(bookmark, forKey: onDeviceVoiceDesignBookmarkKey)
    }
    #endif

    @MainActor
    static func speechConfiguration(in defaults: UserDefaults = .standard, voiceClone: Bool = false) async throws -> Configuration {
        #if os(iOS)
        try Task.checkCancellation()
        excludeManagedSpeechModelsFromBackup()
        return onDeviceSpeechConfiguration(in: defaults, voiceClone: voiceClone)
        #else
        return try await authorizedConfiguration(in: defaults)
        #endif
    }

    /// A typed default path does not grant sandbox access. Ask through the
    /// native picker at first use, before reporting any missing model files.
    @MainActor
    static func authorizedConfiguration(in defaults: UserDefaults = .standard) async throws -> Configuration {
        try Task.checkCancellation()
        let config = configuration(in: defaults)
        do {
            let root = try config.resolve()
            let accessing = root.startAccessingSecurityScopedResource()
            defer { if accessing { root.stopAccessingSecurityScopedResource() } }
            _ = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)
            return config
        } catch {
#if os(macOS)
            let panel = NSOpenPanel()
            panel.title = String(localized: "Authorize HF_HOME")
            panel.message = String(localized: "Allow Synomancer to read the shared chat/image/TTS model cache. Select the HF_HOME folder, including its snapshots and blobs.")
            panel.prompt = String(localized: "Use HF_HOME")
            panel.canChooseDirectories = true
            panel.canChooseFiles = false
            panel.allowsMultipleSelection = false
            panel.showsHiddenFiles = true
            panel.directoryURL = URL(fileURLWithPath: config.path, isDirectory: true)
            let selected: URL? = await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    panel.begin { response in
                        continuation.resume(returning: response == .OK ? panel.url : nil)
                    }
                }
            } onCancel: {
                Task { @MainActor in panel.cancel(nil) }
            }
            try Task.checkCancellation()
            guard let selected else { throw CancellationError() }
            let accessing = selected.startAccessingSecurityScopedResource()
            defer { if accessing { selected.stopAccessingSecurityScopedResource() } }
            try save(selected, in: defaults)
            return configuration(in: defaults)
#else
            throw AccessError.unavailable(config.path)
#endif
        }
    }

    enum AccessError: LocalizedError {
        case unavailable(String)
        var errorDescription: String? {
            switch self {
            case .unavailable(let path): return "HF_HOME is not readable: \(path). Choose its folder in Settings to authorize access."
            }
        }
    }

    static func normalized(_ path: String) -> String {
        let expanded = (path.trimmingCharacters(in: .whitespacesAndNewlines) as NSString).expandingTildeInPath
        return URL(fileURLWithPath: expanded, isDirectory: true).standardizedFileURL.path
    }

    static func resolveBookmark(_ data: Data) throws -> URL {
        var stale = false
#if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
#else
        let options: URL.BookmarkResolutionOptions = []
#endif
        return try URL(resolvingBookmarkData: data, options: options, bookmarkDataIsStale: &stale)
    }

    static func save(_ url: URL, in defaults: UserDefaults = .standard, writable: Bool = false) throws {
#if os(macOS)
        let options: URL.BookmarkCreationOptions = writable ? [.withSecurityScope] : [.withSecurityScope, .securityScopeAllowOnlyReadAccess]
#else
        let options: URL.BookmarkCreationOptions = [.minimalBookmark]
#endif
        let data = try url.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
        defaults.set(data, forKey: bookmarkKey)
        defaults.set(normalized(url.path), forKey: pathKey)
        defaults.set(normalized(url.path), forKey: homeKey)
        if writable { defaults.set(normalized(url.path), forKey: writablePathKey) }
        else { defaults.removeObject(forKey: writablePathKey) }
    }

    @MainActor static func authorizedWritableConfiguration(in defaults: UserDefaults = .standard) async throws -> Configuration {
        try Task.checkCancellation()
        let current = configuration(in: defaults)
        if defaults.string(forKey: writablePathKey) == current.path, current.bookmark != nil {
            return current
        }
#if os(macOS)
        let panel = NSOpenPanel()
        panel.title = String(localized: "允许写入 HF_HOME")
        panel.message = String(localized: "选择 HF_HOME 文件夹，允许 Synomancer 保存下载的模型。现有只读授权不能用于下载。")
        panel.prompt = String(localized: "允许下载到此文件夹")
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.allowsMultipleSelection = false; panel.canCreateDirectories = true; panel.showsHiddenFiles = true
        panel.directoryURL = URL(fileURLWithPath: current.path, isDirectory: true)
        let url: URL? = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                panel.begin { response in continuation.resume(returning: response == .OK ? panel.url : nil) }
            }
        } onCancel: { Task { @MainActor in panel.cancel(nil) } }
        try Task.checkCancellation()
        guard let url else { throw CancellationError() }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        try save(url, in: defaults, writable: true)
        return configuration(in: defaults)
#else
        throw AccessError.unavailable(current.path)
#endif
    }
}
