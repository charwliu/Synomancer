import SwiftUI

struct OpenAISettings: View {
    var refreshModels: () -> Void
    @Bindable var state: OpenAISettingsState
    @Binding var modelList: OpenAIModelList?
    @State private var selectedID: String?
    @State private var status = ""

    var body: some View {
        Section("OpenAI-compatible Services") {
            if let error = state.loadError { Text(error).foregroundStyle(.red) }
            if !state.services.isEmpty {
                Picker("Service", selection: Binding(get: { selectedID ?? state.services.first!.id }, set: { selectedID = $0 })) {
                    ForEach(state.services) { service in
                        Text(service.profile.name).tag(service.id)
                    }
                }
            }
            HStack {
                Button("Add Service") {
                    if let id = state.add() {
                        selectedID = id
                        applyChanges(to: id)
                    }
                }
                if let selected = selected {
                    Button("Remove Service", role: .destructive) {
                        do {
                            try state.removeAndApply(selected.id)
                            selectedID = state.services.first?.id
                            status = ""
                            refreshModels()
                        } catch { status = error.localizedDescription }
                    }
                }
            }.disabled(state.loadError != nil)
            if let selected {
                OpenAIServiceEditor(editor: selected, present: { list in
                    guard self.selected === selected else { return }
                    modelList = list
                }, applyChanges: { applyChanges(to: selected.id) })
                    .id(selected.id)
            }
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
            Text("Each service has its own models and Keychain credentials, even when Base URLs match. Changing a URL loads only that service’s key for the destination. Removing a service deletes its saved keys. Existing conversations remain.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var selected: OpenAIServiceSettingsState? {
        state.services.first { $0.id == selectedID } ?? state.services.first
    }

    private func applyChanges(to id: String) {
        do {
            if try state.applyChanges(to: id) { refreshModels() }
            status = ""
        } catch { status = error.localizedDescription }
    }
}

private struct OpenAIServiceEditor: View {
    @Bindable var editor: OpenAIServiceSettingsState
    let present: (OpenAIModelList) -> Void
    let applyChanges: () -> Void
    @State private var status = ""
    @State private var fetching = false
    @FocusState private var focusedField: Field?

    private enum Field: Hashable {
        case name, baseURL, apiKey, models
    }

    var body: some View {
        Group {
            VStack(alignment: .leading, spacing: 6) {
                Text("Service name").font(.caption).foregroundStyle(.secondary)
                TextField("Service name", text: $editor.profile.name)
                    .labelsHidden().textFieldStyle(.roundedBorder).autocorrectionDisabled()
                    .accessibilityLabel("Service name").frame(maxWidth: .infinity)
                    .focused($focusedField, equals: .name)
            }
            Toggle("Enable this service", isOn: applying($editor.profile.enabled))
            Text("Selecting a model sends conversation text and this service’s key to its configured endpoint. Only use services you trust.")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text("Base URL").font(.caption).foregroundStyle(.secondary)
                TextField("https://api.openai.com/v1", text: Binding(get: { editor.profile.baseURL }, set: { editor.editBaseURL($0) }))
                    .labelsHidden().textFieldStyle(.roundedBorder).autocorrectionDisabled()
                    .accessibilityLabel("Base URL").frame(maxWidth: .infinity)
                    .focused($focusedField, equals: .baseURL)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    #endif
            }
            Text("Default: https://api.openai.com/v1. Include the API path prefix (such as /v1), without /responses or /chat/completions. Remote APIs require HTTPS; loopback servers may use HTTP. Requests do not follow redirects.")
                .font(.caption).foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 6) {
                Text("API Key (optional for compatible servers)").font(.caption).foregroundStyle(.secondary)
                SecureField("Enter API key", text: $editor.apiKey)
                    .textFieldStyle(.roundedBorder).autocorrectionDisabled()
                    .accessibilityLabel("API Key (optional for compatible servers)")
                    .frame(maxWidth: .infinity)
                    .focused($focusedField, equals: .apiKey)
            }
            if let error = editor.keyLoadError { Text(error).font(.caption).foregroundStyle(.red) }
            Link("Get an OpenAI API key", destination: URL(string: "https://platform.openai.com/api-keys")!)
            Toggle("Use Responses API", isOn: applying($editor.profile.useResponses))
            Text("Turn it off for services or models that require Chat Completions.")
                .font(.caption).foregroundStyle(.secondary)
            Toggle("Send temperature parameter", isOn: applying($editor.profile.sendTemperature))
            TextField("Model IDs (one per line)", text: $editor.profile.models, axis: .vertical)
                .font(.system(.body, design: .monospaced)).lineLimit(1...8).autocorrectionDisabled()
                .focused($focusedField, equals: .models)
            Button(fetching ? "Loading…" : "Choose API Models…") { fetch() }
                .disabled(!editor.profile.enabled || fetching)
            if !status.isEmpty { Text(status).font(.caption).foregroundStyle(.secondary) }
        }
        .onSubmit {
            if focusedField != .models { focusedField = nil }
        }
        .onChange(of: focusedField) { previous, _ in
            if previous != nil { applyChanges() }
        }
        .onDisappear(perform: applyChanges)
    }

    private func applying(_ binding: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { binding.wrappedValue }, set: { value in
            binding.wrappedValue = value
            applyChanges()
        })
    }

    private func fetch() {
        fetching = true
        Task {
            defer { fetching = false }
            do {
                try editor.validateKey()
                let configuration = try OpenAIConfiguration.transport(apiKey: editor.apiKey, baseURL: editor.profile.baseURL,
                    useResponses: editor.profile.useResponses, sendTemperature: editor.profile.sendTemperature)
                let ids = try await OpenAIChatService.shared.models(configuration: configuration)
                guard editor.profile.enabled,
                      (try? OpenAIConfiguration.normalizedBaseURL(editor.profile.baseURL)) == configuration.baseURL else { return }
                present(OpenAIModelList(editor: editor, availableIDs: ids, applyChanges: applyChanges))
                status = ""
            } catch { status = error.localizedDescription }
        }
    }
}

struct OpenAIModelList: Identifiable {
    let id = UUID()
    let editor: OpenAIServiceSettingsState
    let availableIDs: [String]
    let applyChanges: () -> Void
}

struct OpenAIModelListView: View {
    let list: OpenAIModelList
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(list.editor.profile.name + " Models").font(.headline)
            Text("Select text models supported by this service and API mode.").font(.caption)
            ScrollView {
                LazyVStack(alignment: .leading) {
                    ForEach(list.availableIDs, id: \.self) { id in
                        Toggle(id, isOn: Binding(get: { list.editor.profile.modelIDs.contains(id) }, set: { selected in
                            var ids = Set(list.editor.profile.modelIDs)
                            if selected { ids.insert(id) } else { ids.remove(id) }
                            list.editor.profile.models = ids.sorted().joined(separator: "\n")
                            list.applyChanges()
                        }))
                    }
                }
            }
            Button("Done") { dismiss() }
        }.padding()
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 400)
        #endif
    }
}
