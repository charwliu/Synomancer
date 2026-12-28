
@MainActor enum MarkLatency {
    private struct Failure: Error { let reason: String }
    private static var targetID: String?
    private static var visibleYellow = Set<String>()
    private static var expected: String?
    private static var start = ContinuousClock.now
    private static var lastPublication = "none"
    private static var origin = ""
    private static var step = 0

    private static func position(_ reader: EBookSession) -> String {
        "\(reader.layout?.chapter.spineIndex ?? -1):\(reader.pageIndex)"
    }

    static func publish(_ sheets: [[EBookLayout.Highlight]], patch: EBookMetalPatch?) {
        guard let targetID else {
            visibleYellow = Set(sheets.joined().compactMap {
                $0.color == .yellow && $0.style != .underline ? $0.markID : nil
            })
            return
        }
        let elapsed = start.duration(to: .now)
        let mark = sheets.joined().first { $0.markID == targetID }
        let name = mark.map { $0.style == .underline ? "underline" : $0.color.rawValue } ?? "absent"
        lastPublication = "\(name)/\(patch == nil ? "page" : "patch")"
        guard let expected, expected == name, elapsed <= .seconds(2) else { return }
        print("LATENCY", name, elapsed, patch?.frame.width ?? 0, patch?.frame.height ?? 0)
        self.expected = nil
    }

    static func run(_ reader: EBookSession) async {
        origin = position(reader)
        do {
            try await measure(reader)
            print("FINISHED")
        } catch {
            let saved = reader.marks.first { $0.id == targetID }
            let visible = reader.layout.map { layout in
                layout.pageHighlights(reader.displayedHighlights(in: layout), onPage: reader.pageIndex)
                    .contains { $0.markID == targetID }
            } ?? false
            print((error as? Failure)?.reason ?? "FAIL \(error)", "step", step,
                  "expected", expected ?? "-", "elapsed", start.duration(to: .now),
                  "model", saved.map { $0.style == .underline ? "underline" : $0.color.rawValue } ?? "absent",
                  "lastPublication", lastPublication, "origin", origin, "current", position(reader),
                  "markOnPage", visible, "active", NSApp.isActive, "keyWindow", NSApp.keyWindow != nil)
        }
        NSApp.terminate(nil)
    }

    private static func validate(_ reader: EBookSession) throws {
        guard position(reader) == origin else { throw Failure(reason: "INVALID page changed") }
        guard NSApp.isActive else { throw Failure(reason: "INVALID inactive window") }
    }

    private static func waitForPublication(_ reader: EBookSession) async throws {
        while expected != nil {
            try validate(reader)
            guard start.duration(to: .now) < .seconds(2) else { throw Failure(reason: "TIMEOUT publication") }
            try await Task.sleep(for: .milliseconds(5))
        }
        try validate(reader)
    }

    private static func measure(_ reader: EBookSession) async throws {
        // App activation can lag behind opening the book. Do not time this as a style change.
        start = .now
        while !NSApp.isActive || NSApp.keyWindow == nil {
            guard start.duration(to: .now) < .seconds(10) else { throw Failure(reason: "INVALID window not ready") }
            try await Task.sleep(for: .milliseconds(50))
        }
        try validate(reader)
        guard let layout = reader.layout else { throw Failure(reason: "FAIL missing layout") }
        let text = layout.chapter.text.string as NSString
        let begin = text.range(of: "The GetCommandLineArguments() function")
        let end = text.range(of: "preceding few pages.)")
        guard begin.location < end.location, end.location != NSNotFound else {
            throw Failure(reason: "FAIL passage not found")
        }
        let existing = Set(reader.marks.map(\.id))
        reader.select(begin.location..<NSMaxRange(end), on: layout)
        reader.addTextMark(color: .yellow)
        reader.dismissSelection()
        // The model can be ready before the page, or the page can publish before polling starts.
        start = .now
        while targetID == nil {
            try validate(reader)
            if let id = reader.marks.first(where: { !existing.contains($0.id) })?.id,
               visibleYellow.contains(id) {
                targetID = id
                break
            }
            guard start.duration(to: .now) < .seconds(2) else { throw Failure(reason: "TIMEOUT initial highlight") }
            try await Task.sleep(for: .milliseconds(5))
        }
        guard let id = targetID else { throw Failure(reason: "FAIL missing new mark") }
        for _ in 0..<5 {
            for color in [ReaderTextMark.Color.green, .blue, .pink, .purple, nil, .yellow] {
                try validate(reader)
                step += 1
                expected = color?.rawValue ?? "underline"
                start = .now
                if let color { reader.updateTextMark(id, note: nil, color: color) }
                else { reader.updateTextMark(id, note: nil, color: nil, style: .underline) }
                try await waitForPublication(reader)
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        if ProcessInfo.processInfo.environment["CHECK_BURST"] == "1" {
            try validate(reader)
            for _ in 0..<10 {
                reader.updateTextMark(id, note: nil, color: .blue)
                reader.updateTextMark(id, note: nil, color: nil, style: .underline)
            }
            step += 1
            expected = "pink"
            start = .now
            reader.updateTextMark(id, note: nil, color: .pink)
            await reader.reloadMarks()
            try await waitForPublication(reader)
            guard let mark = reader.marks.first(where: { $0.id == id }),
                  mark.style == .highlight, mark.color == .pink else { throw Failure(reason: "FAIL burst") }
        }
    }
}
