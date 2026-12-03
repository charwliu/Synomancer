import Foundation
import PDFKit
import SwiftUI
#if os(macOS)
import AppKit
#else
import UIKit
#endif

enum ReaderPDFPageLookup: Equatable {
    case page(Int)
    case matches([Int])
    case invalid

    static func resolve(_ input: String, labels: [String?], physicalOnly: Bool = false) -> Self {
        let query = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return .invalid }
        if !physicalOnly {
            let matches = labels.indices.filter { labels[$0] == query }
            if matches.count == 1, let index = matches.first { return .page(index) }
            if !matches.isEmpty { return .matches(matches) }
        }
        guard let number = Int(query), number > 0, number <= labels.count else { return .invalid }
        return .page(number - 1)
    }
}

struct ReaderPDFJumpHistory {
    struct Viewport: Equatable {
        struct ScrollPosition: Equatable {
            let offset: CGPoint
            let size: CGSize
            let scale: CGFloat
            let layout: PDFDisplayMode
            let fingerprint: String
        }

        let pageID: String
        let point: CGPoint?
        var scroll: ScrollPosition? = nil

        func isNear(_ other: Self) -> Bool {
            guard pageID == other.pageID else { return false }
            guard let point, let otherPoint = other.point else { return true }
            return abs(point.x - otherPoint.x) < 1 && abs(point.y - otherPoint.y) < 1
        }
    }

    private static let limit = 100
    private var backward: [Viewport] = []
    private var forward: [Viewport] = []

    var canGoBack: Bool { !backward.isEmpty }
    var canGoForward: Bool { !forward.isEmpty }

    mutating func record(from origin: Viewport, to destination: Viewport) {
        guard !origin.isNear(destination) else { return }
        Self.append(origin, to: &backward)
        forward.removeAll()
    }

    mutating func goBack(from current: Viewport) -> Viewport? {
        guard let target = backward.popLast() else { return nil }
        Self.append(current, to: &forward)
        return target
    }

    mutating func goForward(from current: Viewport) -> Viewport? {
        guard let target = forward.popLast() else { return nil }
        Self.append(current, to: &backward)
        return target
    }

    mutating func retainPages(_ pageIDs: [String]) {
        let retained = Set(pageIDs)
        backward.removeAll { !retained.contains($0.pageID) }
        forward.removeAll { !retained.contains($0.pageID) }
    }

    private static func append(_ viewport: Viewport, to locations: inout [Viewport]) {
        if locations.count == limit { locations.removeFirst() }
        locations.append(viewport)
    }
}

@MainActor
final class ReaderPDFNavigationView: PDFView {
    var followInternalLink: ((PDFDestination) -> Void)?
    private var isAppNavigation = false

    func prepareNavigation(_ update: () -> Void) {
        let previous = isAppNavigation
        isAppNavigation = true
        defer { isAppNavigation = previous }
        update()
    }

    override func perform(_ action: PDFAction) {
        if let link = action as? PDFActionGoTo, follow(link.destination) { return }
        super.perform(action)
    }

    override func go(to destination: PDFDestination) {
        if follow(destination) { return }
        super.go(to: destination)
    }

    func scrollPosition(fingerprint: String) -> ReaderPDFJumpHistory.Viewport.ScrollPosition? {
        guard displayMode == .singlePageContinuous || displayMode == .twoUpContinuous, let scrollView else { return nil }
        #if os(macOS)
        let viewport = scrollView.contentView.bounds
        let offset = viewport.origin
        #else
        let viewport = scrollView.bounds
        let offset = scrollView.contentOffset
        #endif
        return .init(offset: offset, size: viewport.size, scale: scaleFactor, layout: displayMode, fingerprint: fingerprint)
    }

    func restoreScroll(_ position: ReaderPDFJumpHistory.Viewport.ScrollPosition, fingerprint: String) -> Bool {
        guard let current = scrollPosition(fingerprint: fingerprint), let scrollView,
              current.fingerprint == position.fingerprint, current.size == position.size,
              current.layout == position.layout, abs(current.scale - position.scale) < 0.001 else { return false }
        #if os(macOS)
        scrollView.contentView.scroll(to: position.offset)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        #else
        scrollView.setContentOffset(position.offset, animated: false)
        #endif
        return true
    }

    #if os(macOS)
    private var scrollView: NSScrollView? { documentView?.enclosingScrollView }
    #else
    private var scrollView: UIScrollView? {
        var view = documentView
        while let current = view, current !== self {
            if let scroll = current as? UIScrollView { return scroll }
            view = current.superview
        }
        return nil
    }
    #endif

    private func follow(_ destination: PDFDestination) -> Bool {
        guard !isAppNavigation, let followInternalLink, let document,
              destination.page?.document === document else { return false }
        followInternalLink(destination)
        return true
    }
}

struct ReaderPDFPageJumpView: View {
    let labels: [String?]
    let onGo: (Int) -> Void
    @Environment(\.dismiss) private var dismiss
    @FocusState private var isEditing: Bool
    @State private var input = ""
    @State private var physicalOnly = false
    @State private var showInvalid = false

    private var result: ReaderPDFPageLookup {
        ReaderPDFPageLookup.resolve(input, labels: labels, physicalOnly: physicalOnly)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Go to Page").font(.headline)
            Picker("Search by", selection: $physicalOnly) {
                Text("Page Label").tag(false)
                Text("Physical Page").tag(true)
            }
            .pickerStyle(.segmented)
            TextField(physicalOnly ? "Physical page number" : "Label or page number", text: $input)
                .textFieldStyle(.roundedBorder)
                .focused($isEditing)
                .onSubmit(submit)
            if case .matches(let indices) = result {
                Text("Choose a physical page for this label.").font(.subheadline).foregroundStyle(.secondary)
                ScrollView {
                    LazyVStack(alignment: .leading) {
                        ForEach(indices, id: \.self) { index in
                            Button("Physical Page \(index + 1) of \(labels.count)") { jump(to: index) }
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(height: CGFloat(min(indices.count, 5) * 33))
            } else if showInvalid {
                Text("Enter a valid page label or a number from 1 to \(labels.count).")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Go", action: submit)
                    .keyboardShortcut(.defaultAction)
                    .disabled(input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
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
