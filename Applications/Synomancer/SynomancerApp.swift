//
//  SynomancerApp.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/12.
//

import SwiftUI
import SwiftData
import AppIntents
@_spi(Startup) import PDFRenderer



@main
enum SynomancerLauncher {
    @MainActor
    static func main() {
        PDFMetalDocument.installPageDrawing()
        PDFMetalDocument.prewarmPipelines()
        AppInterfaceLanguageSettings.shared.language.applyPlatformLanguage()
        #if os(macOS)
        NSWindow.allowsAutomaticWindowTabbing = false
        #endif
        SynomancerApp.main()
    }
}

struct SynomancerApp: App {
    @State private var appStore = AppStore.shared
#if os(macOS)
    @Environment(\.scenePhase) private var scenePhase
    @NSApplicationDelegateAdaptor(PanelManager.self) var panelManager
    @Environment(\.openWindow) private var openWindow
#elseif os(iOS)
    @UIApplicationDelegateAdaptor(ReaderApplicationDelegate.self) private var applicationDelegate
#endif
    
    var body: some Scene {
        let locale = AppInterfaceLanguageSettings.shared.language.locale
#if os(macOS)
        Window(String(appLocalized: "Library"), id: ReaderWindow.libraryID) {
            ReaderLibraryView()
                .appInterfaceLocale()
                .onAppear {
                    panelManager.connectReaderWindows(openWindow)
                    PanelShortcut.shared.activate { panelManager.togglePanel() }
                }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onOpenURL(perform: openBookInReader)
                .task {
                    if CommandLine.arguments.dropFirst().elementsEqual(["--check-code-service"]) {
                        do {
                            try await CodeCheckClient.smokeTest()
                            print("PASS signed CodeCheckService: grep, JavaScriptCore and Python unittest")
                            exit(0)
                        } catch {
                            print("FAIL CodeCheckService: \(error.localizedDescription)")
                            exit(1)
                        }
                    }
                    ReaderCloudController.shared.restore()
                    ReaderLANController.shared.restore()
                    await LocalChatAPIServer.shared.restore()
                }
                .onChange(of: scenePhase, refreshReaderWhenActive)
        }
        .keyboardShortcut("l", modifiers: [.command, .option])
        .defaultSize(width: 940, height: 690)
        .defaultLaunchBehavior(.presented)
        .windowToolbarStyle(.unified)
        .handlesExternalEvents(matching: ["*"])
        .onChange(of: scenePhase, initial: true) {
            if scenePhase == .active { panelManager.connectReaderWindows(openWindow) }
        }
        .commands {
            Menus()
            ReaderCommands()
        }
        .environment(\.locale, locale)

        WindowGroup(String(appLocalized: "Ebook"), id: ReaderWindow.readingGroupID, for: String.self) { $id in
            ReaderMacDocumentScene(id: $id)
                .appInterfaceLocale()
                .onOpenURL(perform: openBookInReader)
        }
        .defaultWindowPlacement { _, context in
            ReaderMacWindowSlot.initialPlacement(displayHeight: context.defaultDisplay.bounds.height)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        .windowToolbarStyle(.unified)
        .environment(\.locale, locale)

        SwiftUI.Settings {
            Settings()
                .appInterfaceLocale()
        }
        .windowResizability(.contentSize)
        .environment(\.locale, locale)

        Window(String(appLocalized: "Keyboard Shortcuts"), id: "keyboard-shortcuts") {
            KeyboardShortcutsDemo()
                .appInterfaceLocale()
        }
        .defaultLaunchBehavior(.suppressed)
        .environment(\.locale, locale)

#elseif os(iOS)
        WindowGroup(id: ReaderWindow.libraryID, for: UUID.self) { $id in
            ReaderWorkspaceScene()
                .task {
                    guard UIDevice.current.userInterfaceIdiom == .pad else { return }
                    do {
                        try await MyFilesLocation.register()
                    } catch {
                        NSLog("Synomancer My Files: %@", error.localizedDescription)
                    }
                }
                .onAppear {
                    if UIDevice.current.userInterfaceIdiom == .pad, id != ReaderWindow.libraryWorkspaceID {
                        id = ReaderWindow.libraryWorkspaceID
                    }
                }
                .appInterfaceLocale()
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
        } defaultValue: {
            ReaderWindow.libraryWorkspaceID
        }
        .handlesExternalEvents(matching: ["*"])
        .environment(\.locale, locale)

        WindowGroup(String(appLocalized: "Ebook"), id: ReaderWindow.readingGroupID, for: String.self) { $id in
            ReaderDocumentScene(id: id)
                .appInterfaceLocale()
        }
        .environment(\.locale, locale)
#endif
        
#if os(macOS)
        MenuBarExtra {
            MenuBarControl()
                .appInterfaceLocale()
        } label: {
            if let iconName = appStore.menuBarIcon {
                Image(systemName: iconName)
            } else {
                MenuBarControlView.icon
            }
        }
        .menuBarExtraStyle(.window)
        .environment(\.locale, locale)
#endif
    }

    #if os(macOS)
    private func refreshReaderWhenActive(_ previous: ScenePhase, _ phase: ScenePhase) {
        if phase == .active { ReaderCloudController.shared.requestSync() }
    }

    private func openBookInReader(_ url: URL) {
        ReaderLibraryPresentation.open(url, using: openWindow)
    }
    #endif
}

#if os(macOS)
private struct ReaderMacDocumentScene: View {
    @Binding var id: String?
    @State private var admitted: ReaderLibraryPresentation?

