//
//  SynomancerApp.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/12.
//

import SwiftUI
import SwiftData
import AppIntents



@main
enum SynomancerLauncher {
    @MainActor
    static func main() {
        AppInterfaceLanguageSettings.shared.language.applyPlatformLanguage()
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
        Window(String(appLocalized: "Library"), id: ReaderWindowKind.pdf.id) {
            ReaderLibraryView()
                .appInterfaceLocale()
                .onAppear {
                    PanelShortcut.shared.activate { panelManager.togglePanel() }
                    NSWindow.allowsAutomaticWindowTabbing = false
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
                    await LocalChatAPIServer.shared.restore()
                }
                .onChange(of: scenePhase, refreshReaderWhenActive)
        }
        .defaultSize(width: 940, height: 690)
        .defaultLaunchBehavior(.presented)
        .windowToolbarStyle(.unified)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            Menus()
            ReaderCommands()
        }
        .environment(\.locale, locale)

        WindowGroup(String(appLocalized: "Ebook"), id: ReaderWindowKind.ebooks.id, for: String.self) { $id in
            if let id {
                ReaderLibraryView(presentation: ReaderLibraryPresentation.ebook(id), ebookWindowID: id)
                    .appInterfaceLocale()
                    .onOpenURL(perform: openBookInReader)
            }
        }
        .defaultSize(width: 940, height: 760)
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
        WindowGroup {
            ReaderWorkspaceScene()
                .appInterfaceLocale()
        }
        .commands { ReaderCommands() }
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

#if os(iOS)
private struct ReaderWorkspaceScene: View {
    @Environment(\.scenePhase) private var scenePhase
    @State private var presentation = ReaderLibraryPresentation()
    @State private var showingLibrary = false
    @State private var showingChat = false
    @State private var queuedBooks: [ReaderImportSource] = []

    var body: some View {
        Group {
            if UIDevice.current.userInterfaceIdiom == .pad {
                ReaderLibraryView(onOpenChat: { showingChat = true }, presentation: presentation)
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
        return true
    }
}
#endif
