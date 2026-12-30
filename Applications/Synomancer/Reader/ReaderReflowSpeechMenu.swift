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
    @ObservedObject private var speech = SpeechSynthesizer.shared

    var body: some View {
        Button("Read from Here", systemImage: "play") { actions?.readHere?() }
            .disabled(actions?.readHere == nil)
        Button("Read Selection", systemImage: "text.cursor") { actions?.readSelection?() }
            .disabled(actions?.readSelection == nil)
        if let id = actions?.sessionID, speech.isReading(for: id) {
            Divider()
            if speech.readingError(for: id) != nil {
                Button("Try Again", systemImage: "arrow.clockwise") { speech.retryReading(for: id) }
            }
            if speech.isReaderPaused {
                Button("Resume", systemImage: "play") { speech.continueReading(for: id) }
            } else {
                Button("Pause", systemImage: "pause") { speech.pauseReading(for: id) }
            }
            Button("Stop Reading", systemImage: "stop") { speech.stopReading(for: id) }
        }
        Divider()
        Menu("Playback Speed (\(speech.readingSpeed.title))", systemImage: "speedometer") {
            ReaderSpeechSpeedChoices(current: speech.readingSpeed, select: speech.setReadingSpeed)
        }
        .disabled(actions == nil)
    }
}

private struct ReaderSpeechSpeedChoices: View {
    let current: ReaderPlaybackSpeed
    let select: @MainActor (ReaderPlaybackSpeed) -> Void

    var body: some View {
        ForEach(ReaderPlaybackSpeed.allCases, id: \.self) { speed in
            Button {
                select(speed)
            } label: {
                if speed == current {
                    Label { Text(verbatim: speed.title) } icon: { Image(systemName: "checkmark") }
                } else {
                    Text(verbatim: speed.title)
                }
            }
        }
    }
}

#if os(iOS) || os(macOS)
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

struct ReaderSpeechToolbar: View {
    let actions: ReaderSpeechActions
    let ready: Bool
    let identifierPrefix: String
    var ink: Color? = nil
    @ObservedObject private var speech = SpeechSynthesizer.shared
    @Environment(\.readerControls) private var controls
    @State private var presented = false
    @State private var idleHold = UUID()

    var body: some View {
        let id = actions.sessionID
        let reading = speech.isReading(for: id)
        let paused = reading && speech.isReaderPaused
        let startReading = actions.readSelection ?? actions.readHere
        let startHint: LocalizedStringKey = actions.readSelection == nil ? "Read from Here" : "Read Selection"
        let canRead = paused || (ready && !reading && startReading != nil)
        #if os(macOS)
        let optionsArrowEdge = Edge.bottom
        #else
        let optionsArrowEdge = Edge.top
        #endif
        HStack(spacing: 0) {
            transportButton("Read Aloud", icon: .symbol("play.fill"), identifier: "ReadAloud", enabled: canRead) {
                if paused {
                    speech.continueReading(for: id)
                } else {
                    startReading?()
                }
            }
            .accessibilityHint(Text(paused ? "Resume" : startHint))

            transportButton("Pause", icon: .symbol("pause.fill"), identifier: "PauseReading", enabled: reading && !paused) {
                speech.pauseReading(for: id)
            }

            transportButton("Stop", icon: .symbol("stop.fill"), identifier: "StopReading", enabled: reading) {
                speech.stopReading(for: id)
            }

            transportButton("Speed", icon: .speed, identifier: "ReadAloudOptions", enabled: ready) {
                presented.toggle()
            }
            .accessibilityLabel(Text("Playback Speed (\(speech.readingSpeed.title))"))
            .popover(isPresented: $presented, arrowEdge: optionsArrowEdge) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Playback Speed (\(speech.readingSpeed.title))")
                        .font(.headline)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    ReaderSpeechSpeedChoices(current: speech.readingSpeed) { speed in
                        speech.setReadingSpeed(speed)
                        presented = false
                    }
                }
                .buttonStyle(ReaderSpeechRowStyle())
                .font(.body)
                .padding(10)
                .frame(width: 220)
                .presentationCompactAdaptation(.popover)
            }
        }
        .buttonStyle(.plain)
        .onChange(of: presented) { _, visible in controls?.setIdleHold(visible, for: idleHold) }
        .onDisappear { controls?.setIdleHold(false, for: idleHold) }
    }

    private enum TransportIcon {
        case symbol(String)
        case speed
    }

    private func transportButton(_ title: LocalizedStringKey, icon: TransportIcon, identifier: String,
                                 enabled: Bool, action: @escaping () -> Void) -> some View {
        Button {
            controls?.recordActivity()
            action()
        } label: {
            VStack(spacing: 3) {
                switch icon {
                case .symbol(let symbol):
                    Image(systemName: symbol)
                        .font(.system(size: 15, weight: .semibold))
                case .speed:
                    Text(verbatim: speech.readingSpeed.title)
                        .font(.system(size: 15, weight: .semibold).monospacedDigit())
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                Text(title)
                    .font(.caption2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }
            .padding(.horizontal, 2)
            .frame(width: ReaderRoundButtonLabel.diameter, height: ReaderRoundButtonLabel.diameter)
            .foregroundStyle(ink ?? .primary)
            .opacity(enabled ? 1 : 0.35)
            .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier(identifierPrefix + identifier)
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
