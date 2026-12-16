import SwiftUI

struct LocalSpeechSettings: View {
    var body: some View {
        Section("Local Voice Input") {
            Text("KernStride · macOS")
            Text("Uses installed offline speech recognition resources for your preferred language.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }
}
