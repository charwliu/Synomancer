import SwiftUI

struct ReaderCommandActions: Equatable, Sendable {
    typealias Action = @MainActor () -> Void

    let owner: UUID
    var find: Action?
    var back: Action?
    var forward: Action?
    var goToPage: Action?
    var highlight: Action?
    var saveForm: Action?
    var supportsPDFHistory = false
    var undoPDFEdit: Action?
    var redoPDFEdit: Action?
    var exportTitle: LocalizedStringResource
    var export: Action?

    private var availability: [Bool] {
        [find != nil, back != nil, forward != nil, goToPage != nil, highlight != nil, saveForm != nil, export != nil,
         supportsPDFHistory, undoPDFEdit != nil, redoPDFEdit != nil]
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.owner == rhs.owner && lhs.exportTitle.key == rhs.exportTitle.key && lhs.availability == rhs.availability
    }
}

struct ReaderBookCommandsPreference: PreferenceKey {
    static let defaultValue: ReaderCommandActions? = nil

    static func reduce(value: inout ReaderCommandActions?, nextValue: () -> ReaderCommandActions?) {
        if let current = nextValue() { value = current }
    }
}

extension FocusedValues {
    @Entry var readerImportBooks: ReaderCommandActions.Action? = nil
    @Entry var readerBookCommands: ReaderCommandActions? = nil
}

struct ReaderCommands: Commands {
    @FocusedValue(\.readerImportBooks) private var importBooks
    @FocusedValue(\.readerBookCommands) private var book

    var body: some Commands {
        CommandGroup(after: .newItem) {
            command("Import Books", importBooks, key: "o")
        }
        CommandGroup(after: .undoRedo) {
            if let book, book.supportsPDFHistory {
                Button("Undo PDF Edit") { book.undoPDFEdit?() }.disabled(book.undoPDFEdit == nil)
                Button("Redo PDF Edit") { book.redoPDFEdit?() }.disabled(book.redoPDFEdit == nil)
            }
        }
        CommandMenu("Reader") {
            command("Search in Book", book?.find, key: "f")
            command("Go to Page", book?.goToPage, key: "g", modifiers: [.command, .option])
            command("Go Back", book?.back, key: "[")
            command("Go Forward", book?.forward, key: "]")
            Divider()
            command("Highlight Selection", book?.highlight, key: "h", modifiers: [.command, .shift])
            command("Save Form Changes", book?.saveForm, key: "s")
            command(book?.exportTitle ?? "Export", book?.export, key: "e", modifiers: [.command, .shift])
        }
    }

    private func command(_ name: LocalizedStringResource, _ action: ReaderCommandActions.Action?, key: KeyEquivalent,
                         modifiers: EventModifiers = .command) -> some View {
        Button {
            action?()
        } label: {
            Text(name)
        }
        .keyboardShortcut(key, modifiers: modifiers)
        .disabled(action == nil)
    }
}
