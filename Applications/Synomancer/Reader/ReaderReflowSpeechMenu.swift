import SwiftUI

struct ReaderSpeechActions: Equatable, Sendable {
    let sessionID: UUID
    var readHere: ReaderCommandActions.Action?
    var readSelection: ReaderCommandActions.Action?

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.sessionID == rhs.sessionID && (lhs.readHere != nil) == (rhs.readHere != nil)
            && (lhs.readSelection != nil) == (rhs.readSelection != nil)
    }
}

extension ReaderReflowSession {
    var readingActions: ReaderSpeechActions {
        var actions = ReaderSpeechActions(sessionID: speechID, readHere: { self.readAloud() })
        if selectedLocation?.selector != nil {
            actions.readSelection = {
                if let selector = self.selectedLocation?.selector { self.readAloud(selection: selector) }
            }
        }
        return actions
    }
}

struct ReaderSpeechMenuItems: View {
    let actions: ReaderSpeechActions?
    var onCommand: (() -> Void)? = nil
    @ObservedObject private var speech = SpeechSynthesizer.shared

    private func perform(_ command: () -> Void) {
        command()
        onCommand?()
    }

    var body: some View {
        Button("Read from Here", systemImage: "play") { perform { actions?.readHere?() } }
            .disabled(actions?.readHere == nil)
        Button("Read Selection", systemImage: "text.cursor") { perform { actions?.readSelection?() } }
            .disabled(actions?.readSelection == nil)
        if let id = actions?.sessionID, speech.isReading(for: id) {
            Divider()
            if speech.readingError(for: id) != nil {
                Button("Try Again", systemImage: "arrow.clockwise") { perform { speech.retryReading(for: id) } }
            }
            if speech.isReaderPaused {
                Button("Resume", systemImage: "play") { perform { speech.continueReading(for: id) } }
            } else {
                Button("Pause", systemImage: "pause") { perform { speech.pauseReading(for: id) } }
            }
            Button("Stop Reading", systemImage: "stop") { perform { speech.stopReading(for: id) } }
        }
        Divider()
        Menu("Playback Speed (\(speech.readingSpeed.title))", systemImage: "speedometer") {
            ForEach(ReaderPlaybackSpeed.allCases, id: \.self) { speed in
                Button {
                    perform { speech.setReadingSpeed(speed) }
                } label: {
                    if speed == speech.readingSpeed {
                        Label { Text(verbatim: speed.title) } icon: { Image(systemName: "checkmark") }
                    } else {
                        Text(verbatim: speed.title)
                    }
                }
            }
        }
        .disabled(actions == nil)
    }
}

#if os(iOS)
private struct ReaderSpeechRowStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .labelStyle(.titleAndIcon)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .padding(.horizontal, 12)
            .contentShape(Rectangle())
            .foregroundStyle(enabled ? Color.primary : Color.secondary)
            .opacity(configuration.isPressed ? 0.5 : 1)
    }
}

struct ReaderEPUBSpeechPopover: View {
    let session: EBookSession
    let ink: Color
    @ObservedObject private var speech = SpeechSynthesizer.shared
    @Environment(\.readerControls) private var controls
    @State private var presented = false
    @State private var idleHold = UUID()

    var body: some View {
        let playing = speech.isReading(for: session.speechID)
        Button {
            presented.toggle()
        } label: {
            ReaderRoundButtonLabel(symbol: playing ? "speaker.wave.2.fill" : "speaker.wave.2",
                                   ink: ink, showsBackground: false)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Read Aloud")
        .accessibilityIdentifier("ReaderEPUBReadAloud")
        .accessibilityAddTraits(playing ? .isSelected : [])
        .disabled(!session.ready)
        .popover(isPresented: $presented, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 2) {
                ReaderSpeechMenuItems(actions: session.readingActions, onCommand: { presented = false })
            }
            .buttonStyle(ReaderSpeechRowStyle())
            .font(.body)
            .padding(10)
            .frame(width: 290)
            .presentationCompactAdaptation(.popover)
        }
        .onChange(of: presented) { _, visible in controls?.setIdleHold(visible, for: idleHold) }
        .onDisappear { controls?.setIdleHold(false, for: idleHold) }
    }
}
#endif

struct ReaderReflowSpeechMenu<Session: ReaderReflowSession>: View {
    let session: Session
    var round = false
    var showsRoundBackground = true
    @ObservedObject private var speech = SpeechSynthesizer.shared

    var body: some View {
        let playing = speech.isReading(for: session.speechID)
        let symbol = playing ? "speaker.wave.2.fill" : "speaker.wave.2"
        Menu {
            ReaderSpeechMenuItems(actions: session.readingActions)
        } label: {
            if round {
                ReaderRoundButtonLabel(symbol: symbol, showsBackground: showsRoundBackground).accessibilityLabel("Read Aloud")
            } else {
                Label("Read Aloud", systemImage: symbol)
            }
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
