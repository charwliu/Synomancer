import SwiftUI

private struct ReaderAIExternalQuestionPreview<Source: View>: View {
    let prompt: String
    let model: ReaderAIExternalModel
    let send: () -> Void
    @ViewBuilder let sourceText: () -> Source

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text("Send Question to an External Model").font(.headline)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(model.displayName)
                        Text(model.endpoint.absoluteString).font(.caption).textSelection(.enabled)
                    }
                    Divider()
                    Text("Question").font(.subheadline.weight(.semibold))
                    Text(prompt).textSelection(.enabled)
                    Text("Included Context").font(.subheadline.weight(.semibold))
                    sourceText()
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
            }
            .frame(minHeight: 150, idealHeight: 310)
            Divider()
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                Button("Send Question") {
                    send()
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
            }
            .padding(16)
        }
        .frame(idealWidth: 490)
    }
}

struct ReaderChatExternalQuestionView: View {
    let prompt: String
    let context: ReaderChatContext
    let model: ReaderAIExternalModel
    let includesHistory: Bool
    let send: () -> Void

    var body: some View {
        ReaderAIExternalQuestionPreview(prompt: prompt, model: model, send: send) {
            Text(context.source.title).font(.subheadline.weight(.semibold))
            Text("Book title, author and format")
            if let currentText = context.currentText {
                Text(currentText.scope.label)
                if currentText.scope.isPartial {
                    Text("Source details and part of this page or section (\(currentText.passage.text.count) characters)")
                } else {
                    Text("Source details and current text (\(currentText.passage.text.count) characters)")
                }
            }
            if let selection = context.selection {
                Text("Source details and selected text (\(selection.count) characters)")
            }
            if includesHistory { Text("Previous questions and answers") }
        }
    }
}

struct ReaderAIExternalQuestionView: View {
    let question: ReaderAIQuestion
    let model: ReaderAIExternalModel
    let send: () -> Void

    var body: some View {
        ReaderAIExternalQuestionPreview(prompt: question.question, model: model, send: send) {
            sourceText
            if question.previousTurns > 0 {
                Text("Previous questions and answers (\(question.previousTurns))")
            }
            if question.previousExcerpts > 0 {
                Text("Earlier source passages (\(question.previousExcerpts))")
            }
        }
    }

    @ViewBuilder
    private var sourceText: some View {
        switch question.sourceText {
        case .bookDetails:
            Text("Book title, author and format")
        case .selection(let characters):
            Text("Source details and selected text (\(characters) characters)")
        case .currentText(let scope, let characters):
            Text(scope.label)
            if scope.isPartial {
                Text("Source details and part of this page or section (\(characters) characters)")
            } else {
                Text("Source details and current text (\(characters) characters)")
            }
        case .bookSearch(let labels, let characters):
            Text("Source details and matching passages (\(characters) characters)")
            ForEach(labels.indices, id: \.self) { index in
                Text("S\(index + 1) · \(labels[index])").font(.subheadline)
            }
        case .note(let characters):
            Text("Note title and the first \(characters) characters of the note")
        case .notePassages(let labels, let characters):
            Text("Note title and saved paragraphs (\(characters) characters)")
            ForEach(labels.indices, id: \.self) { index in
                Text("S\(index + 1) · \(labels[index])").font(.subheadline)
            }
        }
    }
}
