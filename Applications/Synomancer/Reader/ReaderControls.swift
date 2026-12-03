import Observation
import SwiftUI

@MainActor
@Observable
final class ReaderControls {
    private(set) var hidden = false

    func toggle() { hidden.toggle() }
    func show() { hidden = false }
}

extension EnvironmentValues {
    @Entry var readerControls: ReaderControls? = nil
}
