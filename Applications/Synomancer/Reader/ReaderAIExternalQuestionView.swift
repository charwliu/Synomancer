import SwiftUI

struct ReaderAIExternalQuestionView: View {
    let question: ReaderAIQuestion
    let model: ReaderAIExternalModel
    let send: () -> Void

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
                    Text(question.question).textSelection(.enabled)
                    Text("Included Context").font(.subheadline.weight(.semibold))
                    sourceText
                    if question.previousTurns > 0 {
                        Text("Previous questions and answers (\(question.previousTurns))")
                    }
                    if question.previousExcerpts > 0 {
                        Text("Earlier source passages (\(question.previousExcerpts))")
                    }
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
