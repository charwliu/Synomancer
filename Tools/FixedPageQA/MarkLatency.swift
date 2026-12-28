
@MainActor enum MarkLatency {
    static var expected: String?
    static var start = ContinuousClock.now

    static func publish(_ mark: EBookLayout.Highlight?, patch: EBookMetalPatch?) {
        guard let mark, let expected else { return }
        let name = mark.style == .underline ? "underline" : mark.color.rawValue
        guard name == expected else { return }
        print("LATENCY", name, start.duration(to: .now), patch?.frame.width ?? 0, patch?.frame.height ?? 0)
        self.expected = nil
    }

    static func run(_ reader: EBookSession) async throws {
        try await Task.sleep(for: .seconds(1))
        guard let layout = reader.layout else { fatalError("Missing layout") }
        let text = layout.chapter.text.string as NSString
        let begin = text.range(of: "The GetCommandLineArguments() function")
        let end = text.range(of: "preceding few pages.)")
        precondition(begin.location < end.location && end.location != NSNotFound)
        reader.select(begin.location..<NSMaxRange(end), on: layout)
        reader.addTextMark(color: .yellow)
        reader.dismissSelection()
        try await Task.sleep(for: .seconds(2))
        guard let id = reader.marks.first?.id else { fatalError("Mark missing") }
        for _ in 0..<5 {
            for color in [ReaderTextMark.Color.green, .blue, .pink, .purple, nil, .yellow] {
                expected = color?.rawValue ?? "underline"
                start = .now
                if let color { reader.updateTextMark(id, note: nil, color: color) }
                else { reader.updateTextMark(id, note: nil, color: nil, style: .underline) }
                for _ in 0..<400 where expected != nil { try await Task.sleep(for: .milliseconds(5)) }
                guard expected == nil else {
                    print("TIMEOUT", expected ?? "", "active", NSApp.isActive)
                    exit(1)
                }
                try await Task.sleep(for: .milliseconds(200))
            }
        }
        if ProcessInfo.processInfo.environment["CHECK_BURST"] == "1" {
            for _ in 0..<10 {
                reader.updateTextMark(id, note: nil, color: .blue)
                reader.updateTextMark(id, note: nil, color: nil, style: .underline)
            }
            expected = "pink"
            start = .now
            reader.updateTextMark(id, note: nil, color: .pink)
            await reader.reloadMarks()
            try await Task.sleep(for: .seconds(1))
            guard expected == nil, reader.marks.first?.style == .highlight, reader.marks.first?.color == .pink else {
                print("FAIL burst")
                exit(1)
            }
        }
        print("FINISHED")
        NSApp.terminate(nil)
    }
}
