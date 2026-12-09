//
//  Menus.swift
//  Synomancer
//
//  Created by Liu Wei on 2024/9/9.
//


import Foundation
import SwiftUI

#if os(macOS)
struct ReaderPrintKey: FocusedValueKey {
    typealias Value = @MainActor () -> Void
}

extension FocusedValues {
    var readerPrint: ReaderPrintKey.Value? {
        get { self[ReaderPrintKey.self] }
        set { self[ReaderPrintKey.self] = newValue }
    }
}

struct Menus: Commands {
   @FocusedValue(\.readerPrint) var readerPrint
   @Environment(\.openWindow) private var openWindow

   var body: some Commands {
       CommandGroup(replacing: .printItem) {
           Button("Print…") { readerPrint?() }
               .keyboardShortcut("p", modifiers: .command)
               .disabled(readerPrint == nil)
       }
       CommandGroup(after: .windowArrangement) {
           Button("Library") { openWindow(id: "reader-library") }
               .keyboardShortcut("l", modifiers: [.command, .shift])
           Button("Chat") {
               ReaderLibraryPresentation.shared.requestsChat = true
               openWindow(id: "reader-library")
           }
       }
  }
}
#endif
