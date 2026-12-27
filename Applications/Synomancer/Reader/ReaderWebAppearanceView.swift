import SwiftUI

struct ReaderWebAppearanceView: View {
    @Binding var appearance: ReaderWebAppearance
    let fixed: Bool
    let showsFixedSpreads: Bool
    var readingPanels = false
    let resetMagnification: () -> Void

    var body: some View {
        Form {
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .pad {
                settings.listRowBackground(Color.clear)
            } else {
                settings
            }
            #else
            settings
            #endif
        }
        .formStyle(.grouped)
        #if os(iOS)
        .scrollContentBackground(UIDevice.current.userInterfaceIdiom == .pad ? .hidden : .automatic)
        #endif
        .frame(minWidth: 320, minHeight: fixed ? 230 : 475)
    }

    @ViewBuilder
    private var settings: some View {
        if showsPageTurnEffect {
            Picker("Page Turn Effect", selection: Binding(
                get: { appearance.pageTurnEffect ?? .curl },
                set: { appearance.pageTurnEffect = $0 }
            )) {
                #if os(macOS)
                Text("Slide").tag(ReaderWebAppearance.PageTurnEffect.curl)
                #else
                Text("Page Curl").tag(ReaderWebAppearance.PageTurnEffect.curl)
                #endif
                Text("Instant").tag(ReaderWebAppearance.PageTurnEffect.instant)
            }
            .disabled(!fixed && appearance.flow == .scrolled)
        }
        Picker("Text Layout", selection: $appearance.textBackend) {
            Text(verbatim: "Core Text").tag(ReaderWebAppearance.TextBackend.coreText)
            Text(verbatim: "HarfBuzz").tag(ReaderWebAppearance.TextBackend.harfBuzz)
        }
        if appearance.epubDrawingBackend != nil {
            Picker("Page Renderer", selection: $appearance.epubDrawingBackend) {
                Text(verbatim: "Metal").tag(Optional(ReaderWebAppearance.DrawingBackend.metal))
                Text(verbatim: "Core Graphics").tag(Optional(ReaderWebAppearance.DrawingBackend.coreGraphics))
            }
        }
        if fixed {
            if showsFixedSpreads {
                Picker("Page Layout", selection: $appearance.columns) {
                    Text("Automatic").tag(ReaderWebAppearance.Columns.automatic)
                    Text("Single Page").tag(ReaderWebAppearance.Columns.single)
                    Text("Two Pages").tag(ReaderWebAppearance.Columns.double)
                }
            }
            Picker("Page Zoom", selection: $appearance.fixedZoom) {
                Text("Fit Page").tag(ReaderWebAppearance.FixedZoom.fitPage)
                Text("Fit Width").tag(ReaderWebAppearance.FixedZoom.fitWidth)
                Text("Actual Size").tag(ReaderWebAppearance.FixedZoom.actualSize)
            }
            if readingPanels { Button("Exit Panel Reading", action: resetMagnification) }
            else { Button("Reset Zoom", action: resetMagnification) }
        } else {
            Picker("Theme", selection: $appearance.theme) {
                Text("Light").tag(ReaderWebAppearance.Theme.light)
                Text("Paper").tag(ReaderWebAppearance.Theme.paper)
                Text("Dark").tag(ReaderWebAppearance.Theme.dark)
            }
            Picker("Page Flow", selection: $appearance.flow) {
                Text("Page Turning").tag(ReaderWebAppearance.Flow.paginated)
                Text("Continuous Scroll").tag(ReaderWebAppearance.Flow.scrolled)
            }
            Picker("Columns", selection: $appearance.columns) {
                Text("Automatic").tag(ReaderWebAppearance.Columns.automatic)
                Text("One Column").tag(ReaderWebAppearance.Columns.single)
                Text("Two Columns").tag(ReaderWebAppearance.Columns.double)
            }
            .disabled(appearance.flow == .scrolled)
            typography
            Button("Restore Book Typography") { appearance.restorePublicationTypography() }
        }
    }

    private var showsPageTurnEffect: Bool {
        #if os(macOS)
        true
        #else
        UIDevice.current.userInterfaceIdiom == .pad
        #endif
    }

    @ViewBuilder
    private var typography: some View {
        Picker("Font", selection: $appearance.font) {
            Text("Book Font").tag(ReaderWebAppearance.Font.publication)
            Text("Serif").tag(ReaderWebAppearance.Font.serif)
            Text("Sans Serif").tag(ReaderWebAppearance.Font.sansSerif)
        }
        Stepper(value: $appearance.textSize, in: ReaderWebAppearance.textSizes, step: 5) {
            Text("Text Size \(Double(appearance.textSize) / 100, format: .percent)")
        }
        Picker("Line Spacing", selection: $appearance.lineSpacing) {
            Text("Book Default").tag(ReaderWebAppearance.LineSpacing.publication)
            Text("Compact").tag(ReaderWebAppearance.LineSpacing.compact)
            Text("Regular").tag(ReaderWebAppearance.LineSpacing.regular)
            Text("Relaxed").tag(ReaderWebAppearance.LineSpacing.relaxed)
        }
        Picker("Letter Spacing", selection: $appearance.letterSpacing) {
            Text("Book Default").tag(ReaderWebAppearance.LetterSpacing.publication)
            Text("Tight").tag(ReaderWebAppearance.LetterSpacing.tight)
            Text("Regular").tag(ReaderWebAppearance.LetterSpacing.regular)
            Text("Wide").tag(ReaderWebAppearance.LetterSpacing.wide)
        }
        Picker("Page Margins", selection: $appearance.margins) {
            Text("Default").tag(ReaderWebAppearance.Margins.publication)
            Text("Narrow").tag(ReaderWebAppearance.Margins.narrow)
            Text("Regular").tag(ReaderWebAppearance.Margins.regular)
            Text("Wide").tag(ReaderWebAppearance.Margins.wide)
        }
    }
}