    var body: some View {
        ZStack {
            if let admitted, let id {
                ReaderLibraryView(presentation: admitted, readingWindowID: id, sceneID: self.$id)
                    .background(ReaderMacWindowAttachment { window in
                        admitted.windowSlot.readerMounted(in: window, key: ReaderWindow.frameKey(for: id))
                    })
            } else {
                ProgressView("Opening Book")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .background(ReaderMacWindowAttachment(preparing: admitted == nil) { window in
            guard let id, let destination = ReaderLibraryPresentation.existingReader(id),
                  destination.windowSlot.claim(window, onClose: { [weak destination] in
                      destination?.unregisterWindow()
                  }) else {
                window.close()
                return
            }
            admitted = destination
        })
    }
}
#endif

#if os(iOS)
private struct ReaderDocumentScene: View {
    let id: String?
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows

    var body: some View {
        // A restored scene ID alone cannot renew account or file access.
        if let id, let presentation = ReaderLibraryPresentation.existingReader(id) {
            ReaderLibraryView(presentation: presentation, readingWindowID: id)
        } else if UIDevice.current.userInterfaceIdiom == .pad && supportsMultipleWindows {
            ProgressView().task {
                if let id {
                    ReaderLibraryPresentation.shared.returnToLibrary(from: id, using: openWindow)
                } else {
                    openWindow(id: ReaderWindow.libraryID, value: ReaderWindow.libraryWorkspaceID)
                    dismissWindow()
                }
            }
        } else {
            ReaderWorkspaceScene()
        }
    }
}

// System-created and restored windows can bypass openWindow(value:). Only the
// owner mounts the library and consumes its shared file and navigation queues.
private struct LibrarySessionProbe: UIViewRepresentable {
    let admitted: () -> Void

    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.admitted = admitted
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        private static var sessions = ReaderWindow.LibrarySessions()
        var admitted: (() -> Void)?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            guard let scene = window?.windowScene else { return }
            Task { @MainActor [weak self] in
                guard let self, window?.windowScene === scene, let admitted else { return }
                self.admitted = nil
                let app = UIApplication.shared
                let session = scene.session
                let open = app.openSessions
                let owner = Self.sessions.claim(session.persistentIdentifier, open: Set(open.map(\.persistentIdentifier)))
                guard owner != session.persistentIdentifier,
                      let existing = open.first(where: { $0.persistentIdentifier == owner }) else {
                    admitted()
                    return
                }
                app.activateSceneSession(for: .init(session: existing))
                app.requestSceneSessionDestruction(session, options: nil, errorHandler: nil)
            }
        }
    }
}

private struct ReaderWorkspaceScene: View {
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.openWindow) private var openWindow
    @Environment(\.supportsMultipleWindows) private var supportsMultipleWindows
    @State private var ownsLibrary = false
    private let presentation = ReaderLibraryPresentation.shared
    @State private var showingLibrary = false
    @State private var showingChat = false
    @State private var queuedBooks: [ReaderImportSource] = []

    var body: some View {
        Group {
            if UIDevice.current.userInterfaceIdiom == .pad {
                if ownsLibrary || !supportsMultipleWindows {
                    library
                } else {
                    ProgressView()
                        .background(LibrarySessionProbe { ownsLibrary = true })
                        .onContinueUserActivity(ReaderHandoff.activityType) { activity in
                            guard let payload = ReaderHandoff(activity: activity) else { return }
                            presentation.routeHandoff(payload, account: ReaderCloudController.shared.libraryRevision,
                                                      using: openWindow)
                        }
                }
            } else {
                ApplicationEntry()
                    .fullScreenCover(isPresented: $showingLibrary) {
                        ReaderLibraryView(onClose: { showingLibrary = false }, presentation: presentation)
                    }
            }
        }
        .onOpenURL(perform: openBookInLibrary)
        .task { await LocalChatAPIServer.shared.restore() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { ReaderCloudController.shared.requestSync() }
        }
    }

    private var library: some View {
        ReaderLibraryView(onOpenChat: { showingChat = true }, presentation: presentation)
            .onChange(of: scenePhase == .active ? presentation.returningReaders : [], initial: true) { _, pending in
                guard !pending.isEmpty, scenePhase == .active else { return }
                showingChat = false
                presentation.finishReturns(using: dismissWindow)
            }
            .fullScreenCover(isPresented: $showingChat, onDismiss: enqueueQueuedBooks) {
                ApplicationEntry()
                    .safeAreaInset(edge: .top, spacing: 0) {
                        HStack {
                            Button("Library", systemImage: "chevron.left") { showingChat = false }
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                    }
            }
    }

    private func openBookInLibrary(_ url: URL) {
        if showingChat || !queuedBooks.isEmpty {
            guard ReaderLibraryPresentation.canOpen(url) else { return }
            if !queuedBooks.contains(where: { $0.url == url }) {
                queuedBooks.append(ReaderImportSource(url))
            }
            showingChat = false
        } else if presentation.enqueue(url), UIDevice.current.userInterfaceIdiom != .pad {
            showingLibrary = true
        }
    }

    private func enqueueQueuedBooks() {
        for source in queuedBooks { presentation.enqueue(source) }
        queuedBooks.removeAll()
    }
}

private final class ReaderApplicationDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        SpeechCacheAccess.excludeManagedSpeechModelsFromBackup()
        ReaderCloudController.shared.restore()
        ReaderLANController.shared.restore()
        return true
    }
}
#endif
