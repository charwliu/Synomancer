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
struct SynomancerApp: App {
    @State private var appStore = AppStore.shared
    @Environment(\.scenePhase) private var scenePhase
#if os(macOS)
    @NSApplicationDelegateAdaptor(PanelManager.self) var panelManager
    @Environment(\.openWindow) private var openWindow
#elseif os(iOS)
    @UIApplicationDelegateAdaptor(ReaderApplicationDelegate.self) private var applicationDelegate
    @State private var showingLibrary = false
    @State private var showingChat = false
    @State private var queuedBooks: [ReaderImportSource] = []
#endif
    
    var body: some Scene {
#if os(macOS)
        Window("Library", id: "reader-library") {
            ReaderLibraryView(onOpenChat: { openWindow(id: "chat") })
                .onAppear {
                    PanelShortcut.shared.activate { panelManager.togglePanel() }
                    NSWindow.allowsAutomaticWindowTabbing = false
                }
                .handlesExternalEvents(preferring: ["*"], allowing: ["*"])
                .onOpenURL { _ = ReaderLibraryPresentation.shared.enqueue($0) }
                .task {
                    ReaderCloudController.shared.restore()
                    await LocalChatAPIServer.shared.restore()
                }
                .onChange(of: scenePhase, refreshReaderWhenActive)
        }
        .defaultSize(width: 940, height: 690)
        .defaultLaunchBehavior(.presented)
        .handlesExternalEvents(matching: ["*"])
        .commands {
            Menus()
            ReaderCommands()
        }

        WindowGroup("Chat", id: "chat") {
            ApplicationEntry()
                .onOpenURL(perform: openBookInLibrary)
        }
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)

        SwiftUI.Settings {
            Settings()
        }

        Window("Keyboard Shortcuts", id: "keyboard-shortcuts") {
            KeyboardShortcutsDemo()
        }
        .defaultLaunchBehavior(.suppressed)

#elseif os(iOS)
        WindowGroup {
            Group {
                if UIDevice.current.userInterfaceIdiom == .pad {
                    ReaderLibraryView(onOpenChat: { showingChat = true })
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
                            ReaderLibraryView(onClose: { showingLibrary = false })
                        }
                }
            }
            .onOpenURL(perform: openBookInLibrary)
            .task {
                await LocalChatAPIServer.shared.restore()
            }
            .onChange(of: scenePhase, refreshReaderWhenActive)
        }
        .commands { ReaderCommands() }
#endif
        
#if os(macOS)
        MenuBarExtra {
            MenuBarControl()
        } label: {
            if let iconName = appStore.menuBarIcon {
                Image(systemName: iconName)
            } else {
                MenuBarControlView.icon
            }
        }
        .menuBarExtraStyle(.window)
#endif
    }

    private func refreshReaderWhenActive(_ previous: ScenePhase, _ phase: ScenePhase) {
        if phase == .active { ReaderCloudController.shared.requestSync() }
    }

    private func openBookInLibrary(_ url: URL) {
        #if os(macOS)
        if ReaderLibraryPresentation.shared.enqueue(url) { openWindow(id: "reader-library") }
        #elseif os(iOS)
        if showingChat || !queuedBooks.isEmpty {
            guard ReaderLibraryPresentation.canImport(url) else { return }
            if !queuedBooks.contains(where: { $0.url == url }) {
                queuedBooks.append(ReaderImportSource(url))
            }
            showingChat = false
        } else if ReaderLibraryPresentation.shared.enqueue(url), UIDevice.current.userInterfaceIdiom != .pad {
            showingLibrary = true
        }
        #endif
    }

    #if os(iOS)
    private func enqueueQueuedBooks() {
        for source in queuedBooks { ReaderLibraryPresentation.shared.enqueue(source) }
        queuedBooks.removeAll()
    }
    #endif
}

#if os(iOS)
private final class ReaderApplicationDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        ReaderCloudController.shared.restore()
        return true
    }
}
#endif
