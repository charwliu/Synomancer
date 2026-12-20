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

   var body: some Commands {
       CommandGroup(replacing: .printItem) {
           Button(String(appLocalized: "Print…")) { readerPrint?() }
               .keyboardShortcut("p", modifiers: .command)
               .disabled(readerPrint == nil)
       }
  }
}
#endif
