@_spi(PDFRendering) import PDFCore
import SwiftUI

struct ViewerLink: View {
    let model: ViewerModel
    let page: Int
    let box: CGRect
    let existing: PDFReadingAnnotation?
    let close: () -> Void
    @Binding var address: String
    private var destination: PDFReadingLink? { Self.resolve(address, pages: model.current?.reader.count ?? 0) }

    static func resolve(_ address: String, pages: Int) -> PDFReadingLink? {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        if let number = Int(value), number > 0, number <= pages {
            return .page(number)
        }
        guard let url = URL(string: value), PDFReadingLink.allowed(url) else { return nil }
        return .web(url)
    }

    var body: some View {
        switch existing?.link {
        case .web(let url):
            Link(url.absoluteString, destination: url)
        case .page(let target):
            Button("Go to page \(target)") {
                close()
                model.jump = target
            }
        case nil:
            if existing != nil { Text("Unsupported link destination") }
        }
        if model.current?.canEditPages == true {
            TextField("Physical page number or HTTP(S) address", text: $address)
                .textFieldStyle(.roundedBorder)
                .onAppear {
                    switch existing?.link {
                    case .page(let number): address = String(number)
                    case .web(let url): address = url.absoluteString
                    case nil: address = ""
                    }
                }
            HStack {
                if let existing {
                    Button("Delete link", role: .destructive) {
                        model.edit([.init(page: page, action: .remove(index: existing.id))])
                        close()
                    }
                }
                Spacer()
                Button(existing == nil ? "Add link" : "Update link") {
                    guard let destination else { return }
                    let action = existing.map { PDFPageEdit.retarget(index: $0.id, to: destination) }
                        ?? .link(in: box, to: destination)
                    model.edit([.init(page: page, action: action)])
                    close()
                }.disabled(destination == nil || destination == existing?.link)
            }
        }
    }
}
