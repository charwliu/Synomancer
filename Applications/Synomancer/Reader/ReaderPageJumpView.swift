import SwiftUI

enum ReaderPDFPageLookup: Equatable {
    case page(Int)
    case matches([Int])
    case invalid

    static func resolve(_ input: String, labels: [String?], physicalOnly: Bool = false) -> Self {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .invalid }
        if !physicalOnly {
            let exact = labels.indices.filter { labels[$0] == query }
            let matches = exact.isEmpty
                ? labels.indices.filter { labels[$0]?.compare(query, options: .caseInsensitive) == .orderedSame }
                : exact
            if matches.count == 1, let index = matches.first { return .page(index) }
            if !matches.isEmpty { return .matches(matches) }
        }
        return resolveNumber(query, count: labels.count)
    }

    static func resolveNumber(_ input: String, count: Int) -> Self {
        guard let number = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)),
              number > 0, number <= count else { return .invalid }
        return .page(number - 1)
    }
}

struct ReaderPageJumpView: View {
    let count: Int
    var labels: [String?]? = nil
    var compact = false
    let onGo: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditing: Bool
    @State private var input = ""
    @State private var physicalOnly = false
    @State private var showInvalid = false

    private var result: ReaderPDFPageLookup {
        if let labels { return ReaderPDFPageLookup.resolve(input, labels: labels, physicalOnly: physicalOnly) }
        return ReaderPDFPageLookup.resolveNumber(input, count: count)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !compact { Text("Go to Page").font(.headline) }
            if labels != nil {
                Picker("Search by", selection: $physicalOnly) {
                    Text("Page Label").tag(false)
                    Text("Physical Page").tag(true)
                }
                .pickerStyle(.segmented)
            }
            if compact {
                HStack {
                    pageInput
                    goButton
                }
            } else {
                pageInput
            }
            if case .matches(let indices) = result {
                Text("Choose a physical page for this label.").font(.subheadline).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(indices, id: \.self) { index in
                            Button("Physical Page \(index + 1) of \(count)") { jump(to: index) }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: CGFloat(min(indices.count, 5) * 33))
            } else if showInvalid {
                Group {
                    if labels != nil && !physicalOnly {
                        Text("Enter a valid page label or a number from 1 to \(count).")
                    } else {
                        Text("Enter a page number from 1 to \(count).")
                    }
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
            }
            if !compact {
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }
                        .keyboardShortcut(.cancelAction)
                    goButton
                }
            }
        }
        .padding()
        .frame(width: compact ? 280 : nil)
        #if os(macOS)
        .frame(width: 330)
        #else
        .frame(maxWidth: 370)
        .presentationDetents([.medium, .large])
        #endif
        .onAppear { isEditing = true }
        .onChange(of: input) { _, _ in showInvalid = false }
        .onChange(of: physicalOnly) { _, _ in showInvalid = false }
    }

    private var pageInput: some View {
        let prompt: LocalizedStringKey = if labels != nil && !physicalOnly { "Label or page number" }
            else if !compact && physicalOnly { "Physical page number" }
            else { "Page number" }
        return TextField(prompt, text: $input)
            .textFieldStyle(.roundedBorder)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            #endif
            .focused($isEditing)
            .onSubmit(submit)
            .accessibilityIdentifier("ReaderPageJumpInput")
    }

    private var goButton: some View {
        Button("Go", action: submit)
            .keyboardShortcut(.defaultAction)
            .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    private func submit() {
        switch result {
        case .page(let index): jump(to: index)
        case .matches: isEditing = false
        case .invalid: showInvalid = true
        }
    }

    private func jump(to index: Int) {
        onGo(index)
        dismiss()
    }
}
