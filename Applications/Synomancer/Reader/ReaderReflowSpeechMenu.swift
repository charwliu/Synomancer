import SwiftUI

struct ReaderReflowSpeechMenu<Session: ReaderReflowSession>: View {
    let session: Session
    var round = false
    @ObservedObject private var speech = SpeechSynthesizer.shared

    var body: some View {
        let playing = speech.isReading(for: session.speechID)
        let symbol = playing ? "speaker.wave.2.fill" : "speaker.wave.2"
        Menu {
            Button("Read from Here", systemImage: "play") { session.readAloud() }
            Button("Read Selection", systemImage: "text.cursor") {
                if let selector = session.selectedLocation?.selector { session.readAloud(selection: selector) }
            }
            .disabled(session.selectedLocation?.selector == nil)
            if playing {
                Divider()
                if speech.readingError(for: session.speechID) != nil {
                    Button("Try Again", systemImage: "arrow.clockwise") { speech.retryReading(for: session.speechID) }
                }
                if speech.isReaderPaused {
                    Button("Resume", systemImage: "play") { speech.continueReading(for: session.speechID) }
                } else {
                    Button("Pause", systemImage: "pause") { speech.pauseReading(for: session.speechID) }
                }
                Button("Stop Reading", systemImage: "stop") { session.stopReading() }
            }
        } label: {
            #if os(iOS)
            if round {
                ReaderRoundButtonLabel(symbol: symbol).accessibilityLabel("Read Aloud")
            } else {
                Label("Read Aloud", systemImage: symbol)
            }
            #else
            Label("Read Aloud", systemImage: symbol)
            #endif
        }
        .disabled(!session.ready)
    }
}

struct ReaderReflowSpeechAlerts<Session: ReaderReflowSession>: ViewModifier {
    let session: Session
    let active: Bool
    @ObservedObject private var speech = SpeechSynthesizer.shared
    @State private var retryMessage: String?

    func body(content: Content) -> some View {
        content
            .alert("Read Aloud", isPresented: Binding(get: { active && session.speechError != nil },
                                                     set: { if !$0 { session.clearSpeechError() } })) {
                Button("OK", role: .cancel) { session.clearSpeechError() }
            } message: { Text(session.speechError ?? "") }
            .onChange(of: speech.readingError(for: session.speechID)) { _, error in
                if active { retryMessage = error }
            }
            .onChange(of: active) { _, active in
                if !active { retryMessage = nil }
            }
            .alert("Read Aloud", isPresented: Binding(get: { active && retryMessage != nil },
                                                     set: { if !$0 { retryMessage = nil } })) {
                Button("Try Again") { speech.retryReading(for: session.speechID) }
                Button("OK", role: .cancel) {}
            } message: { Text(retryMessage ?? "") }
    }
}
