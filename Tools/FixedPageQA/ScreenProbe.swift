
@MainActor enum ScreenProbe {
    private static var monitor: Any?
    private static var id: String?

    static func prepare(_ reader: EBookSession) async {
        guard let layout = reader.layout else { return }
        let text = layout.chapter.text.string as NSString
        let begin = text.range(of: "The GetCommandLineArguments() function")
        let end = text.range(of: "preceding few pages.)")
        guard begin.location < end.location, end.location != NSNotFound else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .leftMouseUp, .rightMouseDown]) { event in
            if event.type == .leftMouseUp { print("PHASE dispatch", CACurrentMediaTime()) }
            print("EVENT", event.type.rawValue, event.timestamp, event.locationInWindow)
            return event
        }
        reader.select(begin.location..<NSMaxRange(end), on: layout)
        reader.addTextMark(color: .yellow)
        reader.dismissSelection()
        for _ in 0..<200 {
            if let mark = reader.marks.first {
                id = mark.id
                print("SEED", CACurrentMediaTime(), NSApp.mainWindow?.windowNumber ?? -1)
                return
            }
            try? await Task.sleep(for: .milliseconds(20))
        }
        print("FAIL seed")
    }

    static func published(_ marks: [EBookLayout.Highlight]) {
        guard let id, let mark = marks.first(where: { $0.markID == id }) else { return }
        print("PUBLISHED", mark.style == .underline ? "underline" : mark.color.rawValue, CACurrentMediaTime())
    }
}
