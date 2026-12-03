//
//  Menus.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/9.
//


import Foundation
import SwiftUI

#if os(macOS)
struct ShowSettingsKey: FocusedValueKey {
    typealias Value = Binding<Bool>
}

struct ReaderPrintKey: FocusedValueKey {
    typealias Value = @MainActor () -> Void
}

extension FocusedValues {
    var showSettings: Binding<Bool>? {
        get { self[ShowSettingsKey.self] }
        set { self[ShowSettingsKey.self] = newValue }
    }

    var readerPrint: ReaderPrintKey.Value? {
        get { self[ReaderPrintKey.self] }
        set { self[ReaderPrintKey.self] = newValue }
    }
}

struct Menus: Commands {
   @FocusedValue(\.showSettings) var showSettings
   @FocusedValue(\.readerPrint) var readerPrint
   @Environment(\.openWindow) private var openWindow
   @Environment(\.openSettings) private var openSettings

   var body: some Commands {
       CommandGroup(replacing: .appSettings) {
           Button("Settings") {
               if let showSettings { showSettings.wrappedValue = true }
               else { openSettings() }
           }
           .keyboardShortcut(",", modifiers: .command)
       }
       CommandGroup(replacing: .printItem) {
           Button("Print…") { readerPrint?() }
               .keyboardShortcut("p", modifiers: .command)
               .disabled(readerPrint == nil)
       }
       CommandGroup(after: .windowArrangement) {
           Button("Library") { openWindow(id: "reader-library") }
               .keyboardShortcut("l", modifiers: [.command, .shift])
           Button("Chat") { openWindow(id: "chat") }
       }
  }
}
#endif
